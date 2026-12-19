import Foundation
import SwiftUI
import UIKit

public enum AppBootState: Equatable {
    case booting
    case ready
    case crashed(CoreCrashReport)
    case failed(String)
}

public enum LoginSheetRequest: Identifiable, Equatable {
    case web(WebLoginSite, searchQuery: String? = nil)
    case qr(mode: CoreMode, label: String)
    case cookie(mode: CoreMode, label: String)

    public var id: String {
        switch self {
        case .web(let site, let searchQuery):
            let trimmed = searchQuery?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? "web-\(site.mode.id)" : "web-\(site.mode.id)-\(trimmed)"
        case .qr(let mode, _): return "qr-\(mode.id)"
        case .cookie(let mode, _): return "cookie-\(mode.id)"
        }
    }
}

@MainActor
public final class ToastHostState: ObservableObject {
    @Published public var message: String?

    public init(message: String? = nil) {
        self.message = message
    }
}

@MainActor
private final class BackgroundTaskHandle {
    var id: UIBackgroundTaskIdentifier = .invalid

    func endIfNeeded() {
        guard id != .invalid else { return }
        let current = id
        id = .invalid
        UIApplication.shared.endBackgroundTask(current)
    }
}

public extension AppDestination {
    /// True for fullscreen media/reader stages that declare their own `DuoChromePreferences`,
    /// preventing sibling `DuoChromePreferencesKey` collisions with the root chrome bridge.
    var ownsChromePreferences: Bool {
        switch self {
        case .shortFeed, .longPlayer, .audioPlayer, .reader:
            return true
        case .browse, .detail, .creator:
            return false
        }
    }
}

@MainActor
public final class AppStore: ObservableObject {
    @Published public private(set) var bootState: AppBootState = .booting
    @Published public private(set) var modeInfos: [ModeInfo] = [] {
        didSet { playbackController?.modeInfos = modeInfos }
    }
    @Published public var settings: CoreSettings = CoreSettings()
    @Published public private(set) var authStatus: AuthStatus = AuthStatus()
    @Published public private(set) var companionStatus: CompanionStatus = CompanionStatus()
    @Published public private(set) var coreVersion: String = ""
    @Published public var currentMode: CoreMode = .tvbox
    @Published public private(set) var groupMemory: ModeGroupMemory = ModeGroupMemory()
    @Published public private(set) var preferredOrientation: DuoOrientationPreference = .automatic
    @Published public var activeTab: ShellTab = .discover
    @Published public var requestedChannelKind: String?
    @Published var requestedSearchQuery: String?
    @Published public var historyRefreshToken: Int = 0
    @Published public var destination: AppDestination = .browse
    /// Monotonically incremented whenever `destination` is pushed, replaced, or handed off
    /// so SwiftUI player/detail/reader stages never reuse stale `@State` across transitions.
    @Published public private(set) var destinationTransitionID: Int = 0 {
        didSet { shortFeedPiPRequest = nil }
    }
    // 只供本次画中画返回时首播使用，不改变队列的分页资格。
    private(set) var shortFeedPiPRequest: PlayRequest?
    @Published public var loginSheet: LoginSheetRequest? {
        didSet {
            if loginSheet != nil, activeDynamicPost != nil {
                activeDynamicPost = nil
            }
        }
    }
    @Published public var activeDynamicPost: MediaCard? {
        didSet {
            if activeDynamicPost != nil {
                activeDynamicPostToken = UUID()
                if loginSheet != nil {
                    loginSheet = nil
                }
            }
        }
    }
    @Published public private(set) var activeDynamicPostToken = UUID()
    @Published public var pendingCrashReport: CoreCrashReport?

    public let toastState = ToastHostState()
    public let postureStore = DuoPostureStore()
    public let feedCache: FeedCacheStore
    public let runtime = CoreRuntime()
    public private(set) var client: CoreClient?
    public private(set) var imageLoader: CoverImageLoader?
    public internal(set) var playbackController: PlaybackController?
    private var reverseBridge: NativeReverseBridge?
    private let proxyMonitor = SystemProxyMonitor()

    private var destinationStack: [AppDestination] = []
    private var suspendedPiPDestination: AppDestination?
    private static let maxNavigationStackDepth = 8

    private var eventsTask: Task<Void, Never>?
    private var eventLoopGeneration: UInt64 = 0
    private var skipNextEventConnectRefresh = false
    private var toastTask: Task<Void, Never>?
    private var lifecycleTask: Task<Void, Never>?
    private var lifecycleGeneration: UInt64 = 0
    private var postResumeTask: Task<Void, Never>?
    private var pendingResumePortsChanged = false
    private var pendingResumeSessionsInvalidated = false
    private var deferredSuspendTask: Task<Void, Never>?
    private var deferredSuspendBgTask: BackgroundTaskHandle?
    private var inlineSettingsTask: Task<Void, Never>?
    private var delayedHistoryRefreshTask: Task<Void, Never>?
    private var hongguoCloudSyncTask: Task<Void, Never>?
    private var hongguoCloudSyncGeneration: UInt64 = 0
    private var lastHongguoCloudSyncAt: Date?
    private var lastConfirmedSettings: CoreSettings = CoreSettings()
    private var isCoreSuspended = false
    private var isInBackground = false
    private var narrationActive = false

    func narrationActivityChanged(_ active: Bool) {
        guard narrationActive != active else { return }
        narrationActive = active
        if !active && isInBackground { suspendIfStillBackgrounded() }
    }
    private let userDefaults: UserDefaults
    private var hasBootstrapped = false
    private let hasLocalLaunchMode: Bool
    private var userSelectedModeSinceLaunch = false
    private var pendingDouyinDislikeIDs: Set<String> = []

    private static let lastModeKey = "duoflow.ios.lastMode"
    private static let launchModeKey = "duoflow.ios.launchMode"
    private static let groupMemoryKey = "duoflow.ios.groupMemory"
    private static let preferredOrientationKey = "duoflow.ios.preferredOrientation"
    private static let hongguoCloudSyncCooldownSec: TimeInterval = 45
    private static let douyinRecommendChannels: [String] = ["recommend", "picks"]

    public init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        feedCache = FeedCacheStore(userDefaults: userDefaults)
        // 首次指定启动平台前，沿用旧版本记住的浏览位置。
        let savedMode = userDefaults.string(forKey: Self.launchModeKey) ?? userDefaults.string(forKey: Self.lastModeKey)
        if let saved = savedMode, !saved.isEmpty {
            currentMode = CoreMode(saved)
            hasLocalLaunchMode = true
        } else {
            hasLocalLaunchMode = false
        }
        groupMemory = ModeGroupMemory.decode(userDefaults.string(forKey: Self.groupMemoryKey))
        if let savedOrientation = userDefaults.string(forKey: Self.preferredOrientationKey),
           let parsedOrientation = DuoOrientationPreference(rawValue: savedOrientation) {
            preferredOrientation = parsedOrientation
        }
        feedCache.shouldExcludeCard = { [weak self] mode, channelId, card in
            guard let self,
                  mode == .douyin,
                  Self.douyinRecommendChannels.contains(channelId),
                  card.source == .douyin else {
                return false
            }
            return self.pendingDouyinDislikeIDs.contains(card.id)
        }
    }

    public var effectiveWebViewProxy: String {
        let trimmed = settings.proxyUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? proxyMonitor.currentProxyURL() : trimmed
    }

    /// Returns the WebView proxy URL only for overseas platforms (`tiktok`, `youtube`, or `modeInfo.needsProxy == true`).
    /// Domestic platforms (`douyin`, `fanqie`, `bili`, `ximalaya`, etc.) always use direct connection so overseas proxies never cause geo-blocks.
    public func webLoginProxy(for mode: CoreMode) -> String {
        let needsOverseasProxy = mode == .tiktok
            || mode == .youtube
            || (modeInfos.first(where: { $0.id == mode })?.needsProxy == true)
        return needsOverseasProxy ? effectiveWebViewProxy : ""
    }

    public func bootstrapIfNeeded() {
        guard !hasBootstrapped else { return }
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return
        }
        hasBootstrapped = true
        if let crash = runtime.pendingCrashReport() {
            pendingCrashReport = crash
            bootState = .crashed(crash)
            return
        }
        startCoreNow()
    }

    public func ignoreCrashAndStart() {
        runtime.clearCrashMarker()
        startCoreNow()
    }

    public func dismissCrashReport() {
        pendingCrashReport = nil
        runtime.clearCrashMarker()
    }

    public func retryStart() {
        startCoreNow()
    }

    private func startCoreNow() {
        bootState = .booting
        let sysProxy = proxyMonitor.currentProxyURL()
        let av1 = CoreRuntime.detectAV1HardwareSupport()

        Task { [weak self] in
            guard let self else { return }
            do {
                let runtime = self.runtime
                let endpoint = try await Task.detached(priority: .userInitiated) {
                    try runtime.start(systemProxy: sysProxy, supportsAV1: av1)
                }.value

                let coreClient = CoreClient(endpoint: endpoint)
                let loader = CoverImageLoader(client: coreClient)
                let controller = PlaybackController(client: coreClient, imageLoader: loader)
                controller.modeInfos = self.modeInfos
                let bridge = NativeReverseBridge(client: coreClient)

                controller.onToast = { [weak self] msg in
                    self?.showToast(msg)
                }
                controller.onPiPStateEndedOrFailedInBackground = { [weak self] in
                    self?.suspendIfStillBackgrounded()
                }
                controller.onPiPStoppedWhileOffStage = { [weak self] in
                    self?.handlePiPStoppedWhileOffStage()
                }
                controller.onPiPRestoreRequested = { [weak self] in
                    self?.restorePiPPlayerStage()
                }
                controller.onHongguoProgressFlushed = { [weak self] in
                    await self?.refreshHongguoTrackAfterPlayback(client: coreClient)
                }
                controller.onDidInteract = { [weak self] source, action, authorId, followed in
                    self?.handlePlaybackInteraction(
                        source: source,
                        action: action,
                        authorId: authorId,
                        followed: followed
                    )
                }

                self.client = coreClient
                self.imageLoader = loader
                self.playbackController = controller
                self.reverseBridge = bridge
                self.feedCache.attachClient(coreClient)
                self.isCoreSuspended = false

                bridge.start()
                self.startProxyMonitoring(initialProxy: sysProxy)
                await self.loadInitialMetadata()
                self.bootState = .ready
                if self.isInBackground {
                    self.performBackgroundSuspend()
                } else {
                    self.startEventLoop(refreshOnFirstConnect: false)
                }
            } catch {
                self.bootState = .failed(error.localizedDescription)
            }
        }
    }

    private func startProxyMonitoring(initialProxy: String) {
        proxyMonitor.start(initialProxy: initialProxy) { [weak self] proxyURL in
            guard let self else { return false }
            return await self.deliverProxyToCore(proxyURL)
        }
    }

    private func deliverProxyToCore(_ proxyURL: String) async -> Bool {
        guard let client, !isCoreSuspended else { return false }
        do {
            try await client.reportProxy(proxyURL)
            if settings.proxyUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                reverseBridge?.updateProxy(proxyURL)
            }
            return true
        } catch {
            return false
        }
    }

    private func startEventLoop(refreshOnFirstConnect: Bool) {
        eventsTask?.cancel()
        guard let client else { return }
        eventLoopGeneration &+= 1
        let generation = eventLoopGeneration
        skipNextEventConnectRefresh = !refreshOnFirstConnect
        eventsTask = Task { [weak self] in
            let stream = client.eventStream { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.eventLoopGeneration == generation else { return }
                    if self.skipNextEventConnectRefresh {
                        self.skipNextEventConnectRefresh = false
                        return
                    }
                    await self.refreshCompanionAndAuth()
                }
            }
            for await event in stream {
                if Task.isCancelled { break }
                await self?.handleCoreEvent(event)
            }
        }
    }

    private func loadInitialMetadata() async {
        guard let client else { return }
        async let healthTask = client.health()
        async let modesTask = client.modes()
        async let settingsTask = client.settings()
        async let authTask = client.authStatus()
        async let compTask = client.companionStatus()

        if let health = try? await healthTask {
            coreVersion = health.version
        }

        var failedCritical = false
        do {
            modeInfos = try await modesTask
        } catch {
            failedCritical = true
            // One immediate retry before proceeding.
            if let retried = try? await client.modes() {
                modeInfos = retried
                failedCritical = false
            }
        }

        do {
            let loadedSettings = try await settingsTask
            settings = loadedSettings
            lastConfirmedSettings = loadedSettings
            playbackController?.applySettings(loadedSettings, autoSelectSubtitleIfNeeded: false)
            applyEffectiveWebViewProxy()
            reconcileCurrentMode(applyDefaultOnBoot: !hasLocalLaunchMode && !userSelectedModeSinceLaunch)
        } catch {
            failedCritical = true
            if let retried = try? await client.settings() {
                settings = retried
                lastConfirmedSettings = retried
                playbackController?.applySettings(retried, autoSelectSubtitleIfNeeded: false)
                applyEffectiveWebViewProxy()
                reconcileCurrentMode(applyDefaultOnBoot: !hasLocalLaunchMode && !userSelectedModeSinceLaunch)
                failedCritical = false
            }
        }

        if let auth = try? await authTask {
            authStatus = auth
            if auth.modes[CoreMode.hongguo.id]?.signedIn == true {
                triggerHongguoCloudSync(force: true)
            }
        }
        if let comp = try? await compTask {
            companionStatus = comp
        }
        if failedCritical {
            showToast("部分初始化配置加载失败，已使用默认配置")
        }
    }

    private func reconcileCurrentMode(applyDefaultOnBoot: Bool = false) {
        let hidden = Set(settings.hiddenModes)
        let visible = ModeGroup.allModes(modeInfos: modeInfos).filter { !hidden.contains($0) }
        if applyDefaultOnBoot && !hidden.contains(settings.defaultMode) && visible.contains(settings.defaultMode) {
            applyModeSelection(settings.defaultMode, userInitiated: false)
            return
        }
        if !visible.contains(currentMode) {
            let fallback = (!hidden.contains(settings.defaultMode) && visible.contains(settings.defaultMode))
                ? settings.defaultMode
                : (visible.first ?? .tvbox)
            applyModeSelection(fallback, userInitiated: false)
        }
    }

    public func setPreferredOrientation(_ preference: DuoOrientationPreference) {
        guard preferredOrientation != preference else { return }
        preferredOrientation = preference
        userDefaults.set(preference.rawValue, forKey: Self.preferredOrientationKey)
    }

    public func selectMode(_ mode: CoreMode) {
        applyModeSelection(mode, userInitiated: true)
    }

    private func applyModeSelection(_ mode: CoreMode, userInitiated: Bool) {
        if userInitiated {
            userSelectedModeSinceLaunch = true
        }
        currentMode = mode
        groupMemory = groupMemory.remembering(mode, modeInfos: modeInfos)
        userDefaults.set(mode.id, forKey: Self.lastModeKey)
        userDefaults.set(groupMemory.encode(), forKey: Self.groupMemoryKey)
    }

    public func applySavedSettings(_ newSettings: CoreSettings) {
        inlineSettingsTask?.cancel()
        inlineSettingsTask = nil
        let previous = lastConfirmedSettings
        settings = newSettings
        lastConfirmedSettings = newSettings
        playbackController?.applySettings(newSettings)
        applyEffectiveWebViewProxy()
        reconcileCurrentMode()
        if previous.defaultMode != newSettings.defaultMode {
            userDefaults.set(newSettings.defaultMode.id, forKey: Self.launchModeKey)
            userDefaults.removeObject(forKey: Self.lastModeKey)
        }
        if previous.proxyUrl != newSettings.proxyUrl
            || previous.tiktokRegion != newSettings.tiktokRegion
            || previous.skipLive != newSettings.skipLive {
            feedCache.invalidateAll()
        } else {
            if previous.tvboxUseProxy != newSettings.tvboxUseProxy {
                feedCache.invalidate(mode: .tvbox)
            }
            if previous.hideDouyinPicks != newSettings.hideDouyinPicks {
                if newSettings.hideDouyinPicks {
                    feedCache.clearSelectedChannelIfMatches(mode: .douyin, channelId: "picks", fallback: "recommend")
                }
                feedCache.invalidate(mode: .douyin)
            }
        }
        showToast("设置已保存")
    }

    /// Triggers background two-way Hongguo cloud sync (`POST /api/v1/hongguo/sync`), then refreshes
    /// watch history and the active Hongguo `track` tab if currently displayed.
    public func triggerHongguoCloudSync(force: Bool = false) {
        guard let client, !isCoreSuspended, authStatus.modes[CoreMode.hongguo.id]?.signedIn == true else { return }
        if !force {
            if hongguoCloudSyncTask != nil { return }
            if let last = lastHongguoCloudSyncAt,
               Date().timeIntervalSince(last) < Self.hongguoCloudSyncCooldownSec {
                return
            }
        } else {
            hongguoCloudSyncTask?.cancel()
        }
        hongguoCloudSyncGeneration &+= 1
        let gen = hongguoCloudSyncGeneration
        hongguoCloudSyncTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.hongguoCloudSyncGeneration == gen {
                    self.hongguoCloudSyncTask = nil
                }
            }
            guard (try? await client.syncHongguo()) != nil, !Task.isCancelled, let self else { return }
            guard self.hongguoCloudSyncGeneration == gen,
                  !self.isCoreSuspended,
                  self.authStatus.modes[CoreMode.hongguo.id]?.signedIn == true else {
                return
            }
            self.lastHongguoCloudSyncAt = Date()
            self.historyRefreshToken &+= 1
            if self.currentMode == .hongguo && self.feedCache.selectedChannel(for: .hongguo)?.id == "track" {
                await self.feedCache.refreshFeed(mode: .hongguo, channelId: "track", client: client)
            }
        }
    }

    public func notifyHistoryMutated(source: CoreMode?, id: String?) {
        if let source, let id {
            if source == .hongguo {
                feedCache.removeItems(
                    mode: .hongguo,
                    channelId: "track",
                    requiredFilter: (key: "track", value: "recent")
                ) { $0.id == id }
            }
        } else {
            feedCache.removeItems(
                mode: .hongguo,
                channelId: "track",
                requiredFilter: (key: "track", value: "recent")
            ) { _ in true }
        }
    }

    public func notifyHistoryChangedFromFeed() {
        historyRefreshToken &+= 1
    }

    public func saveInlineSettings(_ updated: CoreSettings) {
        settings = updated
        playbackController?.applySettings(updated)
        inlineSettingsTask?.cancel()
        guard let client else {
            inlineSettingsTask = nil
            return
        }
        inlineSettingsTask = Task { [weak self] in
            do {
                let saved = try await client.saveSettings(updated)
                guard !Task.isCancelled, let self else { return }
                self.settings = saved
                self.lastConfirmedSettings = saved
                self.playbackController?.applySettings(saved)
                self.inlineSettingsTask = nil
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, let self else { return }
                let rollback = self.lastConfirmedSettings
                self.settings = rollback
                self.playbackController?.applySettings(rollback)
                self.inlineSettingsTask = nil
                self.showToast("保存设置失败：\(error.localizedDescription)")
            }
        }
    }

    private func applyEffectiveWebViewProxy() {
        reverseBridge?.updateProxy(effectiveWebViewProxy)
    }

    public func syncCookiesToBridge(_ cookies: [WebAuthCookie], for mode: CoreMode) async {
        await reverseBridge?.syncCookies(cookies, for: mode)
    }

    public func clearCookiesFromBridge(for mode: CoreMode) async {
        await reverseBridge?.clearCookies(for: mode)
    }

    public func refreshCompanionAndAuth(invalidateMode: CoreMode? = nil, invalidateAllFeeds: Bool = false) async {
        guard let client else { return }
        async let modesTask = client.modes()
        async let authTask = client.authStatus()
        async let compTask = client.companionStatus()
        async let settingsTask = client.settings()

        if let modes = try? await modesTask {
            modeInfos = modes
        }
        if let auth = try? await authTask {
            let wasSignedIn = authStatus.modes[CoreMode.hongguo.id]?.signedIn == true
            authStatus = auth
            let isSignedIn = auth.modes[CoreMode.hongguo.id]?.signedIn == true
            if !wasSignedIn && isSignedIn {
                triggerHongguoCloudSync(force: true)
            } else if !isSignedIn {
                hongguoCloudSyncGeneration &+= 1
                hongguoCloudSyncTask?.cancel()
                hongguoCloudSyncTask = nil
                lastHongguoCloudSyncAt = nil
            }
        }
        if let comp = try? await compTask {
            companionStatus = comp
        }
        if let loadedSettings = try? await settingsTask {
            let previousConfirmed = lastConfirmedSettings
            let previousSettings = settings
            let proxyChanged = loadedSettings.proxyUrl != previousConfirmed.proxyUrl
                || loadedSettings.proxyUrl != previousSettings.proxyUrl
            let picksVisibilityChanged = loadedSettings.hideDouyinPicks != previousConfirmed.hideDouyinPicks
                || loadedSettings.hideDouyinPicks != previousSettings.hideDouyinPicks
            settings = loadedSettings
            lastConfirmedSettings = loadedSettings
            playbackController?.applySettings(loadedSettings)
            if proxyChanged {
                applyEffectiveWebViewProxy()
            }
            if loadedSettings.hideDouyinPicks {
                feedCache.clearSelectedChannelIfMatches(mode: .douyin, channelId: "picks", fallback: "recommend")
            }
            if picksVisibilityChanged && !invalidateAllFeeds && invalidateMode != .douyin {
                feedCache.invalidate(mode: .douyin)
            }
            reconcileCurrentMode()
        }
        if invalidateAllFeeds {
            feedCache.invalidateAll()
        } else if let mode = invalidateMode {
            feedCache.invalidate(mode: mode)
        }
    }

    // MARK: - Navigation Stack & Playback Routing

    private func isPlayerDestination(_ dest: AppDestination) -> Bool {
        switch dest {
        case .shortFeed, .longPlayer, .audioPlayer:
            return true
        case .browse, .detail, .creator, .reader:
            return false
        }
    }

    public func handleCreatorFollowChanged(for mode: CoreMode) {
        if mode == .douyin {
            feedCache.invalidateFeed(mode: .douyin, channelId: "mine")
        }
    }

    // 追剧页在播放器下方保持挂载。跨季进度落盘后再取回内核合并的新卡片。
    func refreshHongguoTrackAfterPlayback(client: any CoreClientProtocol) async {
        guard !isPlayerDestination(destination), activeTab == .discover, currentMode == .hongguo,
              feedCache.selectedChannel(for: .hongguo)?.id == "track", !isInBackground else { return }
        await feedCache.refreshFeed(mode: .hongguo, channelId: "track", client: client)
    }

    public func handlePlaybackInteraction(
        source: CoreMode,
        action: InteractAction,
        authorId: String = "",
        followed: Bool? = nil
    ) {
        if source == .douyin {
            if action == .follow, let followed {
                feedCache.updateCreatorFollowState(mode: source, authorId: authorId, followed: followed)
            }
            if action == .follow || action == .like || action == .collect {
                feedCache.invalidateFeed(mode: .douyin, channelId: "mine")
            }
        } else if source == .ximalaya && action == .collect {
            feedCache.invalidate(mode: .ximalaya)
        } else if source == .hongguo && action == .collect {
            feedCache.invalidateFeed(mode: .hongguo, channelId: "track")
        }
    }

    private func handleExitingPlayerDestination() {
        guard isPlayerDestination(destination), let playbackController else { return }
        if !playbackController.isAudioBackgroundActive && !playbackController.isPiPActive {
            playbackController.stop()
        } else if playbackController.isPiPActive {
            suspendedPiPDestination = destination
        }
    }

    public func pushDestination(_ next: AppDestination) {
        if activeDynamicPost != nil {
            activeDynamicPost = nil
        }
        if isPlayerDestination(next) {
            suspendedPiPDestination = nil
        } else if isPlayerDestination(destination) {
            handleExitingPlayerDestination()
        }
        if destination != .browse {
            // Replace player-to-player directly so Back returns cleanly to Detail or Browse.
            if !(isPlayerDestination(destination) && isPlayerDestination(next)) {
                saveReturnDestination(destination)
            }
        }
        destinationTransitionID &+= 1
        destination = next
    }

    private func saveReturnDestination(_ target: AppDestination) {
        destinationStack.append(target)
        if destinationStack.count > Self.maxNavigationStackDepth {
            destinationStack.removeFirst(destinationStack.count - Self.maxNavigationStackDepth)
        }
    }

    public func popDestination() {
        destinationTransitionID &+= 1
        if let previous = destinationStack.popLast() {
            destination = previous
        } else {
            destination = .browse
        }
    }

    private func returnToBrowse() {
        activeDynamicPost = nil
        handleExitingPlayerDestination()
        destinationStack.removeAll()
        destinationTransitionID &+= 1
        destination = .browse
    }

    public func openSettingsTab() {
        returnToBrowse()
        activeTab = .settings
        Task { await refreshCompanionAndAuth() }
    }

    func searchTopic(_ topic: String, in mode: CoreMode) {
        guard let query = Self.normalizedNonEmpty(topic) else { return }
        if currentMode != mode { selectMode(mode) }
        returnToBrowse()
        requestedSearchQuery = query
        activeTab = .search
    }

    public func requestTVBoxChannel(_ kind: String) {
        selectMode(.tvbox)
        activeTab = .discover
        requestedChannelKind = kind
    }

    public func consumeRequestedChannelKind() {
        requestedChannelKind = nil
    }

    private static func resolveQueueSelection(
        for card: MediaCard,
        in filtered: [MediaCard]
    ) -> (cards: [MediaCard], startIndex: Int) {
        if let found = filtered.firstIndex(where: { $0.id == card.id && $0.source == card.source }) {
            return (filtered, found)
        }
        return ([card], 0)
    }

    /// Computes the routing target for tapping a card from Feed, Search, History, Detail related, or Disk.
    public static func resolveCardDestination(
        _ card: MediaCard,
        queue: [MediaCard],
        modeInfos: [ModeInfo],
        paginationChannelId: String? = nil
    ) -> AppDestination? {
        if card.isReservationOnly || card.isDynamicPostCard {
            return nil
        }
        if card.isUserCard {
            return card.supportsCreatorProfile ? .creator(card) : nil
        }

        let startSec: Double? = card.progressSec > 0 ? Double(card.progressSec) : nil
        let normalizedPaginationChannelId = Self.normalizedNonEmpty(paginationChannelId)
        let modeInfo = modeInfos.first(where: { $0.id == card.source })

        // 图文即使来自竖屏插件，也和书籍一样先打开详情。
        if card.isBook(in: modeInfos) || card.isGalleryCard {
            return .detail(card)
        }

        // Disk audio files play in AudioPlayerStage with background audio support.
        if card.id.hasPrefix("remote:") && card.isAudioFile {
            let req = PlayRequest(source: card.source, id: card.id, episodeIndex: card.episodeIndex, extra: card.extra)
            return .audioPlayer(card: card, initialRequest: req, startAtSec: startSec)
        }

        // Built-in or dynamic live radio / live audio modes tune in directly on AudioPlayerStage with background audio.
        if card.isRadioCard || (card.source.isAudioMode(modeInfos: modeInfos) && card.isLive) {
            let req = PlayRequest(source: card.source, id: card.id, episodeIndex: card.episodeIndex, extra: card.extra)
            return .audioPlayer(card: card, initialRequest: req, startAtSec: nil)
        }

        // Live rooms (ModeLive / Douyin Live / Bili Live / YouTube Live / IPTV):
        if card.isLive || card.source == .live {
            let req = PlayRequest(source: card.source, id: card.id, episodeIndex: card.episodeIndex, extra: card.extra)
            let liveQueue = queue.filter {
                $0.source == card.source
                    && ($0.isLive || $0.source == .live)
                    && !$0.isFolder
                    && !$0.isUserCard
                    && !$0.isDynamicPostCard
            }
            return .longPlayer(card: card, initialRequest: req, queue: liveQueue, startAtSec: nil)
        }

        // Douyin collected mixes (`mix:...`) and Bilibili collections/subscribed folders (`ugc_season:...` / `fav_folder:...`)
        // always open Detail so users can browse episodes and launch continuous collection playback.
        if card.isCollection {
            return .detail(card)
        }

        // Douyin & TikTok non-live videos (including landscape Douyin clips): stay in ShortFeedStage.
        if card.source == .douyin || card.source == .tiktok {
            let filtered = queue.filter {
                $0.source == card.source && $0.isShortFeedCandidate && $0.totalEpisodes <= 1
            }
            let selection = resolveQueueSelection(for: card, in: filtered)
            let req: PlayRequest? = startSec != nil
                ? PlayRequest(source: card.source, id: card.id, episodeIndex: card.episodeIndex, extra: card.extra)
                : nil
            return .shortFeed(
                cards: selection.cards,
                startIndex: selection.startIndex,
                initialRequest: req,
                startAtSec: startSec,
                paginationChannelId: normalizedPaginationChannelId
            )
        }

        // 刷剧从点中的剧开始，追剧和历史只续播内核返回的那一季。
        if card.source == .hongguo {
            if card.source.isHongguoDramaFeed(channelId: normalizedPaginationChannelId) {
                let selection = resolveQueueSelection(for: card, in: FeedCacheStore.hongguoDramaCards(queue))
                return .shortFeed(
                    cards: selection.cards, startIndex: selection.startIndex,
                    startAtSec: startSec, paginationChannelId: normalizedPaginationChannelId
                )
            }
            let trackedEpisode = normalizedPaginationChannelId == "track" && card.episode > 0
            if card.progressSec > 0 || card.episodeIndex > 0 || trackedEpisode {
                let req = PlayRequest(source: .hongguo, id: card.id, episodeIndex: card.episodeIndex, extra: card.extra)
                if card.isVertical {
                    return .shortFeed(
                        cards: [card],
                        startIndex: 0,
                        initialRequest: req,
                        startAtSec: startSec,
                        paginationChannelId: nil
                    )
                }
                return .longPlayer(card: card, initialRequest: req, queue: [], startAtSec: startSec)
            }
            return .detail(card)
        }

        // YouTube: Shorts (`isVertical`) -> ShortFeedStage; regular videos -> LongPlayerStage WITH queue & resume!
        if card.source == .youtube {
            let req = PlayRequest(source: .youtube, id: card.id, episodeIndex: card.episodeIndex, extra: card.extra)
            if card.isVertical {
                let shortsQueue = queue.filter {
                    $0.source == .youtube && $0.isVertical && $0.isShortFeedCandidate
                }
                let selection = resolveQueueSelection(for: card, in: shortsQueue)
                return .shortFeed(
                    cards: selection.cards,
                    startIndex: selection.startIndex,
                    initialRequest: req,
                    startAtSec: startSec,
                    paginationChannelId: normalizedPaginationChannelId
                )
            }
            let videoQueue = queue.filter {
                $0.source == .youtube && !$0.isFolder && !$0.isVertical && !$0.isUserCard && !$0.isDynamicPostCard
            }
            return .longPlayer(card: card, initialRequest: req, queue: videoQueue, startAtSec: startSec)
        }

        // Disk video files (`remote:`): preserve sibling playable queue & resume!
        if card.id.hasPrefix("remote:") {
            let req = PlayRequest(source: card.source, id: card.id, episodeIndex: card.episodeIndex, extra: card.extra)
            let diskQueue = queue.filter { $0.id.hasPrefix("remote:") && !$0.isFolder && !$0.isAudioFile }
            return .longPlayer(card: card, initialRequest: req, queue: diskQueue, startAtSec: startSec)
        }

        // Vertical plugin short dramas (e.g. `dongpian`): single-ep goes straight to ShortFeedStage; multi-ep goes to Detail.
        if card.source.supportsVerticalShortStage(card: card, modeInfo: modeInfo) && card.totalEpisodes <= 1 {
            let filtered = queue.filter {
                $0.source == card.source && $0.isVertical && $0.isShortFeedCandidate && $0.totalEpisodes <= 1
            }
            let selection = resolveQueueSelection(for: card, in: filtered)
            let req: PlayRequest? = startSec != nil
                ? PlayRequest(source: card.source, id: card.id, episodeIndex: card.episodeIndex, extra: card.extra)
                : nil
            return .shortFeed(
                cards: selection.cards,
                startIndex: selection.startIndex,
                initialRequest: req,
                startAtSec: startSec,
                paginationChannelId: normalizedPaginationChannelId
            )
        }

        return .detail(card)
    }

    public func openCard(_ card: MediaCard, queue: [MediaCard] = [], paginationChannelId: String? = nil) {
        if card.isReservationOnly {
            showToast("该剧尚未上线（预约中）")
            return
        }
        if card.isUserCard {
            if card.supportsCreatorProfile {
                pushDestination(.creator(card))
            } else {
                showToast("创作者主页功能敬请期待")
            }
            return
        }
        if card.isDynamicPostCard {
            activeDynamicPost = card
            return
        }
        guard let target = Self.resolveCardDestination(
            card,
            queue: queue,
            modeInfos: modeInfos,
            paginationChannelId: paginationChannelId
        ) else {
            return
        }
        pushDestination(target)
    }

    func enterHongguoFeed() {
        guard activeTab == .discover, destination == .browse, !isInBackground,
              loginSheet == nil, activeDynamicPost == nil,
              playbackController?.isPiPActive != true, playbackController?.isAudioBackgroundActive != true,
              let channel = feedCache.selectedChannel(for: currentMode),
              currentMode.isHongguoDramaFeed(channelId: channel.id),
              let page = feedCache.feedState(mode: currentMode, channelId: channel.id).page else { return }
        guard let first = page.items.first(where: FeedCacheStore.isHongguoDramaCard) else { return }
        openCard(first, queue: page.items, paginationChannelId: channel.id)
    }

    public func launchShortFeed(cards: [MediaCard], startIndex: Int, paginationChannelId: String? = nil) {
        let targetCard = (startIndex >= 0 && startIndex < cards.count) ? cards[startIndex] : nil
        let normalizedChannelId = Self.normalizedNonEmpty(paginationChannelId)
        let isDramaFeed = (targetCard ?? cards.first)?.source.isHongguoDramaFeed(channelId: normalizedChannelId) == true
        let filtered = isDramaFeed ? FeedCacheStore.hongguoDramaCards(cards) : FeedCacheStore.filterShortFeedCards(cards)
        guard !filtered.isEmpty else {
            showToast("当前列表暂无可连续刷播的视频")
            return
        }
        let resolvedIdx: Int
        if let targetCard, let found = filtered.firstIndex(where: { $0.id == targetCard.id && $0.source == targetCard.source }) {
            resolvedIdx = found
        } else {
            resolvedIdx = min(max(0, startIndex), filtered.count - 1)
        }
        pushDestination(
            .shortFeed(
                cards: filtered,
                startIndex: resolvedIdx,
                initialRequest: nil,
                startAtSec: nil,
                paginationChannelId: normalizedChannelId
            )
        )
    }

    public func playFromDetail(card: MediaCard, request: PlayRequest, startAtSec: Double? = nil) {
        if card.isReservationOnly {
            showToast("该剧尚未上线（预约中）")
            return
        }
        let modeInfo = modeInfos.first(where: { $0.id == card.source })
        if card.isBook(in: modeInfos) {
            pushDestination(.reader(book: card, initialItemId: ""))
        } else if card.isRadioCard || card.source.isAudioMode(modeInfos: modeInfos) || (card.id.hasPrefix("remote:") && card.isAudioFile) {
            let effectiveStart = (card.isRadioCard || card.isLive) ? nil : startAtSec
            pushDestination(.audioPlayer(card: card, initialRequest: request, startAtSec: effectiveStart))
        } else if card.source.supportsVerticalShortStage(card: card, modeInfo: modeInfo) && !card.isLive {
            pushDestination(.shortFeed(cards: [card], startIndex: 0, initialRequest: request, startAtSec: startAtSec))
        } else {
            pushDestination(.longPlayer(card: card, initialRequest: request, queue: [], startAtSec: startAtSec))
        }
    }

    public func openReader(book: MediaCard, itemId: String) {
        pushDestination(.reader(book: book, initialItemId: itemId))
    }

    private func hongguoFeedPosition(at card: MediaCard) -> AppDestination? {
        guard case .shortFeed(let cards, _, nil, _, let channel) = destination,
              card.source.isHongguoDramaFeed(channelId: channel),
              let index = cards.firstIndex(where: { $0.source == card.source && $0.id == card.id })
        else { return nil }
        return .shortFeed(cards: cards, startIndex: index, paginationChannelId: channel)
    }

    func openHongguoEpisodeFromFeed(_ card: MediaCard, request: PlayRequest) {
        guard request.source == card.source, request.id == card.id,
              let feed = hongguoFeedPosition(at: card) else { return }
        // 选集切入单剧，返回时仍停在刚才那部剧，保留已翻到的页。
        saveReturnDestination(feed)
        pushDestination(.shortFeed(cards: [card], startIndex: 0, initialRequest: request))
    }

    public func openDetailFromShortFeed(_ card: MediaCard) {
        if let feed = hongguoFeedPosition(at: card) { destination = feed }
        pushDestination(.detail(card))
    }

    public func openTOCFromReader(book: MediaCard) {
        // If Detail for the same book is right beneath Reader on the stack, pop back to it; otherwise push Detail.
        if case .detail(let stackedCard) = destinationStack.last,
           stackedCard.id == book.id && stackedCard.source == book.source
        {
            scheduleHistoryRefresh()
            popDestination()
        } else {
            scheduleHistoryRefresh()
            pushDestination(.detail(book))
        }
    }

    public func playLiveChannel(_ channel: LiveChannel, allChannels: [LiveChannel]) {
        let card = channel.asMediaCard
        let queue = allChannels.map(\.asMediaCard)
        let req = PlayRequest(source: .tvbox, id: channel.id)
        pushDestination(.longPlayer(card: card, initialRequest: req, queue: queue, startAtSec: nil))
    }

    public func reopenMiniAudioPlayer() {
        guard let controller = playbackController,
              let card = controller.miniPlayerCard,
              let req = controller.miniPlayerRequest
        else { return }
        pushDestination(.audioPlayer(card: card, initialRequest: req, startAtSec: nil))
    }

    public func dismissMiniAudioPlayer() {
        playbackController?.stop()
        scheduleHistoryRefresh()
    }

    public func closeStage() {
        handleExitingPlayerDestination()
        scheduleHistoryRefresh()
        popDestination()
    }

    private func handlePiPStoppedWhileOffStage() {
        suspendedPiPDestination = nil
        guard !isPlayerDestination(destination) else { return }
        guard let playbackController, !playbackController.isAudioBackgroundActive else { return }
        playbackController.stop()
        scheduleHistoryRefresh()
    }

    // 单卡首屏和画中画恢复都要保留频道分页。单剧选集始终带有明确请求。
    static func supportsShortFeedQueue(cards: [MediaCard], initialRequest: PlayRequest?, channelId: String?) -> Bool {
        guard initialRequest == nil, let first = cards.first else { return false }
        return cards.count > 1 || first.source.isHongguoDramaFeed(channelId: channelId)
            || (first.source == .douyin && first.totalEpisodes <= 1 && (channelId == "recommend" || channelId == "picks"))
    }

    static func resolveRestoredShortFeed(
        savedCards: [MediaCard],
        savedStartIndex: Int,
        savedRequest: PlayRequest?,
        activeCard: MediaCard?,
        lastRequest: PlayRequest?,
        resumeSec: Double?,
        paginationChannelId: String? = nil
    ) -> AppDestination {
        let restoredCards: [MediaCard]
        let resolvedIdx: Int

        if let activeCard {
            if let found = savedCards.firstIndex(where: { $0.id == activeCard.id && $0.source == activeCard.source }) {
                restoredCards = savedCards
                resolvedIdx = found
            } else if savedCards.count > 1 {
                restoredCards = savedCards + [activeCard]
                resolvedIdx = restoredCards.count - 1
            } else {
                restoredCards = [activeCard]
                resolvedIdx = 0
            }
        } else {
            restoredCards = savedCards
            resolvedIdx = savedCards.isEmpty ? 0 : min(max(0, savedStartIndex), savedCards.count - 1)
        }

        let trimmedChannel = normalizedNonEmpty(paginationChannelId)
        let canPreservePagination = supportsShortFeedQueue(
            cards: restoredCards, initialRequest: savedRequest, channelId: trimmedChannel
        )
        let restoredReq: PlayRequest? = canPreservePagination
            ? nil
            : (lastRequest ?? savedRequest)
        let restoredPaginationChannelId: String? = canPreservePagination
            ? trimmedChannel
            : nil

        return .shortFeed(
            cards: restoredCards,
            startIndex: resolvedIdx,
            initialRequest: restoredReq,
            startAtSec: resumeSec,
            paginationChannelId: restoredPaginationChannelId
        )
    }

    func pushRestoredShortFeed(_ restored: AppDestination, lastRequest: PlayRequest?) {
        pushDestination(restored)
        guard case .shortFeed(let cards, let index, _, _, _) = restored,
              cards.indices.contains(index),
              let lastRequest, lastRequest.source == cards[index].source, lastRequest.id == cards[index].id
        else { return }
        shortFeedPiPRequest = lastRequest
    }

    private func restorePiPPlayerStage() {
        let saved = suspendedPiPDestination
        suspendedPiPDestination = nil
        guard !isPlayerDestination(destination) else { return }
        guard let controller = playbackController else { return }

        let hasActiveItem = controller.session != nil
            && controller.player.currentItem != nil
            && controller.errorMessage == nil
        let resumeSec: Double? = (hasActiveItem || controller.session?.isLive == true)
            ? nil
            : (controller.currentTimeSec > 0 ? controller.currentTimeSec : nil)

        if let saved {
            switch saved {
            case .longPlayer(let savedCard, let savedReq, let queue, _):
                let card = controller.currentCard ?? savedCard
                let req = controller.lastRequest ?? savedReq
                pushDestination(.longPlayer(card: card, initialRequest: req, queue: queue, startAtSec: resumeSec))
                return
            case .shortFeed(let cards, let startIndex, let savedReq, _, let paginationChannelId):
                let restored = Self.resolveRestoredShortFeed(
                    savedCards: cards,
                    savedStartIndex: startIndex,
                    savedRequest: savedReq,
                    activeCard: controller.currentCard,
                    lastRequest: controller.lastRequest,
                    resumeSec: resumeSec,
                    paginationChannelId: paginationChannelId
                )
                pushRestoredShortFeed(restored, lastRequest: controller.lastRequest)
                return
            case .audioPlayer(let savedCard, let savedReq, _):
                let card = controller.currentCard ?? savedCard
                let req = controller.lastRequest ?? savedReq
                pushDestination(.audioPlayer(card: card, initialRequest: req, startAtSec: nil))
                return
            case .browse, .detail, .creator, .reader:
                break
            }
        }

        guard let card = controller.currentCard,
              let req = controller.lastRequest else {
            return
        }
        let modeInfo = modeInfos.first(where: { $0.id == card.source })
        if card.isRadioCard || card.source.isAudioMode(modeInfos: modeInfos) || (card.id.hasPrefix("remote:") && card.isAudioFile) {
            pushDestination(.audioPlayer(card: card, initialRequest: req, startAtSec: nil))
        } else if card.source.supportsVerticalShortStage(card: card, modeInfo: modeInfo)
            && !(controller.session?.isLive ?? card.isLive) {
            pushRestoredShortFeed(
                .shortFeed(cards: [card], startIndex: 0, initialRequest: req, startAtSec: resumeSec),
                lastRequest: req
            )
        } else {
            pushDestination(.longPlayer(card: card, initialRequest: req, queue: [], startAtSec: resumeSec))
        }
    }

    private func scheduleHistoryRefresh() {
        historyRefreshToken &+= 1
        delayedHistoryRefreshTask?.cancel()
        // Follow-up tick after background POST /progress completes so History/Detail always see persisted position.
        delayedHistoryRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            self?.historyRefreshToken &+= 1
        }
    }

    // MARK: - Douyin Dislike & Short-Feed Recommendation Refresh

    public func canShowDouyinDislike(channelId: String?) -> Bool {
        let normalized = (channelId ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if normalized == "recommend"
            || normalized == "douyin/recommend"
            || normalized == "picks"
            || normalized == "douyin/picks" {
            return true
        }
        if activeTab == .history {
            return false
        }
        if normalized == "mine"
            || normalized == "douyin/mine"
            || normalized == "history"
            || normalized == "douyin/history" {
            return false
        }
        return true
    }

    public func dislikeDouyinCard(_ card: MediaCard) async -> Bool {
        guard let client else { return false }
        return await dislikeDouyinCard(card, client: client)
    }

    internal func dislikeDouyinCard(_ card: MediaCard, client: any CoreClientProtocol) async -> Bool {
        guard card.isDouyinDislikeEligible else {
            return false
        }
        guard pendingDouyinDislikeIDs.insert(card.id).inserted else {
            return false
        }
        defer {
            pendingDouyinDislikeIDs.remove(card.id)
        }

        var snapshots: [(channelId: String, original: CachedFeedState, updated: CachedFeedState)] = []
        for channelId in Self.douyinRecommendChannels {
            if let snap = feedCache.removeItemsWithSnapshot(
                mode: .douyin,
                channelId: channelId,
                where: { $0.id == card.id }
            ) {
                snapshots.append((channelId: channelId, original: snap.original, updated: snap.updated))
            }
        }

        do {
            let request = InteractRequest(
                source: .douyin,
                id: card.id,
                action: .dislike,
                on: true,
                authorId: card.authorId
            )
            _ = try await client.interact(request)
            pruneDislikedDouyinCardFromDestinations(id: card.id)
            showToast("已标记不感兴趣")
            return true
        } catch {
            for snap in snapshots {
                feedCache.restoreFeedStateIfUnchanged(
                    mode: .douyin,
                    channelId: snap.channelId,
                    expectedCurrent: snap.updated,
                    restore: snap.original
                )
            }
            if !isCancellationError(error) {
                showToast(browseErrorDetail(from: error).message)
            }
            return false
        }
    }

    private static func pruningDouyinCard(
        id cardId: String,
        from destination: AppDestination
    ) -> (destination: AppDestination, isEmptyShortFeed: Bool)? {
        guard case .shortFeed(let cards, let startIndex, let initialRequest, let startAtSec, let paginationChannelId) = destination else {
            return nil
        }
        let matchesInitial = initialRequest?.source == .douyin && initialRequest?.id == cardId
        let matchesCard = cards.contains { $0.source == .douyin && $0.id == cardId }
        guard matchesCard || matchesInitial else {
            return nil
        }

        let remaining = cards.filter { !($0.source == .douyin && $0.id == cardId) }
        let nextInitialRequest: PlayRequest? = matchesInitial ? nil : initialRequest
        let nextStartAtSec: Double? = matchesInitial ? nil : startAtSec
        let nextStartIndex: Int
        if remaining.isEmpty {
            nextStartIndex = 0
        } else {
            let clampedOld = min(max(0, startIndex), cards.count)
            let removedBefore = cards.prefix(clampedOld).filter { $0.source == .douyin && $0.id == cardId }.count
            nextStartIndex = min(max(0, clampedOld - removedBefore), remaining.count - 1)
        }
        return (
            .shortFeed(
                cards: remaining,
                startIndex: nextStartIndex,
                initialRequest: nextInitialRequest,
                startAtSec: nextStartAtSec,
                paginationChannelId: paginationChannelId
            ),
            remaining.isEmpty
        )
    }

    private func pruneDislikedDouyinCardFromDestinations(id cardId: String) {
        if let pruned = Self.pruningDouyinCard(id: cardId, from: destination) {
            destination = pruned.destination
        }
        if let saved = suspendedPiPDestination,
           let pruned = Self.pruningDouyinCard(id: cardId, from: saved) {
            suspendedPiPDestination = pruned.isEmptyShortFeed ? nil : pruned.destination
        }
        if !destinationStack.isEmpty {
            var nextStack: [AppDestination] = []
            nextStack.reserveCapacity(destinationStack.count)
            for entry in destinationStack {
                if let pruned = Self.pruningDouyinCard(id: cardId, from: entry) {
                    if !pruned.isEmptyShortFeed {
                        nextStack.append(pruned.destination)
                    }
                } else {
                    nextStack.append(entry)
                }
            }
            destinationStack = nextStack
        }
    }

    public func loadMoreForShortFeed(mode: CoreMode, channelId: String) async -> [MediaCard] {
        guard let client else { return [] }
        return await loadMoreForShortFeed(mode: mode, channelId: channelId, client: client)
    }

    internal func loadMoreForShortFeed(
        mode: CoreMode,
        channelId: String,
        client: any CoreClientProtocol
    ) async -> [MediaCard] {
        await loadShortFeedPage(mode: mode, channelId: channelId, client: client)?.cards ?? []
    }

    func loadShortFeedPage(
        mode: CoreMode,
        channelId: String,
        client: (any CoreClientProtocol)? = nil
    ) async -> ShortFeedPageResult? {
        guard let client = client ?? self.client else { return nil }
        let startTransitionID = destinationTransitionID
        var cursors = Set<String>()
        // 单次最多跨三页，重复或停滞时保留下一次上滑的重试机会。
        while !Task.isCancelled {
            let cursor = feedCache.feedState(mode: mode, channelId: channelId).page?.nextCursor ?? ""
            cursors.insert(cursor)
            guard let page = await feedCache.loadShortFeedPage(mode: mode, channelId: channelId, client: client),
                  !Task.isCancelled, destinationTransitionID == startTransitionID,
                  case .shortFeed(_, _, _, _, let channel) = destination, channel == channelId
            else { return nil }
            guard page.error == nil else { return page }
            let appended = appendShortFeedCards(page.cards)
            if appended || !page.hasMore
                || page.nextCursor.isEmpty || cursors.contains(page.nextCursor) || cursors.count >= 3 {
                return page
            }
        }
        return nil
    }

    private func appendShortFeedCards(_ fetched: [MediaCard]) -> Bool {
        guard case .shortFeed(let cards, let startIndex, let initialRequest, let startAtSec, let paginationChannelId) = destination
        else { return false }
        var existingKeys = Set(cards.map { "\($0.source.id)::\($0.id)" })
        var merged = cards
        for card in fetched {
            if card.source == .douyin && pendingDouyinDislikeIDs.contains(card.id) {
                continue
            }
            let key = "\(card.source.id)::\(card.id)"
            if existingKeys.insert(key).inserted {
                merged.append(card)
            }
        }
        guard merged.count != cards.count else { return false }
        destination = .shortFeed(
            cards: merged,
            startIndex: startIndex,
            initialRequest: initialRequest,
            startAtSec: startAtSec,
            paginationChannelId: paginationChannelId
        )
        return true
    }

    public func refreshDouyinRecommendForShortFeed(channelId: String?) async -> [MediaCard]? {
        guard let client else { return nil }
        return await refreshDouyinRecommendForShortFeed(channelId: channelId, client: client)
    }

    internal func refreshDouyinRecommendForShortFeed(
        channelId: String?,
        client: any CoreClientProtocol
    ) async -> [MediaCard]? {
        let resolvedChannel = Self.resolveDouyinRecommendChannel(channelId)
        let filter = feedCache.feedState(mode: .douyin, channelId: resolvedChannel).filter
        let startTransitionID = destinationTransitionID
        let startFeedToken = feedCache.feedInvalidationToken(for: .douyin, channelId: resolvedChannel)
        do {
            var page = try await client.feed(mode: .douyin, channel: resolvedChannel, cursor: "", filter: filter)
            guard !Task.isCancelled,
                  destinationTransitionID == startTransitionID,
                  case .shortFeed = destination,
                  feedCache.feedInvalidationToken(for: .douyin, channelId: resolvedChannel) == startFeedToken,
                  feedCache.feedState(mode: .douyin, channelId: resolvedChannel).filter == filter else {
                return nil
            }
            if !pendingDouyinDislikeIDs.isEmpty {
                let pending = pendingDouyinDislikeIDs
                page.items.removeAll { pending.contains($0.id) }
                for idx in page.shelves.indices {
                    page.shelves[idx].items.removeAll { pending.contains($0.id) }
                }
            }
            let rawItems = page.items.isEmpty ? page.shelves.flatMap(\.items) : page.items
            let playableCards = FeedCacheStore.filterShortFeedCards(rawItems).filter {
                $0.source == .douyin && $0.totalEpisodes <= 1
            }
            if !playableCards.isEmpty {
                feedCache.replaceFeedPage(
                    mode: .douyin,
                    channelId: resolvedChannel,
                    page: page,
                    filter: filter
                )
                // Update destination in place without bumping `destinationTransitionID` so
                // the mounted `ShortFeedStage` keeps its live `@State` while receiving fresh
                // pagination channel, dislike eligibility, and PiP restore metadata.
                destination = .shortFeed(
                    cards: playableCards,
                    startIndex: 0,
                    initialRequest: nil,
                    startAtSec: nil,
                    paginationChannelId: resolvedChannel
                )
            }
            return playableCards
        } catch {
            if !isCancellationError(error),
               destinationTransitionID == startTransitionID,
               case .shortFeed = destination,
               feedCache.feedInvalidationToken(for: .douyin, channelId: resolvedChannel) == startFeedToken,
               feedCache.feedState(mode: .douyin, channelId: resolvedChannel).filter == filter {
                showToast(browseErrorDetail(from: error).message)
            }
            return nil
        }
    }

    internal static func resolveDouyinRecommendChannel(_ channelId: String?) -> String {
        let normalized = (channelId ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if normalized == "picks" || normalized == "douyin/picks" {
            return "picks"
        }
        return "recommend"
    }

    // MARK: - Login Sheets

    private static func normalizedNonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    public func openPreferredLogin(for mode: CoreMode, searchQuery: String? = nil) {
        let effectiveQuery = Self.normalizedNonEmpty(searchQuery)
        let label = modeInfos.first(where: { $0.id == mode })?.label ?? mode.fallbackLabel
        let status = authStatus.modes[mode.id]

        // Match Android: prefer native QR / device code for Bilibili, Ximalaya, YouTube, Hongguo, Renren;
        // prefer WebView login for Douyin, TikTok, Fanqie.
        let prefersQR = mode == .bili || mode == .ximalaya || mode == .youtube || mode == .hongguo || mode == .renren
        if prefersQR && (status?.canQr == true || mode == .bili || mode == .youtube || mode == .hongguo || mode == .renren) {
            loginSheet = .qr(mode: mode, label: label)
            return
        }
        if let webSite = WebLoginSite.site(for: mode) {
            loginSheet = .web(webSite, searchQuery: effectiveQuery)
            return
        }
        if status?.canQr == true {
            loginSheet = .qr(mode: mode, label: label)
        } else {
            loginSheet = .cookie(mode: mode, label: label)
        }
    }

    public func openWebLogin(for mode: CoreMode, searchQuery: String? = nil) {
        let effectiveQuery = Self.normalizedNonEmpty(searchQuery)
        if let webSite = WebLoginSite.site(for: mode) {
            loginSheet = .web(webSite, searchQuery: effectiveQuery)
        } else {
            openPreferredLogin(for: mode, searchQuery: effectiveQuery)
        }
    }

    public func openQRLogin(for mode: CoreMode) {
        let label = modeInfos.first(where: { $0.id == mode })?.label ?? mode.fallbackLabel
        loginSheet = .qr(mode: mode, label: label)
    }

    // MARK: - Scene Lifecycle & Memory Pressure

    private func endDeferredSuspendBgTask() {
        deferredSuspendBgTask?.endIfNeeded()
        deferredSuspendBgTask = nil
    }

    private nonisolated static func awaitWithTimeout(
        nanoseconds: UInt64,
        task: Task<Void, Never>
    ) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await withTaskCancellationHandler {
                    await task.value
                } onCancel: {
                    task.cancel()
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: nanoseconds)
            }
            _ = await group.next()
            group.cancelAll()
        }
    }

    private func performBackgroundSuspend(finishBgTaskAfterSuspend: Bool = true) {
        guard bootState == .ready, !isCoreSuspended else {
            endDeferredSuspendBgTask()
            return
        }
        deferredSuspendTask?.cancel()
        deferredSuspendTask = nil
        postResumeTask?.cancel()
        postResumeTask = nil

        let ownedBgTaskHandle: BackgroundTaskHandle?
        if finishBgTaskAfterSuspend {
            if let existing = deferredSuspendBgTask {
                ownedBgTaskHandle = existing
                deferredSuspendBgTask = nil
            } else {
                let handle = BackgroundTaskHandle()
                handle.id = UIApplication.shared.beginBackgroundTask(withName: "DuoFlowCoreSuspend") {
                    handle.endIfNeeded()
                }
                ownedBgTaskHandle = handle
            }
        } else {
            endDeferredSuspendBgTask()
            ownedBgTaskHandle = nil
        }

        // Pause AVPlayer cleanly before closing loopback listeners so it doesn't hit ECONNREFUSED.
        let flushTask: Task<Void, Never>? = playbackController?.pauseForBackgroundSuspend()

        isCoreSuspended = true
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        eventLoopGeneration &+= 1
        eventsTask?.cancel()
        eventsTask = nil
        hongguoCloudSyncGeneration &+= 1
        hongguoCloudSyncTask?.cancel()
        hongguoCloudSyncTask = nil
        reverseBridge?.stop()

        let previous = lifecycleTask
        let runtime = self.runtime
        lifecycleTask = Task { [weak self] in
            await previous?.value
            defer {
                ownedBgTaskHandle?.endIfNeeded()
            }
            guard let self, self.lifecycleGeneration == generation, self.isCoreSuspended else {
                return
            }
            if finishBgTaskAfterSuspend, let flushTask {
                await Self.awaitWithTimeout(nanoseconds: 800_000_000, task: flushTask)
                guard self.lifecycleGeneration == generation, self.isCoreSuspended else {
                    return
                }
            }
            await Task.detached(priority: .utility) {
                runtime.suspend()
            }.value
        }
    }

    private func suspendIfStillBackgrounded(fromExpirationHandler: Bool = false) {
        guard isInBackground, bootState == .ready, !isCoreSuspended else {
            endDeferredSuspendBgTask()
            return
        }
        if narrationActive || playbackController?.hasActiveBackgroundKeepAlive == true {
            endDeferredSuspendBgTask()
            return
        }
        performBackgroundSuspend(finishBgTaskAfterSuspend: !fromExpirationHandler)
    }

    public func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .background:
            isInBackground = true
            playbackController?.discardPrepared()
            guard bootState == .ready, !isCoreSuspended else { return }
            if narrationActive || playbackController?.hasActiveBackgroundKeepAlive == true {
                return
            }
            if playbackController?.isAutoPiPEligible == true {
                // Give iOS Auto-PiP a brief 1.8s grace window to invoke `willStartPictureInPicture`.
                // If screen lock / disabled Auto-PiP prevented PiP from starting, suspend Go core cleanly before iOS reclaims sockets.
                deferredSuspendTask?.cancel()
                endDeferredSuspendBgTask()
                let graceHandle = BackgroundTaskHandle()
                graceHandle.id = UIApplication.shared.beginBackgroundTask(withName: "DuoFlowAutoPiPGrace") { [weak self] in
                    self?.suspendIfStillBackgrounded(fromExpirationHandler: true)
                    graceHandle.endIfNeeded()
                }
                deferredSuspendBgTask = graceHandle
                deferredSuspendTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 1_800_000_000)
                    guard !Task.isCancelled else { return }
                    self?.suspendIfStillBackgrounded(fromExpirationHandler: false)
                }
                return
            }
            performBackgroundSuspend()

        case .active:
            isInBackground = false
            deferredSuspendTask?.cancel()
            deferredSuspendTask = nil
            endDeferredSuspendBgTask()
            guard bootState == .ready else { return }
            playbackController?.clearExternalPlayerHandoff()

            if !isCoreSuspended {
                Task { [weak self] in
                    _ = await self?.proxyMonitor.reportCurrentProxy()
                }
                triggerHongguoCloudSync(force: false)
                return
            }

            isCoreSuspended = false
            lifecycleGeneration &+= 1
            let generation = lifecycleGeneration
            postResumeTask?.cancel()
            postResumeTask = nil
            let previous = lifecycleTask
            lifecycleTask = Task { [weak self] in
                await previous?.value
                guard let self, self.lifecycleGeneration == generation, !self.isCoreSuspended else {
                    return
                }
                let runtime = self.runtime
                do {
                    let resumed = try await Task.detached(priority: .userInitiated) {
                        try runtime.resume()
                    }.value
                    self.client?.updateEndpoint(resumed)
                    if resumed.portsChanged {
                        self.pendingResumePortsChanged = true
                    }
                    if resumed.sessionsInvalidated {
                        self.pendingResumeSessionsInvalidated = true
                    }
                    guard self.lifecycleGeneration == generation, !self.isCoreSuspended else {
                        return
                    }
                    self.reverseBridge?.start()
                    self.startEventLoop(refreshOnFirstConnect: true)

                    let portsChanged = self.pendingResumePortsChanged
                    let sessionsInvalidated = self.pendingResumeSessionsInvalidated
                    self.postResumeTask?.cancel()
                    self.postResumeTask = Task { [weak self] in
                        guard let self, !Task.isCancelled else { return }
                        // Report system proxy AFTER Go core listener is back up.
                        _ = await self.proxyMonitor.reportCurrentProxy(force: true)
                        guard !Task.isCancelled, !self.isCoreSuspended, self.lifecycleGeneration == generation else {
                            return
                        }
                        await self.playbackController?.handleCoreResumed(
                            portsChanged: portsChanged,
                            sessionsInvalidated: sessionsInvalidated,
                            settings: self.settings
                        )
                        guard !Task.isCancelled, !self.isCoreSuspended, self.lifecycleGeneration == generation else {
                            return
                        }
                        self.pendingResumePortsChanged = false
                        self.pendingResumeSessionsInvalidated = false
                        self.triggerHongguoCloudSync(force: false)
                    }
                } catch {
                    if self.lifecycleGeneration == generation && !self.isCoreSuspended {
                        self.isCoreSuspended = true
                        self.showToast("恢复内核失败：\(error.localizedDescription)")
                    }
                }
            }

        case .inactive:
            break
        @unknown default:
            break
        }
    }

    public func handleMemoryWarning() {
        imageLoader?.trimMemory()
        reverseBridge?.trimMemory()
        // 播放器和下层网格共用刷剧游标，清掉它会从第一页重新加载。
        let activeFeedKey: String?
        if activeTab == .discover, let channel = feedCache.selectedChannel(for: currentMode),
           currentMode.isHongguoDramaFeed(channelId: channel.id) {
            activeFeedKey = feedCache.feedKey(mode: currentMode, channelId: channel.id)
        } else {
            activeFeedKey = nil
        }
        feedCache.trimMemory(keepingActiveKey: activeFeedKey)
        let activeID = playbackController?.session?.sessionId ?? ""
        playbackController?.discardPrepared()
        Task.detached(priority: .utility) { [runtime] in
            runtime.trimMemory(level: 1, keeping: activeID)
        }
    }

    // MARK: - Core Events & Toast

    private func handleCoreEvent(_ event: CoreEvent) async {
        switch event {
        case .downloadUpdated(_, let title, let status):
            NotificationCenter.default.post(name: .downloadListChanged, object: nil)
            if status == "completed" { showToast("下载完成 · " + title) }
            if status == "failed" { showToast("下载失败 · " + title) }
        case .authUpdated(let mode, _, _):
            await refreshCompanionAndAuth(invalidateMode: mode)
        case .companionStatus(_, _, _):
            await refreshCompanionAndAuth(invalidateAllFeeds: true)
            historyRefreshToken &+= 1
            if authStatus.modes[CoreMode.hongguo.id]?.signedIn == true {
                triggerHongguoCloudSync(force: false)
            }
        case .companionHandoff(let handoff):
            if handoff.card.isBook(in: modeInfos) {
                let transition = destinationTransitionID
                let postToken = activeDynamicPostToken
                let detail = try? await client?.detail(card: handoff.card)
                guard !Task.isCancelled, transition == destinationTransitionID,
                      postToken == activeDynamicPostToken else { return }
                guard let detail, let itemId = handoff.readerItemId(in: detail) else {
                    showToast("未找到接力章节，请重试")
                    return
                }
                activeDynamicPost = nil
                openReader(book: handoff.card, itemId: itemId)
                showToast("已接力阅读：\(handoff.card.title)")
            } else {
                activeDynamicPost = nil
                // Go core emits 0-based episode index in `companion.handoff`.
                let req = PlayRequest(
                    source: handoff.card.source,
                    id: handoff.card.id,
                    episodeIndex: max(0, handoff.episode),
                    extra: handoff.card.extra
                )
                let startSec: Double? = (handoff.card.isRadioCard || handoff.card.isLive)
                    ? nil
                    : (handoff.positionSec > 0 ? Double(handoff.positionSec) : nil)
                playFromDetail(card: handoff.card, request: req, startAtSec: startSec)
                showToast("已接力播放：\(handoff.card.title)")
            }
        case .remoteProxyUpdated:
            if let s = try? await client?.settings() {
                settings = s
                lastConfirmedSettings = s
                playbackController?.applySettings(s)
                applyEffectiveWebViewProxy()
                feedCache.invalidateAll()
            }
        case .remoteSourceAdded(_, let name):
            feedCache.invalidate(mode: .tvbox)
            showToast("已添加源：\(name)")
        case .remoteOpen(let source, let id, let url):
            let resolvedId = !id.isEmpty ? id : url
            if let source, !resolvedId.isEmpty {
                let card = MediaCard(source: source, id: resolvedId, title: resolvedId)
                if !card.isDynamicPostCard && activeDynamicPost != nil {
                    activeDynamicPost = nil
                }
                openCard(card)
            }
        case .toast(let message, _):
            if !message.isEmpty { showToast(message) }
        case .remoteSearch, .remoteKey, .unknown:
            break
        }
    }

    public func showToast(_ text: String) {
        toastTask?.cancel()
        toastState.message = text
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            if !Task.isCancelled {
                self?.toastState.message = nil
            }
        }
    }
}
