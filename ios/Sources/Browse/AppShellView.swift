import SwiftUI

public enum ShellTab: String, CaseIterable, Identifiable {
    case discover
    case search
    case history
    case settings

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .discover: return "发现"
        case .search: return "搜索"
        case .history: return "历史"
        case .settings: return "设置"
        }
    }

    public var symbolName: String {
        switch self {
        case .discover: return "sparkles.tv.fill"
        case .search: return "magnifyingglass"
        case .history: return "clock.arrow.circlepath"
        case .settings: return "gearshape.fill"
        }
    }
}

public struct AppShellView<SettingsContent: View, SourcesContent: View, DiskContent: View, LiveContent: View, MiniBar: View>: View {
    private let client: any CoreClientProtocol
    private let imageLoader: any CoverImageLoaderProtocol
    @ObservedObject private var postureStore: DuoPostureStore
    private let modeInfos: [ModeInfo]
    private let settings: CoreSettings
    @Binding private var currentMode: CoreMode
    @Binding public var activeTab: ShellTab
    @ObservedObject public var feedCache: FeedCacheStore
    private let groupMemory: ModeGroupMemory
    public var requestedChannelKind: String?
    public var onConsumeRequestedChannelKind: (() -> Void)?
    public var historyRefreshToken: Int
    public var onToast: ((String) -> Void)?
    private let onSelectMode: (CoreMode) -> Void
    private let onOpenCard: (MediaCard, [MediaCard]) -> Void
    private let onOpenLogin: (CoreMode) -> Void
    private let onOpenSettingsTab: () -> Void
    private let onLaunchShortFeed: (([MediaCard], Int) -> Void)?
    private let settingsContent: () -> SettingsContent
    private let sourcesContent: () -> SourcesContent
    private let diskContent: () -> DiskContent
    private let liveContent: () -> LiveContent
    private let miniAudioBar: () -> MiniBar

    @State private var showModePicker: Bool = false
    @State private var mountedTabs: Set<ShellTab>

    public init(
        client: any CoreClientProtocol,
        imageLoader: any CoverImageLoaderProtocol,
        postureStore: DuoPostureStore,
        modeInfos: [ModeInfo],
        settings: CoreSettings,
        currentMode: Binding<CoreMode>,
        activeTab: Binding<ShellTab>,
        feedCache: FeedCacheStore,
        groupMemory: ModeGroupMemory,
        requestedChannelKind: String? = nil,
        onConsumeRequestedChannelKind: (() -> Void)? = nil,
        historyRefreshToken: Int = 0,
        onToast: ((String) -> Void)? = nil,
        onSelectMode: @escaping (CoreMode) -> Void,
        onOpenCard: @escaping (MediaCard, [MediaCard]) -> Void,
        onOpenLogin: @escaping (CoreMode) -> Void,
        onOpenSettingsTab: @escaping () -> Void = {},
        onLaunchShortFeed: (([MediaCard], Int) -> Void)? = nil,
        @ViewBuilder settingsContent: @escaping () -> SettingsContent,
        @ViewBuilder sourcesContent: @escaping () -> SourcesContent,
        @ViewBuilder diskContent: @escaping () -> DiskContent,
        @ViewBuilder liveContent: @escaping () -> LiveContent,
        @ViewBuilder miniAudioBar: @escaping () -> MiniBar
    ) {
        self.client = client
        self.imageLoader = imageLoader
        _postureStore = ObservedObject(wrappedValue: postureStore)
        self.modeInfos = modeInfos
        self.settings = settings
        _currentMode = currentMode
        _activeTab = activeTab
        _feedCache = ObservedObject(wrappedValue: feedCache)
        self.groupMemory = groupMemory
        self.requestedChannelKind = requestedChannelKind
        self.onConsumeRequestedChannelKind = onConsumeRequestedChannelKind
        self.historyRefreshToken = historyRefreshToken
        self.onToast = onToast
        self.onSelectMode = onSelectMode
        self.onOpenCard = onOpenCard
        self.onOpenLogin = onOpenLogin
        self.onOpenSettingsTab = onOpenSettingsTab
        self.onLaunchShortFeed = onLaunchShortFeed
        self.settingsContent = settingsContent
        self.sourcesContent = sourcesContent
        self.diskContent = diskContent
        self.liveContent = liveContent
        self.miniAudioBar = miniAudioBar
        _mountedTabs = State(initialValue: [activeTab.wrappedValue])
    }

    private var metrics: DuoLayoutMetrics {
        postureStore.effectiveMetrics
    }

    private var accent: Color {
        DuoTheme.accentColor(for: currentMode, modeInfos: modeInfos)
    }

    private var hiddenSet: Set<CoreMode> {
        Set(settings.hiddenModes)
    }

    private var currentModeInfo: ModeInfo {
        modeInfos.first(where: { $0.id == currentMode }) ?? ModeInfo(id: currentMode)
    }

    private var activeGroup: ModeGroup {
        ModeGroup.of(currentMode, modeInfos: modeInfos)
    }

    private var visibleGroups: [ModeGroup] {
        let visible = ModeGroup.visibleGroups(hidden: hiddenSet, modeInfos: modeInfos)
        return visible.isEmpty ? ModeGroup.allCases : visible
    }

    private var siblingModes: [CoreMode] {
        let visible = activeGroup.visibleModes(hidden: hiddenSet, modeInfos: modeInfos)
        return visible.isEmpty ? activeGroup.modes(modeInfos: modeInfos) : visible
    }

    private var canvasBackground: Color {
        DuoTheme.canvasBackground(oledBlack: settings.oledBlack)
    }

    public var body: some View {
        DuoAdaptiveNavigationContainer(metrics: metrics) {
            unfoldedSideRail
        } content: {
            activeTabContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(canvasBackground)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    VStack(spacing: 0) {
                        miniAudioBar()
                        if !metrics.supportsSideBySide {
                            foldedBottomTabBar
                        }
                    }
                }
        }
        .tint(accent)
        .background(canvasBackground.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showModePicker) {
            ModePickerSheet(
                modeInfos: modeInfos,
                hiddenModes: hiddenSet,
                currentMode: currentMode,
                metrics: metrics,
                oledBlack: settings.oledBlack,
                imageLoader: imageLoader,
                onSelect: { mode in
                    activeTab = .discover
                    chooseMode(mode)
                },
                onOpenLogin: { mode in
                    onOpenLogin(mode)
                }
            )
            .presentationDetents(metrics.supportsSideBySide ? [.large] : [.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .task(id: "\(currentMode.id)|\(feedCache.invalidationEpoch)") {
            await feedCache.ensureChannels(mode: currentMode, client: client)
            applyRequestedChannelKindIfNeeded()
        }
        .onAppear {
            mountedTabs.insert(activeTab)
            applyRequestedChannelKindIfNeeded()
        }
        .onChange(of: requestedChannelKind) { _, _ in
            applyRequestedChannelKindIfNeeded()
        }
        .onChange(of: feedCache.channels(for: currentMode)) { _, _ in
            applyRequestedChannelKindIfNeeded()
        }
        .onChange(of: activeTab) { _, nextTab in
            mountedTabs.insert(nextTab)
            if nextTab == .settings {
                onOpenSettingsTab()
            }
        }
    }

    // MARK: - Active Tab Content (Identity-Preserving Lazy-Mounted ZStack)

    private var activeTabContent: some View {
        ZStack {
            if mountedTabs.contains(.discover) {
                VStack(spacing: 0) {
                    if metrics.supportsSideBySide {
                        unfoldedTopBar
                    } else {
                        foldedTopHeader
                    }
                    discoverBody
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .opacity(activeTab == .discover ? 1 : 0)
                .allowsHitTesting(activeTab == .discover)
                .accessibilityHidden(activeTab != .discover)
                .zIndex(activeTab == .discover ? 1 : 0)
            }

            if mountedTabs.contains(.search) {
                SearchView(
                    client: client,
                    imageLoader: imageLoader,
                    currentMode: currentMode,
                    modeInfos: modeInfos,
                    metrics: metrics,
                    oledBlack: settings.oledBlack,
                    hiddenModes: Set(settings.hiddenModes.map(\.id)),
                    onOpenCard: onOpenCard,
                    onOpenLogin: onOpenLogin,
                    onOpenSettings: openSettings,
                    onToast: onToast
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .opacity(activeTab == .search ? 1 : 0)
                .allowsHitTesting(activeTab == .search)
                .accessibilityHidden(activeTab != .search)
                .zIndex(activeTab == .search ? 1 : 0)
            }

            if mountedTabs.contains(.history) {
                HistoryView(
                    client: client,
                    imageLoader: imageLoader,
                    modeInfos: modeInfos,
                    metrics: metrics,
                    oledBlack: settings.oledBlack,
                    refreshToken: historyRefreshToken,
                    onOpenCard: onOpenCard,
                    onOpenLogin: onOpenLogin,
                    onOpenSettings: openSettings,
                    onToast: onToast
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .opacity(activeTab == .history ? 1 : 0)
                .allowsHitTesting(activeTab == .history)
                .accessibilityHidden(activeTab != .history)
                .zIndex(activeTab == .history ? 1 : 0)
            }

            if mountedTabs.contains(.settings) {
                settingsContent()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(canvasBackground)
                    .opacity(activeTab == .settings ? 1 : 0)
                    .allowsHitTesting(activeTab == .settings)
                    .accessibilityHidden(activeTab != .settings)
                    .zIndex(activeTab == .settings ? 1 : 0)
            }
        }
    }

    // MARK: - Folded Bottom Tab Bar & Top Header

    private var foldedBottomTabBar: some View {
        HStack(spacing: 0) {
            ForEach(ShellTab.allCases) { tab in
                let selected = activeTab == tab
                Button {
                    activeTab = tab
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: tab.symbolName)
                            .font(.system(size: 18, weight: selected ? .semibold : .regular))
                            .foregroundStyle(selected ? accent : DuoTheme.textSecondary)
                        Text(tab.title)
                            .font(.system(size: 10, weight: selected ? .semibold : .regular))
                            .foregroundStyle(selected ? DuoTheme.textPrimary : DuoTheme.textSecondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 9)
                    .padding(.bottom, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .background(DuoTheme.surface.opacity(0.96).ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) {
            Divider().overlay(DuoTheme.stroke)
        }
    }

    private var foldedTopHeader: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                modeCapsuleButton
                Spacer(minLength: 6)
                if currentModeInfo.needsLogin && !currentModeInfo.signedIn && currentMode != .tvbox {
                    Button {
                        onOpenLogin(currentMode)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "person.crop.circle.badge.exclamationmark")
                                .font(.caption)
                            Text("登录")
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Color.orange.opacity(0.16)))
                    }
                    .buttonStyle(.plain)
                }
                DuoPostureBadge(postureStore: postureStore)
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)

            if siblingModes.count > 1 {
                siblingModeStrip
            }
        }
        .padding(.bottom, 6)
        .background(DuoTheme.surface.opacity(0.88))
        .overlay(alignment: .bottom) {
            Divider().overlay(DuoTheme.stroke)
        }
    }

    // MARK: - Unfolded Persistent Duo Side Rail & Top Bar

    private var unfoldedSideRail: some View {
        VStack(spacing: 6) {
            Button {
                showModePicker = true
            } label: {
                VStack(spacing: 2) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(accent.opacity(0.24))
                            .overlay(
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .stroke(accent.opacity(0.55), lineWidth: 1)
                            )
                            .frame(width: 38, height: 34)
                        Image(systemName: "square.grid.2x2.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(accent)
                    }
                    Text("平台")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(DuoTheme.textSecondary)
                }
            }
            .buttonStyle(.plain)
            .padding(.top, 8)

            Divider()
                .overlay(DuoTheme.stroke)
                .padding(.horizontal, 12)

            ScrollView(.vertical, showsIndicators: true) {
                VStack(spacing: 3) {
                    ForEach(visibleGroups) { group in
                        let selected = activeTab == .discover && activeGroup == group
                        let targetMode = groupMemory.primaryMode(
                            for: group,
                            currentMode: currentMode,
                            hidden: hiddenSet,
                            modeInfos: modeInfos
                        )
                        let groupAccent = DuoTheme.accentColor(for: targetMode, modeInfos: modeInfos)

                        Button {
                            activeTab = .discover
                            chooseMode(targetMode)
                        } label: {
                            VStack(spacing: 2) {
                                Image(systemName: group.symbolName)
                                    .font(.system(size: 15, weight: selected ? .semibold : .regular))
                                    .foregroundStyle(selected ? groupAccent : DuoTheme.textSecondary)
                                    .frame(width: 42, height: 27)
                                    .background(
                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            .fill(selected ? groupAccent.opacity(0.24) : Color.clear)
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                    .stroke(selected ? groupAccent.opacity(0.65) : Color.clear, lineWidth: 1)
                                            )
                                    )
                                Text(group.title)
                                    .font(.system(size: 10, weight: selected ? .semibold : .regular))
                                    .foregroundStyle(selected ? DuoTheme.textPrimary : DuoTheme.textSecondary)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.78)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 2)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
            }
            .scrollIndicators(.automatic)
            .overlay(alignment: .bottom) {
                LinearGradient(
                    colors: [DuoTheme.surface.opacity(0), DuoTheme.surface.opacity(0.85)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 10)
                .allowsHitTesting(false)
            }

            Divider()
                .overlay(DuoTheme.stroke)
                .padding(.horizontal, 12)

            VStack(spacing: 3) {
                railTabButton(tab: .search)
                railTabButton(tab: .history)
                railTabButton(tab: .settings)
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DuoTheme.surface.ignoresSafeArea(edges: .bottom))
    }

    private func railTabButton(tab: ShellTab) -> some View {
        let selected = activeTab == tab
        return Button {
            activeTab = tab
        } label: {
            VStack(spacing: 2) {
                Image(systemName: tab.symbolName)
                    .font(.system(size: 15, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? accent : DuoTheme.textSecondary)
                    .frame(width: 42, height: 27)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(selected ? accent.opacity(0.24) : Color.clear)
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .stroke(selected ? accent.opacity(0.65) : Color.clear, lineWidth: 1)
                            )
                    )
                Text(tab.title)
                    .font(.system(size: 10, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? DuoTheme.textPrimary : DuoTheme.textSecondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 2)
        }
        .buttonStyle(.plain)
    }

    private var unfoldedTopBar: some View {
        HStack(spacing: 12) {
            modeCapsuleButton

            if siblingModes.count > 1 {
                siblingModeStrip
            } else {
                Spacer(minLength: 0)
            }

            if currentModeInfo.needsLogin && !currentModeInfo.signedIn && currentMode != .tvbox {
                Button {
                    onOpenLogin(currentMode)
                } label: {
                    Label("登录", systemImage: "person.crop.circle.badge.exclamationmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Color.orange.opacity(0.16)))
                }
                .buttonStyle(.plain)
            }

            DuoPostureBadge(postureStore: postureStore)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(DuoTheme.surface.opacity(0.88))
        .overlay(alignment: .bottom) {
            Divider().overlay(DuoTheme.stroke)
        }
    }

    // MARK: - Shared Header Controls

    private var modeCapsuleButton: some View {
        Button {
            showModePicker = true
        } label: {
            HStack(spacing: 7) {
                Circle()
                    .fill(accent)
                    .frame(width: 8, height: 8)
                Image(systemName: ModeGroup.symbolName(for: currentMode))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(accent)
                Text(currentModeInfo.label)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DuoTheme.textPrimary)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(DuoTheme.textSecondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(
                Capsule()
                    .fill(DuoTheme.surfaceElevated)
                    .overlay(Capsule().stroke(accent.opacity(0.45), lineWidth: 1))
            )
        }
        .buttonStyle(.plain)
    }

    private var siblingModeStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(siblingModes) { mode in
                    let info = modeInfos.first(where: { $0.id == mode }) ?? ModeInfo(id: mode)
                    let selected = mode == currentMode
                    let pillAccent = DuoTheme.accentColor(for: mode, modeInfos: modeInfos)
                    Button {
                        chooseMode(mode)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: ModeGroup.symbolName(for: mode))
                                .font(.caption2)
                                .foregroundStyle(selected ? pillAccent : DuoTheme.textSecondary)
                            Text(info.label)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(selected ? DuoTheme.textPrimary : DuoTheme.textSecondary)
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(
                            Capsule()
                                .fill(selected ? pillAccent.opacity(0.24) : DuoTheme.surfaceElevated.opacity(0.75))
                                .overlay(
                                    Capsule().stroke(
                                        selected ? pillAccent.opacity(0.65) : DuoTheme.stroke,
                                        lineWidth: 1
                                    )
                                )
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, metrics.supportsSideBySide ? 2 : 14)
        }
    }

    // MARK: - Discover Body & Special Channel Routing

    @ViewBuilder
    private var discoverBody: some View {
        let tabs = feedCache.channels(for: currentMode)
        let activeChannel = feedCache.selectedChannel(for: currentMode)
        let isLoadingChannels = feedCache.loadingChannelsModes.contains(currentMode)
        let channelsNotLoadedYet = feedCache.channelsByMode[currentMode] == nil
        let channelError = feedCache.channelErrors[currentMode]

        VStack(spacing: 0) {
            if !tabs.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(tabs) { tab in
                            let selected = tab.id == activeChannel?.id
                            Button(tab.title) {
                                feedCache.selectChannel(tab, for: currentMode)
                            }
                            .buttonStyle(DuoPillButtonStyle(active: selected, accent: accent))
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }
                .background(DuoTheme.surface.opacity(0.45))
                .overlay(alignment: .bottom) {
                    Divider().overlay(DuoTheme.stroke)
                }
            }

            if tabs.isEmpty && (isLoadingChannels || (channelsNotLoadedYet && channelError == nil)) {
                VStack(spacing: 12) {
                    ProgressView().tint(accent)
                    Text("正在加载 \(currentModeInfo.label)…")
                        .font(.subheadline)
                        .foregroundStyle(DuoTheme.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let err = channelError, tabs.isEmpty {
                VStack(spacing: 12) {
                    DuoErrorBanner(
                        message: err.message,
                        action: err.action,
                        accent: accent,
                        onRetry: {
                            Task { await feedCache.ensureChannels(mode: currentMode, client: client, force: true) }
                        },
                        onOpenLogin: { onOpenLogin(currentMode) },
                        onOpenSettings: openSettings
                    )
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let channel = activeChannel {
                routedChannelView(channel: channel)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 10) {
                    Text("当前平台暂无可用频道")
                        .font(.subheadline)
                        .foregroundStyle(DuoTheme.textSecondary)
                    Button("刷新") {
                        Task { await feedCache.ensureChannels(mode: currentMode, client: client, force: true) }
                    }
                    .buttonStyle(DuoPillButtonStyle(active: true, accent: accent))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    @ViewBuilder
    private func routedChannelView(channel: ChannelTab) -> some View {
        switch channel.kind {
        case "sources":
            sourcesContent()
        case "disk":
            diskContent()
        case "live" where currentMode == .tvbox:
            liveContent()
        default:
            FeedGridView(
                client: client,
                imageLoader: imageLoader,
                mode: currentMode,
                modeInfo: currentModeInfo,
                metrics: metrics,
                channel: channel,
                cacheStore: feedCache,
                showShortFeedBanner: channel.kind == "short_feed",
                oledBlack: settings.oledBlack,
                onOpenCard: onOpenCard,
                onLaunchShortFeed: onLaunchShortFeed,
                onOpenLogin: onOpenLogin,
                onOpenSettings: openSettings,
                onOpenSources: openSourcesChannelIfAvailable
            )
        }
    }

    // MARK: - Actions

    private func chooseMode(_ mode: CoreMode) {
        if activeTab != .discover {
            activeTab = .discover
        }
        guard currentMode != mode else { return }
        onSelectMode(mode)
    }

    private func openSettings() {
        activeTab = .settings
    }

    private func openSourcesChannelIfAvailable() {
        let tabs = feedCache.channels(for: currentMode)
        if let sourcesTab = tabs.first(where: { $0.kind == "sources" }) {
            feedCache.selectChannel(sourcesTab, for: currentMode)
        }
    }

    private func applyRequestedChannelKindIfNeeded() {
        guard let kind = requestedChannelKind, !kind.isEmpty else { return }
        if activeTab != .discover {
            activeTab = .discover
        }
        let tabs = feedCache.channels(for: currentMode)
        if let match = tabs.first(where: { $0.kind == kind }) {
            feedCache.selectChannel(match, for: currentMode)
            onConsumeRequestedChannelKind?()
        } else if feedCache.channelsByMode[currentMode] != nil && !feedCache.loadingChannelsModes.contains(currentMode) {
            onConsumeRequestedChannelKind?()
        }
    }
}

public extension AppShellView where MiniBar == EmptyView {
    init(
        client: any CoreClientProtocol,
        imageLoader: any CoverImageLoaderProtocol,
        postureStore: DuoPostureStore,
        modeInfos: [ModeInfo],
        settings: CoreSettings,
        currentMode: Binding<CoreMode>,
        activeTab: Binding<ShellTab>,
        feedCache: FeedCacheStore,
        groupMemory: ModeGroupMemory,
        requestedChannelKind: String? = nil,
        onConsumeRequestedChannelKind: (() -> Void)? = nil,
        historyRefreshToken: Int = 0,
        onToast: ((String) -> Void)? = nil,
        onSelectMode: @escaping (CoreMode) -> Void,
        onOpenCard: @escaping (MediaCard, [MediaCard]) -> Void,
        onOpenLogin: @escaping (CoreMode) -> Void,
        onOpenSettingsTab: @escaping () -> Void = {},
        onLaunchShortFeed: (([MediaCard], Int) -> Void)? = nil,
        @ViewBuilder settingsContent: @escaping () -> SettingsContent,
        @ViewBuilder sourcesContent: @escaping () -> SourcesContent,
        @ViewBuilder diskContent: @escaping () -> DiskContent,
        @ViewBuilder liveContent: @escaping () -> LiveContent
    ) {
        self.init(
            client: client,
            imageLoader: imageLoader,
            postureStore: postureStore,
            modeInfos: modeInfos,
            settings: settings,
            currentMode: currentMode,
            activeTab: activeTab,
            feedCache: feedCache,
            groupMemory: groupMemory,
            requestedChannelKind: requestedChannelKind,
            onConsumeRequestedChannelKind: onConsumeRequestedChannelKind,
            historyRefreshToken: historyRefreshToken,
            onToast: onToast,
            onSelectMode: onSelectMode,
            onOpenCard: onOpenCard,
            onOpenLogin: onOpenLogin,
            onOpenSettingsTab: onOpenSettingsTab,
            onLaunchShortFeed: onLaunchShortFeed,
            settingsContent: settingsContent,
            sourcesContent: sourcesContent,
            diskContent: diskContent,
            liveContent: liveContent,
            miniAudioBar: { EmptyView() }
        )
    }
}
