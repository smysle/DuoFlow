import SwiftUI
import UIKit
import WebKit

// MARK: - Settings View

/// Adaptive DuoFlow settings view for iPhone Duo:
/// - Unfolded Duo (`metrics.supportsSideBySide`): left category sidebar (34%, non-crease-crushed) + detail pane
/// - Folded / compact / portrait: top horizontal scrollable category pills + detail pane
///
/// Anchors the active detail pane (including `CompanionPairView` and active `Form`) permanently at
/// Slot 0 of a custom `Layout` so folding or unfolding never tears down pairing state, Bonjour scans,
/// or in-progress edits.
public struct SettingsView: View {
    private enum SettingsCategory: String, CaseIterable, Identifiable {
        case general = "general"
        case danmaku = "danmaku"
        case platforms = "platforms"
        case plugins = "plugins"
        case accounts = "accounts"
        case companion = "companion"
        case diagnostics = "diagnostics"

        var id: String { rawValue }

        var shortTitle: String {
            switch self {
            case .general: return "播放与常规"
            case .danmaku: return "弹幕与字幕"
            case .platforms: return "平台管理"
            case .plugins: return "插件管理"
            case .accounts: return "平台账号"
            case .companion: return "客厅伴侣"
            case .diagnostics: return "诊断与关于"
            }
        }

        var symbolName: String {
            switch self {
            case .general: return "play.circle.fill"
            case .danmaku: return "captions.bubble.fill"
            case .platforms: return "square.grid.2x2.fill"
            case .plugins: return "puzzlepiece.extension.fill"
            case .accounts: return "person.crop.circle.badge.checkmark"
            case .companion: return "desktopcomputer"
            case .diagnostics: return "rectangle.split.2x1.fill"
            }
        }
    }

    private enum PosturePreviewOption: String, CaseIterable, Identifiable {
        case auto = "Auto"
        case folded = "外屏"
        case unfolded = "展开"
        case tabletop = "悬停"

        var id: String { rawValue }

        var overrideValue: DuoPosture? {
            switch self {
            case .auto: return nil
            case .folded: return .folded
            case .unfolded: return .unfolded
            case .tabletop: return .tabletop
            }
        }

        static func from(_ override: DuoPosture?) -> PosturePreviewOption {
            switch override {
            case nil: return .auto
            case .folded: return .folded
            case .unfolded: return .unfolded
            case .tabletop: return .tabletop
            }
        }
    }

    private static let qualityChoices: [(value: String, label: String)] = [
        ("", "自动（智能）"),
        ("4K", "4K"),
        ("2K", "2K"),
        ("1080P", "1080P"),
        ("720P", "720P"),
        ("540P", "540P"),
    ]

    private static let tiktokRegions: [(code: String, label: String)] = [
        ("US", "US · 美国"),
        ("JP", "JP · 日本"),
        ("GB", "GB · 英国"),
        ("SG", "SG · 新加坡"),
        ("KR", "KR · 韩国"),
        ("TW", "TW · 中国台湾"),
        ("HK", "HK · 中国香港"),
        ("DE", "DE · 德国"),
    ]

    public let client: any CoreClientProtocol
    @ObservedObject public var postureStore: DuoPostureStore
    public let modeInfos: [ModeInfo]
    public let currentMode: CoreMode
    @Binding public var settings: CoreSettings
    public let authStatus: AuthStatus
    public let companionStatus: CompanionStatus
    public let crashReport: CoreCrashReport?
    public let coreVersion: String
    public let isActive: Bool
    public let preferredOrientation: DuoOrientationPreference
    public let onSettingsSaved: (CoreSettings) -> Void
    public let onAuthChanged: () -> Void
    public let onCompanionChanged: () -> Void
    public let onOpenWebLogin: (CoreMode) -> Void
    public let onOpenQRLogin: (CoreMode) -> Void
    public let onDismissCrashReport: () -> Void
    public let onClearModeCookies: ((CoreMode) async -> Void)?
    public let onCookiesImported: ((CoreMode, [WebAuthCookie]) async -> Void)?
    public let onModesChanged: (() -> Void)?
    private let onBackupImported: (CoreMode) -> Void
    private let feedCache: FeedCacheStore?
    public let onPreferredOrientationChange: ((DuoOrientationPreference) -> Void)?
    public let onToast: ((String) -> Void)?

    @State private var selectedCategory: SettingsCategory = .general
    @State private var proxyDraft: String = ""
    @State private var isSavingProxy: Bool = false
    @State private var blockKeywordDraft: String = ""
    @State private var loggingOutMode: CoreMode?
    @State private var cookieImportTarget: CoreMode?
    @State private var showCrashLogSheet: Bool = false
    @State private var saveError: String = ""
    @State private var preEditSettings: CoreSettings?
    @State private var sliderDraft: CoreSettings?
    @State private var sliderDebounceTask: Task<Void, Never>?
    @State private var hasDirtySliderEdit: Bool = false
    @State private var pendingRollback: CoreSettings?
    @State private var saveTask: Task<Void, Never>?
    @State private var saveGeneration: Int = 0

    // About / Core version state
    @State private var fetchedCoreVersion: String = ""

    // Plugin Manager state
    @State private var installedPlugins: [PluginInfo] = []
    @State private var isLoadingPlugins: Bool = false
    @State private var pluginsLoadedOnce: Bool = false
    @State private var pluginsError: String = ""
    @State private var verifyingPlugin: (id: String, probeNetwork: Bool)?
    @State private var deletingPluginId: String?
    @State private var pendingDeletePlugin: PluginInfo?
    @State private var verifyReports: [String: PluginVerifyReport] = [:]
    @State private var showInstallPluginSheet: Bool = false

    public init(
        client: any CoreClientProtocol,
        postureStore: DuoPostureStore,
        modeInfos: [ModeInfo],
        currentMode: CoreMode = .douyin,
        settings: Binding<CoreSettings>,
        authStatus: AuthStatus,
        companionStatus: CompanionStatus,
        crashReport: CoreCrashReport?,
        coreVersion: String = "",
        isActive: Bool = true,
        preferredOrientation: DuoOrientationPreference = .automatic,
        onSettingsSaved: @escaping (CoreSettings) -> Void,
        onAuthChanged: @escaping () -> Void,
        onCompanionChanged: @escaping () -> Void,
        onOpenWebLogin: @escaping (CoreMode) -> Void,
        onOpenQRLogin: @escaping (CoreMode) -> Void,
        onDismissCrashReport: @escaping () -> Void,
        onClearModeCookies: ((CoreMode) async -> Void)? = nil,
        onCookiesImported: ((CoreMode, [WebAuthCookie]) async -> Void)? = nil,
        onModesChanged: (() -> Void)? = nil,
        onBackupImported: @escaping (CoreMode) -> Void = { _ in },
        feedCache: FeedCacheStore? = nil,
        onPreferredOrientationChange: ((DuoOrientationPreference) -> Void)? = nil,
        onToast: ((String) -> Void)? = nil
    ) {
        self.client = client
        self._postureStore = ObservedObject(wrappedValue: postureStore)
        self.modeInfos = modeInfos
        self.currentMode = currentMode
        self._settings = settings
        self.authStatus = authStatus
        self.companionStatus = companionStatus
        self.crashReport = crashReport
        self.coreVersion = coreVersion
        self.isActive = isActive
        self.preferredOrientation = preferredOrientation
        self.onSettingsSaved = onSettingsSaved
        self.onAuthChanged = onAuthChanged
        self.onCompanionChanged = onCompanionChanged
        self.onOpenWebLogin = onOpenWebLogin
        self.onOpenQRLogin = onOpenQRLogin
        self.onDismissCrashReport = onDismissCrashReport
        self.onClearModeCookies = onClearModeCookies
        self.onCookiesImported = onCookiesImported
        self.onModesChanged = onModesChanged
        self.onBackupImported = onBackupImported
        self.feedCache = feedCache
        self.onPreferredOrientationChange = onPreferredOrientationChange
        self.onToast = onToast
    }

    private var metrics: DuoLayoutMetrics {
        postureStore.effectiveMetrics
    }

    private var activeAccent: Color {
        DuoTheme.accentColor(for: currentMode, modeInfos: modeInfos)
    }

    private var activeOnAccent: Color {
        DuoTheme.onAccentColor(for: currentMode, modeInfos: modeInfos)
    }

    private var displayedSettings: CoreSettings {
        sliderDraft ?? settings
    }

    private var allModes: [CoreMode] {
        ModeGroup.allModes(modeInfos: modeInfos)
    }

    private var hiddenSet: Set<CoreMode> {
        Set(settings.hiddenModes)
    }

    private var visibleModes: [CoreMode] {
        let filtered = allModes.filter { !hiddenSet.contains($0) }
        return filtered.isEmpty ? allModes : filtered
    }

    private var showShortVideoSkipLive: Bool {
        !ModeGroup.shortVideo.visibleModes(hidden: hiddenSet, modeInfos: modeInfos).isEmpty
    }

    private var showDouyinPicks: Bool {
        !hiddenSet.contains(.douyin)
    }

    private var showTikTokRegion: Bool {
        !hiddenSet.contains(.tiktok)
    }

    private var showFoldableDiagnostics: Bool {
        postureStore.metrics.isFoldableHardware || postureStore.simulatedPostureOverride != nil
    }

    private var standardDeviceLabel: String {
        UIDevice.current.userInterfaceIdiom == .pad ? "标准 iPad" : "标准 iPhone"
    }

    private func categorySymbolName(_ category: SettingsCategory) -> String {
        if category == .diagnostics && !showFoldableDiagnostics {
            return UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        }
        return category.symbolName
    }

    private var canvasBackground: Color {
        DuoTheme.canvasBackground(oledBlack: settings.oledBlack)
    }

    private var resolvedAppVersion: String {
        let shortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let buildNumber = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        if !shortVersion.isEmpty && !buildNumber.isEmpty && shortVersion != buildNumber {
            return "\(shortVersion) (\(buildNumber))"
        }
        if !shortVersion.isEmpty { return shortVersion }
        if !buildNumber.isEmpty { return buildNumber }
        return "dev"
    }

    private var resolvedCoreVersion: String {
        let explicit = coreVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        if !explicit.isEmpty { return explicit }
        let fetched = fetchedCoreVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        return fetched.isEmpty ? "—" : fetched
    }

    public var body: some View {
        adaptiveContent
            .background(canvasBackground.ignoresSafeArea())
            .tint(activeAccent)
            .environment(\.colorScheme, .dark)
            .onAppear {
                proxyDraft = settings.proxyUrl
                if crashReport != nil {
                    selectedCategory = .diagnostics
                }
            }
            .task {
                if coreVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   fetchedCoreVersion.isEmpty,
                   let health = try? await client.health(),
                   !health.version.isEmpty {
                    fetchedCoreVersion = health.version
                }
                if !pluginsLoadedOnce {
                    await loadPlugins()
                }
            }
            .onChange(of: settings.proxyUrl) { _, newValue in
                if proxyDraft != newValue && !isSavingProxy {
                    proxyDraft = newValue
                }
            }
            .onChange(of: selectedCategory) { _, nextCategory in
                flushPendingSliderEditIfNeeded()
                if nextCategory == .plugins && !pluginsLoadedOnce {
                    Task { await loadPlugins() }
                }
            }
            .onChange(of: isActive) { _, nextActive in
                if !nextActive {
                    flushPendingSliderEditIfNeeded()
                }
            }
            .onDisappear {
                flushPendingSliderEditIfNeeded()
            }
            .sheet(item: $cookieImportTarget) { mode in
                CookieImportSheet(
                    mode: mode,
                    modeLabel: label(for: mode),
                    client: client,
                    modeInfos: modeInfos,
                    oledBlack: settings.oledBlack,
                    onCookiesImported: onCookiesImported.map { callback in
                        { cookies in
                            await callback(mode, cookies)
                        }
                    },
                    onSuccess: {
                        onAuthChanged()
                        let suffix = mode == .renren ? "Token 已导入" : "登录态已导入"
                        onToast?("\(label(for: mode)) \(suffix)")
                    }
                )
            }
            .sheet(isPresented: $showInstallPluginSheet) {
                InstallPluginSheet(
                    client: client,
                    accent: activeAccent,
                    onAccent: activeOnAccent,
                    oledBlack: settings.oledBlack,
                    onInstalled: { installed in
                        Task {
                            await loadPlugins()
                            onModesChanged?()
                            onToast?("已安装插件「\(installed.label)」")
                        }
                    }
                )
            }
            .sheet(isPresented: $showCrashLogSheet) {
                if let report = crashReport {
                    CrashReportDetailSheet(
                        report: report,
                        accent: activeAccent,
                        oledBlack: settings.oledBlack,
                        onDismissReport: {
                            showCrashLogSheet = false
                            onDismissCrashReport()
                        }
                    )
                }
            }
            .alert(
                "确认卸载插件？",
                isPresented: Binding(
                    get: { pendingDeletePlugin != nil },
                    set: { if !$0 { pendingDeletePlugin = nil } }
                ),
                presenting: pendingDeletePlugin
            ) { plugin in
                Button("取消", role: .cancel) {
                    pendingDeletePlugin = nil
                }
                Button("卸载", role: .destructive) {
                    pendingDeletePlugin = nil
                    Task { await deletePlugin(plugin) }
                }
            } message: { plugin in
                Text("卸载「\(plugin.label)」(\(plugin.id)) 后该平台将从导航中移除，可随时重新安装。")
            }
    }

    // MARK: - Identity-Preserving Adaptive Layout

    private var adaptiveContent: some View {
        DuoAdaptiveSidebarLayout(
            isSideBySide: metrics.supportsSideBySide,
            sidebarRatio: 0.34,
            minSidebarWidth: 190,
            maxSidebarWidth: 310,
            maxTopBarHeightRatio: 0.25
        ) {
            categorySidebar
        } topBar: {
            foldedCategoryStrip
        } detail: {
            detailPane
                .background(canvasBackground)
        }
    }

    @ViewBuilder
    private var detailPane: some View {
        if selectedCategory == .companion {
            CompanionPairView(
                client: client,
                status: companionStatus,
                onCompanionChanged: onCompanionChanged,
                accent: activeAccent,
                onAccent: activeOnAccent,
                oledBlack: settings.oledBlack,
                isActive: isActive && selectedCategory == .companion,
                onToast: onToast
            )
        } else {
            Form {
                if !saveError.isEmpty {
                    errorBannerSection
                }
                switch selectedCategory {
                case .general:
                    generalPlaybackSection
                    Section("跨端备份") {
                        ForEach(FollowBackup.allCases, id: \.self) { backup in
                            FollowBackupRow(
                                backup: backup, client: client, accent: activeAccent,
                                onImported: onBackupImported, onToast: onToast
                            )
                        }
                    }
                case .danmaku:
                    danmakuSubtitleSections
                case .platforms:
                    platformManagementSections
                case .plugins:
                    pluginManagerSections
                case .accounts:
                    platformAccountsSection
                case .diagnostics:
                    diagnosticsSection
                    aboutSection
                case .companion:
                    EmptyView()
                }
            }
            .formStyle(.grouped)
            .scrollDismissesKeyboard(.interactively)
            .scrollContentBackground(.hidden)
            .background(canvasBackground)
        }
    }

    private var categorySidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                Text("设置")
                    .font(.title2.bold())
                    .foregroundStyle(DuoTheme.textPrimary)
                    .padding(.horizontal, 12)
                    .padding(.top, 14)
                    .padding(.bottom, 8)

                ForEach(SettingsCategory.allCases) { category in
                    sidebarButton(for: category)
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 20)
        }
        .scrollDismissesKeyboard(.interactively)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var foldedCategoryStrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(SettingsCategory.allCases) { category in
                        let active = selectedCategory == category
                        Button {
                            selectedCategory = category
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: categorySymbolName(category))
                                    .foregroundStyle(active ? activeAccent : DuoTheme.textSecondary)
                                Text(category.shortTitle)
                                if category == .diagnostics && crashReport != nil {
                                    Circle()
                                        .fill(DuoTheme.warning)
                                        .frame(width: 6, height: 6)
                                } else if category == .companion && companionStatus.paired {
                                    Circle()
                                        .fill(companionStatus.online ? DuoTheme.ok : DuoTheme.warning)
                                        .frame(width: 6, height: 6)
                                }
                            }
                        }
                        .buttonStyle(DuoPillButtonStyle(active: active, accent: activeAccent, compact: true))
                        .id(category)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
            }
            .onAppear {
                proxy.scrollTo(selectedCategory, anchor: .center)
            }
            .onChange(of: selectedCategory) { _, next in
                withAnimation(.easeInOut(duration: 0.2)) {
                    proxy.scrollTo(next, anchor: .center)
                }
            }
        }
    }

    private func sidebarButton(for category: SettingsCategory) -> some View {
        let active = selectedCategory == category
        return Button {
            selectedCategory = category
        } label: {
            HStack(spacing: 10) {
                Image(systemName: categorySymbolName(category))
                    .font(.callout)
                    .foregroundStyle(active ? activeAccent : DuoTheme.textSecondary)
                    .frame(width: 26, height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(active ? activeAccent.opacity(0.22) : DuoTheme.surfaceElevated)
                    )

                Text(category.shortTitle)
                    .font(.subheadline.weight(active ? .semibold : .medium))
                    .foregroundStyle(DuoTheme.textPrimary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                sidebarBadge(for: category, active: active)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(active ? activeAccent.opacity(0.24) : Color.clear)
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .stroke(active ? activeAccent.opacity(0.65) : Color.clear, lineWidth: 1)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func sidebarBadge(for category: SettingsCategory, active: Bool) -> some View {
        switch category {
        case .diagnostics:
            if crashReport != nil {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(DuoTheme.warning)
                    .fixedSize()
            } else if showFoldableDiagnostics {
                Text(postureLabel(metrics.posture))
                    .font(.caption2)
                    .foregroundStyle(active ? DuoTheme.textPrimary : DuoTheme.textTertiary)
                    .fixedSize()
            }
        case .plugins:
            if !installedPlugins.isEmpty {
                Text("\(installedPlugins.count)")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(active ? DuoTheme.textPrimary : DuoTheme.textTertiary)
            }
        case .accounts:
            let signedInCount = accountModes.filter { isSignedIn($0) }.count
            if signedInCount > 0 {
                Text("\(signedInCount)")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(DuoTheme.ok)
            }
        case .companion:
            Circle()
                .fill(companionStatus.online ? DuoTheme.ok : (companionStatus.paired ? DuoTheme.warning : DuoTheme.textTertiary))
                .frame(width: 8, height: 8)
        default:
            EmptyView()
        }
    }

    private var errorBannerSection: some View {
        Section {
            DuoInlineErrorBanner(message: saveError) {
                saveError = ""
            }
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
        }
    }

    // MARK: - Section 1: General & Playback

    private var generalPlaybackSection: some View {
        Section("播放与常规") {
            Picker(
                "默认启动平台",
                selection: Binding(
                    get: {
                        visibleModes.contains(settings.defaultMode)
                            ? settings.defaultMode
                            : (visibleModes.first ?? settings.defaultMode)
                    },
                    set: { newMode in
                        mutateSettings { $0.defaultMode = newMode }
                    }
                )
            ) {
                ForEach(visibleModes, id: \.self) { mode in
                    Text(label(for: mode)).tag(mode)
                }
            }

            if let feedCache {
                LaunchChannelPicker(
                    client: client, cache: feedCache, modes: visibleModes,
                    currentMode: currentMode, label: label(for:), accent: activeAccent
                )
            }

            if showShortVideoSkipLive {
                Toggle(
                    "短视频双击中间点赞",
                    isOn: Binding(
                        get: { settings.doubleTapLike },
                        set: { value in mutateSettings { $0.doubleTapLike = value } }
                    )
                )
                Picker(
                    "短视频偏好清晰度",
                    selection: Binding(
                        get: { normalizedPreferredQuality(settings.preferredQuality) },
                        set: { quality in
                            mutateSettings { $0.preferredQuality = quality }
                        }
                    )
                ) {
                    ForEach(qualityPickerOptions, id: \.value) { item in
                        Text(item.label).tag(item.value)
                    }
                }
            }

            Toggle(
                "自动连播下一集",
                isOn: Binding(
                    get: { settings.autoNext },
                    set: { value in mutateSettings { $0.autoNext = value } }
                )
            )

            Toggle(
                "跳过片头片尾",
                isOn: Binding(
                    get: { settings.skipIntroOutro },
                    set: { value in mutateSettings { $0.skipIntroOutro = value } }
                )
            )

            Toggle(
                "音量均衡",
                isOn: Binding(
                    get: { settings.loudnessNorm },
                    set: { value in mutateSettings { $0.loudnessNorm = value } }
                )
            )

            Picker(
                "默认播放倍速",
                selection: Binding(
                    get: { DuoPlaybackLimits.normalizeDefaultSpeed(settings.defaultSpeed) },
                    set: { speed in
                        let normalized = DuoPlaybackLimits.normalizeDefaultSpeed(speed)
                        mutateSettings { $0.defaultSpeed = normalized }
                    }
                )
            ) {
                ForEach(DuoPlaybackLimits.playbackSpeeds, id: \.self) { speed in
                    Text(DuoPlaybackLimits.formatSpeed(speed)).tag(speed)
                }
            }

            if showShortVideoSkipLive {
                Toggle(
                    "刷短视频时跳过直播",
                    isOn: Binding(
                        get: { settings.skipLive },
                        set: { value in mutateSettings { $0.skipLive = value } }
                    )
                )
            }

            if showDouyinPicks {
                Toggle(
                    "抖音「精选」栏目",
                    isOn: Binding(
                        get: { !settings.hideDouyinPicks },
                        set: { visible in mutateSettings { $0.hideDouyinPicks = !visible } }
                    )
                )
            }

            Picker(
                "短视频画面缩放",
                selection: Binding(
                    get: { settings.shortVideoScale },
                    set: { scale in mutateSettings { $0.shortVideoScale = scale } }
                )
            ) {
                ForEach(VideoScaleMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }

            if UIDevice.current.userInterfaceIdiom != .pad {
                VStack(alignment: .leading, spacing: 4) {
                    Picker(
                        "屏幕方向",
                        selection: Binding(
                            get: { preferredOrientation },
                            set: { preference in
                                onPreferredOrientationChange?(preference)
                            }
                        )
                    ) {
                        ForEach(DuoOrientationPreference.allCases) { preference in
                            Text(preference.label).tag(preference)
                        }
                    }
                    if postureStore.metrics.isFoldableHardware {
                        Text("仅在外屏折叠时生效；内屏展开与悬停形态自动跟随姿态。")
                            .font(.caption2)
                            .foregroundStyle(DuoTheme.textSecondary)
                    }
                }
                .padding(.vertical, postureStore.metrics.isFoldableHardware ? 2 : 0)
            }

            Toggle(
                "OLED 纯黑背景",
                isOn: Binding(
                    get: { settings.oledBlack },
                    set: { value in mutateSettings { $0.oledBlack = value } }
                )
            )

            if showTikTokRegion {
                Picker(
                    "TikTok 地区",
                    selection: Binding(
                        get: { normalizedTikTokRegion(settings.tiktokRegion) },
                        set: { region in mutateSettings { $0.tiktokRegion = region } }
                    )
                ) {
                    ForEach(tiktokRegionOptions, id: \.code) { region in
                        Text(region.label).tag(region.code)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("自定义代理（海外平台与插件）")
                    .font(.subheadline)
                    .foregroundStyle(DuoTheme.textPrimary)

                HStack(spacing: 8) {
                    TextField("http://127.0.0.1:7890（留空跟随系统）", text: $proxyDraft)
                        .font(.system(.footnote, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .keyboardType(.URL)
                        .submitLabel(.done)
                        .onSubmit {
                            saveProxyURL()
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DuoTheme.surfaceElevated))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(DuoTheme.stroke, lineWidth: 1))

                    Button {
                        saveProxyURL()
                    } label: {
                        if isSavingProxy {
                            ProgressView().controlSize(.small).tint(DuoTheme.textPrimary)
                        } else {
                            Text("保存")
                        }
                    }
                    .buttonStyle(DuoPillButtonStyle(active: true, accent: activeAccent))
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(isSavingProxy)
                }

                if !settings.proxyUrl.isEmpty {
                    HStack {
                        Text("当前代理：\(settings.proxyUrl)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(DuoTheme.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button("清除代理", role: .destructive) {
                            proxyDraft = ""
                            saveProxyURL()
                        }
                        .font(.caption)
                        .buttonStyle(.borderless)
                        .fixedSize(horizontal: true, vertical: false)
                        .disabled(isSavingProxy)
                    }
                }
            }
            .padding(.vertical, 4)

            VStack(alignment: .leading, spacing: 4) {
                Toggle(
                    "影视（MyTV）源走代理",
                    isOn: Binding(
                        get: { settings.tvboxUseProxy },
                        set: { value in mutateSettings { $0.tvboxUseProxy = value } }
                    )
                )
                Text("关闭时影视订阅与直播源默认直连，不影响 TikTok / YouTube 等海外平台代理。")
                    .font(.caption2)
                    .foregroundStyle(DuoTheme.textSecondary)
            }
            .padding(.vertical, 2)
        }
    }

    private func normalizedPreferredQuality(_ raw: String) -> String {
        raw.caseInsensitiveCompare("auto") == .orderedSame ? "" : raw
    }

    private func normalizedTikTokRegion(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return trimmed.isEmpty ? "US" : trimmed
    }

    private var qualityPickerOptions: [(value: String, label: String)] {
        var list = Self.qualityChoices
        let current = normalizedPreferredQuality(settings.preferredQuality)
        if !list.contains(where: { $0.value == current }) {
            list.append((current, current))
        }
        return list
    }

    private var tiktokRegionOptions: [(code: String, label: String)] {
        var list = Self.tiktokRegions
        let cur = normalizedTikTokRegion(settings.tiktokRegion)
        if !list.contains(where: { $0.code == cur }) {
            list.append((cur, cur))
        }
        return list
    }

    // MARK: - Section 2: Danmaku & Subtitles

    @ViewBuilder
    private var danmakuSubtitleSections: some View {
        Section("弹幕设置") {
            Toggle(
                "开启弹幕",
                isOn: Binding(
                    get: { settings.danmaku },
                    set: { value in mutateSettings { $0.danmaku = value } }
                )
            )

            sliderRow(
                title: "弹幕密度",
                valueText: "\(Int((DuoPlaybackLimits.clamp(displayedSettings.danmakuDensity, to: DuoPlaybackLimits.danmakuDensity) * 100).rounded()))%",
                value: Binding(
                    get: { DuoPlaybackLimits.clamp(displayedSettings.danmakuDensity, to: DuoPlaybackLimits.danmakuDensity) },
                    set: { val in
                        updateSliderDraft { $0.danmakuDensity = val }
                    }
                ),
                range: DuoPlaybackLimits.danmakuDensity,
                step: 0.1
            )

            sliderRow(
                title: "弹幕字号",
                valueText: "\(Int((DuoPlaybackLimits.clamp(displayedSettings.danmakuSize, to: DuoPlaybackLimits.danmakuSize) * 100).rounded()))%",
                value: Binding(
                    get: { DuoPlaybackLimits.clamp(displayedSettings.danmakuSize, to: DuoPlaybackLimits.danmakuSize) },
                    set: { val in
                        updateSliderDraft { $0.danmakuSize = val }
                    }
                ),
                range: DuoPlaybackLimits.danmakuSize,
                step: 0.1
            )

            sliderRow(
                title: "弹幕不透明度",
                valueText: "\(Int((DuoPlaybackLimits.clamp(displayedSettings.danmakuOpacity, to: DuoPlaybackLimits.danmakuOpacity) * 100).rounded()))%",
                value: Binding(
                    get: { DuoPlaybackLimits.clamp(displayedSettings.danmakuOpacity, to: DuoPlaybackLimits.danmakuOpacity) },
                    set: { val in
                        updateSliderDraft { $0.danmakuOpacity = val }
                    }
                ),
                range: DuoPlaybackLimits.danmakuOpacity,
                step: 0.05
            )

            VStack(alignment: .leading, spacing: 8) {
                sliderRow(
                    title: "弹幕显示区域",
                    valueText: "\(Int((DuoPlaybackLimits.clamp(displayedSettings.danmakuArea, to: DuoPlaybackLimits.danmakuArea) * 100).rounded()))%",
                    value: Binding(
                        get: { DuoPlaybackLimits.clamp(displayedSettings.danmakuArea, to: DuoPlaybackLimits.danmakuArea) },
                        set: { val in
                            updateSliderDraft { $0.danmakuArea = val }
                        }
                    ),
                    range: DuoPlaybackLimits.danmakuArea,
                    step: 0.05
                )

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(DuoPlaybackLimits.danmakuAreaChoices, id: \.value) { choice in
                            let selected = abs(displayedSettings.danmakuArea - choice.value) < 0.03
                            Button(choice.label) {
                                mutateSettings { $0.danmakuArea = choice.value }
                            }
                            .buttonStyle(DuoPillButtonStyle(active: selected, accent: activeAccent, compact: true))
                        }
                    }
                }
            }
            .padding(.vertical, 2)

            danmakuBlocklistEditor
        }

        Section("字幕设置") {
            Toggle(
                "开启字幕",
                isOn: Binding(
                    get: { settings.subtitles },
                    set: { value in mutateSettings { $0.subtitles = value } }
                )
            )

            Toggle(
                "中英双语字幕",
                isOn: Binding(
                    get: { settings.subtitleBilingual },
                    set: { value in mutateSettings { $0.subtitleBilingual = value } }
                )
            )

            sliderRow(
                title: "字幕字号",
                valueText: "\(Int((DuoPlaybackLimits.clamp(displayedSettings.subtitleSize, to: DuoPlaybackLimits.subtitleSize) * 100).rounded()))%",
                value: Binding(
                    get: { DuoPlaybackLimits.clamp(displayedSettings.subtitleSize, to: DuoPlaybackLimits.subtitleSize) },
                    set: { val in
                        updateSliderDraft { $0.subtitleSize = val }
                    }
                ),
                range: DuoPlaybackLimits.subtitleSize,
                step: 0.1
            )
        }
    }

    private var danmakuBlocklistEditor: some View {
        let trimmedDraft = blockKeywordDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("弹幕屏蔽词")
                    .font(.subheadline)
                    .foregroundStyle(DuoTheme.textPrimary)
                Spacer()
                if !settings.danmakuBlock.isEmpty {
                    Text("\(settings.danmakuBlock.count) 项")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(DuoTheme.textTertiary)
                    Button("清空", role: .destructive) {
                        mutateSettings { $0.danmakuBlock = [] }
                        onToast?("已清空弹幕屏蔽词")
                    }
                    .font(.caption)
                    .buttonStyle(.borderless)
                }
            }

            HStack(spacing: 8) {
                TextField("输入屏蔽关键词并回车添加…", text: $blockKeywordDraft)
                    .font(.footnote)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .submitLabel(.done)
                    .onSubmit {
                        addDanmakuBlockKeyword()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DuoTheme.surfaceElevated))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(DuoTheme.stroke, lineWidth: 1))

                Button("添加") {
                    addDanmakuBlockKeyword()
                }
                .buttonStyle(DuoPillButtonStyle(active: !trimmedDraft.isEmpty, accent: activeAccent))
                .fixedSize(horizontal: true, vertical: false)
                .disabled(trimmedDraft.isEmpty)
            }

            if settings.danmakuBlock.isEmpty {
                Text("暂无屏蔽词，命中关键词的滚动或顶部弹幕将自动隐藏。")
                    .font(.caption)
                    .foregroundStyle(DuoTheme.textTertiary)
            } else {
                WrappingChipFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                    ForEach(settings.danmakuBlock, id: \.self) { keyword in
                        Button {
                            removeDanmakuBlockKeyword(keyword)
                        } label: {
                            HStack(spacing: 4) {
                                Text(keyword)
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(DuoTheme.textSecondary)
                            }
                        }
                        .buttonStyle(DuoPillButtonStyle(active: false, accent: activeAccent, compact: true))
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func addDanmakuBlockKeyword() {
        let keyword = blockKeywordDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return }
        if settings.danmakuBlock.contains(where: { $0.caseInsensitiveCompare(keyword) == .orderedSame }) {
            blockKeywordDraft = ""
            onToast?("屏蔽词「\(keyword)」已存在")
            return
        }
        blockKeywordDraft = ""
        mutateSettings { $0.danmakuBlock.append(keyword) }
    }

    private func removeDanmakuBlockKeyword(_ keyword: String) {
        mutateSettings { $0.danmakuBlock.removeAll { $0 == keyword } }
    }

    private func updateSliderDraft(_ transform: (inout CoreSettings) -> Void) {
        if preEditSettings == nil {
            preEditSettings = settings
        }
        var draft = sliderDraft ?? settings
        transform(&draft)
        sliderDraft = draft
        markSliderDirty()
    }

    private func markSliderDirty() {
        if preEditSettings == nil {
            preEditSettings = settings
        }
        hasDirtySliderEdit = true
        sliderDebounceTask?.cancel()
        sliderDebounceTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            flushPendingSliderEditIfNeeded()
        }
    }

    private func flushPendingSliderEditIfNeeded() {
        sliderDebounceTask?.cancel()
        sliderDebounceTask = nil
        guard hasDirtySliderEdit || sliderDraft != nil || preEditSettings != nil else { return }
        let rollback = preEditSettings ?? settings
        let committed = sliderDraft ?? settings
        sliderDraft = nil
        preEditSettings = nil
        hasDirtySliderEdit = false
        if committed != rollback {
            settings = committed
            persistSettings(committed, rollback: rollback)
        }
    }

    private func sliderRow(
        title: String,
        valueText: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(valueText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(DuoTheme.textSecondary)
            }
            Slider(value: value, in: range, step: step) { editing in
                if editing {
                    if preEditSettings == nil {
                        preEditSettings = settings
                    }
                } else {
                    flushPendingSliderEditIfNeeded()
                }
            }
            .tint(activeAccent)
        }
        .padding(.vertical, 2)
    }

    // MARK: - Section 3: Platform Management

    @ViewBuilder
    private var platformManagementSections: some View {
        Section {
            Toggle(
                "后续新增平台默认隐藏",
                isOn: Binding(
                    get: { settings.newModesDisabled },
                    set: { value in mutateSettings { $0.newModesDisabled = value } }
                )
            )
        } header: {
            Text("平台管理")
        } footer: {
            Text("关闭不常用的平台可精简首页导航，至少需保留 1 个可见平台。")
        }

        ForEach(ModeGroup.allCases) { group in
            let modes = group.modes(modeInfos: modeInfos)
            if !modes.isEmpty {
                Section(group.title) {
                    ForEach(modes, id: \.self) { mode in
                        let isVisible = !hiddenSet.contains(mode)
                        let info = modeInfo(for: mode)
                        Toggle(
                            isOn: Binding(
                                get: { isVisible },
                                set: { nextVisible in
                                    toggleModeVisibility(mode, visible: nextVisible)
                                }
                            )
                        ) {
                            HStack(spacing: 10) {
                                Image(systemName: ModeGroup.symbolName(for: mode))
                                    .foregroundStyle(DuoTheme.accentColor(for: mode, modeInfos: modeInfos))
                                    .frame(width: 24)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(label(for: mode))
                                        .foregroundStyle(DuoTheme.textPrimary)
                                    if let info, !info.name.isEmpty, info.name != info.label {
                                        Text(info.isPlugin ? "\(info.name) · 插件" : info.name)
                                            .font(.caption2)
                                            .foregroundStyle(DuoTheme.textTertiary)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Section 4: Plugin Manager

    @ViewBuilder
    private var pluginManagerSections: some View {
        Section {
            HStack(spacing: 10) {
                Button {
                    showInstallPluginSheet = true
                } label: {
                    Label("安装插件", systemImage: "plus.circle.fill")
                }
                .buttonStyle(DuoPillButtonStyle(active: true, accent: activeAccent))

                Button {
                    Task { await loadPlugins() }
                } label: {
                    HStack(spacing: 5) {
                        if isLoadingPlugins {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                        Text("刷新")
                    }
                }
                .buttonStyle(DuoPillButtonStyle(active: false, accent: activeAccent))
                .disabled(isLoadingPlugins)

                Spacer(minLength: 0)
            }
            .padding(.vertical, 2)
        } header: {
            Text("插件管理")
        } footer: {
            Text("支持粘贴 DuoFlow / MyDouyin 插件包 JSON（含 manifestJson 与 files）即时安装、运行本地/联网自检及卸载第三方插件。")
        }

        if !pluginsError.isEmpty {
            Section {
                DuoInlineErrorBanner(message: pluginsError) {
                    pluginsError = ""
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            }
        }

        Section("已安装插件 · \(installedPlugins.count)") {
            if isLoadingPlugins && installedPlugins.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(activeAccent)
                    Text("正在加载插件列表…")
                        .font(.subheadline)
                        .foregroundStyle(DuoTheme.textSecondary)
                }
                .padding(.vertical, 6)
            } else if installedPlugins.isEmpty {
                Text("暂无已安装的插件，可点击上方「安装插件」导入插件包 JSON。")
                    .font(.footnote)
                    .foregroundStyle(DuoTheme.textTertiary)
                    .padding(.vertical, 4)
            } else {
                ForEach(installedPlugins) { plugin in
                    pluginRow(plugin)
                }
            }
        }
    }

    private func pluginRow(_ plugin: PluginInfo) -> some View {
        let pluginAccent = plugin.accentColor.isEmpty ? activeAccent : Color(hex: plugin.accentColor)
        let isVerifyingAny = verifyingPlugin?.id == plugin.id
        let isVerifyingLocal = verifyingPlugin?.id == plugin.id && verifyingPlugin?.probeNetwork == false
        let isVerifyingNetwork = verifyingPlugin?.id == plugin.id && verifyingPlugin?.probeNetwork == true
        let isDeleting = deletingPluginId == plugin.id
        let report = verifyReports[plugin.id]

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: ModeGroup.symbolName(for: CoreMode(plugin.id)))
                    .font(.callout)
                    .foregroundStyle(pluginAccent)
                    .frame(width: 32, height: 32)
                    .background(pluginAccent.opacity(0.16), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(plugin.label)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(DuoTheme.textPrimary)
                            .lineLimit(1)
                        DuoTagBadge(
                            plugin.builtin ? "内置" : "扩展",
                            foreground: plugin.builtin ? DuoTheme.textSecondary : pluginAccent,
                            background: plugin.builtin ? DuoTheme.surfaceElevated : pluginAccent.opacity(0.18),
                            horizontalPadding: 6
                        )
                        if plugin.isVertical {
                            DuoTagBadge("竖屏", font: .caption2.weight(.medium), horizontalPadding: 6)
                        }
                    }

                    HStack(spacing: 6) {
                        Text(plugin.id)
                            .font(.caption2.monospaced())
                            .foregroundStyle(DuoTheme.textTertiary)
                        if !plugin.version.isEmpty {
                            Text("v\(plugin.version)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(DuoTheme.textSecondary)
                                .fixedSize()
                        }
                        if !plugin.group.isEmpty {
                            Text("· \(ModeGroup.fromGroupId(plugin.group).title)")
                                .font(.caption2)
                                .foregroundStyle(DuoTheme.textTertiary)
                        }
                    }
                    .lineLimit(1)
                }

                Spacer(minLength: 4)
            }

            if !plugin.capabilities.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(plugin.capabilities, id: \.self) { cap in
                            DuoTagBadge(cap, font: .caption2.monospaced(), verticalPadding: 3)
                        }
                    }
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Button {
                        Task { await verifyPlugin(plugin, probeNetwork: false) }
                    } label: {
                        HStack(spacing: 4) {
                            if isVerifyingLocal {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "checkmark.shield")
                            }
                            Text("校验")
                        }
                    }
                    .buttonStyle(DuoPillButtonStyle(active: false, accent: pluginAccent, compact: true))
                    .disabled(isVerifyingAny || isDeleting)

                    Button {
                        Task { await verifyPlugin(plugin, probeNetwork: true) }
                    } label: {
                        HStack(spacing: 4) {
                            if isVerifyingNetwork {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "network")
                            }
                            Text("联网探测")
                        }
                    }
                    .buttonStyle(DuoPillButtonStyle(active: false, accent: pluginAccent, compact: true))
                    .disabled(isVerifyingAny || isDeleting)

                    if !plugin.builtin {
                        Button {
                            pendingDeletePlugin = plugin
                        } label: {
                            HStack(spacing: 4) {
                                if isDeleting {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Image(systemName: "trash")
                                }
                                Text("卸载")
                            }
                        }
                        .buttonStyle(DuoPillButtonStyle(active: false, accent: DuoTheme.danger, compact: true, destructive: true))
                        .disabled(isVerifyingAny || isDeleting)
                    }
                }
            }

            if let report {
                pluginVerifyReportCard(report, pluginId: plugin.id)
            }
        }
        .padding(.vertical, 4)
    }

    private func pluginVerifyReportCard(_ report: PluginVerifyReport, pluginId: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: report.ok ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(report.ok ? DuoTheme.ok : DuoTheme.danger)
                Text(report.ok ? "插件自检通过" : "插件自检未通过")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(report.ok ? DuoTheme.ok : DuoTheme.danger)
                Spacer()
                Button {
                    verifyReports.removeValue(forKey: pluginId)
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(DuoTheme.textTertiary)
                }
                .buttonStyle(.plain)
            }

            ForEach(Array(report.steps.enumerated()), id: \.offset) { _, step in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Image(systemName: step.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(step.ok ? DuoTheme.ok : DuoTheme.danger)
                        Text(step.name)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(DuoTheme.textPrimary)
                        Spacer()
                        if step.durationMs > 0 {
                            Text("\(step.durationMs) ms")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(DuoTheme.textTertiary)
                        }
                    }
                    if !step.detail.isEmpty {
                        Text(step.detail)
                            .font(.caption2)
                            .foregroundStyle(DuoTheme.textSecondary)
                            .padding(.leading, 18)
                    }
                    if !step.error.isEmpty {
                        Text(step.error)
                            .font(.caption2)
                            .foregroundStyle(DuoTheme.danger)
                            .padding(.leading, 18)
                    }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(DuoTheme.surfaceElevated.opacity(0.75)))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke((report.ok ? DuoTheme.ok : DuoTheme.danger).opacity(0.35), lineWidth: 1)
        )
    }

    @MainActor
    private func loadPlugins() async {
        guard !isLoadingPlugins else { return }
        isLoadingPlugins = true
        pluginsError = ""
        defer {
            isLoadingPlugins = false
        }
        do {
            let fetched = try await client.plugins()
            guard !Task.isCancelled else { return }
            installedPlugins = fetched
            pluginsLoadedOnce = true
            let validIDs = Set(fetched.map(\.id))
            verifyReports = verifyReports.filter { validIDs.contains($0.key) }
        } catch {
            if error is CancellationError || Task.isCancelled { return }
            pluginsError = "加载插件列表失败：\(error.localizedDescription)"
        }
    }

    @MainActor
    private func verifyPlugin(_ plugin: PluginInfo, probeNetwork: Bool) async {
        guard verifyingPlugin == nil else { return }
        verifyingPlugin = (id: plugin.id, probeNetwork: probeNetwork)
        pluginsError = ""
        defer { verifyingPlugin = nil }
        do {
            let report = try await client.verifyPlugin(id: plugin.id, probeNetwork: probeNetwork)
            verifyReports[plugin.id] = report
            onToast?(report.ok ? "插件「\(plugin.label)」校验通过" : "插件「\(plugin.label)」校验未通过")
        } catch {
            pluginsError = "校验「\(plugin.label)」失败：\(error.localizedDescription)"
        }
    }

    @MainActor
    private func deletePlugin(_ plugin: PluginInfo) async {
        guard deletingPluginId == nil else { return }
        deletingPluginId = plugin.id
        pluginsError = ""
        defer { deletingPluginId = nil }
        do {
            try await client.deletePlugin(id: plugin.id)
            verifyReports.removeValue(forKey: plugin.id)
            await loadPlugins()
            onModesChanged?()
            onToast?("已卸载插件「\(plugin.label)」")
        } catch {
            pluginsError = "卸载「\(plugin.label)」失败：\(error.localizedDescription)"
        }
    }

    // MARK: - Section 5: Platform Accounts

    private var accountModes: [CoreMode] {
        visibleModes.filter { mode in
            if mode == .tvbox { return false }
            let info = modeInfo(for: mode)
            let st = authStatus.modes[mode.id]
            return isSignedIn(mode)
                || WebLoginSite.site(for: mode) != nil
                || supportsQRLogin(mode: mode, info: info, status: st)
                || supportsCookieImport(mode: mode, info: info, status: st)
        }
    }

    private var platformAccountsSection: some View {
        Section {
            if accountModes.isEmpty {
                Text("当前已启用的平台无需账号登录")
                    .font(.footnote)
                    .foregroundStyle(DuoTheme.textTertiary)
            } else {
                ForEach(accountModes, id: \.self) { mode in
                    accountRow(for: mode)
                }
            }
        } header: {
            Text("平台账号")
        } footer: {
            Text("网页登录可直接读取 HttpOnly Cookie；人人视频支持扫码或导入 Token；聚合直播（虎牙/斗鱼）及自定义插件支持手动导入 Cookie。")
        }
    }

    private func accountRow(for mode: CoreMode) -> some View {
        let info = modeInfo(for: mode)
        let st = authStatus.modes[mode.id]
        let signedIn = isSignedIn(mode)
        let needsLogin = (st?.needsLogin ?? info?.needsLogin ?? false) && !signedIn
        let accountName = st?.account ?? ""
        let webSite = WebLoginSite.site(for: mode)
        let canQr = supportsQRLogin(mode: mode, info: info, status: st)
        let canImport = supportsCookieImport(mode: mode, info: info, status: st)
        let accent = DuoTheme.accentColor(for: mode, modeInfos: modeInfos)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: ModeGroup.symbolName(for: mode))
                    .font(.callout)
                    .foregroundStyle(accent)
                    .frame(width: 30, height: 30)
                    .background(accent.opacity(0.15), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(label(for: mode))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DuoTheme.textPrimary)
                        .lineLimit(1)
                    if signedIn {
                        Text(accountName.isEmpty ? "已登录" : accountName)
                            .font(.caption)
                            .foregroundStyle(DuoTheme.ok)
                            .lineLimit(1)
                    } else if needsLogin {
                        Text("需要登录以加载内容")
                            .font(.caption)
                            .foregroundStyle(DuoTheme.warning)
                            .lineLimit(1)
                    } else {
                        Text(mode == .live ? "未导入虎牙 / 斗鱼 Cookie" : "未登录")
                            .font(.caption)
                            .foregroundStyle(DuoTheme.textTertiary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                if signedIn {
                    DuoTagBadge(
                        "已登录",
                        foreground: DuoTheme.ok,
                        background: DuoTheme.ok.opacity(0.16),
                        horizontalPadding: 8,
                        verticalPadding: 3
                    )
                } else if needsLogin {
                    DuoTagBadge(
                        "需登录",
                        foreground: DuoTheme.warning,
                        background: DuoTheme.warning.opacity(0.16),
                        horizontalPadding: 8,
                        verticalPadding: 3
                    )
                }
            }

            WrappingChipFlowLayout(horizontalSpacing: 8, verticalSpacing: 8) {
                if webSite != nil {
                    Button {
                        onOpenWebLogin(mode)
                    } label: {
                        Label(signedIn ? "重新网页登录" : "网页登录", systemImage: "globe")
                    }
                    .buttonStyle(DuoPillButtonStyle(active: !signedIn, accent: accent, compact: true))
                }

                if canQr {
                    Button {
                        onOpenQRLogin(mode)
                    } label: {
                        Label(
                            mode == .youtube ? "设备码登录" : "扫码登录",
                            systemImage: mode == .youtube ? "key.viewfinder" : "qrcode"
                        )
                    }
                    .buttonStyle(DuoPillButtonStyle(active: !signedIn && webSite == nil, accent: accent, compact: true))
                }

                if canImport {
                    Button {
                        cookieImportTarget = mode
                    } label: {
                        Label(
                            mode == .renren ? "导入 Token" : "导入 Cookie",
                            systemImage: mode == .renren ? "key.fill" : "doc.on.clipboard"
                        )
                    }
                    .buttonStyle(DuoPillButtonStyle(active: !signedIn && webSite == nil && !canQr, accent: accent, compact: true))
                }

                if signedIn {
                    Button {
                        Task { await logout(mode: mode) }
                    } label: {
                        HStack(spacing: 4) {
                            if loggingOutMode == mode {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "rectangle.portrait.and.arrow.right")
                            }
                            Text("退出登录")
                        }
                    }
                    .buttonStyle(DuoPillButtonStyle(active: false, compact: true))
                    .disabled(loggingOutMode == mode)
                }
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - Section 6: iPhone Duo Posture, Diagnostics & About

    private var posturePreviewPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("形态预览切换")
                .font(.subheadline)
                .foregroundStyle(DuoTheme.textPrimary)

            Picker(
                "形态预览",
                selection: Binding(
                    get: { PosturePreviewOption.from(postureStore.simulatedPostureOverride) },
                    set: { postureStore.simulatedPostureOverride = $0.overrideValue }
                )
            ) {
                ForEach(PosturePreviewOption.allCases) { option in
                    Text(option.rawValue).tag(option)
                }
            }
            .pickerStyle(.segmented)
        }
        .padding(.vertical, 4)
    }

    private var diagnosticsSection: some View {
        Section {
            if showFoldableDiagnostics {
                LabeledContent("当前形态") {
                    HStack(spacing: 6) {
                        Text(postureLabel(metrics.posture))
                            .foregroundStyle(activeAccent)
                            .fontWeight(.semibold)
                        if postureStore.simulatedPostureOverride != nil {
                            DuoTagBadge(
                                "模拟",
                                foreground: DuoTheme.warning,
                                background: DuoTheme.warning.opacity(0.18),
                                horizontalPadding: 6
                            )
                        }
                    }
                }

                LabeledContent("铰链状态", value: hingeStatusLabel(metrics.hingeStatus))

                LabeledContent("铰链角度") {
                    if let rad = metrics.hingeAngleRadians {
                        Text(String(format: "%.1f°", rad * 180.0 / .pi))
                            .monospacedDigit()
                    } else {
                        Text("—")
                            .foregroundStyle(DuoTheme.textTertiary)
                    }
                }

                LabeledContent("窗口尺寸") {
                    Text("\(Int(metrics.containerSize.width.rounded())) × \(Int(metrics.containerSize.height.rounded())) pt")
                        .monospacedDigit()
                }

                LabeledContent("侧边栏停靠边", value: verticalBarEdgeLabel(metrics.verticalBarEdge))

                if let crease = metrics.divisionRegion {
                    LabeledContent("折痕区域") {
                        Text("\(crease.isHorizontal ? "水平" : "垂直") · \(Int(crease.frame.width))×\(Int(crease.frame.height)) pt")
                            .monospacedDigit()
                            .foregroundStyle(DuoTheme.textSecondary)
                    }
                }

                posturePreviewPicker
            } else {
                LabeledContent("当前设备") {
                    Text(standardDeviceLabel)
                        .foregroundStyle(activeAccent)
                        .fontWeight(.semibold)
                }

                LabeledContent("窗口尺寸") {
                    Text("\(Int(metrics.containerSize.width.rounded())) × \(Int(metrics.containerSize.height.rounded())) pt")
                        .monospacedDigit()
                }

                DisclosureGroup("折叠布局调试预览") {
                    posturePreviewPicker
                }
            }

            if let report = crashReport {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.octagon.fill")
                            .foregroundStyle(DuoTheme.warning)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("检测到上次 Core 异常退出")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(DuoTheme.textPrimary)
                            Text("阶段：\(report.stage.isEmpty ? "unknown" : report.stage)")
                                .font(.caption)
                                .foregroundStyle(DuoTheme.textSecondary)
                        }
                        Spacer()
                    }

                    HStack(spacing: 10) {
                        Button("查看崩溃日志") {
                            showCrashLogSheet = true
                        }
                        .buttonStyle(DuoPillButtonStyle(active: true, accent: DuoTheme.warning))

                        Button("清除报告") {
                            onDismissCrashReport()
                            onToast?("已清除崩溃日志标记")
                        }
                        .buttonStyle(DuoPillButtonStyle(active: false, accent: activeAccent))
                    }
                }
                .padding(.vertical, 4)
            }
        } header: {
            Text(showFoldableDiagnostics ? "iPhone Duo 形态与诊断" : "设备与诊断")
        } footer: {
            if showFoldableDiagnostics {
                Text("支持实时监听 iPhone Duo 铰链姿态；在非折叠设备上可使用「形态预览切换」体验外屏、内屏展开与悬停支架布局。")
            } else {
                Text("当前运行在\(standardDeviceLabel)上；如需预览 iPhone Duo 折叠形态，可展开「折叠布局调试预览」。")
            }
        }
    }

    private var aboutSection: some View {
        Section("关于 DuoFlow") {
            LabeledContent("应用版本") {
                Text(resolvedAppVersion)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(DuoTheme.textSecondary)
            }
            LabeledContent("Go 内核版本") {
                Text(resolvedCoreVersion)
                    .font(.callout.monospaced())
                    .foregroundStyle(DuoTheme.textSecondary)
            }
        }
    }

    // MARK: - Persistence & Helpers

    private func toggleModeVisibility(_ mode: CoreMode, visible: Bool) {
        var nextHidden = Set(settings.hiddenModes)
        if visible {
            nextHidden.remove(mode)
        } else {
            let currentlyVisibleCount = allModes.filter { !nextHidden.contains($0) }.count
            guard currentlyVisibleCount > 1 else {
                onToast?("至少需要保留 1 个可见平台")
                return
            }
            nextHidden.insert(mode)
        }

        let orderedHidden = allModes.filter { nextHidden.contains($0) }
        mutateSettings { draft in
            draft.hiddenModes = orderedHidden
            if nextHidden.contains(draft.defaultMode),
               let fallback = allModes.first(where: { !nextHidden.contains($0) }) {
                draft.defaultMode = fallback
            }
        }
    }

    private func mutateSettings(_ transform: (inout CoreSettings) -> Void) {
        sliderDebounceTask?.cancel()
        sliderDebounceTask = nil
        let previous = preEditSettings ?? settings
        let base = sliderDraft ?? settings
        sliderDraft = nil
        preEditSettings = nil
        hasDirtySliderEdit = false
        var updated = base
        transform(&updated)
        settings = updated
        persistSettings(updated, rollback: previous)
    }

    private func persistSettings(_ updated: CoreSettings, rollback: CoreSettings) {
        let effectiveRollback = pendingRollback ?? rollback
        pendingRollback = effectiveRollback
        saveTask?.cancel()
        saveGeneration += 1
        let generation = saveGeneration

        saveTask = Task { @MainActor in
            do {
                let saved = try await client.saveSettings(updated)
                guard !Task.isCancelled, saveGeneration == generation else { return }
                settings = saved
                pendingRollback = nil
                saveError = ""
                onSettingsSaved(saved)
            } catch {
                guard !Task.isCancelled, saveGeneration == generation else { return }
                if error is CancellationError { return }
                settings = effectiveRollback
                pendingRollback = nil
                saveError = "保存设置失败：\(error.localizedDescription)"
            }
        }
    }

    @MainActor
    private func saveProxyURL() {
        guard !isSavingProxy else { return }
        flushPendingSliderEditIfNeeded()
        let trimmed = proxyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        var updated = settings
        updated.proxyUrl = trimmed
        let rollback = pendingRollback
        isSavingProxy = true
        saveError = ""

        saveTask?.cancel()
        saveGeneration += 1
        let generation = saveGeneration

        saveTask = Task { @MainActor in
            defer { isSavingProxy = false }
            do {
                let saved = try await client.saveSettings(updated)
                guard !Task.isCancelled, saveGeneration == generation else { return }
                settings = saved
                proxyDraft = saved.proxyUrl
                pendingRollback = nil
                saveError = ""
                onSettingsSaved(saved)
                onToast?(trimmed.isEmpty ? "已恢复跟随系统代理" : "代理已保存")
            } catch {
                guard !Task.isCancelled, saveGeneration == generation else { return }
                if error is CancellationError { return }
                if let rollback {
                    settings = rollback
                    pendingRollback = nil
                }
                saveError = "代理配置无效：\(error.localizedDescription)"
            }
        }
    }

    @MainActor
    private func logout(mode: CoreMode) async {
        guard loggingOutMode == nil else { return }
        loggingOutMode = mode
        defer { loggingOutMode = nil }

        do {
            try await client.logout(mode: mode)
            if let site = WebLoginSite.site(for: mode) {
                await Self.clearWebKitCookies(for: site)
            }
            await onClearModeCookies?(mode)
            onAuthChanged()
            onToast?("已退出 \(label(for: mode)) 登录")
        } catch {
            saveError = "退出失败：\(error.localizedDescription)"
        }
    }

    @MainActor
    private static func clearWebKitCookies(for site: WebLoginSite) async {
        let cookieStore = WKWebsiteDataStore.default().httpCookieStore
        let cookies = await cookieStore.allCookies()
        for cookie in cookies where site.matchesPrimaryCookieDomain(cookie.domain) {
            await cookieStore.deleteCookie(cookie)
        }
    }

    private func modeInfo(for mode: CoreMode) -> ModeInfo? {
        modeInfos.first(where: { $0.id == mode })
    }

    private func label(for mode: CoreMode) -> String {
        modeInfo(for: mode)?.label ?? mode.fallbackLabel
    }

    private func isSignedIn(_ mode: CoreMode) -> Bool {
        if let st = authStatus.modes[mode.id] {
            return st.signedIn
        }
        return modeInfo(for: mode)?.signedIn ?? false
    }

    private func isStatusPopulated(_ status: AuthModeStatus?) -> Bool {
        guard let status else { return false }
        return status.signedIn || status.canQr || status.canImport || (status.needsLogin ?? false)
    }

    private func supportsQRLogin(mode: CoreMode, info: ModeInfo?, status: AuthModeStatus?) -> Bool {
        if let status, isStatusPopulated(status) {
            return status.canQr
        }
        if info?.isPlugin == true || !CoreMode.allBuiltins.contains(mode) {
            return info?.hasCapability("qr_login") == true || info?.hasCapability("qr_auth") == true
        }
        switch mode {
        case .bili, .youtube, .douyin, .hongguo, .renren, .ximalaya:
            return true
        default:
            return false
        }
    }

    private func supportsCookieImport(mode: CoreMode, info: ModeInfo?, status: AuthModeStatus?) -> Bool {
        if mode == .renren {
            if let status, isStatusPopulated(status) {
                return status.canImport
            }
            return true
        }
        if mode == .live { return true }
        if WebLoginSite.site(for: mode) != nil {
            if let status, isStatusPopulated(status) {
                return status.canImport
            }
            return true
        }
        if info?.isPlugin == true || !CoreMode.allBuiltins.contains(mode) {
            if let status, isStatusPopulated(status) {
                return status.canImport
            }
            let caps = info?.capabilities ?? []
            return caps.isEmpty || caps.contains { $0.caseInsensitiveCompare("cookie_auth") == .orderedSame }
        }
        return false
    }

    private func postureLabel(_ posture: DuoPosture) -> String {
        switch posture {
        case .folded: return "外屏折叠"
        case .unfolded: return "内屏展开"
        case .tabletop: return "悬停支架"
        }
    }

    private func hingeStatusLabel(_ status: DuoHingeStatus) -> String {
        switch status {
        case .unknown: return "未知 / 标准屏幕"
        case .closed: return "已闭合"
        case .partiallyOpen: return "半展开"
        case .fullyOpen: return "完全展开"
        }
    }

    private func verticalBarEdgeLabel(_ edge: DuoVerticalBarEdge) -> String {
        switch edge {
        case .unspecified: return "自动"
        case .leading: return "左侧"
        case .trailing: return "右侧"
        }
    }
}

// MARK: - Wrapping Chip Flow Layout

private struct WrappingChipFlowLayout: Layout {
    let horizontalSpacing: CGFloat
    let verticalSpacing: CGFloat

    private struct Arrangement {
        let frames: [CGRect]
        let size: CGSize
    }

    private func arrange(maxWidth: CGFloat, subviews: Subviews) -> Arrangement {
        let hasFiniteWidth = maxWidth.isFinite
        let limitWidth = hasFiniteWidth ? max(0, maxWidth) : CGFloat.infinity
        let subviewProposal = ProposedViewSize(width: hasFiniteWidth ? limitWidth : nil, height: nil)
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var rowHeight: CGFloat = 0
        var measuredMaxWidth: CGFloat = 0
        var frames: [CGRect] = []
        frames.reserveCapacity(subviews.count)

        for subview in subviews {
            let rawSize = subview.sizeThatFits(subviewProposal)
            let clampedWidth = hasFiniteWidth ? min(rawSize.width, limitWidth) : rawSize.width
            let size = CGSize(width: clampedWidth, height: rawSize.height)
            if currentX > 0 && currentX + size.width > limitWidth {
                currentX = 0
                currentY += rowHeight + verticalSpacing
                rowHeight = 0
            }
            frames.append(CGRect(origin: CGPoint(x: currentX, y: currentY), size: size))
            measuredMaxWidth = max(measuredMaxWidth, currentX + size.width)
            currentX += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }

        let resolvedWidth = hasFiniteWidth ? limitWidth : measuredMaxWidth
        return Arrangement(
            frames: frames,
            size: CGSize(width: resolvedWidth, height: currentY + rowHeight)
        )
    }

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        return arrange(maxWidth: maxWidth, subviews: subviews).size
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        let arrangement = arrange(maxWidth: bounds.width, subviews: subviews)
        for (subview, frame) in zip(subviews, arrangement.frames) {
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: frame.width, height: frame.height)
            )
        }
    }
}

// MARK: - Install Plugin Modal Sheet

private struct InstallPluginSheet: View {
    let client: any CoreClientProtocol
    let accent: Color
    let onAccent: Color
    let oledBlack: Bool
    let onInstalled: (PluginInfo) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var bundleText: String = ""
    @State private var isValidJSON: Bool = false
    @State private var isInstalling: Bool = false
    @State private var errorMessage: String = ""
    @FocusState private var isEditorFocused: Bool

    private var trimmedText: String {
        bundleText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func validatePluginJSON(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return false }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] != nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ZStack(alignment: .topLeading) {
                        if bundleText.isEmpty {
                            Text("粘贴插件包 JSON（包含 manifestJson / manifest 及 files 字段）…")
                                .font(.callout)
                                .foregroundStyle(DuoTheme.textTertiary)
                                .padding(.top, 8)
                                .padding(.leading, 4)
                                .allowsHitTesting(false)
                        }
                        TextEditor(text: $bundleText)
                            .font(.system(.caption, design: .monospaced))
                            .frame(minHeight: 200)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)
                            .scrollContentBackground(.hidden)
                            .focused($isEditorFocused)
                    }

                    HStack {
                        Button {
                            if let pasted = UIPasteboard.general.string {
                                bundleText = pasted
                                errorMessage = ""
                            }
                        } label: {
                            Label("从剪贴板粘贴", systemImage: "doc.on.clipboard")
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(accent)

                        Spacer()

                        if !bundleText.isEmpty {
                            Button("清空", role: .destructive) {
                                bundleText = ""
                                errorMessage = ""
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                } header: {
                    Text("插件包 JSON")
                } footer: {
                    if !trimmedText.isEmpty {
                        if isValidJSON {
                            Text("JSON 格式有效，点击下方按钮安装插件。")
                                .foregroundStyle(DuoTheme.ok)
                        } else {
                            Text("当前内容不是合法 JSON 对象，请检查括号与引号。")
                                .foregroundStyle(DuoTheme.warning)
                        }
                    } else {
                        Text("支持 {\"id\": \"...\", \"manifestJson\": \"...\", \"files\": {...}} 或 {\"manifest\": {...}, \"files\": {...}}。")
                    }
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
                        Task { await submitInstall() }
                    } label: {
                        HStack {
                            Spacer()
                            if isInstalling {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(onAccent)
                                Text("正在安装插件…")
                            } else {
                                Label("安装插件", systemImage: "square.and.arrow.down.fill")
                                    .fontWeight(.semibold)
                            }
                            Spacer()
                        }
                    }
                    .buttonStyle(DuoSolidButtonStyle(accent: accent, onAccent: onAccent))
                    .disabled(isInstalling || !isValidJSON)
                    .opacity((isInstalling || !isValidJSON) ? 0.5 : 1.0)
                    .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                    .listRowBackground(Color.clear)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .scrollContentBackground(.hidden)
            .background(DuoTheme.canvasBackground(oledBlack: oledBlack))
            .navigationTitle("安装扩展插件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isInstalling {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Button("安装") {
                            Task { await submitInstall() }
                        }
                        .disabled(!isValidJSON)
                    }
                }
            }
            .onChange(of: bundleText) { _, newValue in
                isValidJSON = Self.validatePluginJSON(newValue)
                if !errorMessage.isEmpty {
                    errorMessage = ""
                }
            }
        }
        .tint(accent)
        .preferredColorScheme(.dark)
    }

    @MainActor
    private func submitInstall() async {
        guard !isInstalling else { return }
        isEditorFocused = false
        let trimmed = trimmedText
        guard let data = trimmed.data(using: .utf8),
              (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] != nil else {
            errorMessage = "插件包不是有效的 JSON 对象，请检查粘贴内容。"
            return
        }

        isInstalling = true
        errorMessage = ""
        defer { isInstalling = false }

        do {
            let installed = try await client.installPlugin(bundleJSON: data)
            onInstalled(installed)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Crash Report Viewer Sheet

private struct CrashReportDetailSheet: View {
    let report: CoreCrashReport
    let accent: Color
    let oledBlack: Bool
    let onDismissReport: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var copied: Bool = false

    private var combinedLog: String {
        var sections: [String] = ["[Stage]\n\(report.stage.isEmpty ? "unknown" : report.stage)"]
        if !report.crashLog.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sections.append("[Crash Log]\n\(report.crashLog)")
        }
        if !report.stderrTail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sections.append("[Stderr Tail]\n\(report.stderrTail)")
        }
        return sections.joined(separator: "\n\n")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(combinedLog)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(DuoTheme.textPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
            .background(DuoTheme.canvasBackground(oledBlack: oledBlack))
            .navigationTitle("崩溃日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        UIPasteboard.general.string = combinedLog
                        copied = true
                    } label: {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    }
                    .accessibilityLabel(copied ? "已复制崩溃日志" : "复制崩溃日志")

                    Button(role: .destructive) {
                        onDismissReport()
                        dismiss()
                    } label: {
                        Image(systemName: "trash")
                            .foregroundStyle(DuoTheme.danger)
                    }
                    .accessibilityLabel("清除崩溃报告")
                }
            }
        }
        .tint(accent)
        .preferredColorScheme(.dark)
    }
}
