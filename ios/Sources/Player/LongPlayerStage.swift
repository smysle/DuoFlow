import AVFoundation
import SwiftUI
import UIKit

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
    public let defaultOrientation: DuoOrientationPreference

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
        case ignored
    }

    @State private var stageOwnerID = UUID()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(LiveGridLayout.storageKey) private var liveLayout: LiveGridLayout = .single
    @State private var gridSuspended = false
    @State private var activeCard: MediaCard
    @State private var activeRequest: PlayRequest
    @State private var hasConsumedInitialStart: Bool = false
    @State private var lockState: PlayerTouchLock = .open
    @State private var isFullCinema: Bool = false
    @State private var landscapeOrientation = PlayerLandscapeOrientationState()
    @State private var useAspectFill: Bool = false
    @State private var isScrubbing: Bool = false
    @State private var selectedSideTab: SideTab = .episodes
    @State private var selectedFoldedTab: FoldedTab = .episodes
    @State private var activeSheet: ActiveSheet?
    @State private var isBlockKeywordFocused: Bool = false

    // Shared 4.0s HUD auto-hide, zero-delay spatial tap & gesture badge controller.
    @StateObject private var hud = PlayerHUDController()
    // Debounced slider settings state (300ms save debounce, instant live preview).
    @StateObject private var settingsBuffer = PlayerDebouncedSettingsBuffer()

    // Canvas gesture coordination state (scrub/brightness/volume/boost).
    @State private var dragMode: VideoDragMode = .none
    @State private var dragStartValue: Double = 0
    @GestureState private var isHoldBoosting: Bool = false
    @GestureState private var isVideoDragging: Bool = false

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
        onOpenSettings: (() -> Void)? = nil,
        defaultOrientation: DuoOrientationPreference = .automatic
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
        self.defaultOrientation = defaultOrientation
        _activeCard = State(initialValue: card)
        _activeRequest = State(initialValue: initialRequest)
    }

    private var effectiveSettings: CoreSettings {
        settingsBuffer.effectiveSettings(base: settings)
    }

    private var settingsActions: PlayerSettingsBindings {
        settingsBuffer.bindings(base: settings, controller: controller, onCommit: onSettingsChange)
    }

    private var canAutoHideHUD: Bool {
        !isScrubbing
            && activeSheet == nil
            && !lockState.isLocked
            && controller.errorMessage == nil
            && controller.showsPauseControl
    }

    private var accent: Color {
        DuoTheme.accentColor(for: activeCard.source, modeInfos: modeInfos)
    }

    private var onAccent: Color {
        DuoTheme.onAccentColor(for: activeCard.source, modeInfos: modeInfos)
    }

    private var isLive: Bool {
        controller.session?.isLive ?? activeCard.isLive
    }

    private var otherLiveRooms: [MediaCard] {
        guard activeCard.source == .live, isLive else { return [] }
        return LiveGridLayout.liveRooms(in: queue, excluding: activeCard.id)
    }

    private var effectiveLiveLayout: Binding<LiveGridLayout> {
        Binding(
            get: { gridSuspended ? .single : liveLayout },
            set: { layout in
                gridSuspended = false
                liveLayout = layout
                scheduleHUDAutoHide()
            }
        )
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
        let isFolded = !baseSplitShowsSecondary && !metrics.isTabletop
        let isFoldedLandscape = metrics.posture == .folded
            && metrics.containerSize.width > metrics.containerSize.height
            && metrics.containerSize.height > 0
        let isEffectiveFoldedFullscreen = landscapeOrientation.isForcedLandscape || isFoldedLandscape
        let isFullscreenActive = (canToggleFullCinema && isFullCinema)
            || (isFolded && isEffectiveFoldedFullscreen)
        let resolvedDefaultOrientation = effectiveDefaultOrientation
        let desiredOrientation = landscapeOrientation.desiredOrientation(
            isFolded: isFolded,
            defaultOrientation: resolvedDefaultOrientation
        )
        let isCompactFolded = isFolded && !isEffectiveFoldedFullscreen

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
                        isFoldedLandscape: isFoldedLandscape,
                        isCompactFolded: isCompactFolded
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
        .observePlayerLandscapeOrientation(
            isFoldedLandscape: isFoldedLandscape,
            defaultOrientation: resolvedDefaultOrientation,
            state: $landscapeOrientation
        )
        .onChange(of: isCompactFolded) { _, compact in
            if compact && lockState != .open {
                lockState = .open
            }
            if !compact && isBlockKeywordFocused {
                isBlockKeywordFocused = false
            }
        }
        .onChange(of: activeCard) { _, _ in
            controller.refreshRemoteCommandStates()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            if activeCard.source == .live { gridSuspended = true }
        }
        .onChange(of: baseSplitShowsSecondary) { _, showsSecondary in
            if showsSecondary {
                landscapeOrientation.reset()
            } else if isFullCinema {
                isFullCinema = false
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
            if !settingsBuffer.hasPendingDraft {
                controller.applySettings(newValue)
            }
        }
        .onChange(of: controller.errorMessage) { _, err in
            if err != nil {
                hud.forceShowHUD()
            }
        }
        .onChange(of: controller.isPlaying) { _, playing in
            if !playing && !controller.isBuffering && !controller.isLoading {
                hud.forceShowHUD()
            } else if playing && hud.showHUD {
                scheduleHUDAutoHide()
            }
        }
        .onChange(of: activeSheet?.id) { _, sheetId in
            if sheetId != nil {
                hud.cancelAutoHide()
            } else if hud.showHUD {
                scheduleHUDAutoHide()
            }
        }
        .onChange(of: isHoldBoosting) { _, boosting in
            if boosting && dragMode == .none && !isLive && controller.showsPauseControl {
                controller.setBoost2x(true)
            } else if !boosting {
                if controller.isBoosted2x {
                    hud.noteBoostEnded()
                }
                controller.setBoost2x(false)
            }
        }
        .onChange(of: controller.showsPauseControl) { _, showsPause in
            if !showsPause && isHoldBoosting && controller.isBoosted2x {
                controller.setBoost2x(false)
            }
        }
        .onChange(of: isVideoDragging) { _, dragging in
            if !dragging && dragMode != .none {
                cancelActiveVideoDrag()
            }
        }
        .onDisappear {
            PlayerHardwareAdjuster.shared.endVolumeAdjustment()
            settingsActions.flush()
            hud.cancelAll()
            controller.danmakuEngine.setRecentPanelVisible(false)
            if controller.clearStageCallbacks(ownerID: stageOwnerID) {
                controller.setBoost2x(false)
            }
        }
        .sheet(item: $activeSheet, onDismiss: { settingsActions.flush() }) { sheet in
            sheetView(for: sheet)
        }
    }

    // MARK: - Core Video Stage (AVPlayer + Danmaku + Subtitles + Gestures + HUD + Lock)

    private func videoStage(
        metrics: DuoLayoutMetrics,
        showOverlayControls: Bool,
        canToggleFullCinema: Bool,
        isFullscreenActive: Bool,
        isFoldedLandscape: Bool,
        isCompactFolded: Bool
    ) -> some View {
        let canSwipeLiveChannels = (activeCard.isLive || isLive) && queue.count > 1
        let previews = liveLayout == .single || gridSuspended ? [] : otherLiveRooms
        let canPreview = !previews.isEmpty && scenePhase == .active && !controller.isPiPActive
            && controller.session?.id == activeCard.id && controller.session?.source == .live
            && !controller.isLoading && controller.errorMessage == nil && controller.hasRenderedFirstFrame
        let hasError = controller.errorMessage != nil
        let effectiveShowHUD = hud.showHUD
            || hasError
            || (!controller.showsPauseControl && !controller.isLoading && !controller.isBuffering)
        let isHUDVisibleOverVideo = showOverlayControls && effectiveShowHUD && !lockState.isLocked && !isBlockKeywordFocused
        let topPad: CGFloat = isFullscreenActive ? max(10, metrics.safeAreaInsets.top) : 10
        let bottomPad: CGFloat = isFullscreenActive ? max(10, metrics.safeAreaInsets.bottom) : 10
        let leadingPad: CGFloat = isFullscreenActive ? max(14, metrics.safeAreaInsets.leading + 8) : 12
        let trailingPad: CGFloat = isFullscreenActive ? max(14, metrics.safeAreaInsets.trailing + 8) : 12
        let overlaySafeInsets = isFullscreenActive ? metrics.safeAreaInsets : EdgeInsets()
        let subtitleHorizontalPad: CGFloat = isFullscreenActive
            ? max(20, max(metrics.safeAreaInsets.leading, metrics.safeAreaInsets.trailing) + 10)
            : 20
        let hudSubtitleBottomOffset: CGFloat = isLive ? 72 : 120

        return GeometryReader { geo in
            let hideCompactLockOverlay = (isCompactFolded || geo.size.height < 260) && !lockState.isLocked
            let frames = liveLayout.frames(size: geo.size, roomCount: canPreview ? 1 + previews.count : 1)
            let main = frames[0]

            ZStack {
                Color.black

                ZStack {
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
                        onAttachSurface: { ownerID in
                            controller.attachSurface(ownerID: ownerID)
                        },
                        onDetachSurface: { ownerID in
                            controller.detachSurface(ownerID: ownerID)
                        },
                        onSurfaceReadyForDisplayChanged: { ready, ownerID in
                            controller.setSurfaceReadyForDisplay(ready, ownerID: ownerID)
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
                        safeAreaInsets: overlaySafeInsets,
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
                        bottomPadding: (isHUDVisibleOverVideo && !hasError)
                            ? (hudSubtitleBottomOffset + (isFullscreenActive ? metrics.safeAreaInsets.bottom : 0))
                            : (16 + (isFullscreenActive ? metrics.safeAreaInsets.bottom : 0)),
                        horizontalPadding: subtitleHorizontalPad,
                        isPlaying: controller.isActivelyAdvancing,
                        progressState: controller.progressState,
                        timeProvider: { controller.livePlaybackTimeSec() }
                    )
                }
                .frame(width: main.width, height: main.height)
                .clipped()
                .position(x: main.midX, y: main.midY)

                // Full mobile gesture layer: instant single-tap HUD, double-tap ±10s/play-pause,
                // long-press 2× boost, horizontal scrub, vertical brightness/volume, and live-only channel swipe.
                if showOverlayControls && !lockState.isLocked {
                    videoGestureLayer(
                        stageSize: geo.size,
                        canSwipeLiveChannels: canSwipeLiveChannels
                    )
                }

                if canPreview {
                    let tiles = Array(zip(previews, frames.dropFirst()))
                    ForEach(tiles, id: \.0.id) { room, frame in
                        LiveRoomPreview(
                            room: room, controller: controller, imageLoader: imageLoader,
                            playing: controller.showsPauseControl, onSelect: { switchToCard(room) }
                        )
                        .frame(width: frame.width, height: frame.height)
                        .position(x: frame.midX, y: frame.midY)
                    }
                    .id(controller.session?.sessionId)
                    .allowsHitTesting(!lockState.isLocked)
                }

                if controller.isLoading || controller.isBuffering {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(1.2)
                }

                if controller.isBoosted2x {
                    PlayerBoost2xBadge(
                        topPadding: isFullscreenActive ? max(46, metrics.safeAreaInsets.top + 36) : 46
                    )
                }

                if let gestureOverlay = hud.gestureOverlay {
                    PlayerGestureOverlayBadge(state: gestureOverlay, accent: accent)
                        .transition(.opacity)
                }

                // Overlay HUD controls (auto-shown on error or pause so Back is never unreachable;
                // bottom transport/scrub bar hides on error so `PlayerErrorOverlay` buttons are never covered).
                if isHUDVisibleOverVideo {
                    hudOverlay(
                        metrics: metrics,
                        canToggleFullCinema: canToggleFullCinema,
                        isFullscreenActive: isFullscreenActive,
                        isFoldedLandscape: isFoldedLandscape
                    )
                }

                if let errorMessage = controller.errorMessage {
                    PlayerErrorOverlay(
                        message: errorMessage,
                        action: controller.errorAction,
                        accent: accent,
                        needsExternalPlayer: controller.needsExternalPlayer,
                        compact: geo.size.height < 280,
                        onRetry: { Task { await retryPlayback() } },
                        onOpenLogin: onOpenLogin.map { cb in { cb(activeCard.source) } },
                        onOpenSettings: onOpenSettings,
                        onOpenExternalPlayer: { activeSheet = .externalPlayer }
                    )
                    .padding(.top, showOverlayControls ? (topPad + 48) : topPad)
                    .padding(.bottom, bottomPad)
                    .padding(.leading, leadingPad)
                    .padding(.trailing, trailingPad)
                }

                // Auto-hiding touch screen lock overlay (`TouchPlayback.kt` parity).
                if showOverlayControls && !hideCompactLockOverlay {
                    PlayerTouchLockOverlay(
                        lock: $lockState,
                        controlsVisible: effectiveShowHUD && !hasError && !isBlockKeywordFocused,
                        leadingSafeInset: isFullscreenActive ? metrics.safeAreaInsets.leading : 0,
                        onUnlock: { revealHUD() }
                    )
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
        }
    }

    private func videoGestureLayer(stageSize: CGSize, canSwipeLiveChannels: Bool) -> some View {
        let tapGesture = SpatialTapGesture()
            .onEnded { value in
                hud.handleSpatialTap(
                    at: value.location,
                    stageSize: stageSize,
                    isBlocked: isHoldBoosting || dragMode != .none,
                    isLive: isLive,
                    controller: controller,
                    canAutoHide: { canAutoHideHUD }
                )
            }

        let dragGesture = DragGesture(minimumDistance: 16)
            .updating($isVideoDragging) { _, state, _ in
                state = true
            }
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
                guard !isLive && dragMode == .none && controller.showsPauseControl else { return }
                if case .second(true, _) = value {
                    state = true
                }
            }

        return Color.clear
            .contentShape(Rectangle())
            .gesture(tapGesture)
            .simultaneousGesture(dragGesture)
            .simultaneousGesture(boostGesture)
    }

    private func handleVideoDragChanged(
        _ value: DragGesture.Value,
        stageSize: CGSize,
        canSwipeLiveChannels: Bool
    ) {
        let dx = value.translation.width
        let dy = value.translation.height

        if dragMode == .none {
            let edgeMargin: CGFloat = 24
            if value.startLocation.y < edgeMargin
                || value.startLocation.y > stageSize.height - edgeMargin
                || value.startLocation.x < edgeMargin
                || value.startLocation.x > stageSize.width - edgeMargin
            {
                dragMode = .ignored
                return
            }
            if abs(dx) >= abs(dy) {
                guard !isLive && controller.durationSec > 1 else {
                    dragMode = .ignored
                    return
                }
                dragMode = .scrub
                dragStartValue = controller.currentTimeSec
                isScrubbing = true
                hud.cancelAutoHide()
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
            hud.setLiveGestureOverlay(.scrub(
                targetSec: target,
                durationSec: controller.durationSec,
                deltaSec: target - dragStartValue
            ))

        case .brightness:
            let delta = Double(-dy / max(stageSize.height * 0.72, 160))
            let next = min(max(dragStartValue + delta, 0.02), 1.0)
            PlayerHardwareAdjuster.shared.setBrightness(CGFloat(next))
            hud.setLiveGestureOverlay(.brightness(next))

        case .volume:
            let delta = Double(-dy / max(stageSize.height * 0.72, 160))
            let next = min(max(dragStartValue + delta, 0.0), 1.0)
            PlayerHardwareAdjuster.shared.setVolume(Float(next))
            hud.setLiveGestureOverlay(.volume(next))

        case .liveChannel, .ignored, .none:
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
            if case .scrub(let targetSec, _, _) = hud.gestureOverlay {
                controller.seek(to: targetSec)
            }
            hud.clearGestureOverlay()
            if hud.showHUD {
                scheduleHUDAutoHide()
            }

        case .brightness:
            hud.scheduleGestureBadgeHide()

        case .volume:
            PlayerHardwareAdjuster.shared.endVolumeAdjustment()
            hud.scheduleGestureBadgeHide()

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

        case .ignored, .none:
            break
        }
    }

    private func cancelActiveVideoDrag() {
        let previousMode = dragMode
        dragMode = .none
        if previousMode == .volume {
            PlayerHardwareAdjuster.shared.endVolumeAdjustment()
        }
        if previousMode == .scrub || isScrubbing {
            isScrubbing = false
            if hud.showHUD {
                scheduleHUDAutoHide()
            }
        }
        if previousMode == .scrub || previousMode == .brightness || previousMode == .volume {
            hud.clearGestureOverlay()
        }
    }

    // MARK: - Video HUD Overlay (Complete In-Fullscreen Drawers & Actions)

    private func hudOverlay(
        metrics: DuoLayoutMetrics,
        canToggleFullCinema: Bool,
        isFullscreenActive: Bool,
        isFoldedLandscape: Bool
    ) -> some View {
        let isFolded = !canToggleFullCinema && !metrics.isTabletop
        let isExpanded = canToggleFullCinema ? isFullCinema : (landscapeOrientation.isForcedLandscape || isFoldedLandscape)
        let topPad: CGFloat = isFullscreenActive ? max(10, metrics.safeAreaInsets.top) : 10
        let bottomPad: CGFloat = isFullscreenActive ? max(10, metrics.safeAreaInsets.bottom) : 10
        let leadingPad: CGFloat = isFullscreenActive ? max(14, metrics.safeAreaInsets.leading + 8) : 12
        let trailingPad: CGFloat = isFullscreenActive ? max(14, metrics.safeAreaInsets.trailing + 8) : 12

        return VStack(spacing: 0) {
            // Top bar
            HStack(spacing: 4) {
                PlayerCircleIconButton(
                    systemName: "chevron.backward",
                    font: .subheadline.weight(.bold),
                    accessibilityLabel: "返回"
                ) {
                    let resolvedDefaultOrientation = effectiveDefaultOrientation
                    if landscapeOrientation.shouldExitLandscapeOnBack(
                        isFolded: isFolded,
                        isCurrentlyLandscape: isFoldedLandscape,
                        defaultOrientation: resolvedDefaultOrientation
                    ) {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                            landscapeOrientation.exitLandscape(
                                isCurrentlyLandscape: isFoldedLandscape,
                                deviceOrientation: UIDevice.current.orientation,
                                defaultOrientation: resolvedDefaultOrientation
                            )
                        }
                        scheduleHUDAutoHide()
                    } else {
                        onClose()
                    }
                }

                Text(displayTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Spacer(minLength: 6)

                if isFullscreenActive {
                    PlayerCircleIconButton(
                        systemName: "aspectratio",
                        foreground: useAspectFill ? accent : .white,
                        accessibilityLabel: useAspectFill ? "切换适应画面" : "切换铺满画面"
                    ) {
                        useAspectFill.toggle()
                        scheduleHUDAutoHide()
                    }
                }

                if !otherLiveRooms.isEmpty {
                    Menu {
                        liveLayoutPicker
                    } label: {
                        Image(systemName: "square.grid.2x2")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(effectiveLiveLayout.wrappedValue == .single ? .white : accent)
                            .frame(width: 36, height: 36)
                            .background(Circle().fill(Color.black.opacity(0.52)))
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("直播布局")
                }

                if controller.isPiPSupported {
                    PlayerCircleIconButton(
                        systemName: controller.isPiPActive ? "pip.exit" : "pip.enter",
                        accessibilityLabel: "画中画"
                    ) {
                        controller.togglePiP()
                        scheduleHUDAutoHide()
                    }
                }

                if controller.needsExternalPlayer || (isFullscreenActive && !(controller.session?.streamUrl.isEmpty ?? true)) {
                    PlayerCircleIconButton(
                        systemName: "arrow.up.forward.app",
                        foreground: controller.needsExternalPlayer ? DuoTheme.warning : .white,
                        accessibilityLabel: "外部播放器"
                    ) {
                        activeSheet = .externalPlayer
                    }
                }

                if isFullscreenActive {
                    PlayerCircleIconButton(
                        systemName: "ellipsis",
                        accessibilityLabel: "更多操作"
                    ) {
                        activeSheet = .more
                    }
                }

                PlayerCircleIconButton(
                    systemName: isExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                    accessibilityLabel: canToggleFullCinema
                        ? (isFullCinema ? "显示侧边栏" : "全屏影院")
                        : (isExpanded ? "退出全屏" : "全屏播放")
                ) {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        if canToggleFullCinema {
                            isFullCinema.toggle()
                        } else {
                            landscapeOrientation.toggleLandscape(
                                isCurrentlyLandscape: isFoldedLandscape,
                                deviceOrientation: UIDevice.current.orientation,
                                defaultOrientation: effectiveDefaultOrientation
                            )
                        }
                    }
                    scheduleHUDAutoHide()
                }
            }
            .padding(.leading, leadingPad)
            .padding(.trailing, trailingPad)
            .padding(.top, topPad)
            .padding(.bottom, 12)
            .background(
                LinearGradient(colors: [.black.opacity(0.72), .clear], startPoint: .top, endPoint: .bottom)
            )

            Spacer()

            // Bottom transport, scrub bar & in-fullscreen quick drawers (hidden on error so error CTA buttons stay unobstructed).
            if controller.errorMessage == nil {
                VStack(spacing: 4) {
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
                                    hud.cancelAutoHide()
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
                            .layoutPriority(-1)

                        let trailingControls = bottomHUDTrailingControls(isFullscreenActive: isFullscreenActive)
                        ViewThatFits(in: .horizontal) {
                            trailingControls
                            ScrollView(.horizontal, showsIndicators: false) {
                                trailingControls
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
    }

    private func bottomHUDTrailingControls(isFullscreenActive: Bool) -> some View {
        HStack(spacing: 4) {
            if controller.session?.danmaku.supported == true {
                Button {
                    settingsActions.immediate { $0.danmaku.toggle() }
                    scheduleHUDAutoHide()
                } label: {
                    Image(systemName: effectiveSettings.danmaku ? "text.bubble.fill" : "text.bubble")
                        .font(.subheadline)
                        .foregroundStyle(effectiveSettings.danmaku ? accent : .white.opacity(0.75))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(effectiveSettings.danmaku ? "关闭弹幕" : "开启弹幕")

                if isFullscreenActive {
                    bottomHUDTextButton("弹幕设置") {
                        activeSheet = .danmaku
                    }
                }
            }

            if let subs = controller.session?.subtitles, !subs.isEmpty {
                bottomHUDTextButton("字幕", foreground: effectiveSettings.subtitles ? accent : .white) {
                    activeSheet = .subtitle
                }
            }

            if !isLive {
                bottomHUDTextButton(DuoPlaybackLimits.formatSpeed(controller.playbackRate), monospaced: true) {
                    activeSheet = .speed
                }
            }

            if let qualities = controller.session?.qualities, !qualities.isEmpty {
                bottomHUDTextButton(activeQualityLabel) {
                    activeSheet = .quality
                }
            }

            if isFullscreenActive {
                if let routes = controller.session?.routes, routes.count > 1 {
                    bottomHUDTextButton(activeRouteLabel) {
                        activeSheet = .route
                    }
                }

                if hasEpisodesOrQueue {
                    bottomHUDTextButton(isLive ? "频道" : "选集") {
                        activeSheet = .episodes
                    }
                }

                bottomHUDTextButton("评论") {
                    activeSheet = .comments
                }
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func bottomHUDTextButton(
        _ title: String,
        foreground: Color = .white,
        monospaced: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(monospaced ? .caption.weight(.semibold).monospacedDigit() : .caption.weight(.semibold))
                .foregroundStyle(foreground)
                .lineLimit(1)
                .padding(.horizontal, 6)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Folded Below-Video Panel

    private var foldedBelowVideoPanel: some View {
        VStack(spacing: 0) {
            if !isBlockKeywordFocused {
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
                                    Text("直播")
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
                                    settingsActions.immediate { $0.skipIntroOutro.toggle() }
                                } label: {
                                    Label(effectiveSettings.skipIntroOutro ? "跳过片头尾" : "片头片尾关", systemImage: "forward.frame")
                                }
                                .buttonStyle(DuoPillButtonStyle(active: effectiveSettings.skipIntroOutro, accent: accent))

                                Button {
                                    activeSheet = .speed
                                } label: {
                                    Label(DuoPlaybackLimits.formatSpeed(controller.playbackRate), systemImage: "speedometer")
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
                                    Label(activeRouteLabel, systemImage: "point.3.connected.trianglepath.dotted")
                                        .lineLimit(1)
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
                                    Label(controller.isPiPActive ? "退出画中画" : "画中画", systemImage: controller.isPiPActive ? "pip.exit" : "pip.enter")
                                }
                                .buttonStyle(DuoPillButtonStyle(active: controller.isPiPActive, accent: accent))
                            }

                            if controller.needsExternalPlayer || !(controller.session?.streamUrl.isEmpty ?? true) {
                                Button {
                                    activeSheet = .externalPlayer
                                } label: {
                                    Label("外部播放器", systemImage: "arrow.up.forward.app")
                                }
                                .buttonStyle(DuoPillButtonStyle(active: controller.needsExternalPlayer, accent: DuoTheme.warning))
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
            }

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
                danmakuLiveAndSettingsPanel(trackInlineFocus: true)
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
                    systemImage: actions.liked ? "heart.fill" : "heart"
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
                                settingsActions.immediate { $0.skipIntroOutro.toggle() }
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
                danmakuLiveAndSettingsPanel(trackInlineFocus: false)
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
                    PlayerCircleIconButton(
                        systemName: "chevron.backward",
                        background: DuoTheme.surfaceElevated,
                        font: .subheadline.weight(.bold),
                        accessibilityLabel: "返回",
                        action: onClose
                    )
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
                        Text("直播")
                            .font(.caption2.bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(DuoTheme.danger))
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
                        } label: {
                            Label("评论", systemImage: "bubble.right.fill")
                        }
                        .buttonStyle(DuoPillButtonStyle(accent: accent))

                        if !isLive {
                            Button {
                                settingsActions.immediate { $0.skipIntroOutro.toggle() }
                            } label: {
                                Label("片头片尾", systemImage: "forward.frame")
                            }
                            .buttonStyle(DuoPillButtonStyle(active: effectiveSettings.skipIntroOutro, accent: accent))

                            Button {
                                activeSheet = .speed
                            } label: {
                                Label(DuoPlaybackLimits.formatSpeed(controller.playbackRate), systemImage: "speedometer")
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
                                Label(activeRouteLabel, systemImage: "point.3.connected.trianglepath.dotted")
                                    .lineLimit(1)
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
                                Label(controller.isPiPActive ? "退出画中画" : "画中画", systemImage: controller.isPiPActive ? "pip.exit" : "pip.enter")
                            }
                            .buttonStyle(DuoPillButtonStyle(active: controller.isPiPActive, accent: accent))
                        }

                        if controller.needsExternalPlayer || !(controller.session?.streamUrl.isEmpty ?? true) {
                            Button {
                                activeSheet = .externalPlayer
                            } label: {
                                Label("外部播放器", systemImage: "arrow.up.forward.app")
                            }
                            .buttonStyle(DuoPillButtonStyle(active: controller.needsExternalPlayer, accent: DuoTheme.warning))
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

    private struct QueueEntry: Identifiable {
        let id: String
        let card: MediaCard
    }

    nonisolated public static func queueScrollTargetID(for queueOffset: Int) -> String {
        "player-queue-\(queueOffset)"
    }

    /// Resolves the active `ScrollViewReader` target ID for the episodes & queue panel.
    /// Prefers episode target over `queue` only when multi-episode or when `queue` is empty so
    /// single-part videos in a multi-item queue stay anchored on the active queue item. Returns
    /// `nil` while a multi-episode item is loading (`episodes.isEmpty && isLoadingSession`) so
    /// transient `session == nil` during episode switches never yanks down to `queue`.
    nonisolated public static func resolveAutoScrollTarget(
        episodes: [Episode],
        currentEpisodeIndex: Int?,
        queue: [MediaCard],
        activeCard: MediaCard,
        isLoadingSession: Bool = false
    ) -> String? {
        if episodes.count > 1 || (!episodes.isEmpty && queue.isEmpty) {
            guard let currentEpisodeIndex,
                  episodes.contains(where: { $0.index == currentEpisodeIndex }) else {
                return nil
            }
            return PlayerEpisodeGrid.scrollTargetID(for: currentEpisodeIndex)
        }
        if episodes.isEmpty && activeCard.totalEpisodes > 1 && isLoadingSession {
            return nil
        }
        if let queueIndex = queue.firstIndex(where: { $0.id == activeCard.id && $0.source == activeCard.source }) {
            return queueScrollTargetID(for: queueIndex)
        }
        return nil
    }

    private var activeEpisodeOrQueueScrollTarget: String? {
        Self.resolveAutoScrollTarget(
            episodes: controller.session?.episodes ?? [],
            currentEpisodeIndex: controller.session?.currentEpisodeIndex,
            queue: queue,
            activeCard: activeCard,
            isLoadingSession: controller.isLoading
        )
    }

    private var episodesAndQueueScrollView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                episodesAndQueueContent
                    .padding(14)
            }
            .playerAutoScroll(proxy: proxy, target: activeEpisodeOrQueueScrollTarget)
        }
    }

    /// Inner content rendered inside `episodesAndQueueScrollView`.
    private var liveLayoutPicker: some View {
        Picker("直播布局", selection: effectiveLiveLayout) {
            ForEach(LiveGridLayout.allCases, id: \.self) { layout in
                Text(layout.title).tag(layout)
            }
        }
    }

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
                        minimumItemWidth: 84,
                        numbered: controller.session?.source == .hongguo
                    ) { index in
                        controller.scheduleEpisode(index)
                        activeSheet = nil
                    }
                }
            }

            if !queue.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    if !otherLiveRooms.isEmpty {
                        liveLayoutPicker.pickerStyle(.segmented)
                    }
                    Text(isLive ? "直播频道 (\(queue.count))" : "播放队列")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DuoTheme.textSecondary)

                    let queueEntries = queue.enumerated().map { idx, item in
                        QueueEntry(id: Self.queueScrollTargetID(for: idx), card: item)
                    }
                    LazyVStack(spacing: 8) {
                        ForEach(queueEntries) { entry in
                            let item = entry.card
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
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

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
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(isCurrent ? accent.opacity(0.20) : DuoTheme.surfaceElevated)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 12, style: .continuous)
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
        let routes = controller.session?.routes ?? []
        let qualities = controller.session?.qualities ?? []
        let subs = controller.session?.subtitles ?? []
        let hasUpperSections = !routes.isEmpty || !qualities.isEmpty || !subs.isEmpty
        let hasSectionsBeforeExternal = hasUpperSections || !isLive

        return ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if !routes.isEmpty {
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
                        }
                    }
                }

                if !qualities.isEmpty {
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
                            Task { await controller.selectQuality(quality.id) }
                        }
                    }
                }

                if !subs.isEmpty {
                    subtitleSettingsContent(tracks: subs)
                }

                if !isLive {
                    if hasUpperSections {
                        Divider().overlay(DuoTheme.stroke)
                    }
                    PlayerLoudnessToggle(
                        isOn: effectiveSettings.loudnessNorm,
                        accent: accent
                    ) { newVal in
                        settingsActions.immediate { $0.loudnessNorm = newVal }
                    }
                }

                if controller.needsExternalPlayer || !(controller.session?.streamUrl.isEmpty ?? true) {
                    if hasSectionsBeforeExternal {
                        Divider().overlay(DuoTheme.stroke)
                    }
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

    private func danmakuLiveAndSettingsPanel(trackInlineFocus: Bool) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                danmakuControlsContent(trackInlineFocus: trackInlineFocus)

                Divider().overlay(DuoTheme.stroke)

                DanmakuRecentListView(
                    engine: controller.danmakuEngine,
                    isLive: isLive,
                    isSupported: controller.session?.danmaku.supported == true
                )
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

    private func danmakuControlsContent(trackInlineFocus: Bool) -> some View {
        PlayerDanmakuSettingsContent(
            settings: effectiveSettings,
            accent: accent,
            onImmediateChange: { mutate in
                settingsActions.immediate(mutate)
            },
            onDebouncedSliderChange: { mutate in
                settingsActions.debounced(mutate)
            },
            onBlockFieldFocusChanged: trackInlineFocus ? { focused in
                isBlockKeywordFocused = focused
            } : nil
        )
    }

    private func subtitleSettingsContent(tracks: [SubtitleTrack]) -> some View {
        PlayerSubtitleSettingsContent(
            controller: controller,
            tracks: tracks,
            settings: effectiveSettings,
            accent: accent,
            onImmediateChange: { autoSelect, mutate in
                settingsActions.immediate(autoSelectSubtitle: autoSelect, mutate)
            },
            onDebouncedSliderChange: { mutate in
                settingsActions.debounced(mutate)
            }
        )
    }

    private var moreActionsSheetContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            PlayerDownloadButton(controller: controller)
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

                Toggle(isOn: $useAspectFill) {
                    Text("铺满画面（裁剪黑边）")
                        .font(.subheadline)
                        .foregroundStyle(DuoTheme.textPrimary)
                }
                .tint(accent)

                if !isLive {
                    Toggle(
                        isOn: Binding(
                            get: { effectiveSettings.skipIntroOutro },
                            set: { val in settingsActions.immediate { $0.skipIntroOutro = val } }
                        )
                    ) {
                        Text("自动跳过片头片尾")
                            .font(.subheadline)
                            .foregroundStyle(DuoTheme.textPrimary)
                    }
                    .tint(accent)

                    Toggle(
                        isOn: Binding(
                            get: { effectiveSettings.autoNext },
                            set: { val in settingsActions.immediate { $0.autoNext = val } }
                        )
                    ) {
                        Text("播完自动连播下一集")
                            .font(.subheadline)
                            .foregroundStyle(DuoTheme.textPrimary)
                    }
                    .tint(accent)

                    PlayerLoudnessToggle(
                        isOn: effectiveSettings.loudnessNorm,
                        accent: accent
                    ) { newVal in
                        settingsActions.immediate { $0.loudnessNorm = newVal }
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

    // MARK: - Sheets

    @ViewBuilder
    private func sheetView(for sheet: ActiveSheet) -> some View {
        PlayerSheetChrome(title: sheetTitle(for: sheet), onDismiss: { activeSheet = nil }) {
            switch sheet {
            case .comments:
                PlayerCommentsPanel(
                    controller: controller,
                    imageLoader: imageLoader,
                    source: activeCard.source,
                    accent: accent
                )
            case .episodes:
                episodesAndQueueScrollView
            case .speed:
                scrollableSheetContainer {
                    PlayerSpeedPicker(
                        speeds: PlaybackController.availableVideoSpeeds,
                        currentRate: controller.playbackRate,
                        accent: accent,
                        minimumItemWidth: 76
                    ) { rate in
                        controller.setRate(rate)
                        activeSheet = nil
                    }
                    if !isLive {
                        Divider().overlay(DuoTheme.stroke)
                        PlayerLoudnessToggle(
                            isOn: effectiveSettings.loudnessNorm,
                            accent: accent
                        ) { newVal in
                            settingsActions.immediate { $0.loudnessNorm = newVal }
                        }
                    }
                }
            case .quality:
                scrollableSheetContainer {
                    PlayerOptionPicker(
                        items: controller.session?.qualities ?? [],
                        accent: accent,
                        style: .list,
                        title: \.label,
                        isActive: \.active
                    ) { quality in
                        Task { await controller.selectQuality(quality.id) }
                        activeSheet = nil
                    }
                }
            case .route:
                scrollableSheetContainer {
                    PlayerOptionPicker(
                        items: controller.session?.routes ?? [],
                        accent: accent,
                        style: .list,
                        title: \.name,
                        isActive: \.active
                    ) { route in
                        Task { await controller.selectRoute(route.id) }
                        activeSheet = nil
                    }
                }
            case .danmaku:
                scrollableSheetContainer {
                    danmakuControlsContent(trackInlineFocus: false)
                }
            case .subtitle:
                scrollableSheetContainer {
                    subtitleSettingsContent(tracks: controller.session?.subtitles ?? [])
                }
            case .more:
                scrollableSheetContainer {
                    moreActionsSheetContent
                }
            case .externalPlayer:
                scrollableSheetContainer {
                    PlayerExternalPlayerPicker(controller: controller, accent: accent) {
                        activeSheet = nil
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func scrollableSheetContainer<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                content()
            }
            .padding(16)
        }
        .scrollDismissesKeyboard(.interactively)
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

    private var activeRouteLabel: String {
        let name = controller.session?.routes.first(where: \.active)?.name
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? "线路" : name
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
        let isSameActiveSession = initialStart == nil
            && controller.isSameActiveSession(card: activeCard, request: activeRequest)
        if !isSameActiveSession {
            await controller.play(
                card: activeCard,
                request: activeRequest,
                settings: effectiveSettings,
                startAtSec: initialStart
            )
        } else {
            controller.applySettings(effectiveSettings)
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

    private func playNextItem(automatic: Bool = false) {
        if let eps = controller.session?.episodes,
           let idx = eps.firstIndex(where: { $0.index == controller.session?.currentEpisodeIndex }),
           idx + 1 < eps.count
        {
            let nextIndex = eps[idx + 1].index
            controller.scheduleEpisode(nextIndex, automatic: automatic)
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
            controller.scheduleEpisode(prevIndex)
            return
        }
        if let qIdx = queue.firstIndex(where: { $0.id == activeCard.id && $0.source == activeCard.source }),
           qIdx > 0
        {
            switchToCard(queue[qIdx - 1])
        }
    }

    private func wireCallbacks() {
        controller.registerStageCallbacks(
            ownerID: stageOwnerID,
            onPlaybackEnded: {
                if controller.session?.isLive == true || activeCard.isLive {
                    // Live stream dropped/disconnected: reconnect current stream instead of switching channels.
                    Task { await retryPlayback() }
                    return
                }
                if controller.currentSettings.autoNext {
                    playNextItem(automatic: true)
                }
            },
            canAutoAdvanceNext: { canPlayNext },
            canAutoAdvancePrevious: { canPlayPrevious },
            onRemoteNextTrack: { playNextItem() },
            onRemotePreviousTrack: { playPreviousItem() }
        )
    }

    private func revealHUD() {
        hud.revealHUD(canAutoHide: { canAutoHideHUD })
    }

    private func scheduleHUDAutoHide() {
        hud.scheduleAutoHide(canAutoHide: { canAutoHideHUD })
    }

    private var effectiveDefaultOrientation: DuoOrientationPreference {
        defaultOrientation.effectiveBaseOrientation(for: postureStore.metrics)
    }
}

/// Observes `DanmakuEngine` directly so the danmaku list and counter update reactively
/// even when video playback is paused or buffering.
private struct DanmakuRecentListView: View {
    @ObservedObject var engine: DanmakuEngine
    let isLive: Bool
    let isSupported: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(isLive ? "实时弹幕" : "弹幕列表")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DuoTheme.textSecondary)
                Spacer()
                Text("\(engine.recentItems.count) / \(engine.loadedCount) 条")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(DuoTheme.textTertiary)
            }

            if engine.recentItems.isEmpty {
                Text(isSupported ? "等待弹幕流入…" : "当前视频无弹幕源")
                    .font(.footnote)
                    .foregroundStyle(DuoTheme.textTertiary)
                    .padding(.vertical, 12)
            } else {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(engine.recentItems.suffix(60).reversed()) { item in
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
}
