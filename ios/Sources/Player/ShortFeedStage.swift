import AVFoundation
import SwiftUI

/// Vertical short-video feed stage (Douyin / TikTok / Hongguo / vertical plugins) with iPhone Duo adaptive postures:
/// - **Folded**: Full-bleed vertical swipe feed, long-press 2× boost, single-tap HUD toggle, double-tap play/pause & ±10s seek, auto-hiding screen lock, floating dock & sheets.
/// - **Unfolded**: `DuoSplitContainer` with uninterrupted video on left/top and live 评论/选集/信息与画质 panel on right/bottom, plus real Full-Cinema mode.
/// - **Tabletop**: `DuoSplitContainer` with clean top video stage and scrollable bottom touch transport deck.
public struct ShortFeedStage: View {
    public let cards: [MediaCard]
    public let startIndex: Int
    public let initialRequest: PlayRequest?
    public let startAtSec: Double?
    @ObservedObject public var controller: PlaybackController
    @ObservedObject public var postureStore: DuoPostureStore
    public let imageLoader: any CoverImageLoaderProtocol
    public let modeInfos: [ModeInfo]
    public let settings: CoreSettings
    public let onClose: () -> Void
    public let onSelectCard: (MediaCard) -> Void
    public let onSettingsChange: (CoreSettings) -> Void
    public let onLoadMoreCards: (() async -> [MediaCard])?
    public let onOpenLogin: ((CoreMode) -> Void)?
    public let onOpenSettings: (() -> Void)?

    private enum SideTab: String, CaseIterable, Identifiable {
        case comments = "评论"
        case episodes = "选集"
        case info = "信息与画质"

        var id: String { rawValue }
    }

    private enum ActiveSheet: Identifiable {
        case comments
        case episodes
        case qualitySpeed
        case route
        case subtitle
        case danmaku
        case externalPlayer

        var id: Int {
            switch self {
            case .comments: return 0
            case .episodes: return 1
            case .qualitySpeed: return 2
            case .route: return 3
            case .subtitle: return 4
            case .danmaku: return 5
            case .externalPlayer: return 6
            }
        }
    }

    @State private var feedCards: [MediaCard]
    @State private var currentIndex: Int
    @State private var hasConsumedInitialRequest: Bool = false
    @State private var isLoadingMoreCards: Bool = false
    @State private var paginationExhausted: Bool = false
    @State private var paginationTask: Task<Void, Never>?
    @State private var showHUD: Bool = true
    @State private var isFullCinema: Bool = false
    @State private var forceAspectFill: Bool? = nil
    @State private var sessionPreferredQuality: String? = nil
    @State private var lockState: PlayerTouchLock = .open
    @State private var isScrubbing: Bool = false
    @State private var hudHideTask: Task<Void, Never>?
    @State private var gestureOverlay: PlayerGestureOverlayState?
    @State private var gestureBadgeHideTask: Task<Void, Never>?
    @State private var lastTapClock: CFTimeInterval = 0
    @State private var lastTapLocation: CGPoint = .zero
    @State private var preTapShowHUD: Bool = true
    @State private var selectedSideTab: SideTab = .comments
    @State private var activeSheet: ActiveSheet?
    @State private var suppressSwipeEnd: Bool = false
    @State private var isSwipingVertically: Bool = false
    @State private var dragOffsetY: CGFloat = 0
    @State private var lastBoostEndedClock: CFTimeInterval = 0
    @StateObject private var settingsBuffer = PlayerDebouncedSettingsBuffer()

    @GestureState private var isHoldBoosting: Bool = false

    public init(
        cards: [MediaCard],
        startIndex: Int,
        initialRequest: PlayRequest? = nil,
        startAtSec: Double? = nil,
        controller: PlaybackController,
        postureStore: DuoPostureStore,
        imageLoader: any CoverImageLoaderProtocol,
        modeInfos: [ModeInfo] = [],
        settings: CoreSettings,
        onClose: @escaping () -> Void,
        onSelectCard: @escaping (MediaCard) -> Void,
        onSettingsChange: @escaping (CoreSettings) -> Void,
        onLoadMoreCards: (() async -> [MediaCard])? = nil,
        onOpenLogin: ((CoreMode) -> Void)? = nil,
        onOpenSettings: (() -> Void)? = nil
    ) {
        self.cards = cards
        self.startIndex = startIndex
        self.initialRequest = initialRequest
        self.startAtSec = startAtSec
        self.controller = controller
        self.postureStore = postureStore
        self.imageLoader = imageLoader
        self.modeInfos = modeInfos
        self.settings = settings
        self.onClose = onClose
        self.onSelectCard = onSelectCard
        self.onSettingsChange = onSettingsChange
        self.onLoadMoreCards = onLoadMoreCards
        self.onOpenLogin = onOpenLogin
        self.onOpenSettings = onOpenSettings
        let clamped = cards.isEmpty ? 0 : min(max(startIndex, 0), cards.count - 1)
        _feedCards = State(initialValue: cards)
        _currentIndex = State(initialValue: clamped)
        let preferEpisodes = cards.count <= 1 && ((cards.first?.totalEpisodes ?? 0) > 1 || (initialRequest?.episodeIndex ?? 0) > 0)
        _selectedSideTab = State(initialValue: preferEpisodes ? .episodes : .comments)
    }

    private var effectiveSettings: CoreSettings {
        settingsBuffer.effectiveSettings(base: settings)
    }

    private var currentCard: MediaCard? {
        guard feedCards.indices.contains(currentIndex) else { return nil }
        return feedCards[currentIndex]
    }

    private var activeSource: CoreMode {
        currentCard?.source ?? .douyin
    }

    private var accent: Color {
        DuoTheme.accentColor(for: activeSource, modeInfos: modeInfos)
    }

    private var onAccent: Color {
        DuoTheme.onAccentColor(for: activeSource, modeInfos: modeInfos)
    }

    private var activeVideoAspect: CGFloat {
        let natural = controller.videoNaturalSize
        if natural.width > 0 && natural.height > 0 {
            return natural.width / natural.height
        }
        if let s = controller.session {
            if s.aspectRatio > 0 {
                return CGFloat(s.aspectRatio)
            }
            if let card = currentCard, card.isVertical == s.isVertical {
                return card.aspectRatioValue
            }
            return s.isVertical ? (9.0 / 16.0) : (16.0 / 9.0)
        }
        return currentCard?.aspectRatioValue ?? (9.0 / 16.0)
    }

    private var isLive: Bool {
        controller.session?.isLive ?? currentCard?.isLive ?? false
    }

    public var body: some View {
        let metrics = postureStore.effectiveMetrics
        let baseSplitShowsSecondary = DuoSplitGeometry.resolve(
            metrics: metrics,
            containerSize: metrics.containerSize,
            splitRatio: 0.56
        ).showsSecondary
        let canToggleFullCinema = baseSplitShowsSecondary && !metrics.isTabletop
        let effectiveShowHUD = showHUD || controller.errorMessage != nil
        let isFullscreenActive = (canToggleFullCinema && isFullCinema)
            || (!baseSplitShowsSecondary && !metrics.isTabletop && !effectiveShowHUD)

        ZStack {
            DuoTheme.canvasBackground(oledBlack: effectiveSettings.oledBlack)
                .ignoresSafeArea()

            if feedCards.isEmpty {
                emptyFeedState
            } else {
                // Single unconditional DuoSplitContainer keeping AVPlayerSurface permanently at slot 0.
                DuoSplitContainer(
                    metrics: metrics,
                    splitRatio: 0.56,
                    hideSecondaryInSplit: canToggleFullCinema && isFullCinema
                ) {
                    videoSurfaceStage(
                        metrics: metrics,
                        canToggleFullCinema: canToggleFullCinema,
                        isFullscreenActive: isFullscreenActive
                    )
                } secondary: {
                    if metrics.isTabletop {
                        tabletopTouchDeck
                    } else {
                        unfoldedSidePanel
                    }
                }
                .ignoresSafeArea(isFullscreenActive ? .all : [])
            }

            PlayerStageToastOverlay(controller: controller)
        }
        .preferredColorScheme(.dark)
        .duoChromePreferences(
            DuoChromePreferences(
                prefersStatusBarHidden: isFullscreenActive,
                prefersHomeIndicatorAutoHidden: isFullscreenActive,
                deferSystemGestures: isFullscreenActive,
                orientation: .automatic,
                disableVerticalBar: true
            )
        )
        .task(id: "\(currentIndex)|\(currentCard?.uniqueKey ?? "")") {
            forceAspectFill = nil
            await loadCurrentCard()
            triggerPaginationIfNeeded()
        }
        .onAppear {
            wireControllerCallbacks()
            scheduleHUDAutoHide()
        }
        .onChange(of: controller.errorMessage) { _, err in
            if err != nil {
                hudHideTask?.cancel()
                showHUD = true
            }
        }
        .onChange(of: controller.isPlaying) { _, playing in
            if !playing && !controller.isBuffering && !controller.isLoading {
                hudHideTask?.cancel()
                showHUD = true
            } else if playing && showHUD {
                scheduleHUDAutoHide()
            }
        }
        .onChange(of: activeSheet?.id) { _, sheetId in
            if sheetId != nil {
                hudHideTask?.cancel()
            } else if showHUD {
                scheduleHUDAutoHide()
            }
        }
        .onChange(of: canToggleFullCinema) { _, canToggle in
            if !canToggle && isFullCinema {
                isFullCinema = false
            }
        }
        .onChange(of: cards) { _, incoming in
            syncExternalCards(incoming)
        }
        .onChange(of: feedCards.count) { _, newCount in
            if newCount == 0 {
                currentIndex = 0
            } else {
                let clamped = min(max(currentIndex, 0), newCount - 1)
                if clamped != currentIndex {
                    currentIndex = clamped
                }
            }
            wireControllerCallbacks()
        }
        .onChange(of: settings) { _, newValue in
            if !settingsBuffer.hasPendingDraft {
                controller.applySettings(newValue)
            }
        }
        .onChange(of: selectedSideTab) { _, tab in
            if tab == .comments && controller.comments.isEmpty && !controller.isLoadingComments {
                Task { await controller.loadComments(reset: true) }
            }
        }
        .onChange(of: isHoldBoosting) { _, boosting in
            if boosting && !isLive && !isSwipingVertically {
                suppressSwipeEnd = true
                if dragOffsetY != 0 {
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.85)) {
                        dragOffsetY = 0
                    }
                }
                controller.setBoost2x(true)
            } else if !boosting {
                if controller.isBoosted2x {
                    lastBoostEndedClock = ProcessInfo.processInfo.systemUptime
                }
                controller.setBoost2x(false)
                DispatchQueue.main.async {
                    suppressSwipeEnd = false
                }
            }
        }
        .onDisappear {
            flushPendingSliderSettings()
            paginationTask?.cancel()
            paginationTask = nil
            isLoadingMoreCards = false
            hudHideTask?.cancel()
            hudHideTask = nil
            gestureBadgeHideTask?.cancel()
            gestureBadgeHideTask = nil
            controller.setBoost2x(false)
            controller.onPlaybackEnded = nil
            controller.canAutoAdvanceNext = nil
            controller.onRemoteNextTrack = nil
            controller.onRemotePreviousTrack = nil
        }
        .sheet(item: $activeSheet, onDismiss: { flushPendingSliderSettings() }) { sheet in
            sheetView(for: sheet)
        }
    }

    // MARK: - Unconditional Video Stage (Slot 0 across Folded / Unfolded / Tabletop)

    private func videoSurfaceStage(
        metrics: DuoLayoutMetrics,
        canToggleFullCinema: Bool,
        isFullscreenActive: Bool
    ) -> some View {
        let isFolded = !canToggleFullCinema && !metrics.isTabletop
        let effectiveShowHUD = showHUD || controller.errorMessage != nil
        let showFloatingDock = isFolded && effectiveShowHUD && !lockState.isLocked
        let showBottomControls = !metrics.isTabletop && effectiveShowHUD && !lockState.isLocked
        let showTopChrome = !lockState.isLocked && (effectiveShowHUD || metrics.isTabletop)
        let danmakuSupported = controller.session?.danmaku.supported ?? false
        let hasSubtitles = !(controller.session?.subtitles.isEmpty ?? true)
        let hasRoutes = (controller.session?.routes.count ?? 0) > 1
        let topSafePad: CGFloat = isFullscreenActive ? max(10, metrics.safeAreaInsets.top) : 10
        let bottomSafePad: CGFloat = isFullscreenActive ? max(10, metrics.safeAreaInsets.bottom) : 10

        return GeometryReader { geo in
            let isCompactTopBar = geo.size.width < 430
            let gravity = resolvedVideoGravity(for: geo.size, isTabletop: metrics.isTabletop)

            ZStack {
                Color.black

                // First-frame shutter backdrop: stays visible until AVPlayerLayer renders its first frame.
                if let card = currentCard, !card.cover.isEmpty, !controller.hasRenderedFirstFrame {
                    CoverAsyncImage(
                        urlString: card.cover,
                        source: card.source,
                        loader: imageLoader,
                        contentMode: gravity == .resizeAspectFill ? .fill : .fit
                    )
                    .opacity(0.75)
                }

                // Always mounted unconditionally at the same structural position.
                AVPlayerSurface(
                    player: controller.player,
                    videoGravity: gravity,
                    allowsPictureInPicture: true,
                    onAttachPiP: { pip in
                        controller.attachPiPController(pip)
                    },
                    onDetachPiP: { pip in
                        controller.detachPiPController(pip)
                    },
                    onReadyForDisplayChanged: { ready in
                        controller.setSurfaceReadyForDisplay(ready)
                    }
                )
                .offset(y: metrics.isTabletop ? 0 : dragOffsetY)

                // Silky 60/120fps Danmaku & 10Hz Subtitle overlays bounded to video rect with stable topInset.
                DanmakuOverlay(
                    engine: controller.danmakuEngine,
                    isPlaying: controller.isPlaying,
                    isBuffering: controller.isBuffering,
                    isLive: isLive,
                    isSupported: danmakuSupported,
                    playbackRate: controller.isBoosted2x ? 2.0 : Double(controller.playbackRate),
                    topInset: 12,
                    videoAspectRatio: activeVideoAspect,
                    videoGravity: gravity,
                    timeProvider: { controller.livePlaybackTimeSec() }
                )

                SubtitleOverlay(
                    cues: controller.subtitleCues,
                    currentTimeSec: controller.currentTimeSec,
                    enabled: effectiveSettings.subtitles,
                    bilingual: effectiveSettings.subtitleBilingual,
                    isBilingualTrack: controller.selectedSubtitleTrack?.bilingual ?? false,
                    fontScale: effectiveSettings.subtitleSize,
                    bottomPadding: subtitleBottomPadding(isFolded: isFolded, isTabletop: metrics.isTabletop) + (isFullscreenActive ? metrics.safeAreaInsets.bottom : 0),
                    isPlaying: controller.isActivelyAdvancing,
                    progressState: controller.progressState,
                    timeProvider: { controller.livePlaybackTimeSec() }
                )

                // Touch gestures (disabled in Tabletop where bottom deck takes over, or when screen-locked).
                if !metrics.isTabletop && !lockState.isLocked {
                    gestureCatcherLayer(stageSize: geo.size)
                }

                // Paused center play button.
                if !metrics.isTabletop
                    && !lockState.isLocked
                    && !controller.showsPauseControl
                    && !controller.isLoading
                    && !controller.isBuffering
                    && controller.errorMessage == nil
                {
                    Button {
                        controller.togglePlayPause()
                        scheduleHUDAutoHide()
                    } label: {
                        Image(systemName: "play.fill")
                            .font(.system(size: 34))
                            .foregroundStyle(.white.opacity(0.92))
                            .padding(20)
                            .background(Circle().fill(Color.black.opacity(0.52)))
                    }
                    .buttonStyle(.plain)
                }

                if controller.isLoading || controller.isBuffering {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(1.15)
                }

                if controller.isBoosted2x {
                    PlayerBoost2xBadge(topPadding: topSafePad + 44)
                }

                if let gestureOverlay {
                    PlayerGestureOverlayBadge(state: gestureOverlay, accent: accent)
                        .transition(.opacity)
                }

                if let errorMessage = controller.errorMessage {
                    PlayerErrorOverlay(
                        message: errorMessage,
                        action: controller.errorAction,
                        accent: accent,
                        needsExternalPlayer: controller.needsExternalPlayer,
                        onRetry: { Task { await retryCurrentCard() } },
                        onOpenLogin: onOpenLogin.map { cb in { cb(activeSource) } },
                        onOpenSettings: onOpenSettings,
                        onOpenExternalPlayer: { activeSheet = .externalPlayer }
                    )
                    .padding(20)
                }

                // Top chrome bar (hides cleanly on single tap just like LongPlayerStage; always reachable in Tabletop or on tap).
                if showTopChrome {
                    VStack {
                        HStack(spacing: isCompactTopBar ? 2 : 4) {
                            closeCircleButton
                            indexCounterPill
                            Spacer(minLength: 4)
                            if !metrics.isTabletop {
                                if danmakuSupported {
                                    if isCompactTopBar {
                                        PlayerCircleIconButton(
                                            systemName: effectiveSettings.danmaku ? "text.bubble.fill" : "text.bubble",
                                            foreground: effectiveSettings.danmaku ? accent : .white.opacity(0.75),
                                            accessibilityLabel: effectiveSettings.danmaku ? "关闭弹幕" : "开启弹幕"
                                        ) {
                                            toggleDanmaku()
                                            scheduleHUDAutoHide()
                                        }
                                    } else {
                                        Button {
                                            toggleDanmaku()
                                            scheduleHUDAutoHide()
                                        } label: {
                                            HStack(spacing: 4) {
                                                Image(systemName: effectiveSettings.danmaku ? "text.bubble.fill" : "text.bubble")
                                                Text(effectiveSettings.danmaku ? "弹幕开" : "弹幕关")
                                            }
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(effectiveSettings.danmaku ? accent : .white.opacity(0.75))
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 8)
                                            .background(Capsule().fill(Color.black.opacity(0.52)))
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel(effectiveSettings.danmaku ? "关闭弹幕" : "开启弹幕")
                                    }
                                }

                                if hasSubtitles {
                                    PlayerCircleIconButton(
                                        systemName: effectiveSettings.subtitles ? "captions.bubble.fill" : "captions.bubble",
                                        foreground: effectiveSettings.subtitles ? accent : .white,
                                        accessibilityLabel: "字幕设置"
                                    ) {
                                        activeSheet = .subtitle
                                    }
                                }

                                if controller.isPiPSupported {
                                    PlayerCircleIconButton(
                                        systemName: controller.isPiPActive ? "pip.exit" : "pip.enter",
                                        accessibilityLabel: "画中画"
                                    ) {
                                        controller.togglePiP()
                                    }
                                }

                                if canToggleFullCinema {
                                    if isCompactTopBar {
                                        PlayerCircleIconButton(
                                            systemName: isFullCinema ? "sidebar.right" : "arrow.up.left.and.arrow.down.right",
                                            accessibilityLabel: isFullCinema ? "退出全屏并显示侧栏" : "全屏播放"
                                        ) {
                                            withAnimation(.easeInOut(duration: 0.22)) {
                                                isFullCinema.toggle()
                                            }
                                            scheduleHUDAutoHide()
                                        }
                                    } else {
                                        Button {
                                            withAnimation(.easeInOut(duration: 0.22)) {
                                                isFullCinema.toggle()
                                            }
                                            scheduleHUDAutoHide()
                                        } label: {
                                            HStack(spacing: 5) {
                                                Image(systemName: isFullCinema ? "sidebar.right" : "arrow.up.left.and.arrow.down.right")
                                                Text(isFullCinema ? "显示侧栏" : "全屏")
                                            }
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 11)
                                            .padding(.vertical, 8)
                                            .background(Capsule().fill(Color.black.opacity(0.52)))
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel(isFullCinema ? "退出全屏并显示侧栏" : "全屏播放")
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.top, topSafePad)
                        Spacer()
                    }
                    .transition(.opacity)
                }

                // Bottom metadata, floating right action dock (Folded), and scrub bar.
                if showBottomControls {
                    VStack(spacing: 8) {
                        Spacer(minLength: 0)

                        if showFloatingDock {
                            HStack(alignment: .bottom, spacing: 10) {
                                VStack(alignment: .leading, spacing: 5) {
                                    if !displayAuthor.isEmpty {
                                        Text("@\(displayAuthor)")
                                            .font(.subheadline.weight(.bold))
                                            .foregroundStyle(.white)
                                            .shadow(color: .black.opacity(0.65), radius: 2, y: 1)
                                    }
                                    Text(displayTitle)
                                        .font(.subheadline)
                                        .foregroundStyle(.white.opacity(0.94))
                                        .lineLimit(3)
                                        .shadow(color: .black.opacity(0.65), radius: 2, y: 1)
                                    if let subtitle = controller.session?.subtitle, !subtitle.isEmpty {
                                        Text(subtitle)
                                            .font(.caption)
                                            .foregroundStyle(.white.opacity(0.78))
                                            .lineLimit(1)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)

                                floatingActionDock(maxHeight: max(180, geo.size.height * 0.50))
                            }
                            .padding(.horizontal, 14)
                        } else {
                            // Unfolded or Full-Cinema bottom bar (NO duplicate fullscreen button; full quick drawers in cinema).
                            VStack(spacing: 8) {
                                HStack(spacing: 8) {
                                    PlayerCircleIconButton(
                                        systemName: controller.showsPauseControl ? "pause.fill" : "play.fill",
                                        font: .footnote.weight(.bold),
                                        accessibilityLabel: controller.showsPauseControl ? "暂停" : "播放"
                                    ) {
                                        controller.togglePlayPause()
                                    }

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(displayTitle)
                                            .font(.footnote.weight(.semibold))
                                            .foregroundStyle(.white)
                                            .lineLimit(1)
                                        if let subtitle = controller.session?.subtitle, !subtitle.isEmpty {
                                            Text(subtitle)
                                                .font(.caption2)
                                                .foregroundStyle(.white.opacity(0.72))
                                                .lineLimit(1)
                                        }
                                    }

                                    Spacer(minLength: 4)

                                    ScrollView(.horizontal, showsIndicators: false) {
                                        HStack(spacing: 6) {
                                            if isFullCinema {
                                                let actions = controller.session?.actions ?? PlayActions()
                                                if actions.canLike {
                                                    cinemaPillButton(
                                                        icon: actions.liked ? "heart.fill" : "heart",
                                                        label: actions.likeCount > 0 ? DuoFormatters.count(actions.likeCount) : "赞",
                                                        tint: actions.liked ? accent : .white
                                                    ) {
                                                        Task { await controller.toggleInteraction(.like) }
                                                    }
                                                }
                                                if actions.canCollect {
                                                    cinemaPillButton(
                                                        icon: actions.collected ? "star.fill" : "star",
                                                        label: actions.collected ? "已藏" : "收藏",
                                                        tint: actions.collected ? accent : .white
                                                    ) {
                                                        Task { await controller.toggleInteraction(.collect) }
                                                    }
                                                }
                                                cinemaPillButton(icon: "bubble.right.fill", label: "评论", tint: .white) {
                                                    activeSheet = .comments
                                                    Task { await controller.loadComments(reset: controller.comments.isEmpty) }
                                                }
                                                if hasEpisodes || feedCards.count > 1 {
                                                    cinemaPillButton(icon: "list.number", label: "选集", tint: .white) {
                                                        activeSheet = .episodes
                                                    }
                                                }
                                                if hasRoutes {
                                                    cinemaPillButton(icon: "point.3.connected.trianglepath.dotted", label: "线路", tint: .white) {
                                                        activeSheet = .route
                                                    }
                                                }
                                                if danmakuSupported {
                                                    cinemaPillButton(icon: "text.bubble", label: "弹幕设置", tint: effectiveSettings.danmaku ? accent : .white) {
                                                        activeSheet = .danmaku
                                                    }
                                                }
                                            }

                                            if hasSubtitles {
                                                cinemaPillButton(
                                                    icon: "captions.bubble",
                                                    label: "字幕",
                                                    tint: effectiveSettings.subtitles ? accent : .white
                                                ) {
                                                    activeSheet = .subtitle
                                                }
                                            }

                                            Button(String(format: "%.2g×", controller.playbackRate)) {
                                                activeSheet = .qualitySpeed
                                            }
                                            .font(.caption.weight(.semibold).monospacedDigit())
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 6)
                                            .background(Capsule().fill(Color.black.opacity(0.52)))
                                            .buttonStyle(.plain)

                                            PlayerCircleIconButton(
                                                systemName: "aspectratio",
                                                foreground: gravity == .resizeAspectFill ? accent : .white,
                                                font: .caption.weight(.semibold),
                                                accessibilityLabel: gravity == .resizeAspectFill ? "适应画面" : "铺满画面"
                                            ) {
                                                let currentlyFilled = (gravity == .resizeAspectFill)
                                                forceAspectFill = !currentlyFilled
                                            }
                                        }
                                    }
                                    .frame(maxWidth: geo.size.width * 0.56)
                                }
                                .padding(.horizontal, 14)
                            }
                        }

                        if !isLive {
                            PlayerLiveScrubBar(
                                progressState: controller.progressState,
                                accent: accent,
                                compact: true,
                                onSeek: {
                                    controller.seek(to: $0)
                                    scheduleHUDAutoHide()
                                },
                                onDraggingChanged: { dragging in
                                    isScrubbing = dragging
                                    if dragging {
                                        hudHideTask?.cancel()
                                    } else {
                                        scheduleHUDAutoHide()
                                    }
                                }
                            )
                            .padding(.horizontal, 14)
                        }
                    }
                    .padding(.bottom, bottomSafePad)
                    .background(
                        LinearGradient(
                            colors: [.clear, .black.opacity(0.68)],
                            startPoint: .center,
                            endPoint: .bottom
                        )
                        .allowsHitTesting(false)
                    )
                    .transition(.opacity)
                }

                // Touch screen lock layer: aligned with HUD visibility.
                if !metrics.isTabletop {
                    PlayerTouchLockOverlay(
                        lock: $lockState,
                        controlsVisible: effectiveShowHUD,
                        onUnlock: { revealHUD() }
                    )
                    .padding(.leading, isFullscreenActive ? metrics.safeAreaInsets.leading : 0)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    private func cinemaPillButton(icon: String, label: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                Text(label)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(Capsule().fill(Color.black.opacity(0.52)))
        }
        .buttonStyle(.plain)
    }

    private func gestureCatcherLayer(stageSize: CGSize) -> some View {
        let tapGesture = SpatialTapGesture()
            .onEnded { value in
                handleSpatialTap(at: value.location, stageSize: stageSize)
            }

        let boostGesture = LongPressGesture(minimumDuration: 0.34, maximumDistance: 18)
            .sequenced(before: DragGesture(minimumDistance: 0))
            .updating($isHoldBoosting) { value, state, _ in
                guard !isLive && !isSwipingVertically else { return }
                if case .second(true, _) = value {
                    state = true
                }
            }

        let swipeGesture = DragGesture(minimumDistance: 18)
            .onChanged { value in
                guard !isHoldBoosting && !suppressSwipeEnd else { return }
                let dx = value.translation.width
                let dy = value.translation.height
                guard abs(dy) > abs(dx) else { return }
                if abs(dy) > 12 {
                    isSwipingVertically = true
                }
                dragOffsetY = dy * 0.25
            }
            .onEnded { value in
                defer {
                    isSwipingVertically = false
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                        dragOffsetY = 0
                    }
                }
                if suppressSwipeEnd || isHoldBoosting {
                    suppressSwipeEnd = false
                    return
                }
                let dx = value.translation.width
                let dy = value.translation.height
                guard abs(dy) > abs(dx), abs(dy) >= 48 else { return }
                if dy <= -48 {
                    stepCard(by: 1)
                } else if dy >= 48 {
                    stepCard(by: -1)
                }
            }

        return Color.clear
            .contentShape(Rectangle())
            .gesture(tapGesture)
            .simultaneousGesture(swipeGesture)
            .simultaneousGesture(boostGesture)
    }

    private func handleSpatialTap(at location: CGPoint, stageSize: CGSize) {
        let now = ProcessInfo.processInfo.systemUptime
        guard !isHoldBoosting && !isSwipingVertically && (now - lastBoostEndedClock) > 0.25 else {
            return
        }
        let deltaT = now - lastTapClock
        let dist = hypot(location.x - lastTapLocation.x, location.y - lastTapLocation.y)

        if deltaT > 0 && deltaT <= 0.26 && dist < 64 {
            // Double tap: restore pre-tap HUD visibility and run zone action (center play/pause, sides ±10s).
            lastTapClock = 0
            showHUD = preTapShowHUD
            let width = max(stageSize.width, 1)
            if !isLive && location.x < width * 0.30 {
                controller.seekBy(-10)
                showTransientGestureBadge(.seekStep(-10))
                if showHUD {
                    scheduleHUDAutoHide()
                } else {
                    hudHideTask?.cancel()
                }
            } else if !isLive && location.x > width * 0.70 {
                controller.seekBy(10)
                showTransientGestureBadge(.seekStep(10))
                if showHUD {
                    scheduleHUDAutoHide()
                } else {
                    hudHideTask?.cancel()
                }
            } else {
                controller.togglePlayPause()
                revealHUD()
            }
            return
        }

        // Single tap: instant HUD show/hide toggle with ZERO 300ms delay (standard video player UX).
        preTapShowHUD = showHUD
        lastTapClock = now
        lastTapLocation = location
        withAnimation(.easeInOut(duration: 0.16)) {
            showHUD.toggle()
        }
        if showHUD {
            scheduleHUDAutoHide()
        } else {
            hudHideTask?.cancel()
        }
    }

    private func subtitleBottomPadding(isFolded: Bool, isTabletop: Bool) -> CGFloat {
        if isTabletop || !showHUD || lockState.isLocked {
            return 16
        }
        return isFolded ? 154 : 88
    }

    // MARK: - Unfolded Side Panel

    private var unfoldedSidePanel: some View {
        VStack(spacing: 0) {
            PlayerPanelTabs(
                tabs: SideTab.allCases,
                selection: $selectedSideTab,
                accent: accent,
                title: \.rawValue
            )
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 10)

            Divider().overlay(DuoTheme.stroke)

            switch selectedSideTab {
            case .comments:
                PlayerCommentsPanel(
                    controller: controller,
                    imageLoader: imageLoader,
                    source: activeSource,
                    accent: accent
                )
            case .episodes:
                episodesAndQueuePanel
            case .info:
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        sideInfoHeader
                        sideQuickInteractionRow
                        Divider().overlay(DuoTheme.stroke)
                        qualityAndSpeedContent
                    }
                    .padding(16)
                }
            }
        }
        .background(DuoTheme.surface)
    }

    // MARK: - Tabletop Touch Deck (Scrollable, with Back & Danmaku/Subtitle Toggles)

    private var tabletopTouchDeck: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 12) {
                HStack(alignment: .center, spacing: 10) {
                    PlayerCircleIconButton(
                        systemName: "chevron.backward",
                        background: DuoTheme.surfaceElevated,
                        font: .subheadline.weight(.bold),
                        accessibilityLabel: "返回",
                        action: onClose
                    )

                    VStack(alignment: .leading, spacing: 3) {
                        Text(displayTitle)
                            .font(.headline)
                            .foregroundStyle(DuoTheme.textPrimary)
                            .lineLimit(1)
                        if !displayAuthor.isEmpty {
                            Text("@\(displayAuthor)")
                                .font(.caption)
                                .foregroundStyle(DuoTheme.textSecondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer()
                    if !isLive {
                        Button {
                            controller.setBoost2x(!controller.isBoosted2x)
                        } label: {
                            Text(controller.isBoosted2x ? "2.0× 开" : "2.0×")
                        }
                        .buttonStyle(DuoPillButtonStyle(active: controller.isBoosted2x, accent: accent))
                    }
                }

                if !isLive {
                    PlayerLiveScrubBar(
                        progressState: controller.progressState,
                        accent: accent,
                        compact: false,
                        onSeek: { controller.seek(to: $0) }
                    )
                }

                HStack(spacing: 28) {
                    Button {
                        stepCard(by: -1)
                    } label: {
                        Image(systemName: "backward.end.fill")
                            .font(.title2)
                            .frame(width: 50, height: 50)
                            .background(Circle().fill(DuoTheme.surfaceElevated))
                    }
                    .buttonStyle(.plain)
                    .disabled(!canStepPrevious)
                    .opacity(canStepPrevious ? 1.0 : 0.4)

                    Button {
                        controller.togglePlayPause()
                    } label: {
                        Image(systemName: controller.showsPauseControl ? "pause.fill" : "play.fill")
                            .font(.title)
                            .foregroundStyle(onAccent)
                            .frame(width: 60, height: 60)
                            .background(Circle().fill(accent))
                    }
                    .buttonStyle(.plain)

                    Button {
                        stepCard(by: 1)
                    } label: {
                        Image(systemName: "forward.end.fill")
                            .font(.title2)
                            .frame(width: 50, height: 50)
                            .background(Circle().fill(DuoTheme.surfaceElevated))
                    }
                    .buttonStyle(.plain)
                    .disabled(!canStepNext)
                    .opacity(canStepNext ? 1.0 : 0.4)
                }
                .foregroundStyle(DuoTheme.textPrimary)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        let actions = controller.session?.actions ?? PlayActions()
                        if actions.canLike {
                            Button {
                                Task { await controller.toggleInteraction(.like) }
                            } label: {
                                Label(
                                    actions.likeCount > 0 ? DuoFormatters.count(actions.likeCount) : "点赞",
                                    systemImage: actions.liked ? "heart.fill" : "heart"
                                )
                            }
                            .buttonStyle(DuoPillButtonStyle(active: actions.liked, accent: accent))
                        }

                        if actions.canCollect {
                            Button {
                                Task { await controller.toggleInteraction(.collect) }
                            } label: {
                                Label(actions.collected ? "已收藏" : "收藏", systemImage: actions.collected ? "star.fill" : "star")
                            }
                            .buttonStyle(DuoPillButtonStyle(active: actions.collected, accent: accent))
                        }

                        if actions.canFollow {
                            Button {
                                Task { await controller.toggleInteraction(.follow) }
                            } label: {
                                Label(actions.followed ? "已关注" : "关注", systemImage: actions.followed ? "person.fill.checkmark" : "person.badge.plus")
                            }
                            .buttonStyle(DuoPillButtonStyle(active: actions.followed, accent: accent))
                        }

                        Button {
                            activeSheet = .comments
                            Task { await controller.loadComments(reset: controller.comments.isEmpty) }
                        } label: {
                            Label("评论", systemImage: "bubble.right.fill")
                        }
                        .buttonStyle(DuoPillButtonStyle(accent: accent))

                        if controller.session?.danmaku.supported == true {
                            Button {
                                toggleDanmaku()
                            } label: {
                                Label(effectiveSettings.danmaku ? "弹幕开" : "弹幕关", systemImage: effectiveSettings.danmaku ? "text.bubble.fill" : "text.bubble")
                            }
                            .buttonStyle(DuoPillButtonStyle(active: effectiveSettings.danmaku, accent: accent))
                        }

                        if !(controller.session?.subtitles.isEmpty ?? true) {
                            Button {
                                activeSheet = .subtitle
                            } label: {
                                Label("字幕", systemImage: "captions.bubble")
                            }
                            .buttonStyle(DuoPillButtonStyle(active: effectiveSettings.subtitles, accent: accent))
                        }

                        if hasEpisodes || feedCards.count > 1 {
                            Button {
                                activeSheet = .episodes
                            } label: {
                                Label("选集", systemImage: "list.number")
                            }
                            .buttonStyle(DuoPillButtonStyle(accent: accent))
                        }

                        if let routes = controller.session?.routes, routes.count > 1 {
                            Button {
                                activeSheet = .route
                            } label: {
                                Label("线路", systemImage: "point.3.connected.trianglepath.dotted")
                            }
                            .buttonStyle(DuoPillButtonStyle(accent: accent))
                        }

                        Button {
                            activeSheet = .qualitySpeed
                        } label: {
                            Label("画质/倍速", systemImage: "slider.horizontal.3")
                        }
                        .buttonStyle(DuoPillButtonStyle(accent: accent))

                        if controller.needsExternalPlayer {
                            Button {
                                activeSheet = .externalPlayer
                            } label: {
                                Label("外部播放器", systemImage: "arrow.up.forward.app")
                            }
                            .buttonStyle(DuoPillButtonStyle(active: true, accent: DuoTheme.warning))
                        }
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .background(DuoTheme.surface)
    }

    // MARK: - Floating Dock (Bounded height for 678pt cover screen)

    private func floatingActionDock(maxHeight: CGFloat) -> some View {
        let actions = controller.session?.actions ?? PlayActions()
        return ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 10) {
                if actions.canLike {
                    dockButton(
                        icon: actions.liked ? "heart.fill" : "heart",
                        label: actions.likeCount > 0 ? DuoFormatters.count(actions.likeCount) : "赞",
                        tint: actions.liked ? accent : .white
                    ) {
                        Task { await controller.toggleInteraction(.like) }
                    }
                }

                if actions.canCollect {
                    dockButton(
                        icon: actions.collected ? "star.fill" : "star",
                        label: actions.collected ? "已藏" : "收藏",
                        tint: actions.collected ? accent : .white
                    ) {
                        Task { await controller.toggleInteraction(.collect) }
                    }
                }

                if actions.canFollow {
                    dockButton(
                        icon: actions.followed ? "person.fill.checkmark" : "person.badge.plus",
                        label: actions.followed ? "已关" : "关注",
                        tint: actions.followed ? accent : .white
                    ) {
                        Task { await controller.toggleInteraction(.follow) }
                    }
                }

                dockButton(
                    icon: "bubble.right.fill",
                    label: actions.commentCount > 0 ? DuoFormatters.count(actions.commentCount) : "评论",
                    tint: .white
                ) {
                    activeSheet = .comments
                    Task { await controller.loadComments(reset: controller.comments.isEmpty) }
                }

                if hasEpisodes {
                    dockButton(icon: "list.number", label: "选集", tint: .white) {
                        activeSheet = .episodes
                    }
                }

                if !(controller.session?.subtitles.isEmpty ?? true) {
                    dockButton(
                        icon: effectiveSettings.subtitles ? "captions.bubble.fill" : "captions.bubble",
                        label: "字幕",
                        tint: effectiveSettings.subtitles ? accent : .white
                    ) {
                        activeSheet = .subtitle
                    }
                }

                dockButton(icon: "slider.horizontal.3", label: "更多", tint: .white) {
                    activeSheet = .qualitySpeed
                }
            }
            .padding(.vertical, 4)
        }
        .frame(maxWidth: 52, maxHeight: maxHeight)
        .fixedSize(horizontal: true, vertical: false)
    }

    private func dockButton(icon: String, label: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(tint)
                    .shadow(color: .black.opacity(0.65), radius: 3, y: 1)
                Text(label)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .shadow(color: .black.opacity(0.65), radius: 2, y: 1)
            }
            .frame(width: 46, height: 40)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Side Panels & Sheets

    @ViewBuilder
    private func sheetView(for sheet: ActiveSheet) -> some View {
        switch sheet {
        case .comments:
            PlayerSheetChrome(title: "评论", onDismiss: { activeSheet = nil }) {
                PlayerCommentsPanel(
                    controller: controller,
                    imageLoader: imageLoader,
                    source: activeSource,
                    accent: accent
                )
            }
            .presentationDetents([.medium, .large])
        case .episodes:
            PlayerSheetChrome(title: "选集与片单", onDismiss: { activeSheet = nil }) {
                episodesAndQueuePanel
            }
            .presentationDetents([.medium, .large])
        case .qualitySpeed:
            PlayerSheetChrome(title: "画质与播放设置", onDismiss: { activeSheet = nil }) {
                qualityAndSpeedPanel
            }
            .presentationDetents([.medium, .large])
        case .route:
            PlayerSheetChrome(title: "切换线路", onDismiss: { activeSheet = nil }) {
                ScrollView {
                    PlayerOptionPicker(
                        items: controller.session?.routes ?? [],
                        accent: accent,
                        style: .list,
                        gridMinimumWidth: 96,
                        title: \.name,
                        isActive: \.active
                    ) { route in
                        Task { await controller.selectRoute(route.id) }
                        activeSheet = nil
                    }
                    .padding(16)
                }
            }
            .presentationDetents([.medium])
        case .subtitle:
            PlayerSheetChrome(title: "字幕设置", onDismiss: { activeSheet = nil }) {
                ScrollView {
                    PlayerSubtitleSettingsContent(
                        controller: controller,
                        tracks: controller.session?.subtitles ?? [],
                        settings: effectiveSettings,
                        accent: accent,
                        onImmediateChange: { autoSelect, mutate in
                            updateSettingsImmediate(autoSelectSubtitle: autoSelect, mutate)
                        },
                        onDebouncedSliderChange: { mutate in
                            updateSettingsDebounced(mutate)
                        }
                    )
                    .padding(16)
                }
            }
            .presentationDetents([.medium, .large])
        case .danmaku:
            PlayerSheetChrome(title: "弹幕设置", onDismiss: { activeSheet = nil }) {
                ScrollView {
                    PlayerDanmakuSettingsContent(
                        settings: effectiveSettings,
                        accent: accent,
                        onImmediateChange: { mutate in
                            updateSettingsImmediate(mutate)
                        },
                        onDebouncedSliderChange: { mutate in
                            updateSettingsDebounced(mutate)
                        }
                    )
                    .padding(16)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .presentationDetents([.medium, .large])
        case .externalPlayer:
            PlayerSheetChrome(title: "外部播放器", onDismiss: { activeSheet = nil }) {
                ScrollView {
                    PlayerExternalPlayerPicker(controller: controller, accent: accent) {
                        activeSheet = nil
                    }
                    .padding(16)
                }
            }
            .presentationDetents([.medium])
        }
    }

    private var sideInfoHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(displayTitle)
                .font(.headline)
                .foregroundStyle(DuoTheme.textPrimary)
            HStack(spacing: 10) {
                if !displayAuthor.isEmpty {
                    Text("@\(displayAuthor)")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(accent)
                }
                if let source = currentCard?.source {
                    Text(source.fallbackLabel)
                        .font(.caption)
                        .foregroundStyle(DuoTheme.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(DuoTheme.surfaceElevated))
                }
                Spacer()
                if let card = currentCard, card.totalEpisodes > 1 {
                    Button("详情") {
                        onSelectCard(card)
                    }
                    .buttonStyle(DuoPillButtonStyle(accent: accent))
                }
            }
            if let subtitle = controller.session?.subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.footnote)
                    .foregroundStyle(DuoTheme.textSecondary)
            }
        }
    }

    private var sideQuickInteractionRow: some View {
        let actions = controller.session?.actions ?? PlayActions()
        return VStack(spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    stepCard(by: -1)
                } label: {
                    Label(isEpisodeStepping ? "上一集" : "上一条", systemImage: "chevron.up")
                }
                .buttonStyle(DuoPillButtonStyle(accent: accent))
                .disabled(!canStepPrevious)

                Button {
                    controller.togglePlayPause()
                } label: {
                    Label(controller.showsPauseControl ? "暂停" : "播放", systemImage: controller.showsPauseControl ? "pause.fill" : "play.fill")
                }
                .buttonStyle(DuoPillButtonStyle(active: true, accent: accent))

                Button {
                    stepCard(by: 1)
                } label: {
                    Label(isEpisodeStepping ? "下一集" : "下一条", systemImage: "chevron.down")
                }
                .buttonStyle(DuoPillButtonStyle(accent: accent))
                .disabled(!canStepNext)
            }

            HStack(spacing: 10) {
                if actions.canLike {
                    Button {
                        Task { await controller.toggleInteraction(.like) }
                    } label: {
                        Label(
                            actions.likeCount > 0 ? DuoFormatters.count(actions.likeCount) : "点赞",
                            systemImage: actions.liked ? "heart.fill" : "heart"
                        )
                    }
                    .buttonStyle(DuoPillButtonStyle(active: actions.liked, accent: accent))
                }

                if actions.canCollect {
                    Button {
                        Task { await controller.toggleInteraction(.collect) }
                    } label: {
                        Label(actions.collected ? "已收藏" : "收藏", systemImage: actions.collected ? "star.fill" : "star")
                    }
                    .buttonStyle(DuoPillButtonStyle(active: actions.collected, accent: accent))
                }

                if actions.canFollow {
                    Button {
                        Task { await controller.toggleInteraction(.follow) }
                    } label: {
                        Label(actions.followed ? "已关注" : "关注", systemImage: actions.followed ? "person.fill.checkmark" : "person.badge.plus")
                    }
                    .buttonStyle(DuoPillButtonStyle(active: actions.followed, accent: accent))
                }
            }
        }
    }

    private var episodesAndQueuePanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let episodes = controller.session?.episodes, !episodes.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("剧集选集 (\(episodes.count))")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(DuoTheme.textSecondary)

                        PlayerEpisodeGrid(
                            episodes: episodes,
                            currentEpisodeIndex: controller.session?.currentEpisodeIndex,
                            accent: accent,
                            minimumItemWidth: 82
                        ) { index in
                            Task { await controller.selectEpisode(index) }
                            activeSheet = nil
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("短视频列表 (\(currentIndex + 1)/\(feedCards.count))")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(DuoTheme.textSecondary)
                        Spacer()
                        if isLoadingMoreCards {
                            ProgressView().tint(.white).scaleEffect(0.75)
                        }
                    }

                    LazyVStack(spacing: 8) {
                        ForEach(Array(feedCards.enumerated()), id: \.offset) { idx, item in
                            let selected = idx == currentIndex
                            Button {
                                currentIndex = idx
                                activeSheet = nil
                            } label: {
                                HStack(spacing: 10) {
                                    CoverAsyncImage(
                                        urlString: item.cover,
                                        source: item.source,
                                        loader: imageLoader,
                                        contentMode: .fill
                                    )
                                    .frame(width: 44, height: 60)
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.title.isEmpty ? "视频 #\(idx + 1)" : item.title)
                                            .font(.subheadline.weight(selected ? .semibold : .regular))
                                            .foregroundStyle(selected ? DuoTheme.textPrimary : DuoTheme.textSecondary)
                                            .lineLimit(2)
                                        if !item.author.isEmpty {
                                            Text("@\(item.author)")
                                                .font(.caption)
                                                .foregroundStyle(DuoTheme.textTertiary)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer()
                                    if selected {
                                        Image(systemName: "waveform")
                                            .foregroundStyle(accent)
                                    }
                                }
                                .padding(8)
                                .background(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(selected ? accent.opacity(0.20) : DuoTheme.surfaceElevated)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                .stroke(selected ? accent.opacity(0.55) : DuoTheme.stroke, lineWidth: 1)
                                        )
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(16)
        }
    }

    private var qualityAndSpeedPanel: some View {
        ScrollView {
            qualityAndSpeedContent
                .padding(16)
        }
    }

    private var qualityAndSpeedContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            if !isLive {
                VStack(alignment: .leading, spacing: 8) {
                    Text("播放倍速")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DuoTheme.textSecondary)
                    PlayerSpeedPicker(
                        speeds: PlaybackController.availableVideoSpeeds,
                        currentRate: controller.playbackRate,
                        accent: accent,
                        minimumItemWidth: 68
                    ) { rate in
                        controller.setRate(rate)
                    }
                }
            }

            if let qualities = controller.session?.qualities, !qualities.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("清晰度")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DuoTheme.textSecondary)
                    PlayerOptionPicker(
                        items: qualities,
                        accent: accent,
                        style: .grid,
                        gridMinimumWidth: 92,
                        title: \.label,
                        isActive: \.active
                    ) { quality in
                        sessionPreferredQuality = quality.id
                        Task { await controller.selectQuality(quality.id) }
                        activeSheet = nil
                    }
                }
            }

            if let routes = controller.session?.routes, routes.count > 1 {
                VStack(alignment: .leading, spacing: 8) {
                    Text("播放线路")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DuoTheme.textSecondary)
                    PlayerOptionPicker(
                        items: routes,
                        accent: accent,
                        style: .grid,
                        gridMinimumWidth: 96,
                        title: \.name,
                        isActive: \.active
                    ) { route in
                        Task { await controller.selectRoute(route.id) }
                        activeSheet = nil
                    }
                }
            }

            if let subs = controller.session?.subtitles, !subs.isEmpty {
                Divider().overlay(DuoTheme.stroke)
                PlayerSubtitleSettingsContent(
                    controller: controller,
                    tracks: subs,
                    settings: effectiveSettings,
                    accent: accent,
                    onImmediateChange: { autoSelect, mutate in
                        updateSettingsImmediate(autoSelectSubtitle: autoSelect, mutate)
                    },
                    onDebouncedSliderChange: { mutate in
                        updateSettingsDebounced(mutate)
                    }
                )
            }

            VStack(alignment: .leading, spacing: 10) {
                Toggle(
                    isOn: Binding(
                        get: { effectiveSettings.autoNext },
                        set: { newVal in updateSettingsImmediate { $0.autoNext = newVal } }
                    )
                ) {
                    Text("播完自动连播下一条")
                        .font(.subheadline)
                        .foregroundStyle(DuoTheme.textPrimary)
                }
                .tint(accent)

                let currentlyFilled = (currentStageResolvedGravity == .resizeAspectFill)
                HStack(spacing: 10) {
                    Button {
                        forceAspectFill = !currentlyFilled
                    } label: {
                        Label(
                            currentlyFilled ? "切换适应画面" : "切换铺满画面",
                            systemImage: "aspectratio"
                        )
                    }
                    .buttonStyle(DuoPillButtonStyle(active: currentlyFilled, accent: accent))

                    if controller.session?.danmaku.supported == true {
                        Button {
                            activeSheet = .danmaku
                        } label: {
                            Label("弹幕设置", systemImage: "text.bubble")
                        }
                        .buttonStyle(DuoPillButtonStyle(active: effectiveSettings.danmaku, accent: accent))
                    }
                }
            }

            if controller.needsExternalPlayer || !(controller.session?.streamUrl.isEmpty ?? true) {
                Divider().overlay(DuoTheme.stroke)
                VStack(alignment: .leading, spacing: 8) {
                    Text("外部播放器")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DuoTheme.textSecondary)
                    PlayerExternalPlayerPicker(controller: controller, accent: accent) {
                        activeSheet = nil
                    }
                }
            }
        }
    }

    // MARK: - Helpers & Reusable Chrome

    private func resolvedVideoGravity(for stageSize: CGSize, isTabletop: Bool) -> AVLayerVideoGravity {
        if isTabletop { return .resizeAspect }
        if let forceAspectFill {
            return forceAspectFill ? .resizeAspectFill : .resizeAspect
        }
        return PlayerVideoScale.shortFeedGravity(stageSize: stageSize, videoAspect: activeVideoAspect)
    }

    private var currentStageResolvedGravity: AVLayerVideoGravity {
        let metrics = postureStore.effectiveMetrics
        let baseSplit = DuoSplitGeometry.resolve(
            metrics: metrics,
            containerSize: metrics.containerSize,
            splitRatio: 0.56
        )
        let hideSecondary = baseSplit.showsSecondary && !metrics.isTabletop && isFullCinema
        let stageSize = hideSecondary ? metrics.containerSize : baseSplit.primaryFrame.size
        return resolvedVideoGravity(for: stageSize, isTabletop: metrics.isTabletop)
    }

    private var closeCircleButton: some View {
        PlayerCircleIconButton(
            systemName: "chevron.backward",
            font: .subheadline.weight(.bold),
            accessibilityLabel: "返回",
            action: onClose
        )
    }

    private var indexCounterPill: some View {
        HStack(spacing: 5) {
            if let source = currentCard?.source {
                Text(source.fallbackLabel)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            if isEpisodeStepping, let pos = currentEpisodePosition, let total = controller.session?.episodes.count {
                Text("第\(pos + 1)/\(total)集")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.82))
                    .lineLimit(1)
            } else {
                Text("\(currentIndex + 1)/\(feedCards.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.82))
                    .lineLimit(1)
            }
        }
        .foregroundStyle(.white)
        .minimumScaleFactor(0.85)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Capsule().fill(Color.black.opacity(0.52)))
    }

    private var emptyFeedState: some View {
        VStack(spacing: 14) {
            Image(systemName: "play.slash.fill")
                .font(.largeTitle)
                .foregroundStyle(DuoTheme.textTertiary)
            Text("暂无短视频内容")
                .foregroundStyle(DuoTheme.textSecondary)
            Button("返回", action: onClose)
                .buttonStyle(DuoPillButtonStyle(active: true, accent: accent))
        }
    }

    private var displayTitle: String {
        if let s = controller.session, !s.title.isEmpty { return s.title }
        return currentCard?.title ?? "短视频"
    }

    private var displayAuthor: String {
        if let s = controller.session, !s.author.isEmpty { return s.author }
        return currentCard?.author ?? ""
    }

    private var hasEpisodes: Bool {
        (controller.session?.episodes.count ?? 0) > 1 || (currentCard?.totalEpisodes ?? 0) > 1
    }

    private var isEpisodeStepping: Bool {
        feedCards.count <= 1 && (controller.session?.episodes.count ?? 0) > 1
    }

    private var currentEpisodePosition: Int? {
        guard let session = controller.session else { return nil }
        return session.episodes.firstIndex(where: { $0.index == session.currentEpisodeIndex })
    }

    private var canStepPrevious: Bool {
        if isEpisodeStepping {
            return (currentEpisodePosition ?? 0) > 0
        }
        return currentIndex > 0
    }

    private var canStepNext: Bool {
        if isEpisodeStepping, let pos = currentEpisodePosition, let count = controller.session?.episodes.count {
            if pos + 1 < count { return true }
            return controller.session?.nextCard != nil
        }
        if currentIndex + 1 < feedCards.count {
            return true
        }
        return controller.session?.nextCard != nil
    }

    private func preferredQualityForCard(_ card: MediaCard) -> String {
        if let sessionPreferredQuality, !sessionPreferredQuality.isEmpty {
            return sessionPreferredQuality
        }
        if card.source == .douyin || card.source == .tiktok {
            return controller.currentSettings.preferredQuality
        }
        return ""
    }

    private func revealHUD() {
        withAnimation(.easeInOut(duration: 0.16)) {
            showHUD = true
        }
        scheduleHUDAutoHide()
    }

    private func scheduleHUDAutoHide() {
        hudHideTask?.cancel()
        guard !isScrubbing,
              activeSheet == nil,
              controller.errorMessage == nil,
              controller.showsPauseControl
        else {
            return
        }
        hudHideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4_500_000_000)
            guard !Task.isCancelled else { return }
            guard !isScrubbing,
                  activeSheet == nil,
                  controller.errorMessage == nil,
                  controller.showsPauseControl
            else {
                return
            }
            withAnimation(.easeInOut(duration: 0.22)) {
                showHUD = false
            }
        }
    }

    private func showTransientGestureBadge(_ state: PlayerGestureOverlayState) {
        gestureBadgeHideTask?.cancel()
        withAnimation(.easeOut(duration: 0.12)) {
            gestureOverlay = state
        }
        gestureBadgeHideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 750_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.18)) {
                gestureOverlay = nil
            }
        }
    }

    private func syncExternalCards(_ incoming: [MediaCard]) {
        if incoming.isEmpty {
            feedCards = []
            currentIndex = 0
            paginationExhausted = false
            return
        }
        if feedCards.first?.uniqueKey != incoming.first?.uniqueKey {
            feedCards = incoming
            currentIndex = min(max(startIndex, 0), incoming.count - 1)
            paginationExhausted = false
        } else if incoming.count > feedCards.count {
            let existing = Set(feedCards.map { "\($0.source.id)::\($0.id)" })
            let extra = incoming.filter { !existing.contains("\($0.source.id)::\($0.id)") }
            if !extra.isEmpty {
                feedCards.append(contentsOf: extra)
            }
        }
    }

    /// Pure predicate deciding whether infinite Discover pagination is allowed for the current stage state.
    /// Single-drama / episode-stepping launches (e.g. Hongguo or vertical multi-episode plugins from Detail/History)
    /// must NEVER append unrelated dramas into `feedCards`.
    public static func shouldAllowFeedPagination(
        feedCount: Int,
        isEpisodeStepping: Bool,
        hasEpisodes: Bool,
        hasInitialRequest: Bool
    ) -> Bool {
        !isEpisodeStepping && !hasEpisodes && !hasInitialRequest && feedCount > 1
    }

    private func triggerPaginationIfNeeded() {
        guard let onLoadMoreCards,
              !isLoadingMoreCards,
              !paginationExhausted,
              Self.shouldAllowFeedPagination(
                feedCount: feedCards.count,
                isEpisodeStepping: isEpisodeStepping,
                hasEpisodes: hasEpisodes,
                hasInitialRequest: initialRequest != nil
              ),
              currentIndex >= max(0, feedCards.count - 3)
        else {
            return
        }

        isLoadingMoreCards = true
        paginationTask?.cancel()
        paginationTask = Task { @MainActor in
            defer {
                isLoadingMoreCards = false
                paginationTask = nil
            }
            let fetched = await onLoadMoreCards()
            guard !Task.isCancelled else { return }
            let existingKeys = Set(feedCards.map { "\($0.source.id)::\($0.id)" })
            var seenNew = Set<String>()
            let fresh = fetched.filter { card in
                let key = "\(card.source.id)::\(card.id)"
                return !existingKeys.contains(key) && seenNew.insert(key).inserted
            }
            if fresh.isEmpty {
                paginationExhausted = true
            } else {
                feedCards.append(contentsOf: fresh)
            }
        }
    }

    private func advanceToNextSeason(_ nextSeason: MediaCard) {
        feedCards = [nextSeason]
        currentIndex = 0
    }

    private func stepCard(by delta: Int) {
        if isEpisodeStepping,
           let session = controller.session,
           let pos = currentEpisodePosition
        {
            let targetPos = pos + delta
            if session.episodes.indices.contains(targetPos) {
                let targetIndex = session.episodes[targetPos].index
                Task { await controller.selectEpisode(targetIndex) }
                return
            }
            if delta > 0, let nextSeason = session.nextCard {
                advanceToNextSeason(nextSeason)
            }
            return
        }
        let next = currentIndex + delta
        if feedCards.indices.contains(next) {
            currentIndex = next
            return
        }
        if delta > 0, let nextSeason = controller.session?.nextCard {
            advanceToNextSeason(nextSeason)
        }
    }

    private func loadCurrentCard() async {
        guard let card = currentCard else { return }

        let request: PlayRequest
        let initialStartSec: Double?

        if !hasConsumedInitialRequest {
            hasConsumedInitialRequest = true
            if var explicit = initialRequest {
                if explicit.quality.isEmpty {
                    explicit.quality = preferredQualityForCard(card)
                }
                request = explicit
            } else {
                request = PlayRequest(
                    source: card.source,
                    id: card.id,
                    episodeIndex: card.episodeIndex,
                    quality: preferredQualityForCard(card),
                    extra: card.extra
                )
            }
            initialStartSec = startAtSec
        } else {
            request = PlayRequest(
                source: card.source,
                id: card.id,
                episodeIndex: card.episodeIndex,
                quality: preferredQualityForCard(card),
                extra: card.extra
            )
            initialStartSec = nil
        }

        let isSameActiveSession = initialStartSec == nil
            && controller.session != nil
            && controller.player.currentItem != nil
            && controller.errorMessage == nil
            && controller.currentCard?.source == card.source
            && controller.currentCard?.id == card.id
            && controller.lastRequest?.routeId == request.routeId
            && controller.lastRequest?.episodeIndex == request.episodeIndex
            && controller.lastRequest?.episodeId == request.episodeId
            && controller.lastRequest?.quality == request.quality
        if !isSameActiveSession {
            await controller.play(
                card: card,
                request: request,
                settings: effectiveSettings,
                startAtSec: initialStartSec
            )
        } else {
            controller.applySettings(effectiveSettings)
        }
        let splitShowsSecondary = DuoSplitGeometry.resolve(
            metrics: postureStore.effectiveMetrics,
            containerSize: postureStore.effectiveMetrics.containerSize,
            splitRatio: 0.56
        ).showsSecondary
        if splitShowsSecondary
            && !postureStore.effectiveMetrics.isTabletop
            && selectedSideTab == .comments
            && (!isSameActiveSession || controller.comments.isEmpty)
        {
            await controller.loadComments(reset: true)
        }
    }

    private func toggleDanmaku() {
        updateSettingsImmediate { $0.danmaku.toggle() }
    }

    private func retryCurrentCard() async {
        guard let card = currentCard else { return }
        let req = controller.lastRequest ?? PlayRequest(
            source: card.source,
            id: card.id,
            episodeIndex: card.episodeIndex,
            quality: preferredQualityForCard(card),
            extra: card.extra
        )
        await controller.play(card: card, request: req, settings: controller.currentSettings)
    }

    private func wireControllerCallbacks() {
        controller.onPlaybackEnded = {
            if controller.currentSettings.autoNext {
                if isEpisodeStepping {
                    if let session = controller.session,
                       let idx = session.episodes.firstIndex(where: { $0.index == session.currentEpisodeIndex }),
                       idx + 1 < session.episodes.count
                    {
                        let nextEp = session.episodes[idx + 1].index
                        Task { await controller.selectEpisode(nextEp) }
                        return
                    }
                } else if currentIndex + 1 < feedCards.count {
                    currentIndex += 1
                    return
                } else if let session = controller.session,
                          let idx = session.episodes.firstIndex(where: { $0.index == session.currentEpisodeIndex }),
                          idx + 1 < session.episodes.count
                {
                    let nextEp = session.episodes[idx + 1].index
                    Task { await controller.selectEpisode(nextEp) }
                    return
                }
                if let nextSeason = controller.session?.nextCard {
                    advanceToNextSeason(nextSeason)
                    return
                }
            }
            // Race-free loop from 0:00 when auto-next is disabled or at end of feed.
            controller.replayFromStart()
        }
        controller.canAutoAdvanceNext = { canStepNext }
        controller.onRemoteNextTrack = { stepCard(by: 1) }
        controller.onRemotePreviousTrack = { stepCard(by: -1) }
    }

    private func updateSettingsImmediate(autoSelectSubtitle: Bool = true, _ mutate: (inout CoreSettings) -> Void) {
        settingsBuffer.updateImmediate(
            base: settings,
            controller: controller,
            autoSelectSubtitle: autoSelectSubtitle,
            onCommit: onSettingsChange,
            mutate
        )
    }

    private func updateSettingsDebounced(_ mutate: (inout CoreSettings) -> Void) {
        settingsBuffer.updateDebounced(
            base: settings,
            controller: controller,
            onCommit: onSettingsChange,
            mutate
        )
    }

    private func flushPendingSliderSettings() {
        settingsBuffer.flush(onCommit: onSettingsChange)
    }
}
