import SwiftUI
import UIKit

@MainActor
private final class DuoFlowSceneDelegate: NSObject, UIWindowSceneDelegate {
    @available(iOS 27.0, *)
    func supportedInterfaceOrientations(for windowScene: UIWindowScene) -> UIInterfaceOrientationMask {
        DuoOrientationLock.supportedInterfaceOrientations
    }
}

@MainActor
private final class DuoFlowAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        if #available(iOS 27.0, *), connectingSceneSession.role == .windowApplication {
            config.delegateClass = DuoFlowSceneDelegate.self
        }
        return config
    }

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        DuoOrientationLock.supportedInterfaceOrientations
    }
}

/// Non-publishing owner so `DuoFlowApp.body` does not re-evaluate `DuoHingeHost`
/// on every `AppStore` toast, mode, or navigation update.
@MainActor
private final class AppStoreOwner: ObservableObject {
    let store = AppStore()
}

@main
public struct DuoFlowApp: App {
    @UIApplicationDelegateAdaptor(DuoFlowAppDelegate.self) private var appDelegate
    @StateObject private var owner = AppStoreOwner()
    @Environment(\.scenePhase) private var scenePhase

    public init() {}

    public var body: some Scene {
        WindowGroup {
            DuoHingeHost(postureStore: owner.store.postureStore) {
                ZStack(alignment: .bottom) {
                    RootContentView(store: owner.store)
                    ToastOverlayView(toastState: owner.store.toastState, store: owner.store)
                        .zIndex(100)
                }
            }
            .ignoresSafeArea()
            .onAppear {
                owner.store.bootstrapIfNeeded()
            }
            .onChange(of: scenePhase) { _, newPhase in
                owner.store.handleScenePhase(newPhase)
            }
            .onReceive(NotificationCenter.default.publisher(for: .duoPlaybackWillStart)) { _ in
                owner.store.playbackController?.yieldToOtherPlayback()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                owner.store.handleMemoryWarning()
            }
        }
    }
}

@MainActor
private final class ToastKeyboardState: ObservableObject {
    @Published var isKeyboardVisible = false
}

/// Non-publishing box so `ToastOverlayView.body` stays uninvalidated on keyboard transitions
/// while no toast is shown, yet `ToastPositionedBanner` sees live keyboard visibility on frame 0
/// even when the keyboard opened before the toast mounted.
@MainActor
private final class ToastKeyboardStateOwner: ObservableObject {
    let state = ToastKeyboardState()
}

private func toastBottomPadding(
    isBrowseReady: Bool,
    showsBottomTabBar: Bool,
    isMiniBarVisible: Bool,
    isKeyboardVisible: Bool
) -> CGFloat {
    if isKeyboardVisible {
        return 16
    }
    let base: CGFloat = showsBottomTabBar ? 72 : 28
    let miniBarExtra: CGFloat = (isBrowseReady && isMiniBarVisible) ? 60 : 0
    return base + miniBarExtra
}

private struct ToastOverlayView: View {
    @ObservedObject var toastState: ToastHostState
    let store: AppStore
    @StateObject private var keyboardOwner = ToastKeyboardStateOwner()

    var body: some View {
        VStack {
            Spacer(minLength: 0)
            if let toast = toastState.message {
                ToastPositionedBanner(
                    text: toast,
                    store: store,
                    postureStore: store.postureStore,
                    keyboardState: keyboardOwner.state
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .allowsHitTesting(false)
        .animation(.easeInOut(duration: 0.2), value: toastState.message)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { notification in
            let visible = DuoKeyboardMetrics.overlapHeight(from: notification) > 0
            if keyboardOwner.state.isKeyboardVisible != visible {
                keyboardOwner.state.isKeyboardVisible = visible
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            if keyboardOwner.state.isKeyboardVisible {
                keyboardOwner.state.isKeyboardVisible = false
            }
        }
    }
}

private struct ToastPositionedBanner: View {
    let text: String
    @ObservedObject var store: AppStore
    @ObservedObject var postureStore: DuoPostureStore
    @ObservedObject var keyboardState: ToastKeyboardState

    private var isBrowseReady: Bool {
        store.bootState == .ready && store.destination == .browse
    }

    private var showsBottomTabBar: Bool {
        isBrowseReady && !postureStore.effectiveMetrics.supportsSideBySide
    }

    var body: some View {
        let isKeyboardVisible = keyboardState.isKeyboardVisible
        if let miniBar = store.playbackController?.miniBarState {
            ToastMiniBarAwareBanner(
                text: text,
                isBrowseReady: isBrowseReady,
                showsBottomTabBar: showsBottomTabBar,
                isKeyboardVisible: isKeyboardVisible,
                miniBar: miniBar
            )
        } else {
            DuoToastBanner(text: text)
                .padding(
                    .bottom,
                    toastBottomPadding(
                        isBrowseReady: isBrowseReady,
                        showsBottomTabBar: showsBottomTabBar,
                        isMiniBarVisible: false,
                        isKeyboardVisible: isKeyboardVisible
                    )
                )
        }
    }
}

private struct ToastMiniBarAwareBanner: View {
    let text: String
    let isBrowseReady: Bool
    let showsBottomTabBar: Bool
    let isKeyboardVisible: Bool
    @ObservedObject var miniBar: PlaybackMiniBarState

    private var isMiniBarVisible: Bool {
        miniBar.isAudioBackgroundActive && miniBar.miniPlayerCard != nil
    }

    var body: some View {
        DuoToastBanner(text: text)
            .padding(
                .bottom,
                toastBottomPadding(
                    isBrowseReady: isBrowseReady,
                    showsBottomTabBar: showsBottomTabBar,
                    isMiniBarVisible: isMiniBarVisible,
                    isKeyboardVisible: isKeyboardVisible
                )
            )
    }
}

private enum RootModalSheet: Identifiable, Equatable {
    case login(LoginSheetRequest)
    case dynamicPost(id: UUID, card: MediaCard)

    var id: String {
        switch self {
        case .login(let req):
            return "login-\(req.id)"
        case .dynamicPost(let token, _):
            return "dynamic-\(token.uuidString)"
        }
    }
}

/// Isolates `DuoPostureStore` observation into a tiny leaf so hinge angle / HUD safe-area
/// updates never invalidate `RootContentView`, and skips posture observation entirely
/// when the user leaves screen orientation on `.automatic`.
private struct RootBaseOrientationChromeBridge: View {
    let preferredOrientation: DuoOrientationPreference
    let postureStore: DuoPostureStore

    var body: some View {
        if preferredOrientation == .automatic {
            Color.clear
                .duoChromePreferences(.default)
        } else {
            RootBaseOrientationChromeObserver(
                preferredOrientation: preferredOrientation,
                postureStore: postureStore
            )
        }
    }
}

private struct RootBaseOrientationChromeObserver: View {
    let preferredOrientation: DuoOrientationPreference
    @ObservedObject var postureStore: DuoPostureStore

    var body: some View {
        let orientation: DuoOrientationPreference = postureStore.hasLiveMetrics
            ? preferredOrientation.effectiveBaseOrientation(for: postureStore.metrics)
            : .automatic
        Color.clear
            .duoChromePreferences(
                DuoChromePreferences(
                    orientation: orientation
                )
            )
    }
}

private struct RootContentView: View {
    @ObservedObject var store: AppStore
    @State private var activeDisk: SourceEntry?

    private var activeModalSheet: Binding<RootModalSheet?> {
        Binding(
            get: {
                if let req = store.loginSheet {
                    return .login(req)
                }
                if let card = store.activeDynamicPost {
                    return .dynamicPost(id: store.activeDynamicPostToken, card: card)
                }
                return nil
            },
            set: { newValue in
                switch newValue {
                case .login(let req):
                    store.loginSheet = req
                case .dynamicPost(_, let card):
                    store.activeDynamicPost = card
                case nil:
                    if store.loginSheet != nil {
                        store.loginSheet = nil
                    }
                    if store.activeDynamicPost != nil {
                        store.activeDynamicPost = nil
                    }
                }
            }
        )
    }

    var body: some View {
        let hasReadyStageHost = store.bootState == .ready
            && store.client != nil
            && store.imageLoader != nil
            && store.playbackController != nil
        let shouldApplyBaseOrientationChrome = !hasReadyStageHost || !store.destination.ownsChromePreferences

        ZStack {
            DuoTheme.canvasBackground(oledBlack: store.settings.oledBlack)
                .ignoresSafeArea()
                .background {
                    if shouldApplyBaseOrientationChrome {
                        RootBaseOrientationChromeBridge(
                            preferredOrientation: store.preferredOrientation,
                            postureStore: store.postureStore
                        )
                    }
                }

            switch store.bootState {
            case .booting:
                BootingView()
            case .crashed(let report):
                CrashDiagnosticView(
                    report: report,
                    onStartAnyway: { store.ignoreCrashAndStart() }
                )
            case .failed(let message):
                VStack(spacing: 16) {
                    DuoErrorBanner(
                        message: "内核启动失败：\(message)",
                        action: .retry,
                        accent: DuoTheme.accentColor(for: store.currentMode, modeInfos: store.modeInfos),
                        onRetry: { store.retryStart() }
                    )
                }
                .padding()
            case .ready:
                if let client = store.client,
                   let imageLoader = store.imageLoader,
                   let playbackController = store.playbackController {
                    readyContent(
                        client: client,
                        imageLoader: imageLoader,
                        playbackController: playbackController
                    )
                }
            }
        }
        .sheet(item: activeModalSheet) { sheet in
            switch sheet {
            case .login(let req):
                if let client = store.client {
                    loginSheetView(for: req, client: client)
                }
            case .dynamicPost(_, let postCard):
                if let imageLoader = store.imageLoader {
                    BiliDynamicPostSheet(
                        card: postCard,
                        imageLoader: imageLoader,
                        modeInfos: store.modeInfos,
                        oledBlack: store.settings.oledBlack,
                        onOpenVideoCard: { videoCard in
                            guard store.activeDynamicPost != nil else { return }
                            store.activeDynamicPost = nil
                            store.openCard(videoCard)
                        },
                        onClose: { store.activeDynamicPost = nil }
                    )
                    .presentationDetents([.large])
                }
            }
        }
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder
    private func readyContent(
        client: CoreClient,
        imageLoader: CoverImageLoader,
        playbackController: PlaybackController
    ) -> some View {
        ZStack {
            AppShellView(
                client: client,
                imageLoader: imageLoader,
                postureStore: store.postureStore,
                modeInfos: store.modeInfos,
                settings: store.settings,
                currentMode: store.currentMode,
                activeTab: $store.activeTab,
                feedCache: store.feedCache,
                groupMemory: store.groupMemory,
                requestedSearchQuery: $store.requestedSearchQuery,
                requestedChannelKind: store.requestedChannelKind,
                onConsumeRequestedChannelKind: { store.consumeRequestedChannelKind() },
                historyRefreshToken: store.historyRefreshToken,
                onHistoryChanged: { store.notifyHistoryChangedFromFeed() },
                onHistoryMutated: { source, id in
                    store.notifyHistoryMutated(source: source, id: id)
                },
                onToast: { store.showToast($0) },
                onSelectMode: { store.selectMode($0) },
                onOpenCard: { card, queue in
                    let paginationChannelId: String? = (store.activeTab == .discover && card.source == store.currentMode)
                        ? store.feedCache.selectedChannel(for: card.source)?.id
                        : nil
                    store.openCard(card, queue: queue, paginationChannelId: paginationChannelId)
                },
                onOpenLogin: { mode in
                    store.openPreferredLogin(for: mode)
                },
                onOpenWebLoginWithQuery: { mode, searchQuery in
                    store.openWebLogin(for: mode, searchQuery: searchQuery)
                },
                onOpenSettingsTab: {
                    Task { await store.refreshCompanionAndAuth() }
                },
                onLaunchShortFeed: { cards, idx in
                    let paginationChannelId = store.feedCache.selectedChannel(for: store.currentMode)?.id
                    store.launchShortFeed(cards: cards, startIndex: idx, paginationChannelId: paginationChannelId)
                },
                onEnterHongguoFeed: { store.enterHongguoFeed() },
                onDislikeDouyinCard: { card in
                    await store.dislikeDouyinCard(card)
                },
                settingsContent: {
                    SettingsView(
                        client: client,
                        postureStore: store.postureStore,
                        modeInfos: store.modeInfos,
                        currentMode: store.currentMode,
                        settings: $store.settings,
                        authStatus: store.authStatus,
                        companionStatus: store.companionStatus,
                        crashReport: store.pendingCrashReport,
                        coreVersion: store.coreVersion,
                        isActive: store.activeTab == .settings && store.destination == .browse,
                        preferredOrientation: store.preferredOrientation,
                        onSettingsSaved: { store.applySavedSettings($0) },
                        onAuthChanged: {
                            Task { await store.refreshCompanionAndAuth(invalidateAllFeeds: true) }
                        },
                        onCompanionChanged: {
                            Task {
                                await store.refreshCompanionAndAuth(invalidateAllFeeds: true)
                                store.historyRefreshToken &+= 1
                            }
                        },
                        onOpenWebLogin: { store.openWebLogin(for: $0) },
                        onOpenQRLogin: { store.openQRLogin(for: $0) },
                        onDismissCrashReport: { store.dismissCrashReport() },
                        onClearModeCookies: { mode in
                            await store.clearCookiesFromBridge(for: mode)
                        },
                        onCookiesImported: { mode, cookies in
                            await store.syncCookiesToBridge(cookies, for: mode)
                        },
                        onModesChanged: {
                            Task { await store.refreshCompanionAndAuth(invalidateAllFeeds: true) }
                        },
                        onBackupImported: { mode in
                            store.feedCache.invalidate(mode: mode)
                            if mode == .hongguo { store.historyRefreshToken &+= 1 }
                        },
                        feedCache: store.feedCache,
                        onPreferredOrientationChange: { store.setPreferredOrientation($0) },
                        onToast: { store.showToast($0) }
                    )
                },
                sourcesContent: {
                    TVBoxSourcesView(
                        client: client,
                        modeInfos: store.modeInfos,
                        oledBlack: store.settings.oledBlack,
                        onOpenDisk: { entry in
                            activeDisk = entry
                            store.requestTVBoxChannel("disk")
                        },
                        onOpenLive: {
                            store.requestTVBoxChannel("live")
                        },
                        onOpenLogin: { mode in
                            store.openPreferredLogin(for: mode)
                        },
                        onOpenSettings: {
                            store.openSettingsTab()
                        },
                        onSourcesChanged: {
                            store.feedCache.invalidate(mode: .tvbox)
                        },
                        onToast: { store.showToast($0) }
                    )
                },
                diskContent: {
                    DiskBrowserView(
                        client: client,
                        imageLoader: imageLoader,
                        initialDisk: activeDisk,
                        modeInfos: store.modeInfos,
                        oledBlack: store.settings.oledBlack,
                        onOpenSources: {
                            store.requestTVBoxChannel("sources")
                        },
                        onOpenLogin: { mode in
                            store.openPreferredLogin(for: mode)
                        },
                        onOpenSettings: {
                            store.openSettingsTab()
                        },
                        onClearInitialDisk: {
                            activeDisk = nil
                        },
                        onToast: { store.showToast($0) },
                        onPlayCardWithQueue: { card, queue in
                            store.openCard(card, queue: queue)
                        }
                    )
                },
                liveContent: {
                    LiveGroupsView(
                        client: client,
                        postureStore: store.postureStore,
                        imageLoader: imageLoader,
                        modeInfos: store.modeInfos,
                        oledBlack: store.settings.oledBlack,
                        onOpenSources: {
                            store.requestTVBoxChannel("sources")
                        },
                        onOpenLogin: { mode in
                            store.openPreferredLogin(for: mode)
                        },
                        onOpenSettings: {
                            store.openSettingsTab()
                        },
                        onToast: { store.showToast($0) },
                        onPlayChannel: { channel, all in
                            store.playLiveChannel(channel, allChannels: all)
                        }
                    )
                },
                miniAudioBar: {
                    GlobalAudioMiniBar(
                        miniBar: playbackController.miniBarState,
                        controller: playbackController,
                        imageLoader: imageLoader,
                        modeInfos: store.modeInfos,
                        onOpenPlayer: { store.reopenMiniAudioPlayer() },
                        onDismiss: { store.dismissMiniAudioPlayer() }
                    )
                }
            )

            destinationOverlay(
                client: client,
                imageLoader: imageLoader,
                playbackController: playbackController
            )
        }
    }

    @ViewBuilder
    private func destinationOverlay(
        client: CoreClient,
        imageLoader: CoverImageLoader,
        playbackController: PlaybackController
    ) -> some View {
        switch store.destination {
        case .browse:
            EmptyView()
        case .detail(let card):
            DetailView(
                card: card,
                client: client,
                cachedAuth: store.authStatus,
                imageLoader: imageLoader,
                postureStore: store.postureStore,
                modeInfos: store.modeInfos,
                oledBlack: store.settings.oledBlack,
                onPlay: { targetCard, req, startAtSec in
                    store.playFromDetail(card: targetCard, request: req, startAtSec: startAtSec)
                },
                onRead: { book, itemId in
                    store.openReader(book: book, itemId: itemId)
                },
                onSelectRelated: { related in
                    store.openCard(related, queue: [related])
                },
                onSearchTopic: { topic in store.searchTopic(topic, in: card.source) },
                onOpenLogin: { mode in
                    store.openPreferredLogin(for: mode)
                },
                onOpenSettings: {
                    store.openSettingsTab()
                },
                onToast: { store.showToast($0) },
                onDidMutateCollection: { mode in
                    store.feedCache.invalidate(mode: mode)
                },
                onClose: {
                    store.popDestination()
                }
            )
            .id("detail-\(store.destinationTransitionID)-\(card.source.id)-\(card.id)")
            .transition(.opacity)
            .zIndex(20)
        case .creator(let card):
            CreatorProfileView(
                card: card,
                client: client,
                imageLoader: imageLoader,
                postureStore: store.postureStore,
                cacheStore: store.feedCache,
                modeInfos: store.modeInfos,
                oledBlack: store.settings.oledBlack,
                onOpenCard: { targetCard, queue in
                    store.openCard(targetCard, queue: queue, paginationChannelId: card.creatorChannelId)
                },
                onOpenLogin: { mode in
                    store.openPreferredLogin(for: mode)
                },
                onOpenSettings: {
                    store.openSettingsTab()
                },
                onToast: { store.showToast($0) },
                onDidFollowChanged: { mode in
                    store.handleCreatorFollowChanged(for: mode)
                },
                onClose: {
                    store.popDestination()
                }
            )
            .id("creator-\(store.destinationTransitionID)-\(card.source.id)-\(card.creatorAuthorId)")
            .transition(.opacity)
            .zIndex(20)
        case .shortFeed(let cards, let startIndex, let initialRequest, let startAtSec, let paginationChannelId):
            let loadMoreCards: (@MainActor () async -> ShortFeedPageResult?)? = {
                guard let channelId = paginationChannelId,
                      !channelId.isEmpty,
                      let mode = cards.first?.source,
                      AppStore.supportsShortFeedQueue(cards: cards, initialRequest: initialRequest, channelId: channelId) else {
                    return nil
                }
                return {
                    await store.loadShortFeedPage(mode: mode, channelId: channelId)
                }
            }()
            ShortFeedStage(
                cards: cards,
                startIndex: startIndex,
                paginationChannelId: paginationChannelId,
                initialRequest: initialRequest,
                restoredRequest: store.shortFeedPiPRequest,
                startAtSec: startAtSec,
                controller: playbackController,
                postureStore: store.postureStore,
                imageLoader: imageLoader,
                modeInfos: store.modeInfos,
                settings: store.settings,
                onClose: { store.closeStage() },
                onSelectCard: { selected in
                    store.openDetailFromShortFeed(selected)
                },
                onSelectHongguoEpisode: { card, request in
                    store.openHongguoEpisodeFromFeed(card, request: request)
                },
                onSettingsChange: { store.saveInlineSettings($0) },
                onLoadMoreCards: loadMoreCards,
                onOpenLogin: { mode in
                    store.openPreferredLogin(for: mode)
                },
                onOpenSettings: {
                    store.openSettingsTab()
                },
                canDislikeDouyin: store.canShowDouyinDislike(channelId: paginationChannelId),
                onRefreshDouyinRecommend: {
                    await store.refreshDouyinRecommendForShortFeed(channelId: paginationChannelId)
                },
                onDislikeDouyinCard: { card in
                    await store.dislikeDouyinCard(card)
                },
                defaultOrientation: store.preferredOrientation
            )
            .id("short-\(store.destinationTransitionID)")
            .transition(.opacity)
            .zIndex(30)
        case .longPlayer(let card, let initialRequest, let queue, let startAtSec):
            LongPlayerStage(
                card: card,
                initialRequest: initialRequest,
                queue: queue,
                startAtSec: startAtSec,
                controller: playbackController,
                postureStore: store.postureStore,
                imageLoader: imageLoader,
                modeInfos: store.modeInfos,
                settings: store.settings,
                onClose: { store.closeStage() },
                onSettingsChange: { store.saveInlineSettings($0) },
                onOpenLogin: { mode in
                    store.openPreferredLogin(for: mode)
                },
                onOpenSettings: {
                    store.openSettingsTab()
                },
                defaultOrientation: store.preferredOrientation
            )
            .id("long-\(store.destinationTransitionID)-\(card.source.id)-\(card.id)")
            .transition(.opacity)
            .zIndex(30)
        case .audioPlayer(let card, let initialRequest, let startAtSec):
            AudioPlayerStage(
                card: card,
                initialRequest: initialRequest,
                startAtSec: startAtSec,
                controller: playbackController,
                postureStore: store.postureStore,
                imageLoader: imageLoader,
                modeInfos: store.modeInfos,
                settings: store.settings,
                onClose: { store.closeStage() },
                onSettingsChange: { store.saveInlineSettings($0) },
                onOpenLogin: { mode in
                    store.openPreferredLogin(for: mode)
                },
                onOpenSettings: {
                    store.openSettingsTab()
                },
                defaultOrientation: store.preferredOrientation
            )
            .id("audio-\(store.destinationTransitionID)-\(card.source.id)-\(card.id)")
            .transition(.opacity)
            .zIndex(30)
        case .reader(let book, let initialItemId):
            ReaderView(
                book: book,
                initialItemId: initialItemId,
                client: client,
                imageLoader: imageLoader,
                cachedAuth: store.authStatus,
                postureStore: store.postureStore,
                oledBlack: store.settings.oledBlack,
                onOpenTOC: {
                    store.feedCache.invalidate(mode: book.source)
                    store.openTOCFromReader(book: book)
                },
                onOpenLogin: { mode in
                    store.openPreferredLogin(for: mode)
                },
                onOpenSettings: {
                    store.openSettingsTab()
                },
                onToast: { store.showToast($0) },
                onClose: {
                    store.feedCache.invalidate(mode: book.source)
                    store.closeStage()
                },
                onNarrationActivity: { store.narrationActivityChanged($0) },
                defaultOrientation: store.preferredOrientation
            )
            .id("reader-\(store.destinationTransitionID)-\(book.id)")
            .transition(.opacity)
            .zIndex(30)
        }
    }

    @ViewBuilder
    private func loginSheetView(for req: LoginSheetRequest, client: CoreClient) -> some View {
        switch req {
        case .web(let site, let searchQuery):
            WebLoginSheet(
                site: site,
                initialURL: WebLoginSheet.initialURL(for: site, searchQuery: searchQuery),
                client: client,
                modeInfos: store.modeInfos,
                oledBlack: store.settings.oledBlack,
                proxyURL: store.webLoginProxy(for: site.mode),
                onCookiesCaptured: { cookies in
                    await store.syncCookiesToBridge(cookies, for: site.mode)
                },
                onSuccess: {
                    store.loginSheet = nil
                    Task { await store.refreshCompanionAndAuth(invalidateMode: site.mode) }
                    let label = store.modeInfos.first(where: { $0.id == site.mode })?.label ?? site.mode.fallbackLabel
                    store.showToast("\(label) 登录成功")
                },
                onDismiss: { store.loginSheet = nil }
            )
        case .qr(let mode, let label):
            QRLoginSheet(
                mode: mode,
                modeLabel: label,
                client: client,
                modeInfos: store.modeInfos,
                oledBlack: store.settings.oledBlack,
                onSuccess: {
                    store.loginSheet = nil
                    Task { await store.refreshCompanionAndAuth(invalidateMode: mode) }
                    store.showToast("\(label) 登录成功")
                },
                onDismiss: { store.loginSheet = nil }
            )
        case .cookie(let mode, let label):
            CookieImportSheet(
                mode: mode,
                modeLabel: label,
                client: client,
                modeInfos: store.modeInfos,
                oledBlack: store.settings.oledBlack,
                onCookiesImported: { cookies in
                    await store.syncCookiesToBridge(cookies, for: mode)
                },
                onSuccess: {
                    store.loginSheet = nil
                    Task { await store.refreshCompanionAndAuth(invalidateMode: mode) }
                    store.showToast("\(label) Cookie 导入成功")
                },
                onDismiss: { store.loginSheet = nil }
            )
        }
    }
}

private struct GlobalAudioMiniBar: View {
    @ObservedObject var miniBar: PlaybackMiniBarState
    let controller: PlaybackController
    let imageLoader: any CoverImageLoaderProtocol
    let modeInfos: [ModeInfo]
    let onOpenPlayer: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        if miniBar.isAudioBackgroundActive, let card = miniBar.miniPlayerCard {
            let accent = DuoTheme.accentColor(for: card.source, modeInfos: modeInfos)
            HStack(spacing: 10) {
                Button(action: onOpenPlayer) {
                    HStack(spacing: 10) {
                        CoverAsyncImage(
                            urlString: card.cover,
                            source: card.source,
                            loader: imageLoader
                        )
                        .frame(width: 38, height: 38)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                        VStack(alignment: .leading, spacing: 2) {
                            Text(miniBar.title.isEmpty ? card.title : miniBar.title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(DuoTheme.textPrimary)
                                .lineLimit(1)
                            Text(subtitleText(card: card))
                                .font(.caption2)
                                .foregroundStyle(DuoTheme.textSecondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                HStack(spacing: 2) {
                    Button {
                        controller.togglePlayPause()
                    } label: {
                        Image(systemName: miniBar.showsPauseControl ? "pause.fill" : "play.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(DuoTheme.textPrimary)
                            .frame(width: 34, height: 34)
                            .background(Circle().fill(accent.opacity(0.24)))
                            .frame(minWidth: 40, minHeight: 40)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(miniBar.showsPauseControl ? "暂停" : "播放")

                    if miniBar.hasEpisodeQueue {
                        Button {
                            controller.advanceBackgroundEpisode(delta: 1)
                        } label: {
                            Image(systemName: "forward.end.fill")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(DuoTheme.textPrimary)
                                .frame(minWidth: 40, minHeight: 40)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("下一集")
                    }

                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(DuoTheme.textSecondary)
                            .frame(minWidth: 40, minHeight: 40)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭后台播放")
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, 6)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(DuoTheme.surfaceElevated)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(accent.opacity(0.35), lineWidth: 1)
                    )
            )
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func subtitleText(card: MediaCard) -> String {
        if !miniBar.subtitle.isEmpty {
            return miniBar.subtitle
        }
        if !card.author.isEmpty {
            return card.author
        }
        return miniBar.showsPauseControl ? "后台播放中" : "已暂停"
    }
}

private struct BootingView: View {
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "play.rectangle.on.rectangle.fill")
                .font(.system(size: 46))
                .foregroundStyle(DuoTheme.accent)
            Text("DuoFlow")
                .font(.title2.bold())
                .foregroundStyle(DuoTheme.textPrimary)
            ProgressView()
                .tint(DuoTheme.accent)
            Text("正在启动本地纯 Go 核心…")
                .font(.footnote)
                .foregroundStyle(DuoTheme.textSecondary)
        }
    }
}

private struct CrashDiagnosticView: View {
    let report: CoreCrashReport
    let onStartAnyway: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("上次启动在「\(report.stage)」阶段异常退出，已拦截防止反复闪退。")
                        .font(.subheadline)
                        .foregroundStyle(DuoTheme.warning)

                    if !report.crashLog.isEmpty {
                        Text("Go Crash Log")
                            .font(.headline)
                            .foregroundStyle(DuoTheme.textPrimary)
                        Text(report.crashLog)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(DuoTheme.textSecondary)
                            .textSelection(.enabled)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(DuoTheme.surface))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(DuoTheme.stroke, lineWidth: 1))
                    }

                    if !report.stderrTail.isEmpty {
                        Text("Stderr Tail")
                            .font(.headline)
                            .foregroundStyle(DuoTheme.textPrimary)
                        Text(report.stderrTail)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(DuoTheme.textSecondary)
                            .textSelection(.enabled)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(DuoTheme.surface))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(DuoTheme.stroke, lineWidth: 1))
                    }

                    Button("清除诊断标记并继续启动", action: onStartAnyway)
                        .buttonStyle(DuoPillButtonStyle(active: true))
                        .padding(.top, 8)
                }
                .padding()
            }
            .background(DuoTheme.background.ignoresSafeArea())
            .scrollContentBackground(.hidden)
            .navigationTitle("启动崩溃诊断")
        }
    }
}
