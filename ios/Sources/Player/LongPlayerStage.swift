import AVFoundation
import SwiftUI

/// Long-form video & live stream player stage (Bilibili / YouTube / TVBox / Renren / Dongpian / Live / Plugins)
/// combining `AVPlayerSurface`, 60fps `DanmakuOverlay`, 10Hz bilingual `SubtitleOverlay`, real edge-to-edge
/// fullscreen across all postures, and full mobile playback gestures:
/// - **Folded**: 16:9 cinema player + below-video info/episodes/comments/danmaku + landscape auto-fullscreen.
/// - **Unfolded**: `DuoSplitContainer` cinema on left + live 弹幕/选集/线路/评论 panel on right (with full-cinema toggle).
/// - **Tabletop**: `DuoSplitContainer` top cinema + scrollable bottom large scrub bar & transport/danmaku/comments/actions deck.
public struct LongPlayerStage: View {
    public let card: MediaCard
    public let initialRequest: PlayRequest
    public let queue: [MediaCard]
    public let startAtSec: Double?
    @ObservedObject public var controller: PlaybackController
    @ObservedObject public var postureStore: DuoPostureStore
    public let imageLoader: any CoverImageLoaderProtocol
    public let modeInfos: [ModeInfo]
    public let settings: CoreSettings
    public let onClose: () -> Void
    public let onSettingsChange: (CoreSettings) -> Void
    public let onOpenLogin: ((CoreMode) -> Void)?
    public let onOpenSettings: (() -> Void)?

    private enum SideTab: String, CaseIterable, Identifiable {
        case danmaku = "弹幕"
        case episodes = "选集"
        case routes = "线路"
        case comments = "评论"

        var id: String { rawValue }
    }

    private enum FoldedTab: String, CaseIterable, Identifiable {
        case episodes = "选集与推荐"
        case comments = "评论"
        case danmaku = "弹幕"

        var id: String { rawValue }
    }

    private enum ActiveSheet: Identifiable {
        case speed
        case quality
        case route
        case episodes
        case danmaku
        case subtitle
        case comments
        case more
        case externalPlayer

        var id: Int {
            switch self {
            case .speed: return 0
            case .quality: return 1
            case .route: return 2
            case .episodes: return 3
            case .danmaku: return 4
            case .subtitle: return 5
            case .comments: return 6
            case .more: return 7
            case .externalPlayer: return 8
            }
        }
    }

    private enum VideoDragMode {
        case none
        case scrub
        case brightness
        case volume
        case liveChannel
    }

    @State private var activeCard: MediaCard
    @State private var activeRequest: PlayRequest
    @State private var hasConsumedInitialStart: Bool = false
    @State private var showHUD: Bool = true
    @State private var lockState: PlayerTouchLock = .open
    @State private var isFullCinema: Bool = false
    @State private var isFoldedFullscreen: Bool = false
    @State private var foldedWantsPortraitExit: Bool = false
    @State private var useAspectFill: Bool = false
    @State private var isScrubbing: Bool = false
    @State private var selectedSideTab: SideTab = .episodes
    @State private var selectedFoldedTab: FoldedTab = .episodes
    @State private var activeSheet: ActiveSheet?
    @State private var hudHideTask: Task<Void, Never>?
    @State private var newBlockKeyword: String = ""
    @FocusState private var isBlockKeywordFocused: Bool

    // Debounced slider settings state (300ms save debounce, instant live preview).
    @State private var sliderSettingsDraft: CoreSettings?
    @State private var sliderDebounceTask: Task<Void, Never>?

    // Canvas gesture coordination state (zero 300ms single-tap delay + scrub/brightness/volume/boost).
    @State private var dragMode: VideoDragMode = .none
    @State private var dragStartValue: Double = 0
    @State private var gestureOverlay: PlayerGestureOverlayState?
    @State private var gestureBadgeHideTask: Task<Void, Never>?
    @State private var lastTapClock: CFTimeInterval = 0
    @State private var lastTapLocation: CGPoint = .zero
    @State private var preTapShowHUD: Bool = true
    @State private var lastBoostEndedClock: CFTimeInterval = 0
    @GestureState private var isHoldBoosting: Bool = false

    public init(
        card: MediaCard,
        initialRequest: PlayRequest,
        queue: [MediaCard] = [],
        startAtSec: Double? = nil,
        controller: PlaybackController,
        postureStore: DuoPostureStore,
        imageLoader: any CoverImageLoaderProtocol,
        modeInfos: [ModeInfo] = [],
        settings: CoreSettings,
        onClose: @escaping () -> Void,
        onSettingsChange: @escaping (CoreSettings) -> Void,
        onOpenLogin: ((CoreMode) -> Void)? = nil,
        onOpenSettings: (() -> Void)? = nil
    ) {
        self.card = card
        self.initialRequest = initialRequest
        self.queue = queue
        self.startAtSec = startAtSec
        self.controller = controller
        self.postureStore = postureStore
        self.imageLoader = imageLoader
        self.modeInfos = modeInfos
        self.settings = settings
        self.onClose = onClose
        self.onSettingsChange = onSettingsChange
        self.onOpenLogin = onOpenLogin
        self.onOpenSettings = onOpenSettings
        _activeCard = State(initialValue: card)
        _activeRequest = State(initialValue: initialRequest)
    }

    private var effectiveSettings: CoreSettings {
        sliderSettingsDraft ?? settings
    }

    private var accent: Color {
        DuoTheme.accentColor(for: activeCard.source, modeInfos: modeInfos)
    }

    private var onAccent: Color {
        DuoTheme.onAccentColor(for: activeCard.source)
    }

    private var isLive: Bool {
        controller.session?.isLive ?? activeCard.isLive
    }

    private var isBiliVOD: Bool {
        activeCard.source == .bili && !isLive
    }

    private var videoGravity: AVLayerVideoGravity {
        useAspectFill ? .resizeAspectFill : .resizeAspect
    }

    private var activeVideoAspect: CGFloat {
        let natural = controller.videoNaturalSize
        if natural.width > 0 && natural.height > 0 {
            return natural.width / natural.height
        }
        if let s = controller.session, s.aspectRatio > 0 {
            return CGFloat(s.aspectRatio)
        }
        return activeCard.aspectRatioValue
    }

    private var sessionTaskKey: String {
        "\(activeRequest.source.id)|\(activeRequest.id)|\(activeRequest.routeId)|\(activeRequest.episodeIndex)|\(activeRequest.episodeId)"
    }

    public var body: some View {
        let metrics = postureStore.effectiveMetrics
        let baseSplitShowsSecondary = DuoSplitGeometry.resolve(
            metrics: metrics,
            containerSize: metrics.containerSize,
            splitRatio: 0.62
        ).showsSecondary
        let canToggleFullCinema = baseSplitShowsSecondary && !metrics.isTabletop
        let isFoldedLandscape = metrics.posture == .folded
            && metrics.containerSize.width > metrics.containerSize.height
            && metrics.containerSize.height > 0
        let isEffectiveFoldedFullscreen = isFoldedFullscreen || isFoldedLandscape
        let isFullscreenActive = (canToggleFullCinema && isFullCinema)
            || (!baseSplitShowsSecondary && !metrics.isTabletop && isEffectiveFoldedFullscreen)
        let desiredOrientation: DuoOrientationPreference = {
            guard !baseSplitShowsSecondary && !metrics.isTabletop else { return .automatic }
            if isFoldedFullscreen { return .landscape }
            if foldedWantsPortraitExit { return .portrait }
            return .automatic
        }()
        let isCompactFolded = !baseSplitShowsSecondary && !metrics.isTabletop && !isEffectiveFoldedFullscreen

        let baseCompactHeight = max(
            180,
            min(metrics.containerSize.width * 9.0 / 16.0, metrics.containerSize.height * 0.48)
        )
        let compactVideoHeight = isBlockKeywordFocused ? min(baseCompactHeight, 128) : baseCompactHeight

        ZStack {
            DuoTheme.canvasBackground(oledBlack: effectiveSettings.oledBlack)
                .ignoresSafeArea()

            // Single unconditional DuoSplitContainer + VStack keeping AVPlayerSurface permanently at child 0
            // across Folded / Folded Fullscreen / Folded Landscape / Unfolded / Unfolded Portrait / Full-Cinema / Tabletop.
            DuoSplitContainer(
                metrics: metrics,
                splitRatio: 0.62,
                hideSecondaryInSplit: canToggleFullCinema && isFullCinema
            ) {
                VStack(spacing: 0) {
                    videoStage(
                        metrics: metrics,
                        showOverlayControls: !metrics.isTabletop,
                        canToggleFullCinema: canToggleFullCinema,
                        isFullscreenActive: isFullscreenActive,
                        isFoldedLandscape: isFoldedLandscape
                    )
                    .frame(
                        maxWidth: .infinity,
                        minHeight: isCompactFolded ? compactVideoHeight : 0,
                        maxHeight: isCompactFolded ? compactVideoHeight : .infinity
                    )
                    .animation(.easeInOut(duration: 0.2), value: isBlockKeywordFocused)

                    if isCompactFolded {
                        foldedBelowVideoPanel
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } secondary: {
                if metrics.isTabletop {
                    tabletopControlDeck
                } else {
                    unfoldedSidePanel
                }
            }
            .ignoresSafeArea(isFullscreenActive ? .all : [])

            PlayerStageToastOverlay(controller: controller)
        }
        .preferredColorScheme(.dark)
        .duoChromePreferences(
            DuoChromePreferences(
                prefersStatusBarHidden: isFullscreenActive,
                prefersHomeIndicatorAutoHidden: isFullscreenActive,
                deferSystemGestures: isFullscreenActive,
                orientation: desiredOrientation,
                disableVerticalBar: true
            )
        )
        .onChange(of: isFoldedLandscape) { _, landscape in
            if !landscape && foldedWantsPortraitExit {
                foldedWantsPortraitExit = false
            }
        }
        .task(id: sessionTaskKey) {
            await startPlayback()
        }
        .onAppear {
            wireCallbacks()
            scheduleHUDAutoHide()
        }
        .onChange(of: settings) { _, newValue in
            if sliderSettingsDraft == nil {
                controller.applySettings(newValue)
            }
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
        .onChange(of: isHoldBoosting) { _, boosting in
            if boosting && dragMode == .none && !isLive {
                controller.setBoost2x(true)
            } else if !boosting {
                if controller.isBoosted2x {
                    lastBoostEndedClock = ProcessInfo.processInfo.systemUptime
                }
                controller.setBoost2x(false)
            }
        }
        .onChange(of: selectedSideTab) { _, tab in
            if tab == .comments && controller.comments.isEmpty {
                Task { await controller.loadComments(reset: true) }
            }
        }
        .onChange(of: selectedFoldedTab) { _, tab in
            if tab == .comments && controller.comments.isEmpty {
                Task { await controller.loadComments(reset: true) }
            }
        }
        .onDisappear {
            flushPendingSliderSettings()
            hudHideTask?.cancel()
            hudHideTask = nil
            gestureBadgeHideTask?.cancel()
            gestureBadgeHideTask = nil
            controller.setBoost2x(false)
            controller.danmakuEngine.setRecentPanelVisible(false)
            controller.onPlaybackEnded = nil
            controller.onRemoteNextTrack = nil
            controller.onRemotePreviousTrack = nil
        }
        .sheet(item: $activeSheet, onDismiss: { flushPendingSliderSettings() }) { sheet in
            sheetView(for: sheet)
        }
    }

    // MARK: - Core Video Stage (AVPlayer + Danmaku + Subtitles + Gestures + HUD + Lock)

    private func videoStage(
        metrics: DuoLayoutMetrics,
        showOverlayControls: Bool,
        canToggleFullCinema: Bool,
        isFullscreenActive: Bool,
        isFoldedLandscape: Bool
    ) -> some View {
        let canSwipeLiveChannels = (activeCard.isLive || isLive) && queue.count > 1
        let effectiveShowHUD = showHUD
            || controller.errorMessage != nil
            || (!controller.showsPauseControl && !controller.isLoading && !controller.isBuffering)

        return GeometryReader { geo in
            ZStack {
                Color.black

                // First-frame shutter poster eliminates black flash during episode/card switches.
                if !controller.hasRenderedFirstFrame && !displayCover.isEmpty {
                    CoverAsyncImage(
                        urlString: displayCover,
                        source: activeCard.source,
                        loader: imageLoader,
                        contentMode: useAspectFill ? .fill : .fit
                    )
                    .opacity(0.68)
                }

                AVPlayerSurface(
                    player: controller.player,
                    videoGravity: videoGravity,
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

                // 60/120fps Canvas Danmaku Layer with stable topInset (never teleports on HUD toggle) & video-rect bounding.
                DanmakuOverlay(
                    engine: controller.danmakuEngine,
                    isPlaying: controller.isPlaying,
                    isBuffering: controller.isBuffering,
                    isLive: isLive,
                    isSupported: controller.session?.danmaku.supported ?? false,
                    playbackRate: controller.isBoosted2x ? 2.0 : Double(controller.playbackRate),
                    topInset: 10,
                    videoAspectRatio: activeVideoAspect,
                    videoGravity: videoGravity,
                    timeProvider: { controller.livePlaybackTimeSec() }
                )

                // 10Hz Bilingual & Overlapping Subtitle Layer.
                SubtitleOverlay(
                    cues: controller.subtitleCues,
                    currentTimeSec: controller.currentTimeSec,
                    enabled: effectiveSettings.subtitles,
                    bilingual: effectiveSettings.subtitleBilingual,
                    isBilingualTrack: controller.selectedSubtitleTrack?.bilingual ?? false,
                    fontScale: effectiveSettings.subtitleSize,
                    bottomPadding: (showOverlayControls && effectiveShowHUD && !lockState.isLocked)
                        ? (88 + (isFullscreenActive ? metrics.safeAreaInsets.bottom : 0))
                        : (16 + (isFullscreenActive ? metrics.safeAreaInsets.bottom : 0)),
                    isPlaying: controller.isActivelyAdvancing,
                    timeProvider: { controller.livePlaybackTimeSec() }
                )

                // Full mobile gesture layer: instant single-tap HUD, double-tap ±10s/play-pause,
                // long-press 2× boost, horizontal scrub, vertical brightness/volume, and live-only channel swipe.
                if showOverlayControls && !lockState.isLocked {
                    videoGestureLayer(
                        stageSize: geo.size,
                        canSwipeLiveChannels: canSwipeLiveChannels
                    )
                }

                if controller.isLoading || controller.isBuffering {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(1.2)
                }

                if controller.isBoosted2x {
                    VStack {
                        HStack(spacing: 6) {
                            Image(systemName: "forward.fill")
                            Text("2.0× 倍速播放中")
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(Color.black.opacity(0.68)))
                        .padding(.top, isFullscreenActive ? max(46, metrics.safeAreaInsets.top + 36) : 46)
                        Spacer()
                    }
                    .allowsHitTesting(false)
                }

                if let gestureOverlay {
                    PlayerGestureOverlayBadge(state: gestureOverlay, accent: accent)
                        .transition(.opacity)
                }

                if let errorMessage = controller.errorMessage {
                    VStack(spacing: 12) {
                        DuoErrorBanner(
                            message: errorMessage,
                            action: controller.errorAction,
                            accent: accent,
                            onRetry: { Task { await retryPlayback() } },
                            onOpenLogin: onOpenLogin.map { cb in { cb(activeCard.source) } },
                            onOpenSettings: onOpenSettings
                        )
                        if controller.needsExternalPlayer {
                            Button {
                                activeSheet = .externalPlayer
                            } label: {
                                Label("使用外部播放器打开 (Infuse / VLC)", systemImage: "arrow.up.forward.app.fill")
                            }
                            .buttonStyle(DuoPillButtonStyle(active: true, accent: .orange))
                        }
                    }
                    .padding(16)
                }

                // Overlay HUD controls (auto-shown on error or pause so Back is never unreachable).
                if showOverlayControls && effectiveShowHUD && !lockState.isLocked {
                    hudOverlay(
                        metrics: metrics,
                        canToggleFullCinema: canToggleFullCinema,
                        isFullscreenActive: isFullscreenActive,
                        isFoldedLandscape: isFoldedLandscape
                    )
                }

                // Auto-hiding touch screen lock overlay (`TouchPlayback.kt` parity).
                if showOverlayControls {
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

    private func videoGestureLayer(stageSize: CGSize, canSwipeLiveChannels: Bool) -> some View {
        let tapGesture = SpatialTapGesture()
            .onEnded { value in
                handleSpatialTap(at: value.location, stageSize: stageSize)
            }

        let dragGesture = DragGesture(minimumDistance: 16)
            .onChanged { value in
                guard !isHoldBoosting else { return }
                handleVideoDragChanged(
                    value,
                    stageSize: stageSize,
                    canSwipeLiveChannels: canSwipeLiveChannels
                )
            }
            .onEnded { value in
                handleVideoDragEnded(
                    value,
                    stageSize: stageSize,
                    canSwipeLiveChannels: canSwipeLiveChannels
                )
            }

        let boostGesture = LongPressGesture(minimumDuration: 0.35, maximumDistance: 18)
            .sequenced(before: DragGesture(minimumDistance: 0))
            .updating($isHoldBoosting) { value, state, _ in
                guard !isLive && dragMode == .none else { return }
                if case .second(true, _) = value {
                    state = true
                }
            }
            .onEnded { _ in
                controller.setBoost2x(false)
            }

        return Color.clear
            .contentShape(Rectangle())
            .gesture(tapGesture)
            .simultaneousGesture(dragGesture)
            .simultaneousGesture(boostGesture)
    }

    private func handleSpatialTap(at location: CGPoint, stageSize: CGSize) {
        let now = ProcessInfo.processInfo.systemUptime
        guard !isHoldBoosting && dragMode == .none && (now - lastBoostEndedClock) > 0.25 else {
            return
        }
        let deltaT = now - lastTapClock
        let dist = hypot(location.x - lastTapLocation.x, location.y - lastTapLocation.y)

        if deltaT > 0 && deltaT <= 0.26 && dist < 64 {
            // Double tap detected: restore pre-tap HUD visibility and run zone action.
            lastTapClock = 0
            showHUD = preTapShowHUD
            let width = max(stageSize.width, 1)
            if !isLive && location.x < width * 0.30 {
                controller.seekBy(-10)
                showTransientGestureBadge(.seekStep(-10))
            } else if !isLive && location.x > width * 0.70 {
                controller.seekBy(10)
                showTransientGestureBadge(.seekStep(10))
            } else {
                controller.togglePlayPause()
                revealHUD()
            }
            return
        }

        // Single tap: instant HUD toggle with ZERO 300ms delay!
        preTapShowHUD = showHUD
        lastTapClock = now
        lastTapLocation = location
        withAnimation(.easeInOut(duration: 0.16)) {
            showHUD.toggle()
        }
        if showHUD {
            scheduleHUDAutoHide()
        }
    }

    private func handleVideoDragChanged(
        _ value: DragGesture.Value,
        stageSize: CGSize,
        canSwipeLiveChannels: Bool
    ) {
        let dx = value.translation.width
        let dy = value.translation.height

        if dragMode == .none {
            if abs(dx) >= abs(dy) {
                guard !isLive && controller.durationSec > 1 else { return }
                dragMode = .scrub
                dragStartValue = controller.currentTimeSec
                isScrubbing = true
                hudHideTask?.cancel()
            } else if canSwipeLiveChannels {
                dragMode = .liveChannel
            } else {
                let isLeftHalf = value.startLocation.x < max(stageSize.width, 1) * 0.5
                if isLeftHalf {
                    dragMode = .brightness
                    dragStartValue = Double(PlayerHardwareAdjuster.shared.currentBrightness())
                } else {
                    dragMode = .volume
                    dragStartValue = Double(PlayerHardwareAdjuster.shared.currentVolume())
                }
            }
        }

        switch dragMode {
        case .scrub:
            let spanSec = min(max(controller.durationSec * 0.45, 60.0), 240.0)
            let deltaSec = Double(dx / max(stageSize.width, 1)) * spanSec
            let target = min(max(0, dragStartValue + deltaSec), controller.durationSec)
            gestureOverlay = .scrub(
                targetSec: target,
                durationSec: controller.durationSec,
                deltaSec: target - dragStartValue
            )

        case .brightness:
            let delta = Double(-dy / max(stageSize.height * 0.72, 160))
            let next = min(max(dragStartValue + delta, 0.02), 1.0)
            PlayerHardwareAdjuster.shared.setBrightness(CGFloat(next))
            gestureOverlay = .brightness(next)

        case .volume:
            let delta = Double(-dy / max(stageSize.height * 0.72, 160))
            let next = min(max(dragStartValue + delta, 0.0), 1.0)
            PlayerHardwareAdjuster.shared.setVolume(Float(next))
            gestureOverlay = .volume(next)

        case .liveChannel, .none:
            break
        }
    }

    private func handleVideoDragEnded(
        _ value: DragGesture.Value,
        stageSize: CGSize,
        canSwipeLiveChannels: Bool
    ) {
        let mode = dragMode
        dragMode = .none

        switch mode {
        case .scrub:
            isScrubbing = false
            if case .scrub(let targetSec, _, _) = gestureOverlay {
                controller.seek(to: targetSec)
            }
            gestureOverlay = nil
            if showHUD {
                scheduleHUDAutoHide()
            }

        case .brightness, .volume:
            gestureBadgeHideTask?.cancel()
            gestureBadgeHideTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 700_000_000)
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.18)) {
                    gestureOverlay = nil
                }
            }

        case .liveChannel:
            guard canSwipeLiveChannels else { return }
            let dx = value.translation.width
            let dy = value.translation.height
            guard abs(dy) > abs(dx), abs(dy) >= 48 else { return }
            if dy <= -48 {
                playNextItem()
                revealHUD()
            } else if dy >= 48 {
                playPreviousItem()
                revealHUD()
            }

        case .none:
            break
        }
    }

    private func showTransientGestureBadge(_ state: PlayerGestureOverlayState) {
        gestureBadgeHideTask?.cancel()
        withAnimation(.easeInOut(duration: 0.12)) {
            gestureOverlay = state
        }
        gestureBadgeHideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 750_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                gestureOverlay = nil
            }
        }
    }

    // MARK: - Video HUD Overlay (Complete In-Fullscreen Drawers & Actions)

    private func hudOverlay(
        metrics: DuoLayoutMetrics,
        canToggleFullCinema: Bool,
        isFullscreenActive: Bool,
        isFoldedLandscape: Bool
    ) -> some View {
        let isExpanded = canToggleFullCinema ? isFullCinema : (isFoldedFullscreen || isFoldedLandscape)
        let topPad: CGFloat = isFullscreenActive ? max(10, metrics.safeAreaInsets.top) : 10
        let bottomPad: CGFloat = isFullscreenActive ? max(10, metrics.safeAreaInsets.bottom) : 10
        let leadingPad: CGFloat = isFullscreenActive ? max(14, metrics.safeAreaInsets.leading + 8) : 12
        let trailingPad: CGFloat = isFullscreenActive ? max(14, metrics.safeAreaInsets.trailing + 8) : 12

        return VStack(spacing: 0) {
            // Top bar
            HStack(spacing: 8) {
                Button {
                    if !canToggleFullCinema && isFoldedFullscreen {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                            isFoldedFullscreen = false
                            if isFoldedLandscape {
                                foldedWantsPortraitExit = true
                            }
                        }
                    } else {
                        onClose()
                    }
                } label: {
                    Image(systemName: "chevron.backward")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(Color.black.opacity(0.5)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("返回")

                Text(displayTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Spacer(minLength: 6)

                if isFullscreenActive {
                    Button {
                        useAspectFill.toggle()
                        scheduleHUDAutoHide()
                    } label: {
                        Image(systemName: useAspectFill ? "arrow.down.forward.and.arrow.up.backward" : "arrow.up.backward.and.arrow.down.forward")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(useAspectFill ? accent : .white)
                            .frame(width: 36, height: 36)
                            .background(Circle().fill(Color.black.opacity(0.5)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(useAspectFill ? "切换适应画面" : "切换铺满画面")
                }

                if controller.isPiPSupported {
                    Button {
                        controller.togglePiP()
                    } label: {
                        Image(systemName: controller.isPiPActive ? "pip.exit" : "pip.enter")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(Circle().fill(Color.black.opacity(0.5)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("画中画")
                }

                if controller.needsExternalPlayer || (isFullscreenActive && !(controller.session?.streamUrl.isEmpty ?? true)) {
                    Button {
                        activeSheet = .externalPlayer
                    } label: {
                        Image(systemName: "arrow.up.forward.app")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(controller.needsExternalPlayer ? .orange : .white)
                            .frame(width: 36, height: 36)
                            .background(Circle().fill(Color.black.opacity(0.5)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("外部播放器")
                }

                if isFullscreenActive {
                    Button {
                        activeSheet = .more
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(Circle().fill(Color.black.opacity(0.5)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("更多操作")
                }

                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        if canToggleFullCinema {
                            isFullCinema.toggle()
                        } else if isFoldedFullscreen {
                            isFoldedFullscreen = false
                            if isFoldedLandscape {
                                foldedWantsPortraitExit = true
                            }
                        } else if isFoldedLandscape {
                            foldedWantsPortraitExit = true
                        } else {
                            foldedWantsPortraitExit = false
                            isFoldedFullscreen = true
                        }
                    }
                    scheduleHUDAutoHide()
                } label: {
                    Image(systemName: isExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(Color.black.opacity(0.5)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    canToggleFullCinema
                        ? (isFullCinema ? "显示侧边栏" : "全屏影院")
                        : (isExpanded ? "退出全屏" : "全屏播放")
                )
            }
            .padding(.leading, leadingPad)
            .padding(.trailing, trailingPad)
            .padding(.top, topPad)
            .padding(.bottom, 12)
            .background(
                LinearGradient(colors: [.black.opacity(0.72), .clear], startPoint: .top, endPoint: .bottom)
            )

            Spacer()

            // Bottom transport, scrub bar & in-fullscreen quick drawers
            VStack(spacing: 4) {
                if !isLive {
                    PlayerScrubBar(
                        currentSec: controller.currentTimeSec,
                        durationSec: controller.durationSec,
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
                }

                HStack(spacing: 10) {
                    Button {
                        controller.togglePlayPause()
                        scheduleHUDAutoHide()
                    } label: {
                        Image(systemName: controller.showsPauseControl ? "pause.fill" : "play.fill")
                            .font(.body.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 32, height: 32)
                    }
                    .buttonStyle(.plain)

                    if canPlayNext {
                        Button {
                            playNextItem()
                            scheduleHUDAutoHide()
                        } label: {
                            Image(systemName: "forward.end.fill")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(width: 28, height: 32)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("下一集")
                    }

                    if isLive {
                        HStack(spacing: 5) {
                            Circle().fill(DuoTheme.danger).frame(width: 7, height: 7)
                            Text(queue.count > 1 ? "直播中 · 上下切台" : "直播中")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 4)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            if controller.session?.danmaku.supported == true {
                                Button {
                                    updateSettingsImmediate { $0.danmaku.toggle() }
                                } label: {
                                    Image(systemName: effectiveSettings.danmaku ? "text.bubble.fill" : "text.bubble")
                                        .font(.subheadline)
                                        .foregroundStyle(effectiveSettings.danmaku ? accent : .white.opacity(0.75))
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(effectiveSettings.danmaku ? "关闭弹幕" : "开启弹幕")

                                if isFullscreenActive {
                                    Button("弹幕设置") {
                                        activeSheet = .danmaku
                                    }
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .buttonStyle(.plain)
                                }
                            }

                            if let subs = controller.session?.subtitles, !subs.isEmpty {
                                Button("字幕") {
                                    activeSheet = .subtitle
                                }
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(effectiveSettings.subtitles ? accent : .white)
                                .buttonStyle(.plain)
                            }

                            if !isLive {
                                Button(String(format: "%.2g×", controller.playbackRate)) {
                                    activeSheet = .speed
                                }
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundStyle(.white)
                                .buttonStyle(.plain)
                            }

                            if let qualities = controller.session?.qualities, !qualities.isEmpty {
                                Button(activeQualityLabel) {
                                    activeSheet = .quality
                                }
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .buttonStyle(.plain)
                            }

                            if isFullscreenActive {
                                if let routes = controller.session?.routes, routes.count > 1 {
                                    Button("线路") {
                                        activeSheet = .route
                                    }
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .buttonStyle(.plain)
                                }

                                if hasEpisodesOrQueue {
                                    Button(isLive ? "频道" : "选集") {
                                        activeSheet = .episodes
                                    }
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .buttonStyle(.plain)
                                }

                                Button("评论") {
                                    activeSheet = .comments
                                    Task { await controller.loadComments(reset: controller.comments.isEmpty) }
                                }
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            .padding(.leading, leadingPad)
            .padding(.trailing, trailingPad)
            .padding(.bottom, bottomPad)
            .padding(.top, 12)
            .background(
                LinearGradient(colors: [.clear, .black.opacity(0.76)], startPoint: .top, endPoint: .bottom)
            )
        }
    }

    // MARK: - Folded Below-Video Panel

    private var foldedBelowVideoPanel: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(displayTitle)
                            .font(.headline)
                            .foregroundStyle(DuoTheme.textPrimary)
                            .lineLimit(2)
                        HStack(spacing: 8) {
                            if !displayAuthor.isEmpty {
                                Text(displayAuthor)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(accent)
                            }
                            Text(activeCard.source.fallbackLabel)
                                .font(.caption2)
                                .foregroundStyle(DuoTheme.textSecondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(DuoTheme.surfaceElevated))
                            if isLive {
                                Text("LIVE")
                                    .font(.caption2.bold())
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(DuoTheme.danger))
                            }
                        }
                    }
                    Spacer()
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        interactionButtonsRow

                        if !isLive {
                            Button {
                                updateSettingsImmediate { $0.skipIntroOutro.toggle() }
                            } label: {
                                Label(effectiveSettings.skipIntroOutro ? "跳过片头尾" : "片头片尾关", systemImage: "forward.frame")
                            }
                            .buttonStyle(DuoPillButtonStyle(active: effectiveSettings.skipIntroOutro, accent: accent))

                            Button {
                                activeSheet = .speed
                            } label: {
                                Label(String(format: "%.2g×", controller.playbackRate), systemImage: "speedometer")
                            }
                            .buttonStyle(DuoPillButtonStyle(accent: accent))
                        }

                        if let qualities = controller.session?.qualities, !qualities.isEmpty {
                            Button {
                                activeSheet = .quality
                            } label: {
                                Label(activeQualityLabel, systemImage: "sparkles.tv")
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

                        if controller.session?.danmaku.supported == true {
                            Button {
                                activeSheet = .danmaku
                            } label: {
                                Label(effectiveSettings.danmaku ? "弹幕开" : "弹幕关", systemImage: "text.bubble")
                            }
                            .buttonStyle(DuoPillButtonStyle(active: effectiveSettings.danmaku, accent: accent))
                        }

                        if let subs = controller.session?.subtitles, !subs.isEmpty {
                            Button {
                                activeSheet = .subtitle
                            } label: {
                                Label("字幕", systemImage: "captions.bubble")
                            }
                            .buttonStyle(DuoPillButtonStyle(active: effectiveSettings.subtitles, accent: accent))
                        }

                        Button {
                            useAspectFill.toggle()
                        } label: {
                            Label(useAspectFill ? "铺满画面" : "适应画面", systemImage: "aspectratio")
                        }
                        .buttonStyle(DuoPillButtonStyle(active: useAspectFill, accent: accent))

                        if controller.isPiPSupported {
                            Button {
                                controller.togglePiP()
                            } label: {
                                Label(controller.isPiPActive ? "退出画中画" : "画中画", systemImage: "pip")
                            }
                            .buttonStyle(DuoPillButtonStyle(active: controller.isPiPActive, accent: accent))
                        }

                        if controller.needsExternalPlayer || !(controller.session?.streamUrl.isEmpty ?? true) {
                            Button {
                                activeSheet = .externalPlayer
                            } label: {
                                Label("外部播放器", systemImage: "arrow.up.forward.app")
                            }
                            .buttonStyle(DuoPillButtonStyle(active: controller.needsExternalPlayer, accent: .orange))
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(DuoTheme.surface)

            Divider().overlay(DuoTheme.stroke)

            PlayerPanelTabs(
                tabs: FoldedTab.allCases,
                selection: $selectedFoldedTab,
                accent: accent,
                title: \.rawValue
            )
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            switch selectedFoldedTab {
            case .episodes:
                episodesAndQueueScrollView
            case .comments:
                PlayerCommentsPanel(
                    controller: controller,
                    imageLoader: imageLoader,
                    source: activeCard.source,
                    accent: accent
                )
            case .danmaku:
                danmakuLiveAndSettingsPanel
            }
        }
        .background(DuoTheme.canvasBackground(oledBlack: effectiveSettings.oledBlack))
    }

    @ViewBuilder
    private var interactionButtonsRow: some View {
        let actions = controller.session?.actions ?? PlayActions()
        if actions.canLike {
            Button {
                Task { await controller.toggleInteraction(.like) }
            } label: {
                Label(
                    actions.likeCount > 0 ? DuoFormatters.count(actions.likeCount) : "点赞",
                    systemImage: actions.liked ? "hand.thumbsup.fill" : "hand.thumbsup"
                )
            }
            .buttonStyle(DuoPillButtonStyle(active: actions.liked, accent: accent))
        }

        if isBiliVOD {
            Button {
                Task { await controller.toggleInteraction(.coin) }
            } label: {
                Label("投币", systemImage: "bitcoinsign.circle")
            }
            .buttonStyle(DuoPillButtonStyle(accent: accent))

            Button {
                Task { await controller.toggleInteraction(.triple) }
            } label: {
                Label("三连", systemImage: "sparkles")
            }
            .buttonStyle(DuoPillButtonStyle(active: actions.liked && actions.collected, accent: accent))
        }

        if actions.canCollect {
            Button {
                Task { await controller.toggleInteraction(.collect) }
            } label: {
                Label(actions.collected ? "已收藏" : "收藏", systemImage: actions.collected ? "star.fill" : "star")
            }
            .buttonStyle(DuoPillButtonStyle(active: actions.collected, accent: .orange))
        }

        if actions.canFollow {
            Button {
                Task { await controller.toggleInteraction(.follow) }
            } label: {
                Label(actions.followed ? "已关注" : "关注", systemImage: actions.followed ? "checkmark" : "plus")
            }
            .buttonStyle(DuoPillButtonStyle(active: actions.followed, accent: accent))
        }
    }

    // MARK: - Unfolded Side Panel

    private var unfoldedSidePanel: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Text(displayTitle)
                    .font(.headline)
                    .foregroundStyle(DuoTheme.textPrimary)
                    .lineLimit(2)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        if !displayAuthor.isEmpty {
                            Text(displayAuthor)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(accent)
                        }
                        interactionButtonsRow
                        if !isLive {
                            Button {
                                updateSettingsImmediate { $0.skipIntroOutro.toggle() }
                            } label: {
                                Label("片头片尾", systemImage: "forward.frame")
                            }
                            .buttonStyle(DuoPillButtonStyle(active: effectiveSettings.skipIntroOutro, accent: accent))
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            PlayerPanelTabs(
                tabs: SideTab.allCases,
                selection: $selectedSideTab,
                accent: accent,
                compact: true,
                title: \.rawValue
            )
            .padding(.horizontal, 12)
            .padding(.bottom, 10)

            Divider().overlay(DuoTheme.stroke)

            switch selectedSideTab {
            case .danmaku:
                danmakuLiveAndSettingsPanel
            case .episodes:
                episodesAndQueueScrollView
            case .routes:
                routesAndQualityPanel
            case .comments:
                PlayerCommentsPanel(
                    controller: controller,
                    imageLoader: imageLoader,
                    source: activeCard.source,
                    accent: accent
                )
            }
        }
        .background(DuoTheme.surface)
    }

    // MARK: - Tabletop Control Deck (Scrollable + Comments + Interactions + Skip Intro/Outro)

    private var tabletopControlDeck: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 12) {
                HStack(spacing: 10) {
                    Button(action: onClose) {
                        Image(systemName: "chevron.backward")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(Circle().fill(DuoTheme.surfaceElevated))
                    }
                    .buttonStyle(.plain)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(displayTitle)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(DuoTheme.textPrimary)
                            .lineLimit(1)
                        if !displayAuthor.isEmpty {
                            Text(displayAuthor)
                                .font(.caption2)
                                .foregroundStyle(DuoTheme.textSecondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer()
                    if isLive {
                        Text("LIVE")
                            .font(.caption2.bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(DuoTheme.danger))
                    }
                }

                if !isLive {
                    PlayerScrubBar(
                        currentSec: controller.currentTimeSec,
                        durationSec: controller.durationSec,
                        accent: accent,
                        compact: false,
                        onSeek: { controller.seek(to: $0) }
                    )
                }

                HStack(spacing: 20) {
                    if !isLive {
                        Button {
                            controller.seekBy(-10)
                        } label: {
                            Image(systemName: "gobackward.10")
                                .font(.title3)
                                .frame(width: 44, height: 44)
                                .background(Circle().fill(DuoTheme.surfaceElevated))
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        playPreviousItem()
                    } label: {
                        Image(systemName: "backward.end.fill")
                            .font(.title3)
                            .frame(width: 44, height: 44)
                            .background(Circle().fill(DuoTheme.surfaceElevated))
                    }
                    .buttonStyle(.plain)
                    .disabled(!canPlayPrevious)
                    .opacity(canPlayPrevious ? 1 : 0.35)

                    Button {
                        controller.togglePlayPause()
                    } label: {
                        Image(systemName: controller.showsPauseControl ? "pause.fill" : "play.fill")
                            .font(.title2)
                            .foregroundStyle(onAccent)
                            .frame(width: 58, height: 58)
                            .background(Circle().fill(accent))
                    }
                    .buttonStyle(.plain)

                    Button {
                        playNextItem()
                    } label: {
                        Image(systemName: "forward.end.fill")
                            .font(.title3)
                            .frame(width: 44, height: 44)
                            .background(Circle().fill(DuoTheme.surfaceElevated))
                    }
                    .buttonStyle(.plain)
                    .disabled(!canPlayNext)
                    .opacity(canPlayNext ? 1 : 0.35)

                    if !isLive {
                        Button {
                            controller.seekBy(10)
                        } label: {
                            Image(systemName: "goforward.10")
                                .font(.title3)
                                .frame(width: 44, height: 44)
                                .background(Circle().fill(DuoTheme.surfaceElevated))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .foregroundStyle(DuoTheme.textPrimary)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        interactionButtonsRow

                        Button {
                            activeSheet = .comments
                            Task { await controller.loadComments(reset: controller.comments.isEmpty) }
                        } label: {
                            Label("评论", systemImage: "bubble.right.fill")
                        }
                        .buttonStyle(DuoPillButtonStyle(accent: accent))

                        if !isLive {
                            Button {
                                updateSettingsImmediate { $0.skipIntroOutro.toggle() }
                            } label: {
                                Label("片头片尾", systemImage: "forward.frame")
                            }
                            .buttonStyle(DuoPillButtonStyle(active: effectiveSettings.skipIntroOutro, accent: accent))

                            Button {
                                activeSheet = .speed
                            } label: {
                                Label(String(format: "%.2g×", controller.playbackRate), systemImage: "speedometer")
                            }
                            .buttonStyle(DuoPillButtonStyle(accent: accent))
                        }

                        if let qualities = controller.session?.qualities, !qualities.isEmpty {
                            Button {
                                activeSheet = .quality
                            } label: {
                                Label(activeQualityLabel, systemImage: "sparkles.tv")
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

                        if hasEpisodesOrQueue {
                            Button {
                                activeSheet = .episodes
                            } label: {
                                Label(isLive ? "频道" : "选集", systemImage: "list.number")
                            }
                            .buttonStyle(DuoPillButtonStyle(accent: accent))
                        }

                        if controller.session?.danmaku.supported == true {
                            Button {
                                activeSheet = .danmaku
                            } label: {
                                Label(effectiveSettings.danmaku ? "弹幕" : "弹幕关", systemImage: "text.bubble")
                            }
                            .buttonStyle(DuoPillButtonStyle(active: effectiveSettings.danmaku, accent: accent))
                        }

                        if let subs = controller.session?.subtitles, !subs.isEmpty {
                            Button {
                                activeSheet = .subtitle
                            } label: {
                                Label("字幕", systemImage: "captions.bubble")
                            }
                            .buttonStyle(DuoPillButtonStyle(active: effectiveSettings.subtitles, accent: accent))
                        }

                        if controller.isPiPSupported {
                            Button {
                                controller.togglePiP()
                            } label: {
                                Label("画中画", systemImage: "pip")
                            }
                            .buttonStyle(DuoPillButtonStyle(active: controller.isPiPActive, accent: accent))
                        }

                        if controller.needsExternalPlayer || !(controller.session?.streamUrl.isEmpty ?? true) {
                            Button {
                                activeSheet = .externalPlayer
                            } label: {
                                Label("外部播放器", systemImage: "arrow.up.forward.app")
                            }
                            .buttonStyle(DuoPillButtonStyle(active: controller.needsExternalPlayer, accent: .orange))
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(DuoTheme.surface)
    }

    // MARK: - Side & Tab Panels

    private var episodesAndQueueScrollView: some View {
        ScrollView {
            episodesAndQueueContent
                .padding(14)
        }
    }

    /// Non-scrolling inner content so `.episodes` sheet never nests a `ScrollView` inside a `ScrollView`.
    private var episodesAndQueueContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let episodes = controller.session?.episodes, !episodes.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("选集 (\(episodes.count))")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DuoTheme.textSecondary)

                    PlayerEpisodeGrid(
                        episodes: episodes,
                        currentEpisodeIndex: controller.session?.currentEpisodeIndex,
                        accent: accent,
                        minimumItemWidth: 84
                    ) { index in
                        Task { await controller.selectEpisode(index) }
                        activeSheet = nil
                    }
                }
            }

            if !queue.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text(isLive ? "直播频道 (\(queue.count))" : "播放队列")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DuoTheme.textSecondary)

                    LazyVStack(spacing: 8) {
                        ForEach(queue) { item in
                            let isCurrent = item.id == activeCard.id && item.source == activeCard.source
                            Button {
                                switchToCard(item)
                                activeSheet = nil
                            } label: {
                                HStack(spacing: 10) {
                                    CoverAsyncImage(
                                        urlString: item.cover,
                                        source: item.source,
                                        loader: imageLoader,
                                        contentMode: .fill
                                    )
                                    .frame(width: 72, height: 46)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))

                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.title)
                                            .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                                            .foregroundStyle(isCurrent ? DuoTheme.textPrimary : DuoTheme.textSecondary)
                                            .lineLimit(2)
                                        if !item.author.isEmpty {
                                            Text(item.author)
                                                .font(.caption)
                                                .foregroundStyle(DuoTheme.textTertiary)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer()
                                    if isCurrent {
                                        Image(systemName: "waveform")
                                            .foregroundStyle(accent)
                                    }
                                }
                                .padding(8)
                                .background(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(isCurrent ? accent.opacity(0.20) : DuoTheme.surfaceElevated)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                .stroke(isCurrent ? accent.opacity(0.55) : DuoTheme.stroke, lineWidth: 1)
                                        )
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            if (controller.session?.episodes.isEmpty ?? true) && queue.isEmpty {
                Text("当前内容为单集视频")
                    .font(.footnote)
                    .foregroundStyle(DuoTheme.textTertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.top, 24)
            }
        }
    }

    private var routesAndQualityPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let routes = controller.session?.routes, !routes.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("播放线路")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(DuoTheme.textSecondary)
                        PlayerRoutePicker(routes: routes, accent: accent, style: .grid) { routeId in
                            Task { await controller.selectRoute(routeId) }
                        }
                    }
                }

                if let qualities = controller.session?.qualities, !qualities.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("清晰度")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(DuoTheme.textSecondary)
                        PlayerQualityPicker(qualities: qualities, accent: accent, style: .grid) { qualityId in
                            Task { await controller.selectQuality(qualityId) }
                        }
                    }
                }

                if let subs = controller.session?.subtitles, !subs.isEmpty {
                    subtitleSettingsContent(tracks: subs)
                }

                if controller.needsExternalPlayer || !(controller.session?.streamUrl.isEmpty ?? true) {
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
            .padding(14)
        }
    }

    private var danmakuLiveAndSettingsPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                danmakuControlsContent

                Divider().overlay(DuoTheme.stroke)

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(isLive ? "实时弹幕" : "弹幕列表")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(DuoTheme.textSecondary)
                        Spacer()
                        Text("\(controller.danmakuEngine.recentItems.count) / \(controller.danmakuEngine.loadedCount) 条")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(DuoTheme.textTertiary)
                    }

                    if controller.danmakuEngine.recentItems.isEmpty {
                        Text(controller.session?.danmaku.supported == true ? "等待弹幕流入..." : "当前视频无弹幕源")
                            .font(.footnote)
                            .foregroundStyle(DuoTheme.textTertiary)
                            .padding(.vertical, 12)
                    } else {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(controller.danmakuEngine.recentItems.suffix(60).reversed()) { item in
                                HStack(alignment: .top, spacing: 8) {
                                    if !isLive {
                                        Text(DuoFormatters.duration(Int(item.timeSec)))
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(DuoTheme.textTertiary)
                                    }
                                    Text(item.text)
                                        .font(.caption)
                                        .foregroundStyle(DuoTheme.textPrimary)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(DuoTheme.surfaceElevated.opacity(0.7))
                                )
                            }
                        }
                    }
                }
            }
            .padding(14)
        }
        .scrollDismissesKeyboard(.interactively)
        .onAppear {
            controller.danmakuEngine.setRecentPanelVisible(true, currentTimeSec: controller.currentTimeSec)
        }
        .onDisappear {
            controller.danmakuEngine.setRecentPanelVisible(false)
        }
    }

    private var danmakuControlsContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle(
                "开启弹幕",
                isOn: Binding(
                    get: { effectiveSettings.danmaku },
                    set: { val in updateSettingsImmediate { $0.danmaku = val } }
                )
            )
            .tint(accent)

            sliderRow(
                title: "弹幕密度",
                valueText: String(format: "%.0f%%", effectiveSettings.danmakuDensity * 100),
                value: Binding(
                    get: { DuoPlaybackLimits.clamp(effectiveSettings.danmakuDensity, to: DuoPlaybackLimits.danmakuDensity) },
                    set: { val in updateSettingsDebounced { $0.danmakuDensity = val } }
                ),
                range: DuoPlaybackLimits.danmakuDensity
            )

            sliderRow(
                title: "不透明度",
                valueText: String(format: "%.0f%%", effectiveSettings.danmakuOpacity * 100),
                value: Binding(
                    get: { DuoPlaybackLimits.clamp(effectiveSettings.danmakuOpacity, to: DuoPlaybackLimits.danmakuOpacity) },
                    set: { val in updateSettingsDebounced { $0.danmakuOpacity = val } }
                ),
                range: DuoPlaybackLimits.danmakuOpacity
            )

            sliderRow(
                title: "字号缩放",
                valueText: String(format: "%.2g×", effectiveSettings.danmakuSize),
                value: Binding(
                    get: { DuoPlaybackLimits.clamp(effectiveSettings.danmakuSize, to: DuoPlaybackLimits.danmakuSize) },
                    set: { val in updateSettingsDebounced { $0.danmakuSize = val } }
                ),
                range: DuoPlaybackLimits.danmakuSize
            )

            sliderRow(
                title: "显示区域",
                valueText: String(format: "%.0f%%", effectiveSettings.danmakuArea * 100),
                value: Binding(
                    get: { DuoPlaybackLimits.clamp(effectiveSettings.danmakuArea, to: DuoPlaybackLimits.danmakuArea) },
                    set: { val in updateSettingsDebounced { $0.danmakuArea = val } }
                ),
                range: DuoPlaybackLimits.danmakuArea
            )

            VStack(alignment: .leading, spacing: 8) {
                Text("屏蔽词")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(DuoTheme.textSecondary)
                HStack(spacing: 8) {
                    TextField("添加弹幕屏蔽词", text: $newBlockKeyword)
                        .textFieldStyle(.roundedBorder)
                        .focused($isBlockKeywordFocused)
                        .submitLabel(.done)
                        .onSubmit {
                            addBlockKeyword()
                        }
                    Button("添加") {
                        addBlockKeyword()
                    }
                    .buttonStyle(DuoPillButtonStyle(active: true, accent: accent))
                }
                if !effectiveSettings.danmakuBlock.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(effectiveSettings.danmakuBlock, id: \.self) { kw in
                                Button {
                                    updateSettingsImmediate { $0.danmakuBlock.removeAll { $0 == kw } }
                                } label: {
                                    Label(kw, systemImage: "xmark.circle.fill")
                                        .font(.caption)
                                }
                                .buttonStyle(DuoPillButtonStyle(accent: accent))
                            }
                        }
                    }
                }
            }
        }
    }

    private func addBlockKeyword() {
        let cleaned = newBlockKeyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, !effectiveSettings.danmakuBlock.contains(cleaned) else {
            isBlockKeywordFocused = false
            return
        }
        updateSettingsImmediate { $0.danmakuBlock.append(cleaned) }
        newBlockKeyword = ""
        isBlockKeywordFocused = false
    }

    private func subtitleSettingsContent(tracks: [SubtitleTrack]) -> some View {
        PlayerSubtitleSettingsContent(
            controller: controller,
            tracks: tracks,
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

    private var moreActionsSheetContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text("互动操作")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DuoTheme.textSecondary)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        interactionButtonsRow
                    }
                }
            }

            Divider().overlay(DuoTheme.stroke)

            VStack(alignment: .leading, spacing: 12) {
                Text("画面与播放")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DuoTheme.textSecondary)

                Toggle("铺满画面（裁剪黑边）", isOn: $useAspectFill)
                    .tint(accent)

                if !isLive {
                    Toggle(
                        "自动跳过片头片尾",
                        isOn: Binding(
                            get: { effectiveSettings.skipIntroOutro },
                            set: { val in updateSettingsImmediate { $0.skipIntroOutro = val } }
                        )
                    )
                    .tint(accent)

                    Toggle(
                        "播完自动连播下一集",
                        isOn: Binding(
                            get: { effectiveSettings.autoNext },
                            set: { val in updateSettingsImmediate { $0.autoNext = val } }
                        )
                    )
                    .tint(accent)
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

    // MARK: - Sheets

    @ViewBuilder
    private func sheetView(for sheet: ActiveSheet) -> some View {
        PlayerSheetChrome(title: sheetTitle(for: sheet), onDismiss: { activeSheet = nil }) {
            if sheet == .comments {
                PlayerCommentsPanel(
                    controller: controller,
                    imageLoader: imageLoader,
                    source: activeCard.source,
                    accent: accent
                )
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        switch sheet {
                        case .speed:
                            PlayerSpeedPicker(
                                speeds: PlaybackController.availableVideoSpeeds,
                                currentRate: controller.playbackRate,
                                accent: accent,
                                minimumItemWidth: 76
                            ) { rate in
                                controller.setRate(rate)
                                activeSheet = nil
                            }
                        case .quality:
                            PlayerQualityPicker(
                                qualities: controller.session?.qualities ?? [],
                                accent: accent,
                                style: .list
                            ) { qualityId in
                                Task { await controller.selectQuality(qualityId) }
                                activeSheet = nil
                            }
                        case .route:
                            PlayerRoutePicker(
                                routes: controller.session?.routes ?? [],
                                accent: accent,
                                style: .list
                            ) { routeId in
                                Task { await controller.selectRoute(routeId) }
                                activeSheet = nil
                            }
                        case .episodes:
                            episodesAndQueueContent
                        case .danmaku:
                            danmakuControlsContent
                        case .subtitle:
                            subtitleSettingsContent(tracks: controller.session?.subtitles ?? [])
                        case .more:
                            moreActionsSheetContent
                        case .externalPlayer:
                            PlayerExternalPlayerPicker(controller: controller, accent: accent) {
                                activeSheet = nil
                            }
                        case .comments:
                            EmptyView()
                        }
                    }
                    .padding(16)
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func sheetTitle(for sheet: ActiveSheet) -> String {
        switch sheet {
        case .speed: return "播放倍速"
        case .quality: return "选择画质"
        case .route: return "切换线路"
        case .episodes: return isLive ? "直播频道" : "选集与队列"
        case .danmaku: return "弹幕设置"
        case .subtitle: return "字幕设置"
        case .comments: return "评论"
        case .more: return "更多设置"
        case .externalPlayer: return "外部播放器"
        }
    }

    private func sliderRow(title: String, valueText: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(DuoTheme.textSecondary)
                Spacer()
                Text(valueText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(DuoTheme.textPrimary)
            }
            Slider(value: value, in: range)
                .tint(accent)
        }
    }

    // MARK: - Playback & Navigation Helpers

    private var displayTitle: String {
        if let s = controller.session, !s.title.isEmpty { return s.title }
        return activeCard.title.isEmpty ? "正在播放" : activeCard.title
    }

    private var displayAuthor: String {
        if let s = controller.session, !s.author.isEmpty { return s.author }
        return activeCard.author
    }

    private var displayCover: String {
        if let s = controller.session, !s.cover.isEmpty { return s.cover }
        return activeCard.cover
    }

    private var activeQualityLabel: String {
        controller.session?.qualities.first(where: \.active)?.label ?? "画质"
    }

    private var hasEpisodesOrQueue: Bool {
        !(controller.session?.episodes.isEmpty ?? true) || !queue.isEmpty
    }

    private var canPlayPrevious: Bool {
        if let eps = controller.session?.episodes,
           let idx = eps.firstIndex(where: { $0.index == controller.session?.currentEpisodeIndex }),
           idx > 0
        {
            return true
        }
        if let qIdx = queue.firstIndex(where: { $0.id == activeCard.id && $0.source == activeCard.source }), qIdx > 0 {
            return true
        }
        return false
    }

    private var canPlayNext: Bool {
        if let eps = controller.session?.episodes,
           let idx = eps.firstIndex(where: { $0.index == controller.session?.currentEpisodeIndex }),
           idx + 1 < eps.count
        {
            return true
        }
        if controller.session?.nextCard != nil {
            return true
        }
        if let qIdx = queue.firstIndex(where: { $0.id == activeCard.id && $0.source == activeCard.source }), qIdx + 1 < queue.count {
            return true
        }
        return false
    }

    private func startPlayback() async {
        let initialStart = hasConsumedInitialStart ? nil : startAtSec
        hasConsumedInitialStart = true
        await controller.play(
            card: activeCard,
            request: activeRequest,
            settings: effectiveSettings,
            startAtSec: initialStart
        )
        if (postureStore.effectiveMetrics.supportsSideBySide && selectedSideTab == .comments) ||
            selectedFoldedTab == .comments
        {
            await controller.loadComments(reset: true)
        }
    }

    private func retryPlayback() async {
        let req = controller.lastRequest ?? activeRequest
        let resumePos = isLive ? nil : (controller.currentTimeSec > 0 ? controller.currentTimeSec : nil)
        await controller.play(
            card: activeCard,
            request: req,
            settings: controller.currentSettings,
            startAtSec: resumePos
        )
    }

    private func switchToCard(_ target: MediaCard) {
        activeCard = target
        // Only apply Douyin/TikTok `preferredQuality` to Douyin/TikTok cards — never inject into other sources/plugins.
        let initialQuality = (target.source == .douyin || target.source == .tiktok)
            ? controller.currentSettings.preferredQuality
            : ""
        activeRequest = PlayRequest(
            source: target.source,
            id: target.id,
            episodeIndex: target.episodeIndex,
            quality: initialQuality,
            extra: target.extra
        )
    }

    private func playNextItem() {
        if let eps = controller.session?.episodes,
           let idx = eps.firstIndex(where: { $0.index == controller.session?.currentEpisodeIndex }),
           idx + 1 < eps.count
        {
            let nextIndex = eps[idx + 1].index
            Task { await controller.selectEpisode(nextIndex) }
            return
        }
        if let nextCard = controller.session?.nextCard {
            switchToCard(nextCard)
            return
        }
        if let qIdx = queue.firstIndex(where: { $0.id == activeCard.id && $0.source == activeCard.source }),
           qIdx + 1 < queue.count
        {
            switchToCard(queue[qIdx + 1])
        }
    }

    private func playPreviousItem() {
        if let eps = controller.session?.episodes,
           let idx = eps.firstIndex(where: { $0.index == controller.session?.currentEpisodeIndex }),
           idx > 0
        {
            let prevIndex = eps[idx - 1].index
            Task { await controller.selectEpisode(prevIndex) }
            return
        }
        if let qIdx = queue.firstIndex(where: { $0.id == activeCard.id && $0.source == activeCard.source }),
           qIdx > 0
        {
            switchToCard(queue[qIdx - 1])
        }
    }

    private func wireCallbacks() {
        controller.onPlaybackEnded = {
            if controller.session?.isLive == true || activeCard.isLive {
                // Live stream dropped/disconnected: reconnect current stream instead of switching channels.
                Task { await retryPlayback() }
                return
            }
            if controller.currentSettings.autoNext {
                playNextItem()
            }
        }
        controller.onRemoteNextTrack = { playNextItem() }
        controller.onRemotePreviousTrack = { playPreviousItem() }
    }

    private func revealHUD() {
        withAnimation(.easeInOut(duration: 0.16)) {
            showHUD = true
        }
        scheduleHUDAutoHide()
    }

    private func scheduleHUDAutoHide() {
        hudHideTask?.cancel()
        hudHideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            if controller.isPlaying && !lockState.isLocked && !isScrubbing && controller.errorMessage == nil {
                withAnimation(.easeInOut(duration: 0.25)) {
                    showHUD = false
                }
            }
        }
    }

    private func updateSettingsImmediate(autoSelectSubtitle: Bool = true, _ mutate: (inout CoreSettings) -> Void) {
        sliderDebounceTask?.cancel()
        sliderDebounceTask = nil
        var copy = sliderSettingsDraft ?? settings
        sliderSettingsDraft = nil
        mutate(&copy)
        controller.applySettings(copy, autoSelectSubtitleIfNeeded: autoSelectSubtitle)
        onSettingsChange(copy)
    }

    private func updateSettingsDebounced(_ mutate: (inout CoreSettings) -> Void) {
        var copy = sliderSettingsDraft ?? settings
        mutate(&copy)
        sliderSettingsDraft = copy
        controller.applySettings(copy, autoSelectSubtitleIfNeeded: false)
        sliderDebounceTask?.cancel()
        sliderDebounceTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, let pending = sliderSettingsDraft else { return }
            sliderSettingsDraft = nil
            onSettingsChange(pending)
        }
    }

    private func flushPendingSliderSettings() {
        sliderDebounceTask?.cancel()
        sliderDebounceTask = nil
        if let pending = sliderSettingsDraft {
            sliderSettingsDraft = nil
            onSettingsChange(pending)
        }
    }
}
