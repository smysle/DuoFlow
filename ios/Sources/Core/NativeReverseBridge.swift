import Darwin
import Foundation
import Network
import UIKit
import WebKit

/// Handles Go core reverse-bridge requests arriving over `WS /api/v1/native/bridge`,
/// executing `webview.eval` calls inside domain-split, window-attached hidden desktop `WKWebView`s.
@MainActor
public final class NativeReverseBridge: NSObject {
    public static let desktopChromeUserAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    private static let blankDocumentHTML = "<!doctype html><html><head></head><body></body></html>"
    private static let webViewHostContainerFrame = CGRect(x: 0, y: 0, width: 1, height: 1)
    private static let webViewFrame = CGRect(x: 0, y: 0, width: 1280, height: 800)
    private static let lowMemoryThresholdBytes: UInt64 = 4_500_000_000
    private static let lowMemoryIdleTeardownNanoseconds: UInt64 = 45_000_000_000
    private static let standardIdleTeardownNanoseconds: UInt64 = 90_000_000_000
    private static let defaultEvalTimeoutMs: Int64 = 20_000
    private static let maxEvalTimeoutMs: Int64 = 3_600_000
    private static let defaultCookieLifetimeSeconds: TimeInterval = 180 * 24 * 60 * 60

    private static var idleTeardownNanoseconds: UInt64 {
        ProcessInfo.processInfo.physicalMemory <= lowMemoryThresholdBytes
            ? lowMemoryIdleTeardownNanoseconds
            : standardIdleTeardownNanoseconds
    }

    private static let domesticDirectHostSuffixes: [String] = [
        "douyin.com", "iesdouyin.com", "bytedance.com", "snssdk.com", "zijieapi.com",
        "bilibili.com", "b23.tv", "biligame.com", "biliapi.net", "biliapi.com", "hdslb.com",
        "fanqienovel.com",
        "ximalaya.com", "xmcdn.com",
    ]

    private static let overseasHostSuffixes: [String] = [
        "tiktok.com", "tiktokv.com", "tiktokcdn.com", "tiktokw.us", "byteoversea.com", "musical.ly",
        "youtube.com", "youtu.be", "googlevideo.com", "google.com", "gstatic.com", "ytimg.com", "googleapis.com",
    ]

    private static let youtubeUserAgentHostSuffixes: [String] = [
        "youtube.com", "youtu.be", "googlevideo.com", "google.com",
    ]

    private final class WebViewSlot {
        var webView: WKWebView?
        var currentPageKey: String?
        var inFlightNavigation: WKNavigation?
    }

    private let client: CoreClient
    private var isRunning = false
    private var activeBridgeSessionID: UUID?
    private var activeBridgeSocket: ActiveWebSocketBox?
    private var bridgeTask: Task<Void, Never>?
    private static let maxPendingFrames = 16
    private var frameTasks: [UUID: (task: Task<Void, Never>, bytes: Int)] = [:]

    /// Persistent direct pool (`WKWebsiteDataStore.default()`) for domestic platforms and unproxied loads.
    private let directSlot = WebViewSlot()
    /// Proxy-isolated pool (`proxyDataStore`) exclusively for overseas platforms when a custom proxy is active.
    private let proxySlot = WebViewSlot()
    private var webViewHostContainer: UIView?
    private weak var activeEvalWebView: WKWebView?

    private var proxyDataStore: WKWebsiteDataStore?
    private var proxyStoreNeedsCookieSync = false
    private var proxyCookieSyncTask: Task<Void, Never>?
    private var cachedCookiesByMode: [CoreMode: [WebAuthCookie]] = [:]

    private var pendingNavigation: WKNavigation?
    private var navigationID: UUID?
    private var navigationContinuation: CheckedContinuation<Void, Error>?
    private var navigationTimeoutTask: Task<Void, Never>?

    private var activeEvalID: UUID?
    private var activeEvalContinuation: CheckedContinuation<String, Error>?
    private var activeEvalTimeoutTask: Task<Void, Never>?

    private var idleTeardownTask: Task<Void, Never>?

    private var isEvaluating = false
    private var evalWaiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    private var lastAppliedProxyURL: String = ""

    public init(client: CoreClient) {
        self.client = client
        super.init()
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        let sessionID = UUID()
        let socketBox = ActiveWebSocketBox()
        activeBridgeSessionID = sessionID
        activeBridgeSocket = socketBox
        launchBridgeLoop(sessionID: sessionID, socketBox: socketBox)
    }

    public func stop() {
        isRunning = false
        activeBridgeSessionID = nil
        activeBridgeSocket?.close()
        activeBridgeSocket = nil
        bridgeTask?.cancel()
        bridgeTask = nil

        proxyCookieSyncTask?.cancel()
        proxyCookieSyncTask = nil

        cancelAllFrameTasks()
        cancelAllEvalWaiters()
        tearDownAllWebViews(reason: BridgeError.cancelled)
    }

    /// Destroys and detaches all hidden `WKWebView` instances immediately when iOS reports memory pressure.
    public func trimMemory() {
        tearDownAllWebViews(reason: BridgeError.cancelled)
    }

    /// Configures an isolated non-default `WKWebsiteDataStore` for overseas domains when an explicit proxy is set,
    /// without ever mutating `WKWebsiteDataStore.default().proxyConfigurations` or disturbing domestic WebViews.
    public func updateProxy(_ proxyURL: String) {
        let trimmed = proxyURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != lastAppliedProxyURL else { return }
        lastAppliedProxyURL = trimmed

        proxyCookieSyncTask?.cancel()
        proxyCookieSyncTask = nil

        if !trimmed.isEmpty, let configuration = DuoNetworkProxyHelper.makeProxyConfiguration(from: trimmed) {
            let store = WKWebsiteDataStore.nonPersistent()
            store.proxyConfigurations = [configuration]
            proxyDataStore = store
            proxyStoreNeedsCookieSync = true
            proxyCookieSyncTask = Task { @MainActor [weak self, weak store] in
                guard let self, let store else { return }
                await self.reinjectOverseasCookies(into: store)
            }
        } else {
            proxyDataStore = nil
            proxyStoreNeedsCookieSync = false
        }

        proxySlot.currentPageKey = nil
        proxySlot.inFlightNavigation = nil
        if !isEvaluating || activeEvalWebView !== proxySlot.webView {
            tearDownSlot(proxySlot, reason: BridgeError.cancelled)
        }
    }

    /// Injects logged-in or manually imported cookies into `.default()` and any active `proxyDataStore`,
    /// and caches them in memory so recreating `proxyDataStore` after a proxy change automatically re-injects them.
    public func syncCookies(_ cookies: [WebAuthCookie], for mode: CoreMode) async {
        guard !cookies.isEmpty else { return }

        if mode == .live {
            var merged = cachedCookiesByMode[mode] ?? []
            for cookie in cookies {
                merged.removeAll {
                    $0.name == cookie.name
                        && ($0.domain ?? "") == (cookie.domain ?? "")
                        && ($0.path ?? "/") == (cookie.path ?? "/")
                }
                merged.append(cookie)
            }
            cachedCookiesByMode[mode] = merged
        } else {
            cachedCookiesByMode[mode] = cookies
        }

        if let syncTask = proxyCookieSyncTask {
            await syncTask.value
        }

        let httpCookies = Self.makeHTTPCookies(from: cookies, for: mode)
        guard !httpCookies.isEmpty else { return }

        await Self.injectCookies(httpCookies, into: WKWebsiteDataStore.default())
        if let proxyStore = proxyDataStore {
            let overseasCookies = Self.isOverseasMode(mode)
                ? httpCookies
                : httpCookies.filter { Self.isOverseasCookieDomain($0.domain) }
            if !overseasCookies.isEmpty {
                await Self.injectCookies(overseasCookies, into: proxyStore)
            }
        }

        let targetDomains = Self.resolveTargetDomains(for: mode, fallbackCookies: cookies)
        if !targetDomains.isEmpty {
            tearDownWebViewsMatching(domains: targetDomains)
        }
    }

    /// Deletes matching domain cookies for `mode` from both `.default()` and `proxyDataStore`,
    /// clears in-memory cached cookies, and tears down any active `WKWebView` loaded on that mode's host.
    public func clearCookies(for mode: CoreMode) async {
        let removedCached = cachedCookiesByMode.removeValue(forKey: mode) ?? []
        if let syncTask = proxyCookieSyncTask {
            await syncTask.value
        }

        let targetDomains = Self.resolveTargetDomains(for: mode, fallbackCookies: removedCached)
        guard !targetDomains.isEmpty else { return }

        await Self.deleteMatchingCookies(domains: targetDomains, from: WKWebsiteDataStore.default())
        if let proxyStore = proxyDataStore {
            await Self.deleteMatchingCookies(domains: targetDomains, from: proxyStore)
        }
        tearDownWebViewsMatching(domains: targetDomains)
    }

    private static func resolveTargetDomains(for mode: CoreMode, fallbackCookies: [WebAuthCookie]) -> [String] {
        var targetDomains = cookieClearDomains(for: mode)
        if targetDomains.isEmpty {
            var seen = Set<String>()
            for cookie in fallbackCookies {
                let cleaned = cookie.domain?
                    .trimmingCharacters(in: CharacterSet(charactersIn: ". \t\r\n"))
                    .lowercased() ?? ""
                if !cleaned.isEmpty, seen.insert(cleaned).inserted {
                    targetDomains.append(cleaned)
                }
            }
        }
        return targetDomains
    }

    // MARK: - WebSocket Loop

    private func launchBridgeLoop(sessionID: UUID, socketBox: ActiveWebSocketBox) {
        let client = self.client
        bridgeTask = Task { [weak self] in
            await CoreWebSocketLoop.run(
                activeSocket: socketBox,
                shouldContinue: { [weak self] in self != nil && !socketBox.isClosed },
                makeTask: { client.makeBridgeWebSocketTask() },
                onMessage: { [weak self] frameData, wsTask in
                    guard let bridge = self else { return }
                    await bridge.enqueueBridgeFrame(frameData, on: wsTask, sessionID: sessionID)
                },
                onDisconnect: { [weak self] in
                    guard let bridge = self else { return }
                    await bridge.handleBridgeDisconnect(sessionID: sessionID)
                }
            )
        }
    }

    private func handleBridgeDisconnect(sessionID: UUID) {
        guard activeBridgeSessionID == sessionID else { return }
        cancelAllFrameTasks()
    }

    private func enqueueBridgeFrame(_ frameData: Data, on wsTask: URLSessionWebSocketTask, sessionID: UUID) async {
        guard isRunning, activeBridgeSessionID == sessionID else { return }
        // WebView 串行执行。按数量和总字节限制等待队列，超限时直接回复，避免拖到超时。
        let pendingBytes = frameTasks.values.reduce(0) { $0 + $1.bytes }
        guard frameTasks.count < Self.maxPendingFrames,
              frameData.count <= CoreClient.bridgeMaxMessageBytes - pendingBytes else {
            let envelope = try? JSONDecoder().decode(BridgeEnvelope.self, from: frameData)
            let reply = BridgeReply(id: envelope?.id ?? "", result: nil, error: "网页处理繁忙，请稍后重试")
            try? await wsTask.send(.string(encodeReply(reply)))
            return
        }
        let taskID = UUID()
        let frameTask = Task { [weak self, weak wsTask] in
            defer {
                self?.frameTasks.removeValue(forKey: taskID)
            }
            guard let self, let wsTask, !Task.isCancelled else { return }
            let replyJSON = await self.handleFrame(frameData)
            guard !Task.isCancelled, self.isRunning, self.activeBridgeSessionID == sessionID else { return }
            try? await wsTask.send(.string(replyJSON))
        }
        frameTasks[taskID] = (frameTask, frameData.count)
    }

    private func cancelAllFrameTasks() {
        let tasks = frameTasks
        frameTasks.removeAll()
        for entry in tasks.values {
            entry.task.cancel()
        }
    }

    // MARK: - Frame Handling

    private func handleFrame(_ data: Data) async -> String {
        guard let envelope = try? JSONDecoder().decode(BridgeEnvelope.self, from: data) else {
            return encodeReply(BridgeReply(id: "", result: nil, error: "bad request frame"))
        }

        switch envelope.method {
        case "webview.eval":
            do {
                let request = try JSONDecoder().decode(WebEvalRequest.self, from: data)
                let result = try await evalInWebView(request.params)
                return encodeReply(BridgeReply(id: envelope.id, result: result, error: ""))
            } catch {
                return encodeReply(BridgeReply(id: envelope.id, result: nil, error: error.localizedDescription))
            }
        default:
            return encodeReply(BridgeReply(id: envelope.id, result: nil, error: "unsupported method: \(envelope.method)"))
        }
    }

    private func encodeReply(_ reply: BridgeReply) -> String {
        guard let encoded = try? JSONEncoder().encode(reply),
              let text = String(data: encoded, encoding: .utf8) else {
            return #"{"id":"","result":null,"error":"failed to encode bridge reply"}"#
        }
        return text
    }

    // MARK: - Serialized WKWebView Evaluation & Idle Teardown

    private static func remainingDuration(until deadline: ContinuousClock.Instant) throws -> Duration {
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard remaining > .zero else {
            throw BridgeError.timedOut
        }
        return min(remaining, .milliseconds(maxEvalTimeoutMs))
    }

    private static func clampedMilliseconds(from duration: Duration) -> Int64 {
        let (seconds, attoseconds) = duration.components
        if seconds <= 0 && attoseconds <= 0 {
            return 0
        }
        if seconds >= maxEvalTimeoutMs / 1_000 {
            return maxEvalTimeoutMs
        }
        let msFromSeconds = seconds * 1_000
        let msFromAttoseconds = attoseconds / 1_000_000_000_000_000
        return min(maxEvalTimeoutMs, max(1, msFromSeconds + msFromAttoseconds))
    }

    private func acquireEvalLock(deadline: ContinuousClock.Instant) async throws {
        guard isRunning, !Task.isCancelled else {
            throw BridgeError.cancelled
        }
        let remaining = try Self.remainingDuration(until: deadline)
        if !isEvaluating {
            isEvaluating = true
            cancelIdleTeardownTimer()
            return
        }
        let waiterID = UUID()
        let waiterTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: remaining, clock: .continuous)
            guard !Task.isCancelled else { return }
            self?.failEvalWaiter(id: waiterID, error: BridgeError.timedOut)
        }
        defer {
            waiterTimeoutTask.cancel()
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard isRunning, !Task.isCancelled else {
                    continuation.resume(throwing: BridgeError.cancelled)
                    return
                }
                guard ContinuousClock.now.duration(to: deadline) > .zero else {
                    continuation.resume(throwing: BridgeError.timedOut)
                    return
                }
                evalWaiters.append((id: waiterID, continuation: continuation))
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.failEvalWaiter(id: waiterID, error: BridgeError.cancelled)
            }
        }
        cancelIdleTeardownTimer()
    }

    private func failEvalWaiter(id: UUID, error: Error) {
        guard let index = evalWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = evalWaiters.remove(at: index)
        waiter.continuation.resume(throwing: error)
    }

    private func cancelAllEvalWaiters() {
        let waiters = evalWaiters
        evalWaiters.removeAll()
        for waiter in waiters {
            waiter.continuation.resume(throwing: BridgeError.cancelled)
        }
    }

    private func releaseEvalLock() {
        while !evalWaiters.isEmpty {
            let next = evalWaiters.removeFirst()
            if isRunning {
                next.continuation.resume()
                return
            }
            next.continuation.resume(throwing: BridgeError.cancelled)
        }
        isEvaluating = false
        if proxyDataStore == nil, proxySlot.webView != nil {
            tearDownSlot(proxySlot, reason: BridgeError.cancelled)
        }
        if isRunning {
            scheduleIdleTeardownTimer()
        }
    }

    private func cancelIdleTeardownTimer() {
        idleTeardownTask?.cancel()
        idleTeardownTask = nil
    }

    private func scheduleIdleTeardownTimer() {
        idleTeardownTask?.cancel()
        guard directSlot.webView != nil || proxySlot.webView != nil else {
            idleTeardownTask = nil
            return
        }
        let timeoutNanoseconds = Self.idleTeardownNanoseconds
        idleTeardownTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: timeoutNanoseconds)
            guard !Task.isCancelled, let self else { return }
            guard !self.isEvaluating, self.evalWaiters.isEmpty else { return }
            self.tearDownAllWebViews(reason: BridgeError.cancelled)
        }
    }

    private func tearDownAllWebViews(reason: Error) {
        cancelIdleTeardownTimer()
        finishNavigation(with: .failure(reason))
        finishActiveEval(with: .failure(reason))
        activeEvalWebView = nil
        tearDownSlot(directSlot, reason: reason)
        tearDownSlot(proxySlot, reason: reason)
    }

    private func tearDownSlot(_ slot: WebViewSlot, reason: Error) {
        if let existing = slot.webView {
            if activeEvalWebView === existing {
                finishNavigation(with: .failure(reason))
                finishActiveEval(with: .failure(reason))
                activeEvalWebView = nil
            }
            existing.stopLoading()
            existing.navigationDelegate = nil
            existing.removeFromSuperview()
        }
        slot.webView = nil
        slot.currentPageKey = nil
        slot.inFlightNavigation = nil
        removeWebViewHostContainerIfUnused()
    }

    private func removeWebViewHostContainerIfUnused() {
        guard directSlot.webView == nil && proxySlot.webView == nil else { return }
        webViewHostContainer?.removeFromSuperview()
        webViewHostContainer = nil
    }

    private func tearDownWebViewsMatching(domains: [String]) {
        for slot in [directSlot, proxySlot] {
            if slotMatches(slot, domains: domains) {
                tearDownSlot(slot, reason: BridgeError.cancelled)
            }
        }
    }

    private func slotMatches(_ slot: WebViewSlot, domains: [String]) -> Bool {
        if let currentHost = slot.webView?.url?.host,
           DuoNetworkProxyHelper.hostMatches(currentHost, suffixes: domains) {
            return true
        }
        if let key = slot.currentPageKey {
            let rawURL = key.hasPrefix("blank:") ? String(key.dropFirst("blank:".count)) : key
            if let keyHost = URL(string: rawURL)?.host,
               DuoNetworkProxyHelper.hostMatches(keyHost, suffixes: domains) {
                return true
            }
        }
        return false
    }

    private func slot(for webView: WKWebView) -> WebViewSlot? {
        if directSlot.webView === webView { return directSlot }
        if proxySlot.webView === webView { return proxySlot }
        return nil
    }

    private func evalInWebView(_ params: WebEvalParams) async throws -> WebEvalResult {
        guard isRunning, !Task.isCancelled else {
            throw BridgeError.cancelled
        }

        guard let targetURL = URL(string: params.url) else {
            throw BridgeError.invalidURL(params.url)
        }

        let rawTimeoutMs = params.timeoutMs ?? Self.defaultEvalTimeoutMs
        guard rawTimeoutMs > 0 else {
            throw BridgeError.timedOut
        }
        let effectiveTimeoutMs = min(rawTimeoutMs, Self.maxEvalTimeoutMs)
        let deadline = ContinuousClock.now + .milliseconds(effectiveTimeoutMs)

        try await acquireEvalLock(deadline: deadline)
        defer { releaseEvalLock() }

        guard isRunning, !Task.isCancelled else {
            throw BridgeError.cancelled
        }
        _ = try Self.remainingDuration(until: deadline)

        if proxyDataStore != nil && Self.shouldUseProxyPool(for: targetURL) {
            await ensureProxyCookiesSynced()
            guard isRunning, !Task.isCancelled else {
                throw BridgeError.cancelled
            }
            _ = try Self.remainingDuration(until: deadline)
        }

        let useProxyPool = (proxyDataStore != nil) && Self.shouldUseProxyPool(for: targetURL)
        let targetSlot = useProxyPool ? proxySlot : directSlot
        let targetStore = useProxyPool ? (proxyDataStore ?? WKWebsiteDataStore.default()) : WKWebsiteDataStore.default()

        let view = ensureWebView(in: targetSlot, dataStore: targetStore)
        activeEvalWebView = view
        defer {
            if activeEvalWebView === view {
                activeEvalWebView = nil
            }
        }

        var value: String = ""
        for attempt in 0...1 {
            guard isRunning, !Task.isCancelled, targetSlot.webView === view, activeEvalWebView === view else {
                throw BridgeError.cancelled
            }
            try await ensurePageLoaded(in: view, slot: targetSlot, url: targetURL, blank: params.blank, deadline: deadline)

            guard isRunning, !Task.isCancelled, targetSlot.webView === view, activeEvalWebView === view else {
                throw BridgeError.cancelled
            }

            let remaining = try Self.remainingDuration(until: deadline)
            let remainingMs = Self.clampedMilliseconds(from: remaining)

            do {
                value = try await evaluateScript(in: view, js: params.js, timeoutMs: remainingMs)
                break
            } catch BridgeError.pageReloaded where attempt == 0 {
                // WAF challenge or redirect reloaded the page mid-eval: await the in-flight navigation and retry once (#574).
                _ = try Self.remainingDuration(until: deadline)
                continue
            }
        }
        let cookies = await Self.matchingCookies(for: targetURL, from: view.configuration.websiteDataStore)
        return WebEvalResult(value: value, cookies: cookies)
    }

    private func ensureWebView(in slot: WebViewSlot, dataStore: WKWebsiteDataStore) -> WKWebView {
        if let existing = slot.webView, existing.configuration.websiteDataStore === dataStore {
            attachWebViewIfPossible(existing)
            return existing
        }
        if slot.webView != nil {
            tearDownSlot(slot, reason: BridgeError.cancelled)
        }

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.defaultWebpagePreferences.preferredContentMode = .desktop
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = .all

        let view = WKWebView(frame: Self.webViewFrame, configuration: configuration)
        view.navigationDelegate = self
        attachWebViewIfPossible(view)
        slot.webView = view
        return view
    }

    /// Attaches the hidden desktop `WKWebView` inside a shared 1×1 clipped container behind the
    /// root view of the active key `UIWindow` when available so iOS WebKit keeps
    /// `document.visibilityState == "visible"` and computes real 1280×800 layout geometry
    /// without rendering a full-screen surface behind translucent chrome.
    private func attachWebViewIfPossible(_ view: WKWebView) {
        view.autoresizingMask = []
        if view.frame != Self.webViewFrame {
            view.frame = Self.webViewFrame
        }
        view.alpha = 1.0
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        view.accessibilityElementsHidden = true
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.isScrollEnabled = false

        guard let window = Self.activeKeyWindow() else { return }
        let container = ensureWebViewHostContainer(in: window)
        if view.superview !== container {
            view.removeFromSuperview()
            container.addSubview(view)
        }
        view.setNeedsLayout()
        view.layoutIfNeeded()
    }

    private func ensureWebViewHostContainer(in window: UIWindow) -> UIView {
        let container: UIView
        if let existing = webViewHostContainer {
            container = existing
            if container.frame != Self.webViewHostContainerFrame {
                container.frame = Self.webViewHostContainerFrame
            }
        } else {
            let created = UIView(frame: Self.webViewHostContainerFrame)
            created.isAccessibilityElement = false
            created.accessibilityElementsHidden = true
            created.isOpaque = false
            created.autoresizingMask = []
            webViewHostContainer = created
            container = created
        }

        container.clipsToBounds = true
        container.alpha = 0.01
        container.isUserInteractionEnabled = false
        container.backgroundColor = .clear

        if container.superview !== window {
            container.removeFromSuperview()
            window.insertSubview(container, at: 0)
        } else {
            window.sendSubviewToBack(container)
        }
        return container
    }

    private static func activeKeyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .sorted { scenePriority($0.activationState) < scenePriority($1.activationState) }
        for scene in scenes {
            if let keyWindow = scene.windows.first(where: { $0.isKeyWindow && !$0.isHidden }) {
                return keyWindow
            }
            if let visibleWindow = scene.windows.first(where: { !$0.isHidden }) {
                return visibleWindow
            }
        }
        return nil
    }

    private static func scenePriority(_ state: UIScene.ActivationState) -> Int {
        switch state {
        case .foregroundActive: return 0
        case .foregroundInactive: return 1
        case .background: return 2
        case .unattached: return 3
        @unknown default: return 4
        }
    }

    private func awaitInFlightNavigationIfNeeded(
        in view: WKWebView,
        slot: WebViewSlot,
        pageKey: String,
        deadline: ContinuousClock.Instant
    ) async throws {
        while slot.currentPageKey == pageKey, slot.inFlightNavigation != nil {
            guard isRunning, !Task.isCancelled, slot.webView === view, activeEvalWebView === view else {
                throw BridgeError.cancelled
            }
            guard view.isLoading else {
                slot.inFlightNavigation = nil
                return
            }

            let remaining = try Self.remainingDuration(until: deadline)
            let navID = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    guard isRunning, !Task.isCancelled, slot.webView === view, activeEvalWebView === view else {
                        continuation.resume(throwing: BridgeError.cancelled)
                        return
                    }
                    guard let currentInFlight = slot.inFlightNavigation, view.isLoading else {
                        slot.inFlightNavigation = nil
                        continuation.resume()
                        return
                    }

                    navigationID = navID
                    navigationContinuation = continuation
                    pendingNavigation = currentInFlight

                    navigationTimeoutTask = Task { @MainActor [weak self, weak view, weak slot] in
                        try? await Task.sleep(for: remaining, clock: .continuous)
                        guard !Task.isCancelled, let self, self.navigationID == navID else { return }
                        slot?.currentPageKey = nil
                        slot?.inFlightNavigation = nil
                        self.finishNavigation(id: navID, with: .failure(BridgeError.timedOut))
                        view?.stopLoading()
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self, weak view, weak slot] in
                    guard let self, self.navigationID == navID else { return }
                    slot?.currentPageKey = nil
                    slot?.inFlightNavigation = nil
                    self.finishNavigation(id: navID, with: .failure(BridgeError.cancelled))
                    view?.stopLoading()
                }
            }
        }
    }

    private func ensurePageLoaded(
        in view: WKWebView,
        slot: WebViewSlot,
        url: URL,
        blank: Bool,
        deadline: ContinuousClock.Instant
    ) async throws {
        let pageKey = blank ? "blank:\(url.absoluteString)" : url.absoluteString
        if slot.currentPageKey == pageKey {
            try await awaitInFlightNavigationIfNeeded(in: view, slot: slot, pageKey: pageKey, deadline: deadline)
            if slot.currentPageKey == pageKey {
                return
            }
        }

        guard isRunning, !Task.isCancelled, slot.webView === view, activeEvalWebView === view else {
            throw BridgeError.cancelled
        }

        let desiredUserAgent = Self.usesDesktopChromeUserAgent(for: url) ? Self.desktopChromeUserAgent : nil
        if view.customUserAgent != desiredUserAgent {
            view.customUserAgent = desiredUserAgent
        }
        if view.frame != Self.webViewFrame {
            view.frame = Self.webViewFrame
        }

        finishNavigation(with: .failure(BridgeError.cancelled))
        view.stopLoading()
        slot.inFlightNavigation = nil
        slot.currentPageKey = pageKey

        let remaining: Duration
        do {
            remaining = try Self.remainingDuration(until: deadline)
        } catch {
            slot.currentPageKey = nil
            throw error
        }

        let navID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard isRunning, !Task.isCancelled, slot.webView === view, activeEvalWebView === view else {
                    slot.currentPageKey = nil
                    slot.inFlightNavigation = nil
                    continuation.resume(throwing: BridgeError.cancelled)
                    return
                }

                navigationID = navID
                navigationContinuation = continuation
                pendingNavigation = nil

                let nav: WKNavigation?
                if blank {
                    nav = view.loadHTMLString(Self.blankDocumentHTML, baseURL: url)
                } else {
                    nav = view.load(URLRequest(url: url))
                }
                guard let nav else {
                    slot.currentPageKey = nil
                    slot.inFlightNavigation = nil
                    finishNavigation(id: navID, with: .failure(BridgeError.navigationFailed("无法发起页面加载")))
                    return
                }
                guard navigationID == navID else { return }
                if pendingNavigation == nil {
                    pendingNavigation = nav
                }
                if slot.inFlightNavigation == nil {
                    slot.inFlightNavigation = nav
                }

                navigationTimeoutTask = Task { @MainActor [weak self, weak view, weak slot] in
                    try? await Task.sleep(for: remaining, clock: .continuous)
                    guard !Task.isCancelled, let self, self.navigationID == navID else { return }
                    slot?.currentPageKey = nil
                    slot?.inFlightNavigation = nil
                    self.finishNavigation(id: navID, with: .failure(BridgeError.timedOut))
                    view?.stopLoading()
                }
            }
        } onCancel: {
            Task { @MainActor [weak self, weak view, weak slot] in
                guard let self, self.navigationID == navID else { return }
                slot?.currentPageKey = nil
                slot?.inFlightNavigation = nil
                self.finishNavigation(id: navID, with: .failure(BridgeError.cancelled))
                view?.stopLoading()
            }
        }

        if slot.currentPageKey == pageKey {
            try await awaitInFlightNavigationIfNeeded(in: view, slot: slot, pageKey: pageKey, deadline: deadline)
        }
    }

    private func finishNavigation(id: UUID? = nil, with result: Result<Void, Error>) {
        if let id, navigationID != id { return }
        navigationID = nil
        pendingNavigation = nil
        navigationTimeoutTask?.cancel()
        navigationTimeoutTask = nil
        guard let continuation = navigationContinuation else { return }
        navigationContinuation = nil
        switch result {
        case .success:
            continuation.resume()
        case .failure(let error):
            continuation.resume(throwing: error)
        }
    }

    private func evaluateScript(
        in view: WKWebView,
        js: String,
        timeoutMs: Int64
    ) async throws -> String {
        guard isRunning, !Task.isCancelled else {
            throw BridgeError.cancelled
        }

        var expr = js.trimmingCharacters(in: .whitespacesAndNewlines)
        while expr.hasSuffix(";") {
            expr.removeLast()
            expr = expr.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let wrapperBody = """
        let __tid;
        try {
            const __evalPromise = Promise.resolve().then(function() {
                return (
        \(expr)
                );
            });
            const __timerPromise = new Promise(function(_, reject) {
                __tid = setTimeout(function() { reject(new Error("webview.eval timed out")); }, __argTimeoutMs);
            });
            const __v = await Promise.race([__evalPromise, __timerPromise]);
            const __serialized = (typeof __v === "string") ? __v : JSON.stringify(__v === undefined ? null : __v);
            return { ok: true, value: __serialized };
        } catch (e) {
            return { ok: false, error: String((e && e.message) || e) };
        } finally {
            if (__tid !== undefined) { clearTimeout(__tid); }
        }
        """

        guard timeoutMs > 0 else {
            throw BridgeError.timedOut
        }
        let effectiveTimeoutMs = min(Self.maxEvalTimeoutMs, max(100, timeoutMs))
        let evalID = UUID()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                guard isRunning, !Task.isCancelled else {
                    continuation.resume(throwing: BridgeError.cancelled)
                    return
                }

                activeEvalID = evalID
                activeEvalContinuation = continuation
                activeEvalTimeoutTask = Task { @MainActor [weak self, weak view] in
                    // Give JS-side setTimeout a tiny 250ms head start before forcibly settling from Swift.
                    try? await Task.sleep(for: .milliseconds(effectiveTimeoutMs + 250), clock: .continuous)
                    guard !Task.isCancelled, let self, self.activeEvalID == evalID else { return }
                    self.finishActiveEval(id: evalID, with: .failure(BridgeError.timedOut))
                    if let view, let hungSlot = self.slot(for: view) {
                        self.tearDownSlot(hungSlot, reason: BridgeError.timedOut)
                    }
                }

                view.callAsyncJavaScript(
                    wrapperBody,
                    arguments: ["__argTimeoutMs": effectiveTimeoutMs],
                    in: nil,
                    in: .page
                ) { [weak self] result in
                    guard let self else { return }
                    switch result {
                    case .success(let rawValue):
                        if let dict = rawValue as? [String: Any] {
                            let ok = dict["ok"] as? Bool ?? false
                            if ok {
                                self.finishActiveEval(id: evalID, with: .success(dict["value"] as? String ?? ""))
                            } else {
                                let message = dict["error"] as? String ?? "script failed"
                                self.finishActiveEval(id: evalID, with: .failure(BridgeError.scriptFailed(message)))
                            }
                        } else if let str = rawValue as? String {
                            self.finishActiveEval(id: evalID, with: .success(str))
                        } else {
                            self.finishActiveEval(id: evalID, with: .success(""))
                        }
                    case .failure(let error):
                        let nsError = error as NSError
                        let jsMessage = nsError.userInfo["WKJavaScriptExceptionMessage"] as? String
                        self.finishActiveEval(
                            id: evalID,
                            with: .failure(BridgeError.scriptFailed(jsMessage ?? error.localizedDescription))
                        )
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.finishActiveEval(id: evalID, with: .failure(BridgeError.cancelled))
            }
        }
    }

    private func finishActiveEval(id: UUID? = nil, with result: Result<String, Error>) {
        if let id, activeEvalID != id { return }
        activeEvalID = nil
        activeEvalTimeoutTask?.cancel()
        activeEvalTimeoutTask = nil
        guard let continuation = activeEvalContinuation else { return }
        activeEvalContinuation = nil
        switch result {
        case .success(let value):
            continuation.resume(returning: value)
        case .failure(let error):
            continuation.resume(throwing: error)
        }
    }

    // MARK: - Cookie Sync, Extraction & Proxy Helpers

    private func ensureProxyCookiesSynced() async {
        if let task = proxyCookieSyncTask {
            await task.value
        }
        if proxyStoreNeedsCookieSync, let store = proxyDataStore {
            await reinjectOverseasCookies(into: store)
        }
    }

    private func reinjectOverseasCookies(into store: WKWebsiteDataStore) async {
        guard proxyDataStore === store else { return }

        let defaultCookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        guard !Task.isCancelled, proxyDataStore === store else { return }

        let now = Date()
        let persistedOverseas = defaultCookies.filter { cookie in
            if let expires = cookie.expiresDate, expires <= now {
                return false
            }
            return Self.isOverseasCookieDomain(cookie.domain)
        }
        await Self.injectCookies(persistedOverseas, into: store)
        guard !Task.isCancelled, proxyDataStore === store else { return }

        for (mode, cookies) in cachedCookiesByMode {
            let httpCookies = Self.makeHTTPCookies(from: cookies, for: mode)
            let overseasCookies = Self.isOverseasMode(mode)
                ? httpCookies
                : httpCookies.filter { Self.isOverseasCookieDomain($0.domain) }
            guard !overseasCookies.isEmpty else { continue }
            await Self.injectCookies(overseasCookies, into: store)
            guard !Task.isCancelled, proxyDataStore === store else { return }
        }

        if proxyDataStore === store {
            proxyStoreNeedsCookieSync = false
        }
    }

    private static func injectCookies(_ cookies: [HTTPCookie], into dataStore: WKWebsiteDataStore) async {
        for cookie in cookies {
            await dataStore.httpCookieStore.setCookie(cookie)
        }
    }

    private static func deleteMatchingCookies(domains: [String], from dataStore: WKWebsiteDataStore) async {
        let allCookies = await dataStore.httpCookieStore.allCookies()
        for cookie in allCookies {
            if DuoNetworkProxyHelper.hostMatches(cookie.domain, suffixes: domains) {
                await dataStore.httpCookieStore.deleteCookie(cookie)
            }
        }
    }

    static func makeHTTPCookies(from cookies: [WebAuthCookie], for mode: CoreMode) -> [HTTPCookie] {
        let fallbackDomain = defaultCookieDomain(for: mode)
        let barePrimary = fallbackDomain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        let expires = Date().addingTimeInterval(defaultCookieLifetimeSeconds)

        return cookies.compactMap { item in
            let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }

            let rawDomain = (item.domain ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedDomain: String
            if rawDomain.isEmpty {
                resolvedDomain = fallbackDomain
            } else if !rawDomain.hasPrefix("."), !barePrimary.isEmpty, rawDomain.lowercased() == barePrimary {
                resolvedDomain = "." + rawDomain
            } else {
                resolvedDomain = rawDomain
            }
            guard !resolvedDomain.isEmpty else { return nil }

            let rawPath = (item.path ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedPath: String
            if rawPath.isEmpty {
                resolvedPath = "/"
            } else if rawPath.hasPrefix("/") {
                resolvedPath = rawPath
            } else {
                resolvedPath = "/" + rawPath
            }

            let properties: [HTTPCookiePropertyKey: Any] = [
                .name: name,
                .value: item.value,
                .domain: resolvedDomain,
                .path: resolvedPath,
                .secure: "TRUE",
                .expires: expires,
            ]
            return HTTPCookie(properties: properties)
        }
    }

    private static func defaultCookieDomain(for mode: CoreMode) -> String {
        switch mode {
        case .douyin: return ".douyin.com"
        case .tiktok: return ".tiktok.com"
        case .fanqie: return ".fanqienovel.com"
        case .ximalaya: return ".ximalaya.com"
        case .bili: return ".bilibili.com"
        case .youtube: return ".youtube.com"
        default:
            if let site = WebLoginSite.site(for: mode), !site.primaryCookieDomain.isEmpty {
                let cleaned = site.primaryCookieDomain.trimmingCharacters(in: CharacterSet(charactersIn: "."))
                return cleaned.isEmpty ? "" : "." + cleaned
            }
            return ""
        }
    }

    static func cookieClearDomains(for mode: CoreMode) -> [String] {
        switch mode {
        case .douyin:
            return ["douyin.com", "iesdouyin.com"]
        case .tiktok:
            return ["tiktok.com", "tiktokv.com", "tiktokw.us", "byteoversea.com", "musical.ly"]
        case .fanqie:
            // Scoped strictly to fanqienovel.com so Fanqie logout never wipes Douyin SSO cookies.
            return ["fanqienovel.com"]
        case .ximalaya:
            return ["ximalaya.com", "xmcdn.com"]
        case .bili:
            return ["bilibili.com", "b23.tv", "biligame.com", "biliapi.net", "biliapi.com"]
        case .youtube:
            return ["youtube.com", "youtu.be", "googlevideo.com", "google.com"]
        case .live:
            return ["huya.com", "douyu.com"]
        case .hongguo:
            return ["novelquickapp.com", "hongguoduanju.com"]
        case .renren:
            return ["rr.tv", "rrsp.com.cn"]
        default:
            if let site = WebLoginSite.site(for: mode), !site.primaryCookieDomain.isEmpty {
                return [site.primaryCookieDomain.lowercased()]
            }
            return []
        }
    }

    static func isDomesticDirectHost(_ url: URL) -> Bool {
        guard let host = url.host else { return false }
        return DuoNetworkProxyHelper.hostMatches(host, suffixes: domesticDirectHostSuffixes)
    }

    static func isOverseasHost(_ url: URL) -> Bool {
        guard let host = url.host else { return false }
        return DuoNetworkProxyHelper.hostMatches(host, suffixes: overseasHostSuffixes)
    }

    static func shouldUseProxyPool(for url: URL) -> Bool {
        guard !isDomesticDirectHost(url) else { return false }
        return isOverseasHost(url)
    }

    private static func isOverseasMode(_ mode: CoreMode) -> Bool {
        mode == .tiktok || mode == .youtube
    }

    private static func isOverseasCookieDomain(_ rawDomain: String) -> Bool {
        DuoNetworkProxyHelper.hostMatches(rawDomain, suffixes: overseasHostSuffixes)
    }

    private static func matchingCookies(
        for url: URL,
        from dataStore: WKWebsiteDataStore
    ) async -> [BridgeCookie] {
        let allCookies = await dataStore.httpCookieStore.allCookies()
        return filterMatchingCookies(allCookies, for: url)
    }

    private struct CookieMatchTarget {
        let host: String
        let path: String
        let isHTTPS: Bool
        let priority: Int
    }

    private struct CookieIdentityKey: Hashable {
        let name: String
        let domain: String
        let path: String
    }

    private struct MatchedCookieCandidate {
        let identity: CookieIdentityKey
        let cookie: BridgeCookie
        let targetPriority: Int
        let isHostOnly: Bool
        let normalizedDomainLength: Int
        let pathLength: Int
        let isSecure: Bool

        func isPreferred(over other: MatchedCookieCandidate) -> Bool {
            if targetPriority != other.targetPriority {
                return targetPriority < other.targetPriority
            }
            if isHostOnly != other.isHostOnly {
                return isHostOnly
            }
            if normalizedDomainLength != other.normalizedDomainLength {
                return normalizedDomainLength > other.normalizedDomainLength
            }
            if pathLength != other.pathLength {
                return pathLength > other.pathLength
            }
            if isSecure != other.isSecure {
                return isSecure
            }
            if identity.domain != other.identity.domain {
                return identity.domain < other.identity.domain
            }
            if identity.path != other.identity.path {
                return identity.path < other.identity.path
            }
            return cookie.value < other.cookie.value
        }
    }

    static func filterMatchingCookies(
        _ allCookies: [HTTPCookie],
        for url: URL,
        now: Date = Date()
    ) -> [BridgeCookie] {
        guard let host = url.host?.lowercased(), !host.isEmpty else {
            return []
        }
        let urlPath = url.path.isEmpty ? "/" : url.path
        let isHTTPS = url.scheme?.lowercased() == "https"

        let allowsPrimaryOriginExpansion: Bool = {
            guard isHTTPS,
                  url.user == nil,
                  url.password == nil,
                  (url.port == nil || url.port == 443),
                  let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
                  components.scheme?.lowercased() == "https",
                  components.user == nil,
                  components.password == nil,
                  (components.port == nil || components.port == 443) else {
                return false
            }
            return true
        }()

        // Also match the site's primary cookie origin when `url` is an eligible HTTPS subdomain
        // (e.g. sso.douyin.com / creator.douyin.com -> www.douyin.com / douyin.com) so
        // cross-subdomain login cookies like `sessionid` are never missed (#574).
        // Primary-origin targets carry higher precedence than subdomain targets, matching
        // Android `collectCookiesForUrl` where primary origin overwrites by cookie name.
        var matchTargets: [CookieMatchTarget] = []
        var nextPriority = 0
        func appendTarget(host targetHost: String, path targetPath: String) {
            guard !targetHost.isEmpty, !matchTargets.contains(where: { $0.host == targetHost }) else {
                return
            }
            matchTargets.append(
                CookieMatchTarget(
                    host: targetHost,
                    path: targetPath,
                    isHTTPS: isHTTPS,
                    priority: nextPriority
                )
            )
            nextPriority += 1
        }

        if allowsPrimaryOriginExpansion,
           let site = WebLoginSite.all.first(where: { $0.matchesPrimaryCookieDomain(host) }) {
            let primaryHosts = [
                site.primaryCookieHost.lowercased(),
                site.primaryCookieDomain.lowercased(),
            ]
            for primaryHost in primaryHosts where !primaryHost.isEmpty {
                let targetPath = (primaryHost == host) ? urlPath : "/"
                appendTarget(host: primaryHost, path: targetPath)
            }
        }
        appendTarget(host: host, path: urlPath)

        var bestByIdentity: [CookieIdentityKey: MatchedCookieCandidate] = [:]
        for cookie in allCookies {
            guard !cookie.name.isEmpty else {
                continue
            }
            if let expires = cookie.expiresDate, expires <= now {
                continue
            }
            let cookieDomain = cookie.domain.lowercased()
            let normalizedPath = cookie.path.isEmpty ? "/" : cookie.path

            var bestPriority: Int?
            for target in matchTargets {
                if cookie.isSecure && !target.isHTTPS {
                    continue
                }
                if domainMatches(host: target.host, cookieDomain: cookieDomain)
                    && pathMatches(urlPath: target.path, cookiePath: normalizedPath) {
                    bestPriority = target.priority
                    break
                }
            }
            guard let targetPriority = bestPriority else { continue }

            let identity = CookieIdentityKey(
                name: cookie.name,
                domain: cookieDomain,
                path: normalizedPath
            )
            let isHostOnly = !cookieDomain.hasPrefix(".")
            let bareDomain = isHostOnly ? cookieDomain : String(cookieDomain.dropFirst())
            let candidate = MatchedCookieCandidate(
                identity: identity,
                cookie: BridgeCookie(
                    name: cookie.name,
                    value: cookie.value,
                    domain: cookie.domain,
                    path: normalizedPath
                ),
                targetPriority: targetPriority,
                isHostOnly: isHostOnly,
                normalizedDomainLength: bareDomain.count,
                pathLength: normalizedPath.count,
                isSecure: cookie.isSecure
            )
            if let existing = bestByIdentity[identity] {
                if candidate.isPreferred(over: existing) {
                    bestByIdentity[identity] = candidate
                }
            } else {
                bestByIdentity[identity] = candidate
            }
        }

        var bestByName: [String: MatchedCookieCandidate] = [:]
        for candidate in bestByIdentity.values {
            let name = candidate.cookie.name
            if let existing = bestByName[name] {
                if candidate.isPreferred(over: existing) {
                    bestByName[name] = candidate
                }
            } else {
                bestByName[name] = candidate
            }
        }

        return bestByName.values
            .map(\.cookie)
            .sorted { lhs, rhs in
                if lhs.name != rhs.name {
                    return lhs.name < rhs.name
                }
                if lhs.domain != rhs.domain {
                    return lhs.domain < rhs.domain
                }
                return lhs.path < rhs.path
            }
    }

    /// RFC 6265 §5.1.3 domain matching:
    /// - Host-only cookies (no leading `.`) require exact host match.
    /// - Domain cookies (leading `.`) match the domain or subdomains, except IPv4/IPv6 literals
    ///   which never allow suffix matching.
    static func domainMatches(host: String, cookieDomain: String) -> Bool {
        let normalizedHost = stripIPv6Brackets(host.lowercased())
        let rawDomain = cookieDomain.lowercased()
        guard !normalizedHost.isEmpty, !rawDomain.isEmpty else { return false }

        guard rawDomain.hasPrefix(".") else {
            return normalizedHost == stripIPv6Brackets(rawDomain)
        }

        let domain = stripIPv6Brackets(String(rawDomain.dropFirst()))
        guard !domain.isEmpty, !domain.hasPrefix(".") else { return false }

        if isIPAddress(normalizedHost) || isIPAddress(domain) {
            return normalizedHost == domain
        }

        return normalizedHost == domain || normalizedHost.hasSuffix("." + domain)
    }

    private static func stripIPv6Brackets(_ host: String) -> String {
        if host.hasPrefix("[") && host.hasSuffix("]") {
            return String(host.dropFirst().dropLast())
        }
        return host
    }

    private static func isIPAddress(_ host: String) -> Bool {
        var candidate = stripIPv6Brackets(host)
        if let zoneIndex = candidate.firstIndex(of: "%") {
            candidate = String(candidate[..<zoneIndex])
        }
        guard !candidate.isEmpty else { return false }
        var addr4 = in_addr()
        if inet_pton(AF_INET, candidate, &addr4) == 1 {
            return true
        }
        var addr6 = in6_addr()
        return inet_pton(AF_INET6, candidate, &addr6) == 1
    }

    private static func pathMatches(urlPath: String, cookiePath: String) -> Bool {
        let normalized = cookiePath.isEmpty ? "/" : cookiePath
        if normalized == "/" || urlPath == normalized {
            return true
        }
        guard urlPath.hasPrefix(normalized) else { return false }
        if normalized.hasSuffix("/") {
            return true
        }
        let nextIndex = urlPath.index(urlPath.startIndex, offsetBy: normalized.count)
        return urlPath[nextIndex] == "/"
    }

    static func usesDesktopChromeUserAgent(for url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        if DuoNetworkProxyHelper.hostMatches(host, suffixes: youtubeUserAgentHostSuffixes) {
            return true
        }
        for site in WebLoginSite.all {
            if DuoNetworkProxyHelper.hostMatches(host, suffixes: site.allowedHostSuffixes) {
                return true
            }
        }
        return false
    }

    private func handleNavigationFailure(_ webView: WKWebView, navigation: WKNavigation?, error: Error) {
        let nsError = error as NSError
        let targetSlot = slot(for: webView)
        let isCancelledError = nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
        // WebKit frame-load-interrupted (code 102) occurs during client/policy redirects.
        let isFrameLoadInterrupted = nsError.domain == "WebKitErrorDomain" && nsError.code == 102

        if isCancelledError || isFrameLoadInterrupted {
            if let targetSlot,
               let navigation,
               targetSlot.inFlightNavigation === navigation,
               !webView.isLoading {
                targetSlot.inFlightNavigation = nil
            }
            return
        }

        // Ignore superseded navigations when a newer redirect/client navigation is already active.
        let trackedNavigation = (webView === activeEvalWebView && navigationContinuation != nil)
            ? (pendingNavigation ?? targetSlot?.inFlightNavigation)
            : targetSlot?.inFlightNavigation
        if let trackedNavigation, let navigation, navigation !== trackedNavigation {
            return
        }

        if let targetSlot {
            targetSlot.inFlightNavigation = nil
            targetSlot.currentPageKey = nil
        }
        guard webView === activeEvalWebView, navigationContinuation != nil else {
            return
        }
        finishNavigation(with: .failure(BridgeError.navigationFailed(error.localizedDescription)))
    }
}

// MARK: - WKNavigationDelegate

extension NativeReverseBridge: WKNavigationDelegate {
    public func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if let targetSlot = slot(for: webView), let navigation {
            targetSlot.inFlightNavigation = navigation
        }
        guard webView === activeEvalWebView else {
            return
        }
        if navigationContinuation != nil {
            if let navigation {
                pendingNavigation = navigation
            }
            return
        }
        // A WAF challenge or redirect navigating the page mid-eval invalidates any in-flight
        // callAsyncJavaScript promise; keep `currentPageKey` and track `inFlightNavigation` so
        // evalInWebView's retry awaits the in-flight navigation instead of aborting it (#574).
        if activeEvalContinuation != nil {
            finishActiveEval(with: .failure(BridgeError.pageReloaded))
        }
    }

    public func webView(
        _ webView: WKWebView,
        didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!
    ) {
        if let targetSlot = slot(for: webView), let navigation {
            targetSlot.inFlightNavigation = navigation
        }
        guard webView === activeEvalWebView, navigationContinuation != nil, let navigation else {
            return
        }
        pendingNavigation = navigation
    }

    public func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if let targetSlot = slot(for: webView), let navigation {
            targetSlot.inFlightNavigation = navigation
        }
        guard webView === activeEvalWebView, navigationContinuation != nil, let navigation else {
            return
        }
        pendingNavigation = navigation
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let targetSlot = slot(for: webView) {
            if targetSlot.inFlightNavigation == nil || navigation == nil || targetSlot.inFlightNavigation === navigation {
                targetSlot.inFlightNavigation = nil
            }
        }
        guard webView === activeEvalWebView, navigationContinuation != nil else {
            return
        }
        if let pendingNavigation, let navigation, navigation !== pendingNavigation {
            return
        }
        finishNavigation(with: .success(()))
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleNavigationFailure(webView, navigation: navigation, error: error)
    }

    public func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        handleNavigationFailure(webView, navigation: navigation, error: error)
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if let targetSlot = slot(for: webView) {
            targetSlot.inFlightNavigation = nil
            targetSlot.currentPageKey = nil
        }
        guard webView === activeEvalWebView else { return }
        finishNavigation(with: .failure(BridgeError.navigationFailed("WebContent process terminated")))
        finishActiveEval(with: .failure(BridgeError.navigationFailed("WebContent process terminated")))
    }
}

// MARK: - Bridge Wire DTOs

private enum BridgeError: LocalizedError {
    case invalidURL(String)
    case navigationFailed(String)
    case scriptFailed(String)
    case pageReloaded
    case timedOut
    case cancelled

    var errorDescription: String? {
        switch self {
        case .invalidURL(let raw): return "页面地址无效：\(raw)"
        case .navigationFailed(let reason): return "页面打不开：\(reason)"
        case .scriptFailed(let reason): return reason
        case .pageReloaded: return "页面正在跳转刷新"
        case .timedOut: return "网页脚本执行超时"
        case .cancelled: return "网页桥接已停止"
        }
    }
}

private struct BridgeEnvelope: Decodable {
    let id: String
    let method: String
}

private struct WebEvalRequest: Decodable {
    let params: WebEvalParams
}

private struct WebEvalParams: Decodable {
    let url: String
    let js: String
    let timeoutMs: Int64?
    let blank: Bool

    enum CodingKeys: String, CodingKey {
        case url, js, timeoutMs, blank
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        url = try c.decode(String.self, forKey: .url)
        js = try c.decode(String.self, forKey: .js)
        timeoutMs = try c.decodeIfPresent(Int64.self, forKey: .timeoutMs)
        blank = try c.decodeIfPresent(Bool.self, forKey: .blank) ?? false
    }
}

struct BridgeCookie: Encodable, Equatable, Sendable {
    let name: String
    let value: String
    let domain: String
    let path: String
}

private struct WebEvalResult: Encodable {
    let value: String
    let cookies: [BridgeCookie]
}

private struct BridgeReply: Encodable {
    let id: String
    let result: WebEvalResult?
    let error: String
}
