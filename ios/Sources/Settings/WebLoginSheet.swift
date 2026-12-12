import Network
import SwiftUI
import UIKit
import WebKit

// MARK: - Interactive WebView Login Sheet

/// Modal interactive `WKWebView` login flow for sites registered in `WebLoginSite`
/// (Douyin, TikTok, Fanqie, Ximalaya, Bilibili).
///
/// Uses a Desktop Chrome 131 User-Agent aligned with `NativeReverseBridge`, an isolated
/// non-persistent `WKWebsiteDataStore` (optionally configured with `ProxyConfiguration` when
/// `proxyURL` is set) so prior logged-out sessions never leak stale cookies into a fresh login
/// (while Douyin search verification with a non-nil `initialURL` pre-seeds existing non-expired
/// `.douyin.com` cookies from the default store so signed-in users don't lose their session),
/// restricts top-level navigation strictly to HTTPS URLs within `site.allowedHostSuffixes`,
/// and extracts only non-expired primary-domain cookies (including `HttpOnly`) after verifying
/// `site.requiredCookieNames`.
public struct WebLoginSheet: View {
    public static let desktopUserAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    private static let offSiteBlockedMessage =
        "这里打不开 Google、Facebook、Apple 等第三方账号登录，请改用手机号、邮箱、用户名或扫码登录。"

    public let site: WebLoginSite
    public let initialURL: URL?
    public let client: any CoreClientProtocol
    public let modeInfos: [ModeInfo]
    public let oledBlack: Bool
    public let proxyURL: String
    public let onCookiesCaptured: (([WebAuthCookie]) async -> Void)?
    public let onSuccess: () -> Void
    public let onDismiss: () -> Void
    private let activeProxyConfigured: Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @StateObject private var sessionBox = WebLoginSessionBox()

    @State private var reloadTrigger: Int = 0
    @State private var backTrigger: Int = 0
    @State private var canGoBack: Bool = false
    @State private var loadingProgress: Double = 0
    @State private var isLoading: Bool = true
    @State private var currentHost: String = ""
    @State private var pageNotice: String = ""
    @State private var importError: String = ""
    @State private var isImporting: Bool = false
    @State private var hasDetectedRequiredCookies: Bool = false

    public init(
        site: WebLoginSite,
        initialURL: URL? = nil,
        client: any CoreClientProtocol,
        modeInfos: [ModeInfo] = [],
        oledBlack: Bool = false,
        proxyURL: String = "",
        onCookiesCaptured: (([WebAuthCookie]) async -> Void)? = nil,
        onSuccess: @escaping () -> Void,
        onDismiss: @escaping () -> Void = {}
    ) {
        self.site = site
        self.initialURL = initialURL
        self.client = client
        self.modeInfos = modeInfos
        self.oledBlack = oledBlack
        self.proxyURL = proxyURL
        self.onCookiesCaptured = onCookiesCaptured
        self.onSuccess = onSuccess
        self.onDismiss = onDismiss
        self.activeProxyConfigured = DuoNetworkProxyHelper.makeProxyConfiguration(from: proxyURL) != nil
    }

    public var startURL: URL {
        if let initialURL, Self.allowsNavigation(url: initialURL, site: site) {
            return initialURL
        }
        return site.loginURL
    }

    private var shouldPreseedExistingCookies: Bool {
        guard site.mode == .douyin, let initialURL else { return false }
        return Self.allowsNavigation(url: initialURL, site: site)
    }

    private static let rfc3986Unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    /// Builds an optional site-specific initial URL (currently Douyin search verification URL
    /// `https://www.douyin.com/search/<encoded>` when `searchQuery` is non-blank).
    public static func initialURL(for site: WebLoginSite, searchQuery: String?) -> URL? {
        guard site.mode == .douyin, let raw = searchQuery else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: Self.rfc3986Unreserved),
              !encoded.isEmpty else {
            return nil
        }
        return URL(string: "https://www.douyin.com/search/\(encoded)")
    }

    private var accentColor: Color {
        DuoTheme.accentColor(for: site.mode, modeInfos: modeInfos)
    }

    private var canvasBackground: Color {
        DuoTheme.canvasBackground(oledBlack: oledBlack)
    }

    private var navigationTitleText: String {
        guard horizontalSizeClass == .compact else { return site.title }
        let concise = site.title
            .replacingOccurrences(of: "网页登录", with: "登录")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return concise.isEmpty ? site.title : concise
    }

    private var importButtonTitle: String {
        isImporting ? "导入中…" : "完成并导入"
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if isLoading {
                    ProgressView(value: max(0.05, min(loadingProgress, 1.0)))
                        .progressViewStyle(.linear)
                        .tint(accentColor)
                }

                if !displayedBannerMessage.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: importError.isEmpty ? "info.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(importError.isEmpty ? DuoTheme.warning : DuoTheme.danger)
                        Text(displayedBannerMessage)
                            .font(.footnote)
                            .foregroundStyle(DuoTheme.textPrimary)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                        Button {
                            importError = ""
                            pageNotice = ""
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(DuoTheme.textSecondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(importError.isEmpty ? DuoTheme.warning.opacity(0.16) : DuoTheme.danger.opacity(0.18))
                }

                LoginWebViewRepresentable(
                    site: site,
                    startURL: startURL,
                    preseedExistingCookies: shouldPreseedExistingCookies,
                    proxyURL: proxyURL,
                    sessionBox: sessionBox,
                    oledBlack: oledBlack,
                    reloadTrigger: reloadTrigger,
                    backTrigger: backTrigger,
                    loadingProgress: $loadingProgress,
                    isLoading: $isLoading,
                    canGoBack: $canGoBack,
                    currentHost: $currentHost,
                    pageNotice: $pageNotice,
                    onPageDidFinish: {
                        Task { await refreshCookieReadiness() }
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                bottomBar
            }
            .background(canvasBackground)
            .navigationTitle(navigationTitleText)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        closeSheet()
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if canGoBack {
                        Button {
                            backTrigger += 1
                        } label: {
                            Image(systemName: "chevron.backward")
                        }
                        .accessibilityLabel("后退")
                    }
                    Button {
                        pageNotice = ""
                        importError = ""
                        reloadTrigger += 1
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("刷新页面")
                }
            }
            .onAppear {
                let trimmed = proxyURL.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty && !activeProxyConfigured {
                    pageNotice = "自定义代理地址格式无效，登录页当前将直连加载。"
                }
            }
        }
        .tint(accentColor)
        .preferredColorScheme(.dark)
    }

    private var displayedBannerMessage: String {
        if !importError.isEmpty { return importError }
        return pageNotice
    }

    private var bottomBar: some View {
        VStack(spacing: 0) {
            Divider().overlay(DuoTheme.stroke)
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(currentHost.isEmpty ? (startURL.host ?? site.loginURL.host ?? site.title) : currentHost)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(DuoTheme.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if activeProxyConfigured {
                            DuoTagBadge(
                                "代理",
                                foreground: accentColor,
                                background: accentColor.opacity(0.18),
                                horizontalPadding: 6,
                                verticalPadding: 1
                            )
                        }
                        if verticalSizeClass == .compact && hasDetectedRequiredCookies {
                            DuoTagBadge(
                                "已就绪",
                                foreground: DuoTheme.ok,
                                background: DuoTheme.ok.opacity(0.16)
                            )
                        }
                    }
                    if verticalSizeClass != .compact {
                        if hasDetectedRequiredCookies {
                            Text("已检测到登录凭据，点击右侧按钮完成导入。")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(DuoTheme.ok)
                                .lineLimit(2)
                        } else {
                            Text("请在网页中完成登录与验证，然后点击右侧按钮导入。")
                                .font(.caption2)
                                .foregroundStyle(DuoTheme.textTertiary)
                                .lineLimit(2)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Button {
                    Task { await completeLoginAndImport() }
                } label: {
                    HStack(spacing: 6) {
                        if isImporting {
                            ProgressView()
                                .controlSize(.small)
                                .tint(DuoTheme.onAccentColor(for: site.mode, modeInfos: modeInfos))
                        } else {
                            Image(systemName: hasDetectedRequiredCookies ? "checkmark.seal.fill" : "checkmark.shield.fill")
                        }
                        Text(importButtonTitle)
                    }
                }
                .buttonStyle(
                    DuoSolidButtonStyle(
                        accent: accentColor,
                        onAccent: DuoTheme.onAccentColor(for: site.mode, modeInfos: modeInfos)
                    )
                )
                .fixedSize(horizontal: true, vertical: false)
                .disabled(isImporting)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, verticalSizeClass == .compact ? 8 : 10)
        }
        .background(DuoTheme.surface)
    }

    private func closeSheet() {
        onDismiss()
        dismiss()
    }

    @MainActor
    private func refreshCookieReadiness() async {
        await sessionBox.waitForCookieSeedIfNeeded()
        let cookieStore = (sessionBox.webView?.configuration.websiteDataStore ?? sessionBox.dataStore).httpCookieStore
        let allCookies = await cookieStore.allCookies()
        let filtered = Self.filterCookies(allCookies, for: site)
        hasDetectedRequiredCookies = Self.hasRequiredCookies(filtered, for: site)
    }

    @MainActor
    private func completeLoginAndImport() async {
        guard !isImporting else { return }
        isImporting = true
        importError = ""
        defer { isImporting = false }

        await sessionBox.waitForCookieSeedIfNeeded()
        let cookieStore = (sessionBox.webView?.configuration.websiteDataStore ?? sessionBox.dataStore).httpCookieStore
        let allCookies = await cookieStore.allCookies()
        let filtered = Self.filterCookies(allCookies, for: site)

        guard !filtered.isEmpty else {
            hasDetectedRequiredCookies = false
            if !currentHost.isEmpty && !site.matchesPrimaryCookieDomain(currentHost) {
                importError = "尚未跳转回 \(site.primaryCookieDomain)（当前位于 \(currentHost)），请先完成授权验证并等待页面跳回主站后再点导入。"
            } else {
                importError = "尚未读取到 \(site.primaryCookieDomain) 的登录 Cookie，请先在网页中完成登录后再试。"
            }
            return
        }

        guard Self.hasRequiredCookies(filtered, for: site) else {
            hasDetectedRequiredCookies = false
            importError = missingRequiredCookiesHint(presentCookies: filtered)
            return
        }

        hasDetectedRequiredCookies = true

        do {
            let status = try await client.importAuth(mode: site.mode, cookies: filtered)
            if status.signedIn {
                await onCookiesCaptured?(filtered)
                onSuccess()
                closeSheet()
            } else {
                let requiredHint = site.requiredCookieNames.sorted().joined(separator: " / ")
                importError = "服务端未识别为已登录状态（需要 \(requiredHint)），请确认已在网页内完成登录并刷新页面后再点导入。"
            }
        } catch {
            importError = error.localizedDescription
        }
    }

    private func missingRequiredCookiesHint(presentCookies: [WebAuthCookie]) -> String {
        let presentNames = Set(
            presentCookies.compactMap { cookie in
                cookie.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : cookie.name
            }
        )
        if site.mode == .bili {
            let missing = site.requiredCookieNames.filter { !presentNames.contains($0) }.sorted()
            let missingText = missing.isEmpty ? "SESSDATA / bili_jct" : missing.joined(separator: "、")
            return "登录步骤尚未完成（缺少 \(missingText)，当前仅检测到访客 Cookie），请先完成扫码或账号登录并等待跳转后再导入。"
        }
        if site.mode == .fanqie && !currentHost.isEmpty && !site.matchesPrimaryCookieDomain(currentHost) {
            return "尚未完成第三方授权回跳（当前位于 \(currentHost)），请等待页面跳回 \(site.primaryCookieDomain) 后再点击导入。"
        }
        let requiredHint = site.requiredCookieNames.sorted().joined(separator: " / ")
        return "登录步骤尚未完成（尚未获取到 \(requiredHint)，当前仅检测到访客 Cookie），请先在网页中完成验证登录并进入主站后再导入。"
    }

    /// Selects non-expired `HTTPCookie` entries scoped strictly to `site.primaryCookieDomain`
    /// (`site.matchesPrimaryCookieDomain`), shared by cookie export and verification pre-seeding.
    public static func matchingExistingCookies(
        _ cookies: [HTTPCookie],
        for site: WebLoginSite,
        now: Date = Date()
    ) -> [HTTPCookie] {
        var result: [HTTPCookie] = []
        result.reserveCapacity(cookies.count)
        for cookie in cookies {
            guard !cookie.name.isEmpty else { continue }
            if let exp = cookie.expiresDate, exp < now { continue }
            guard site.matchesPrimaryCookieDomain(cookie.domain) else { continue }
            result.append(cookie)
        }
        return result
    }

    /// Filters WebKit cookies (including HttpOnly cookies) to non-expired cookies scoped strictly
    /// to `site.primaryCookieDomain` (`site.matchesPrimaryCookieDomain`), preventing cross-domain
    /// SSO cookies (such as `.douyin.com` during Fanqie SSO) from contaminating the export.
    public static func filterCookies(
        _ cookies: [HTTPCookie],
        for site: WebLoginSite,
        now: Date = Date()
    ) -> [WebAuthCookie] {
        matchingExistingCookies(cookies, for: site, now: now).map { cookie in
            WebAuthCookie(
                name: cookie.name,
                value: cookie.value,
                domain: cookie.domain,
                path: cookie.path
            )
        }
    }

    /// Returns `true` when `cookies` satisfy `site.requiredCookieNames` with non-empty values.
    /// Bilibili requires both `SESSDATA` and `bili_jct`; other sites require at least one session token.
    public static func hasRequiredCookies(_ cookies: [WebAuthCookie], for site: WebLoginSite) -> Bool {
        let nonEmptyNames = Set(
            cookies.compactMap { cookie -> String? in
                let trimmed = cookie.value.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : cookie.name
            }
        )
        guard !nonEmptyNames.isEmpty else { return false }
        guard !site.requiredCookieNames.isEmpty else { return true }
        if site.mode == .bili {
            return site.requiredCookieNames.isSubset(of: nonEmptyNames)
        }
        return !site.requiredCookieNames.isDisjoint(with: nonEmptyNames)
    }

    /// Strict HTTPS host-suffix navigation policy preventing off-site leaks or credentialed URLs.
    public static func allowsNavigation(url: URL, site: WebLoginSite) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              components.scheme?.lowercased() == "https",
              components.user == nil,
              components.password == nil,
              (components.port == nil || components.port == 443),
              let host = components.host?.lowercased(),
              !host.isEmpty else {
            return false
        }
        return DuoNetworkProxyHelper.hostMatches(host, suffixes: site.allowedHostSuffixes)
    }

    fileprivate static var offSiteErrorText: String { offSiteBlockedMessage }
}

// MARK: - Isolated WebLogin Session Box

@MainActor
private final class WebLoginSessionBox: ObservableObject {
    let dataStore: WKWebsiteDataStore = .nonPersistent()
    weak var webView: WKWebView?
    private var configuredProxyURL: String?
    private var hasSeededCookies = false
    private var cookieSeedGeneration: UInt64 = 0
    private var cookieSeedTask: Task<Void, Never>?

    func configureProxyIfNeeded(_ rawProxyURL: String) {
        let trimmed = rawProxyURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard configuredProxyURL != trimmed else { return }
        configuredProxyURL = trimmed
        if !trimmed.isEmpty, let proxyConfig = DuoNetworkProxyHelper.makeProxyConfiguration(from: trimmed) {
            dataStore.proxyConfigurations = [proxyConfig]
        } else {
            dataStore.proxyConfigurations = []
        }
    }

    func preseedExistingCookiesIfNeeded(for site: WebLoginSite) async {
        if hasSeededCookies { return }
        if let existingTask = cookieSeedTask {
            await existingTask.value
            return
        }
        cookieSeedGeneration &+= 1
        let gen = cookieSeedGeneration
        let targetStore = dataStore.httpCookieStore
        let task = Task { @MainActor [weak self] in
            let defaultCookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
            guard !Task.isCancelled else { return }
            let seedCookies = WebLoginSheet.matchingExistingCookies(defaultCookies, for: site)
            for cookie in seedCookies {
                guard !Task.isCancelled else { return }
                await targetStore.setCookie(cookie)
            }
            if !Task.isCancelled, let self, self.cookieSeedGeneration == gen {
                self.hasSeededCookies = true
            }
        }
        cookieSeedTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if cookieSeedGeneration == gen {
            cookieSeedTask = nil
        }
    }

    func waitForCookieSeedIfNeeded() async {
        if let task = cookieSeedTask {
            await task.value
        }
    }

    func cancelCookieSeed() {
        cookieSeedGeneration &+= 1
        cookieSeedTask?.cancel()
        cookieSeedTask = nil
    }
}

// MARK: - WKWebView UIViewRepresentable

private struct LoginWebViewRepresentable: UIViewRepresentable {
    let site: WebLoginSite
    let startURL: URL
    let preseedExistingCookies: Bool
    let proxyURL: String
    let sessionBox: WebLoginSessionBox
    let oledBlack: Bool
    let reloadTrigger: Int
    let backTrigger: Int
    @Binding var loadingProgress: Double
    @Binding var isLoading: Bool
    @Binding var canGoBack: Bool
    @Binding var currentHost: String
    @Binding var pageNotice: String
    let onPageDidFinish: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> WKWebView {
        sessionBox.configureProxyIfNeeded(proxyURL)

        let config = WKWebViewConfiguration()
        config.websiteDataStore = sessionBox.dataStore
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.defaultWebpagePreferences.preferredContentMode = .desktop
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = .all

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = WebLoginSheet.desktopUserAgent
        webView.allowsBackForwardNavigationGestures = true
        webView.isOpaque = false
        let bg = UIColor(DuoTheme.canvasBackground(oledBlack: oledBlack))
        webView.backgroundColor = bg
        webView.scrollView.backgroundColor = bg
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator

        sessionBox.webView = webView
        context.coordinator.attachObservers(to: webView)
        context.coordinator.startInitialLoadIfNeeded(on: webView)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.parent = self
        sessionBox.webView = webView
        let bg = UIColor(DuoTheme.canvasBackground(oledBlack: oledBlack))
        if webView.backgroundColor != bg {
            webView.backgroundColor = bg
            webView.scrollView.backgroundColor = bg
        }
        if context.coordinator.lastReloadTrigger != reloadTrigger {
            context.coordinator.lastReloadTrigger = reloadTrigger
            context.coordinator.handleReload(on: webView)
        }
        if context.coordinator.lastBackTrigger != backTrigger {
            context.coordinator.lastBackTrigger = backTrigger
            if webView.canGoBack {
                webView.goBack()
            }
        }
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.cancelInitialLoad()
        coordinator.detachObservers()
        coordinator.parent.sessionBox.cancelCookieSeed()
        coordinator.parent.sessionBox.webView = nil
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var parent: LoginWebViewRepresentable
        var lastReloadTrigger: Int
        var lastBackTrigger: Int

        private var initialLoadTask: Task<Void, Never>?
        private var hasStartedInitialLoad: Bool = false
        private var isInitialLoadReady: Bool = false
        private var progressObservation: NSKeyValueObservation?
        private var loadingObservation: NSKeyValueObservation?
        private var canGoBackObservation: NSKeyValueObservation?
        private var urlObservation: NSKeyValueObservation?

        init(parent: LoginWebViewRepresentable) {
            self.parent = parent
            self.lastReloadTrigger = parent.reloadTrigger
            self.lastBackTrigger = parent.backTrigger
        }

        deinit {
            initialLoadTask?.cancel()
            detachObservers()
        }

        @MainActor
        func startInitialLoadIfNeeded(on webView: WKWebView) {
            guard !hasStartedInitialLoad else { return }
            hasStartedInitialLoad = true
            let startURL = parent.startURL
            guard parent.preseedExistingCookies else {
                isInitialLoadReady = true
                webView.load(URLRequest(url: startURL))
                return
            }
            isInitialLoadReady = false
            let site = parent.site
            let sessionBox = parent.sessionBox
            initialLoadTask = Task { @MainActor [weak self, weak webView] in
                await sessionBox.preseedExistingCookiesIfNeeded(for: site)
                guard !Task.isCancelled, let self, let webView, sessionBox.webView === webView else {
                    return
                }
                self.initialLoadTask = nil
                self.isInitialLoadReady = true
                webView.load(URLRequest(url: startURL))
            }
        }

        @MainActor
        func handleReload(on webView: WKWebView) {
            guard isInitialLoadReady else { return }
            if webView.url == nil {
                webView.load(URLRequest(url: parent.startURL))
            } else {
                webView.reload()
            }
        }

        @MainActor
        func cancelInitialLoad() {
            initialLoadTask?.cancel()
            initialLoadTask = nil
        }

        func attachObservers(to webView: WKWebView) {
            progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] _, change in
                guard let progress = change.newValue else { return }
                Task { @MainActor [weak self] in
                    self?.parent.loadingProgress = progress
                }
            }
            loadingObservation = webView.observe(\.isLoading, options: [.new]) { [weak self] _, change in
                guard let loading = change.newValue else { return }
                Task { @MainActor [weak self] in
                    self?.parent.isLoading = loading
                }
            }
            canGoBackObservation = webView.observe(\.canGoBack, options: [.new]) { [weak self] _, change in
                guard let canBack = change.newValue else { return }
                Task { @MainActor [weak self] in
                    self?.parent.canGoBack = canBack
                }
            }
            urlObservation = webView.observe(\.url, options: [.new]) { [weak self] _, change in
                let host = (change.newValue ?? nil)?.host ?? ""
                Task { @MainActor [weak self] in
                    self?.parent.currentHost = host
                }
            }
        }

        func detachObservers() {
            progressObservation?.invalidate()
            loadingObservation?.invalidate()
            canGoBackObservation?.invalidate()
            urlObservation?.invalidate()
            progressObservation = nil
            loadingObservation = nil
            canGoBackObservation = nil
            urlObservation = nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            Task { @MainActor [weak self] in
                self?.parent.onPageDidFinish()
            }
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction
        ) async -> WKNavigationActionPolicy {
            guard let url = navigationAction.request.url else {
                return .cancel
            }
            let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
            if !isMainFrame {
                return .allow
            }
            if url.absoluteString.lowercased() == "about:blank" {
                return navigationAction.targetFrame == nil ? .cancel : .allow
            }
            if WebLoginSheet.allowsNavigation(url: url, site: parent.site) {
                parent.pageNotice = ""
                if navigationAction.targetFrame == nil {
                    webView.load(navigationAction.request)
                    return .cancel
                }
                return .allow
            } else {
                parent.pageNotice = WebLoginSheet.offSiteErrorText
                return .cancel
            }
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            guard let url = navigationAction.request.url else {
                return nil
            }
            let scheme = url.scheme?.lowercased() ?? ""
            if url.absoluteString.lowercased() == "about:blank" || (scheme != "http" && scheme != "https") {
                return nil
            }
            if WebLoginSheet.allowsNavigation(url: url, site: parent.site) {
                webView.load(navigationAction.request)
            } else {
                Task { @MainActor [weak self] in
                    self?.parent.pageNotice = WebLoginSheet.offSiteErrorText
                }
            }
            return nil
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
            if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 { return }
            Task { @MainActor [weak self] in
                self?.parent.pageNotice = "登录页加载失败：\(error.localizedDescription)"
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
            Task { @MainActor [weak self] in
                self?.parent.pageNotice = "页面加载出错：\(error.localizedDescription)"
            }
        }
    }
}

// MARK: - Manual Cookie / Token Import Sheet

/// Clean modal sheet allowing users to paste raw `k=v; k2=v2` cookies, JSON cookie arrays/objects,
/// Netscape `cookies.txt`, Chrome/Edge `Copy as cURL`, Live `{"platform":"huya"|"douyu","cookies":[...]}`,
/// or Renren tokens (`raw token` / `{"token":"..."}`).
public struct CookieImportSheet: View {
    private enum LiveCookieTarget: String, CaseIterable, Identifiable {
        case auto = "自动识别"
        case huya = "虎牙"
        case douyu = "斗鱼"

        var id: String { rawValue }
        var platformParam: String? {
            switch self {
            case .auto: return nil
            case .huya: return "huya"
            case .douyu: return "douyu"
            }
        }
        var defaultDomain: String? {
            switch self {
            case .auto: return nil
            case .huya: return ".huya.com"
            case .douyu: return ".douyu.com"
            }
        }
    }

    public enum DetectedInputFormat: Equatable, Sendable {
        case empty
        case renrenToken
        case jsonArray
        case jsonObject
        case netscape
        case curl
        case cookieHeader
        case rawText

        var displayLabel: String {
            switch self {
            case .empty: return ""
            case .renrenToken: return "人人视频 Token"
            case .jsonArray: return "JSON Cookie 数组"
            case .jsonObject: return "JSON 凭证对象"
            case .netscape: return "Netscape cookies.txt"
            case .curl: return "cURL 请求命令"
            case .cookieHeader: return "Cookie 字符串"
            case .rawText: return "原始凭证文本"
            }
        }
    }

    public let mode: CoreMode
    public let modeLabel: String
    public let client: any CoreClientProtocol
    public let modeInfos: [ModeInfo]
    public let oledBlack: Bool
    public let onCookiesImported: (([WebAuthCookie]) async -> Void)?
    public let onSuccess: () -> Void
    public let onDismiss: () -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var rawText: String = ""
    @State private var liveTarget: LiveCookieTarget = .auto
    @State private var parsedCookies: [WebAuthCookie] = []
    @State private var detectedFormat: DetectedInputFormat = .empty
    @State private var isSubmitting: Bool = false
    @State private var errorMessage: String = ""
    @FocusState private var isEditorFocused: Bool

    public init(
        mode: CoreMode,
        modeLabel: String = "",
        client: any CoreClientProtocol,
        modeInfos: [ModeInfo] = [],
        oledBlack: Bool = false,
        onCookiesImported: (([WebAuthCookie]) async -> Void)? = nil,
        onSuccess: @escaping () -> Void,
        onDismiss: @escaping () -> Void = {}
    ) {
        self.mode = mode
        self.modeLabel = modeLabel.isEmpty ? mode.fallbackLabel : modeLabel
        self.client = client
        self.modeInfos = modeInfos
        self.oledBlack = oledBlack
        self.onCookiesImported = onCookiesImported
        self.onSuccess = onSuccess
        self.onDismiss = onDismiss
    }

    private var accentColor: Color {
        DuoTheme.accentColor(for: mode, modeInfos: modeInfos)
    }

    private var canvasBackground: Color {
        DuoTheme.canvasBackground(oledBlack: oledBlack)
    }

    private var isRenren: Bool {
        mode == .renren
    }

    private var effectiveDefaultDomain: String? {
        if mode == .live {
            return liveTarget.defaultDomain
        }
        if let site = WebLoginSite.site(for: mode), !site.primaryCookieDomain.isEmpty {
            return "." + site.primaryCookieDomain
        }
        return nil
    }

    private var trimmedInput: String {
        rawText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSubmit: Bool {
        !isSubmitting && !trimmedInput.isEmpty
    }

    private var placeholderText: String {
        if isRenren {
            return "粘贴人人视频账号 Token，或 {\"token\": \"...\"} 格式的 JSON…"
        }
        if mode == .live {
            return "粘贴虎牙/斗鱼 Cookie（k=v;）、JSON 数组，或 {\"platform\": \"huya\", \"cookies\": [...]}…"
        }
        return "粘贴 k=v; Cookie、Cookie-Editor JSON、Netscape cookies.txt 或 Chrome「以 cURL 复制」内容…"
    }

    public var body: some View {
        NavigationStack {
            Form {
                if mode == .live {
                    Section("目标直播平台") {
                        Picker("平台", selection: $liveTarget) {
                            ForEach(LiveCookieTarget.allCases) { target in
                                Text(target.rawValue).tag(target)
                            }
                        }
                        .pickerStyle(.segmented)
                        Text("聚合直播支持虎牙（.huya.com / yyuid）或斗鱼（.douyu.com / acf_uid）的登录 Cookie，也支持粘贴含 platform 字段的 JSON。")
                            .font(.caption)
                            .foregroundStyle(DuoTheme.textSecondary)
                    }
                }

                Section {
                    ZStack(alignment: .topLeading) {
                        if rawText.isEmpty {
                            Text(placeholderText)
                                .font(.callout)
                                .foregroundStyle(DuoTheme.textTertiary)
                                .padding(.top, 8)
                                .padding(.leading, 4)
                                .allowsHitTesting(false)
                        }
                        TextEditor(text: $rawText)
                            .font(.system(.callout, design: .monospaced))
                            .frame(minHeight: 160)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)
                            .scrollContentBackground(.hidden)
                            .focused($isEditorFocused)
                    }

                    HStack {
                        Button {
                            if let pasted = UIPasteboard.general.string {
                                rawText = pasted
                                errorMessage = ""
                            }
                        } label: {
                            Label("从剪贴板粘贴", systemImage: "doc.on.clipboard")
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(accentColor)

                        Spacer()

                        if !rawText.isEmpty {
                            Button("清空", role: .destructive) {
                                rawText = ""
                                errorMessage = ""
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                } header: {
                    Text(isRenren ? "\(modeLabel) Token" : "\(modeLabel) Cookie")
                } footer: {
                    inputStatusFooter
                }

                if !errorMessage.isEmpty {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(DuoTheme.danger)
                    }
                }

                Section {
                    Button {
                        Task { await submitImport() }
                    } label: {
                        HStack {
                            Spacer()
                            if isSubmitting {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(DuoTheme.onAccentColor(for: mode, modeInfos: modeInfos))
                                Text("正在验证并导入…")
                            } else {
                                Label(isRenren ? "导入 Token 登录" : "导入登录态", systemImage: "key.fill")
                                    .fontWeight(.semibold)
                            }
                            Spacer()
                        }
                    }
                    .buttonStyle(
                        DuoSolidButtonStyle(
                            accent: accentColor,
                            onAccent: DuoTheme.onAccentColor(for: mode, modeInfos: modeInfos)
                        )
                    )
                    .disabled(!canSubmit)
                    .opacity(canSubmit ? 1.0 : 0.5)
                    .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                    .listRowBackground(Color.clear)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .scrollContentBackground(.hidden)
            .background(canvasBackground)
            .navigationTitle(isRenren ? "导入 \(modeLabel) Token" : "导入 \(modeLabel) Cookie")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        onDismiss()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSubmitting {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Button("导入") {
                            Task { await submitImport() }
                        }
                        .disabled(!canSubmit)
                    }
                }
            }
            .onChange(of: rawText) { _, _ in
                if !errorMessage.isEmpty {
                    errorMessage = ""
                }
                recomputeParsedInput()
            }
            .onChange(of: liveTarget) { _, _ in
                recomputeParsedInput()
            }
        }
        .tint(accentColor)
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private var inputStatusFooter: some View {
        if isRenren {
            if !trimmedInput.isEmpty {
                Text("已识别人人视频 Token 凭证，可直接提交验证。")
                    .foregroundStyle(DuoTheme.ok)
            } else {
                Text("支持直接粘贴纯文本 Token、JSON 字符串或 {\"token\": \"...\"}。")
            }
        } else if !parsedCookies.isEmpty {
            Text("已识别 \(detectedFormat.displayLabel)（共 \(parsedCookies.count) 项 Cookie）。")
                .foregroundStyle(DuoTheme.ok)
        } else if detectedFormat == .jsonObject {
            Text("已识别 JSON 凭证对象，将交由服务端校验导入。")
                .foregroundStyle(DuoTheme.ok)
        } else if !trimmedInput.isEmpty {
            Text("未解析到常见 Cookie 键值，仍可尝试提交，或改用 k=v; / JSON / cookies.txt / Copy as cURL。")
                .foregroundStyle(DuoTheme.warning)
        } else {
            Text("支持 JSON Cookie 数组/对象、k=v; 请求头、Netscape cookies.txt、Chrome「Copy as cURL」以及直播平台 JSON。")
        }
    }

    private func recomputeParsedInput() {
        let trimmed = trimmedInput
        if trimmed.isEmpty {
            detectedFormat = .empty
            parsedCookies = []
            return
        }
        if isRenren {
            detectedFormat = .renrenToken
            parsedCookies = []
            return
        }
        detectedFormat = Self.detectFormat(trimmed)
        parsedCookies = Self.parseCookies(trimmed, defaultDomain: effectiveDefaultDomain)
    }

    private struct LiveWrappedCookiePayload: Encodable {
        let platform: String
        let cookies: [WebAuthCookie]
    }

    /// Produces a canonical backend submission payload matching `parseCookies(_:defaultDomain:)` so
    /// every input format previewed green in `CookieImportSheet` submits consistently across modes.
    public static func canonicalPayload(
        raw trimmed: String,
        format: DetectedInputFormat,
        cookies: [WebAuthCookie],
        mode: CoreMode
    ) -> String {
        guard mode != .renren, !cookies.isEmpty else {
            return trimmed
        }

        func encodeCookiesJSON() -> String? {
            guard let encoded = try? JSONEncoder().encode(cookies) else { return nil }
            return String(data: encoded, encoding: .utf8)
        }

        switch format {
        case .netscape, .curl:
            let supportsNativeNetscapeAndCurl = (mode == .douyin || mode == .tiktok || mode == .fanqie)
            if !supportsNativeNetscapeAndCurl, let json = encodeCookiesJSON() {
                return json
            }
            return trimmed

        case .cookieHeader:
            return encodeCookiesJSON() ?? trimmed

        case .jsonObject:
            let obj = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any]
            let hasWrappedCookies = (obj?["cookies"] != nil || obj?["cookie"] != nil)
            let explicitPlatform = (obj?["platform"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)

            if mode == .live, let platform = explicitPlatform, !platform.isEmpty {
                let wrapped = LiveWrappedCookiePayload(platform: platform, cookies: cookies)
                if let encoded = try? JSONEncoder().encode(wrapped),
                   let json = String(data: encoded, encoding: .utf8) {
                    return json
                }
                return trimmed
            }

            if hasWrappedCookies {
                let hasBiliRefreshToken = mode == .bili
                    && ((obj?["refresh_token"] as? String)?
                        .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                let hasXimalayaDeviceID = mode == .ximalaya
                    && (((obj?["deviceId"] as? String)?
                        .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                        || ((obj?["device_id"] as? String)?
                            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false))
                if hasBiliRefreshToken || hasXimalayaDeviceID {
                    return trimmed
                }
                return encodeCookiesJSON() ?? trimmed
            }

            // Preserve flat session JSON objects for Bilibili (`sessdata`/`refresh_token`)
            // and Ximalaya (`uid`/`token`/`deviceId`) where Go parses session metadata directly.
            if mode == .bili || mode == .ximalaya {
                return trimmed
            }
            return encodeCookiesJSON() ?? trimmed

        case .jsonArray, .empty, .renrenToken, .rawText:
            return trimmed
        }
    }

    @MainActor
    private func submitImport() async {
        guard !isSubmitting else { return }
        isEditorFocused = false
        let trimmed = trimmedInput
        guard !trimmed.isEmpty else {
            errorMessage = isRenren ? "请先粘贴人人视频 Token。" : "请先粘贴 Cookie 内容。"
            return
        }

        let format = isRenren ? .renrenToken : Self.detectFormat(trimmed)
        let cookies = isRenren ? [] : Self.parseCookies(trimmed, defaultDomain: effectiveDefaultDomain)
        let payloadText = Self.canonicalPayload(
            raw: trimmed,
            format: format,
            cookies: cookies,
            mode: mode
        )

        isSubmitting = true
        errorMessage = ""
        defer { isSubmitting = false }

        do {
            let livePlatform = (mode == .live) ? liveTarget.platformParam : nil
            let status = try await client.importAuthPayload(
                mode: mode,
                text: payloadText,
                livePlatform: livePlatform
            )
            guard status.signedIn else {
                errorMessage = "导入失败：服务端未识别为已登录状态，请检查 Cookie/Token 是否有效"
                return
            }
            if !cookies.isEmpty {
                await onCookiesImported?(cookies)
            }
            onSuccess()
            onDismiss()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Multi-Format Cookie Parsing

    public static func detectFormat(_ raw: String) -> DetectedInputFormat {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }
        if trimmed.hasPrefix("[") { return .jsonArray }
        if trimmed.hasPrefix("{") { return .jsonObject }
        if looksLikeCurl(trimmed) { return .curl }
        if looksLikeNetscape(trimmed) { return .netscape }
        if trimmed.contains("=") { return .cookieHeader }
        return .rawText
    }

    /// Parses Cookie-Editor JSON arrays, wrapped JSON objects (including Live
    /// `{"platform":"huya"|"douyu","cookies":[...]}` and flat JSON cookie maps),
    /// Netscape `cookies.txt`, Chrome/Edge `Copy as cURL`, or raw `Cookie: k=v; k2=v2` headers.
    public static func parseCookies(_ raw: String, defaultDomain: String? = nil) -> [WebAuthCookie] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        // 1. JSON array or object (Cookie-Editor, Live {"platform":..., "cookies":[...]}, flat map)
        if trimmed.hasPrefix("[") || trimmed.hasPrefix("{") {
            let parsed = parseJSONCookies(trimmed, defaultDomain: defaultDomain)
            if !parsed.isEmpty {
                return parsed
            }
        }

        // 2. Chrome/Edge DevTools "Copy as cURL"
        if looksLikeCurl(trimmed) {
            if let header = extractCurlCookieHeader(trimmed) {
                return parseCookieHeader(header, defaultDomain: defaultDomain)
            }
            return []
        }

        // 3. Netscape cookies.txt
        if looksLikeNetscape(trimmed) {
            return parseNetscapeCookies(trimmed, defaultDomain: defaultDomain)
        }

        // 4. Plain "Cookie: k=v; k2=v2" header
        return parseCookieHeader(trimmed, defaultDomain: defaultDomain)
    }

    private static func parseJSONCookies(_ trimmed: String, defaultDomain: String?) -> [WebAuthCookie] {
        guard let data = trimmed.data(using: .utf8) else { return [] }

        if trimmed.hasPrefix("["),
           let decoded = try? JSONDecoder().decode([WebAuthCookie].self, from: data) {
            return normalizeParsedCookies(decoded, defaultDomain: defaultDomain)
        }

        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }

        var inferredDomain = defaultDomain
        if let platform = (obj["platform"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            switch platform {
            case "huya", "hy", "虎牙":
                inferredDomain = ".huya.com"
            case "douyu", "dy", "斗鱼":
                inferredDomain = ".douyu.com"
            default:
                break
            }
        }

        if let cookiesVal = obj["cookies"] {
            if let cookiesStr = cookiesVal as? String {
                return parseCookieHeader(cookiesStr, defaultDomain: inferredDomain)
            }
            if JSONSerialization.isValidJSONObject(cookiesVal),
               let arrData = try? JSONSerialization.data(withJSONObject: cookiesVal),
               let decoded = try? JSONDecoder().decode([WebAuthCookie].self, from: arrData) {
                return normalizeParsedCookies(decoded, defaultDomain: inferredDomain)
            }
        }

        if let cookieStr = obj["cookie"] as? String, !cookieStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return parseCookieHeader(cookieStr, defaultDomain: inferredDomain)
        }

        // Flat map e.g. {"SESSDATA": "...", "bili_jct": "..."} (exclude non-cookie metadata keys)
        let metadataKeys: Set<String> = ["platform", "token", "refresh_token", "cookies", "cookie"]
        var flatCookies: [WebAuthCookie] = []
        for (key, value) in obj {
            guard !metadataKeys.contains(key.lowercased()),
                  let strVal = value as? String else { continue }
            let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
            let v = strVal.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !k.isEmpty, !v.isEmpty else { continue }
            flatCookies.append(WebAuthCookie(name: k, value: v, domain: inferredDomain, path: "/"))
        }
        return flatCookies
    }

    private static func normalizeParsedCookies(_ items: [WebAuthCookie], defaultDomain: String?) -> [WebAuthCookie] {
        items.compactMap { item in
            let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let value = item.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !value.isEmpty else { return nil }
            let domain = (item.domain?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                ? item.domain
                : defaultDomain
            let path = (item.path?.isEmpty == false) ? item.path : "/"
            return WebAuthCookie(name: name, value: value, domain: domain, path: path)
        }
    }

    private static func looksLikeCurl(_ text: String) -> Bool {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.hasPrefix("curl ") || lower.hasPrefix("curl.exe ")
    }

    private static func extractCurlCookieHeader(_ text: String) -> String? {
        let flat = text
            .replacingOccurrences(of: "\\\r\n", with: " ")
            .replacingOccurrences(of: "\\\n", with: " ")
            .replacingOccurrences(of: "^\r\n", with: " ")
            .replacingOccurrences(of: "^\n", with: " ")

        let patterns = [
            #"(?i)(?:-b|--cookie)\s+'([^']+)'"#,
            #"(?i)(?:-b|--cookie)\s+"([^"]+)""#,
            #"(?i)(?:-H|--header)\s+'cookie:\s*([^']+)'"#,
            #"(?i)(?:-H|--header)\s+"cookie:\s*([^"]+)""#,
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(in: flat, range: NSRange(flat.startIndex..., in: flat)),
               match.numberOfRanges > 1,
               let range = Range(match.range(at: 1), in: flat) {
                let extracted = String(flat[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !extracted.isEmpty {
                    return extracted
                }
            }
        }

        // Fallback for escaped cmd/PowerShell headers containing "cookie:"
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if let range = line.range(of: "cookie:", options: .caseInsensitive) {
                var value = String(line[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\\\"'^ "))
                if !value.isEmpty {
                    return value
                }
            }
        }
        return nil
    }

    private static func looksLikeNetscape(_ text: String) -> Bool {
        if text.contains("# Netscape HTTP Cookie File") || text.contains("# HTTP Cookie File") {
            return true
        }
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            if line.hasPrefix("#") && !line.hasPrefix("#HttpOnly_") { continue }
            return line.filter({ $0 == "\t" }).count >= 6
        }
        return false
    }

    private static func parseNetscapeCookies(_ text: String, defaultDomain: String?) -> [WebAuthCookie] {
        let nowEpoch = Int64(Date().timeIntervalSince1970)
        var result: [WebAuthCookie] = []
        for rawLine in text.components(separatedBy: .newlines) {
            var line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            if line.hasPrefix("#HttpOnly_") {
                line = String(line.dropFirst("#HttpOnly_".count))
            } else if line.hasPrefix("#") {
                continue
            }
            let parts = line.components(separatedBy: "\t")
            guard parts.count >= 7 else { continue }
            if let exp = Int64(parts[4].trimmingCharacters(in: .whitespacesAndNewlines)),
               exp > 0 && exp < nowEpoch {
                continue
            }
            let domain = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let path = parts[2].trimmingCharacters(in: .whitespacesAndNewlines)
            let name = parts[5].trimmingCharacters(in: .whitespacesAndNewlines)
            let value = parts[6].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !value.isEmpty else { continue }
            result.append(
                WebAuthCookie(
                    name: name,
                    value: value,
                    domain: domain.isEmpty ? defaultDomain : domain,
                    path: path.isEmpty ? "/" : path
                )
            )
        }
        return result
    }

    private static func parseCookieHeader(_ raw: String, defaultDomain: String?) -> [WebAuthCookie] {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = trimmed.range(of: "cookie:", options: [.caseInsensitive, .anchored]) {
            trimmed = String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        trimmed = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))

        let separators = CharacterSet(charactersIn: ";\r\n")
        var result: [WebAuthCookie] = []
        for token in trimmed.components(separatedBy: separators) {
            let entry = token.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !entry.isEmpty, let eqIdx = entry.firstIndex(of: "=") else { continue }
            let name = String(entry[..<eqIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            let value = String(entry[entry.index(after: eqIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !value.isEmpty, !name.contains(" "), !name.contains("\t") else { continue }
            result.append(WebAuthCookie(name: name, value: value, domain: defaultDomain, path: "/"))
        }
        return result
    }
}
