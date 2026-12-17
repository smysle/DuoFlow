import AVKit
import SwiftUI
import UIKit

/// Dedicated Ximalaya / spoken-audio player stage with lock-screen & background playback indicator,
/// AirPlay routing, playback speed (`0.5×`–`3×`), audio quality & route pickers, sleep timer,
/// and iPhone Duo posture adaptation:
/// - **Unfolded**: Side-by-side artwork + controls on left, live chapter/episode playlist on right.
/// - **Tabletop**: Top ambient artwork stage + bottom dedicated scrub/transport/speed/sleep deck.
/// - **Folded**: Vertical player with artwork, controls, and chapter playlist.
public struct AudioPlayerStage: View {
    public let card: MediaCard
    public let initialRequest: PlayRequest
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

    private enum ActiveSheet: Identifiable {
        case speed
        case quality
        case route
        case sleepTimer
        case chapters
        case externalPlayer

        var id: Int {
            switch self {
            case .speed: return 0
            case .quality: return 1
            case .route: return 2
            case .sleepTimer: return 3
            case .chapters: return 4
            case .externalPlayer: return 5
            }
        }
    }

    private static let sleepPresetMinutes: [Int] = [15, 30, 45, 60]

    @State private var stageOwnerID = UUID()
    @State private var activeSheet: ActiveSheet?
    @State private var selectedSleepPresetMinutes: Int?

    public init(
        card: MediaCard,
        initialRequest: PlayRequest,
        startAtSec: Double? = nil,
        controller: PlaybackController,
        postureStore: DuoPostureStore,
        imageLoader: any CoverImageLoaderProtocol,
        modeInfos: [ModeInfo] = [],
        settings: CoreSettings,
        onClose: @escaping () -> Void,
        onSettingsChange: @escaping (CoreSettings) -> Void = { _ in },
        onOpenLogin: ((CoreMode) -> Void)? = nil,
        onOpenSettings: (() -> Void)? = nil,
        defaultOrientation: DuoOrientationPreference = .automatic
    ) {
        self.card = card
        self.initialRequest = initialRequest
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
    }

    private func updateSettings(_ mutate: (inout CoreSettings) -> Void) {
        var copy = settings
        mutate(&copy)
        controller.applySettings(copy)
        onSettingsChange(copy)
    }

    private var accent: Color {
        DuoTheme.accentColor(for: card.source, modeInfos: modeInfos)
    }

    private var onAccent: Color {
        DuoTheme.onAccentColor(for: card.source, modeInfos: modeInfos)
    }

    private var isLiveAudio: Bool {
        controller.session?.isLive == true || card.isLive || card.isRadioCard
    }

    private var sourceLabel: String {
        let label = modeInfos.first(where: { $0.id == card.source })?.label ?? ""
        return label.isEmpty ? card.source.fallbackLabel : label
    }

    private var hasMultipleEpisodes: Bool {
        (controller.session?.episodes.count ?? 0) > 1
    }

    private var sessionTaskKey: String {
        let startKey = startAtSec.map { String(Int($0.rounded())) } ?? "resume"
        return "\(initialRequest.source.id)|\(initialRequest.id)|\(initialRequest.routeId)|\(initialRequest.episodeIndex)|\(initialRequest.episodeId)|\(startKey)"
    }

    public var body: some View {
        let metrics = postureStore.effectiveMetrics
        let effectiveDefaultOrientation = defaultOrientation.effectiveBaseOrientation(for: postureStore.metrics)

        ZStack {
            ambientBackdrop

            // Single unconditional DuoSplitContainer keeping primary artwork/transport card at slot 0.
            DuoSplitContainer(metrics: metrics, splitRatio: 0.48) {
                primaryStage(metrics: metrics)
            } secondary: {
                if metrics.isTabletop {
                    tabletopControlsDeck
                } else if isLiveAudio && !hasMultipleEpisodes {
                    liveRadioSecondaryPanel
                } else {
                    chapterPlaylistPanel(showHeader: true)
                }
            }

            PlayerStageToastOverlay(controller: controller)
        }
        .preferredColorScheme(.dark)
        .duoChromePreferences(DuoChromePreferences(orientation: effectiveDefaultOrientation))
        .task(id: sessionTaskKey) {
            if controller.modeInfos.isEmpty && !modeInfos.isEmpty {
                controller.modeInfos = modeInfos
            }
            let alreadyPlayingSameAudio = startAtSec == nil
                && controller.isSameActiveSession(
                    card: card,
                    request: initialRequest,
                    requireAudioBackground: true
                )
            if !alreadyPlayingSameAudio {
                await controller.play(
                    card: card,
                    request: initialRequest,
                    settings: settings,
                    startAtSec: startAtSec
                )
            } else {
                controller.applySettings(settings)
            }
        }
        .onAppear {
            wireCallbacks()
        }
        .onChange(of: settings) { _, newValue in
            controller.applySettings(newValue)
        }
        .onDisappear {
            // Clear stage-owned closures ONLY if still active owner so `AudioPlayerStage` is not retained
            // and never clobbers an incoming stage; `PlaybackController` natively handles background chapter auto-next.
            controller.clearStageCallbacks(ownerID: stageOwnerID)
        }
        .sheet(item: $activeSheet) { sheet in
            sheetView(for: sheet)
        }
    }

    // MARK: - Warm Obsidian + Subtle Coral/Accent Radial Glow Backdrop (`PlayerScreens.kt` style)

    private var ambientBackdrop: some View {
        let oledBlack = settings.oledBlack
        let warmObsidian = oledBlack ? DuoTheme.oledBackground : DuoTheme.audioStageBackdrop

        return ZStack {
            warmObsidian
                .ignoresSafeArea()

            if !oledBlack && !displayCover.isEmpty {
                CoverAsyncImage(
                    urlString: displayCover,
                    source: card.source,
                    loader: imageLoader,
                    contentMode: .fill
                )
                .blur(radius: 52)
                .opacity(0.24)
                .ignoresSafeArea()
            }

            RadialGradient(
                colors: [
                    accent.opacity(oledBlack ? 0.16 : 0.28),
                    accent.opacity(oledBlack ? 0.06 : 0.11),
                    .clear
                ],
                center: UnitPoint(x: 0.36, y: 0.44),
                startRadius: 16,
                endRadius: 380
            )
            .ignoresSafeArea()

            LinearGradient(
                stops: [
                    .init(color: Color.black.opacity(0.68), location: 0.0),
                    .init(color: Color.black.opacity(0.18), location: 0.45),
                    .init(color: DuoTheme.canvasBackground(oledBlack: oledBlack).opacity(0.90), location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
        }
    }

    // MARK: - Primary Stage (Slot 0 across Folded / Unfolded / Tabletop)

    private func primaryStage(metrics: DuoLayoutMetrics) -> some View {
        let hasSplitSecondary = DuoSplitGeometry.resolve(
            metrics: metrics,
            containerSize: metrics.containerSize,
            splitRatio: 0.48
        ).showsSecondary

        return GeometryReader { geo in
            let isCompactLandscape = !hasSplitSecondary
                && !metrics.isTabletop
                && geo.size.width > geo.size.height
                && geo.size.width >= 540
                && geo.size.height < 480
            let isCompactPortrait = !hasSplitSecondary && !metrics.isTabletop && !isCompactLandscape && geo.size.height < 680
            let artSize = responsiveArtworkSize(
                for: geo.size,
                isTabletop: metrics.isTabletop,
                isCompactPortrait: isCompactPortrait
            )

            if metrics.isTabletop {
                VStack(spacing: 10) {
                    topHeaderBar
                    Spacer(minLength: 0)
                    HStack(spacing: 18) {
                        artworkCard(size: artSize)
                        VStack(alignment: .leading, spacing: 8) {
                            titleBlock(centered: false)
                            backgroundPlaybackPill
                            if let sleepLabel = activeSleepTimerLabel {
                                Label(sleepLabel, systemImage: "moon.zzz.fill")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(accent)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .frame(width: geo.size.width, height: geo.size.height)
            } else if isCompactLandscape {
                let compactArtSize = max(84, min(156, geo.size.height - 130))
                let leftColumnWidth = min(240, max(168, geo.size.width * 0.35))
                let leftColumn = VStack(spacing: 8) {
                    artworkCard(size: compactArtSize)
                    titleBlock(centered: true, compact: true)
                    backgroundPlaybackPill
                }
                let rightColumn = VStack(spacing: 12) {
                    if let errorMessage = controller.errorMessage {
                        PlayerErrorOverlay(
                            message: errorMessage,
                            action: controller.errorAction,
                            accent: accent,
                            needsExternalPlayer: controller.needsExternalPlayer,
                            compact: true,
                            onRetry: { Task { await retryPlayback() } },
                            onOpenLogin: onOpenLogin.map { cb in { cb(card.source) } },
                            onOpenSettings: onOpenSettings,
                            onOpenExternalPlayer: { activeSheet = .externalPlayer }
                        )
                    }

                    if isLiveAudio {
                        liveAudioStatusBar
                    } else {
                        PlayerLiveScrubBar(
                            progressState: controller.progressState,
                            accent: accent,
                            compact: false,
                            onSeek: { controller.seek(to: $0) }
                        )
                    }

                    transportControls(compact: geo.size.width < 600)
                    utilityControlsStrip(showChaptersButton: !isLiveAudio || hasMultipleEpisodes)
                }

                VStack(spacing: 8) {
                    topHeaderBar

                    HStack(alignment: .center, spacing: 20) {
                        ViewThatFits(in: .vertical) {
                            leftColumn
                            ScrollView(.vertical, showsIndicators: false) {
                                leftColumn
                            }
                        }
                        .frame(width: leftColumnWidth)

                        ViewThatFits(in: .vertical) {
                            rightColumn
                            ScrollView(.vertical, showsIndicators: false) {
                                rightColumn
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .frame(width: geo.size.width, height: geo.size.height)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: (hasSplitSecondary || isCompactPortrait) ? 11 : 16) {
                        topHeaderBar

                        if hasSplitSecondary {
                            Spacer(minLength: 0)
                        }

                        artworkCard(size: artSize)
                        titleBlock(centered: true)
                        backgroundPlaybackPill

                        if let errorMessage = controller.errorMessage {
                            PlayerErrorOverlay(
                                message: errorMessage,
                                action: controller.errorAction,
                                accent: accent,
                                needsExternalPlayer: controller.needsExternalPlayer,
                                onRetry: { Task { await retryPlayback() } },
                                onOpenLogin: onOpenLogin.map { cb in { cb(card.source) } },
                                onOpenSettings: onOpenSettings,
                                onOpenExternalPlayer: { activeSheet = .externalPlayer }
                            )
                        }

                        if isLiveAudio {
                            liveAudioStatusBar
                        } else {
                            PlayerLiveScrubBar(
                                progressState: controller.progressState,
                                accent: accent,
                                compact: false,
                                onSeek: { controller.seek(to: $0) }
                            )
                        }

                        transportControls()
                        utilityControlsStrip(showChaptersButton: !hasSplitSecondary && (!isLiveAudio || hasMultipleEpisodes))

                        if !hasSplitSecondary,
                           let episodes = controller.session?.episodes,
                           (!isLiveAudio && !episodes.isEmpty) || episodes.count > 1 {
                            foldedChapterPreview(episodes: episodes)
                        }

                        if hasSplitSecondary {
                            Spacer(minLength: 0)
                        }
                    }
                    .frame(minHeight: max(0, geo.size.height - 24))
                    .padding(.horizontal, hasSplitSecondary ? 20 : 18)
                    .padding(.vertical, isCompactPortrait ? 10 : 12)
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
        }
    }

    private func responsiveArtworkSize(for size: CGSize, isTabletop: Bool, isCompactPortrait: Bool) -> CGFloat {
        if isTabletop {
            return min(140, max(96, min(size.height * 0.46, size.width * 0.30)))
        }
        let heightFactor: CGFloat = isCompactPortrait ? 0.27 : 0.34
        let heightBound = min(240, max(120, size.height * heightFactor))
        let widthBound = max(120, size.width * 0.56)
        return min(heightBound, widthBound)
    }

    private func foldedChapterPreview(episodes: [Episode]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("章节目录 (\(episodes.count))")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DuoTheme.textSecondary)
                Spacer()
                Button("展开全部") {
                    activeSheet = .chapters
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(accent)
            }

            if let routes = controller.session?.routes, routes.count > 1 {
                routeStrip(routes: routes)
            }

            chapterRows(Array(episodes.prefix(12)))
        }
        .padding(.top, 8)
    }

    // MARK: - Tabletop Controls Deck (Secondary Slot in Tabletop)

    private var tabletopControlsDeck: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 12) {
                if let errorMessage = controller.errorMessage {
                    PlayerErrorOverlay(
                        message: errorMessage,
                        action: controller.errorAction,
                        accent: accent,
                        needsExternalPlayer: controller.needsExternalPlayer,
                        onRetry: { Task { await retryPlayback() } },
                        onOpenLogin: onOpenLogin.map { cb in { cb(card.source) } },
                        onOpenSettings: onOpenSettings,
                        onOpenExternalPlayer: { activeSheet = .externalPlayer }
                    )
                }
                if isLiveAudio {
                    liveAudioStatusBar
                } else {
                    PlayerLiveScrubBar(
                        progressState: controller.progressState,
                        accent: accent,
                        compact: false,
                        onSeek: { controller.seek(to: $0) }
                    )
                }
                transportControls()
                utilityControlsStrip(showChaptersButton: !isLiveAudio || hasMultipleEpisodes)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .background(DuoTheme.surface.opacity(0.95))
    }

    // MARK: - Subcomponents

    private var topHeaderBar: some View {
        HStack(spacing: 10) {
            PlayerCircleIconButton(
                systemName: "chevron.backward",
                background: DuoTheme.surfaceElevated.opacity(0.88),
                font: .subheadline.weight(.bold),
                accessibilityLabel: "返回",
                action: onClose
            )

            VStack(alignment: .leading, spacing: 1) {
                Text(sourceLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(accent)
                if isLiveAudio && !hasMultipleEpisodes {
                    Text("实时广播")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(DuoTheme.textSecondary)
                } else if let episodes = controller.session?.episodes, !episodes.isEmpty {
                    let pos = episodes.firstIndex(where: { $0.index == controller.session?.currentEpisodeIndex }) ?? 0
                    Text("第 \(pos + 1) / \(episodes.count) 集")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(DuoTheme.textSecondary)
                }
            }

            Spacer()

            if !isLiveAudio { PlayerDownloadButton(controller: controller, compact: true) }
            AirPlayRoutePickerButton(accent: accent)
                .frame(width: 34, height: 34)
        }
    }

    private func artworkCard(size: CGFloat) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(DuoTheme.surfaceElevated)
                .frame(width: size, height: size)
                .shadow(color: accent.opacity(controller.isPlaying ? 0.30 : 0.12), radius: 22, y: 8)

            CoverAsyncImage(
                urlString: displayCover,
                source: card.source,
                loader: imageLoader,
                contentMode: .fill
            )
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .stroke(Color.white.opacity(0.14), lineWidth: 1)
            )

            if controller.isLoading || controller.isBuffering {
                ProgressView()
                    .tint(.white)
                    .padding(14)
                    .background(Circle().fill(Color.black.opacity(0.55)))
            }
        }
        .scaleEffect(controller.isPlaying ? 1.0 : 0.96)
        .animation(.spring(response: 0.35, dampingFraction: 0.78), value: controller.isPlaying)
    }

    private func titleBlock(centered: Bool, compact: Bool = false) -> some View {
        VStack(alignment: centered ? .center : .leading, spacing: compact ? 3 : 4) {
            Text(displayTitle)
                .font((compact ? Font.headline : Font.title3).weight(.bold))
                .foregroundStyle(DuoTheme.textPrimary)
                .multilineTextAlignment(centered ? .center : .leading)
                .lineLimit(2)

            if !displayEpisodeTitle.isEmpty && displayEpisodeTitle != displayTitle {
                Text(displayEpisodeTitle)
                    .font(compact ? .caption : .subheadline)
                    .foregroundStyle(DuoTheme.textSecondary)
                    .multilineTextAlignment(centered ? .center : .leading)
                    .lineLimit(compact ? 1 : 2)
            }

            if !displayAuthor.isEmpty {
                Text(displayAuthor)
                    .font((compact ? Font.caption2 : Font.caption).weight(.medium))
                    .foregroundStyle(accent)
                    .lineLimit(1)
            }
        }
    }

    private var backgroundPlaybackPill: some View {
        let liveDotColor: Color = {
            if controller.errorMessage != nil {
                return DuoTheme.danger
            }
            if controller.isPlaying {
                return DuoTheme.ok
            }
            return DuoTheme.warning
        }()

        return HStack(spacing: 6) {
            if isLiveAudio {
                Circle()
                    .fill(liveDotColor)
                    .frame(width: 7, height: 7)
            } else {
                Image(systemName: controller.isAudioBackgroundActive ? "lock.open.rotation" : "headphones")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(controller.isPlaying ? accent : DuoTheme.textSecondary)
            }
            Text(
                isLiveAudio
                    ? (controller.isPlaying
                        ? "实时广播 · 后台播放中"
                        : (controller.isAudioBackgroundActive ? "实时广播 · 支持后台" : "实时广播"))
                    : (controller.isAudioBackgroundActive ? "已启用后台与锁屏播放" : "音频模式")
            )
                .font(.caption2.weight(.medium))
        }
        .foregroundStyle(DuoTheme.textSecondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(
            Capsule()
                .fill(controller.isPlaying ? accent.opacity(0.16) : DuoTheme.surfaceElevated.opacity(0.85))
                .overlay(
                    Capsule().stroke(
                        controller.isPlaying ? accent.opacity(0.45) : DuoTheme.stroke,
                        lineWidth: 1
                    )
                )
        )
    }

    private var liveAudioStatusBar: some View {
        let hasError = controller.errorMessage != nil
        let dotColor: Color = hasError
            ? DuoTheme.danger
            : (controller.isPlaying ? DuoTheme.ok : (controller.isBuffering ? accent : DuoTheme.textTertiary))
        let statusText: String = hasError
            ? "LIVE · 连接失败"
            : (controller.isBuffering ? "正在连接广播流…" : (controller.isPlaying ? "LIVE · 实时收听中" : "LIVE · 已暂停"))

        return HStack(spacing: 10) {
            HStack(spacing: 6) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 8, height: 8)
                Text(statusText)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(DuoTheme.textPrimary)
            }

            Spacer(minLength: 8)

            if let activeQuality = controller.session?.qualities.first(where: \.active), !activeQuality.label.isEmpty {
                Text(activeQuality.label)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(accent)
                    .lineLimit(1)
            } else if !card.badge.isEmpty {
                Text(card.badge)
                    .font(.caption2)
                    .foregroundStyle(DuoTheme.textSecondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(DuoTheme.surfaceElevated.opacity(0.75))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(DuoTheme.stroke, lineWidth: 1)
                )
        )
    }

    private func transportControls(compact: Bool = false) -> some View {
        HStack(spacing: compact ? 14 : 20) {
            if !isLiveAudio {
                Button {
                    controller.seekBy(-15)
                } label: {
                    Image(systemName: "gobackward.15")
                        .font(.title3)
                        .frame(width: 44, height: 44)
                        .background(Circle().fill(DuoTheme.surfaceElevated))
                }
                .buttonStyle(.plain)
            }

            if !isLiveAudio || hasMultipleEpisodes {
                Button {
                    playAdjacentEpisode(delta: -1)
                } label: {
                    Image(systemName: "backward.end.fill")
                        .font(.title3)
                        .frame(width: 44, height: 44)
                        .background(Circle().fill(DuoTheme.surfaceElevated))
                }
                .buttonStyle(.plain)
                .disabled(!canStepEpisode(delta: -1))
                .opacity(canStepEpisode(delta: -1) ? 1 : 0.35)
            }

            Button {
                controller.togglePlayPause()
            } label: {
                Image(systemName: controller.showsPauseControl ? "pause.fill" : "play.fill")
                    .font(.title)
                    .foregroundStyle(onAccent)
                    .frame(width: 64, height: 64)
                    .background(Circle().fill(accent))
                    .shadow(color: accent.opacity(0.42), radius: 12, y: 4)
            }
            .buttonStyle(.plain)

            if !isLiveAudio || hasMultipleEpisodes {
                Button {
                    playAdjacentEpisode(delta: 1)
                } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.title3)
                        .frame(width: 44, height: 44)
                        .background(Circle().fill(DuoTheme.surfaceElevated))
                }
                .buttonStyle(.plain)
                .disabled(!canStepEpisode(delta: 1))
                .opacity(canStepEpisode(delta: 1) ? 1 : 0.35)
            }

            if !isLiveAudio {
                Button {
                    controller.seekBy(15)
                } label: {
                    Image(systemName: "goforward.15")
                        .font(.title3)
                        .frame(width: 44, height: 44)
                        .background(Circle().fill(DuoTheme.surfaceElevated))
                }
                .buttonStyle(.plain)
            }
        }
        .foregroundStyle(DuoTheme.textPrimary)
    }

    private func utilityControlsStrip(showChaptersButton: Bool) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                if !isLiveAudio {
                    Button {
                        activeSheet = .speed
                    } label: {
                        Label(DuoPlaybackLimits.formatSpeed(controller.playbackRate), systemImage: "speedometer")
                    }
                    .buttonStyle(DuoPillButtonStyle(active: abs(controller.playbackRate - 1.0) > 0.01, accent: accent))
                }

                if let qualities = controller.session?.qualities, qualities.count > 1 {
                    Button {
                        activeSheet = .quality
                    } label: {
                        Label(activeQualityLabel, systemImage: "hifispeaker")
                    }
                    .buttonStyle(DuoPillButtonStyle(accent: accent))
                }

                if let routes = controller.session?.routes, routes.count > 1 {
                    Button {
                        activeSheet = .route
                    } label: {
                        Label(activeRouteLabel, systemImage: "point.3.connected.trianglepath.dotted")
                    }
                    .buttonStyle(DuoPillButtonStyle(accent: accent))
                }

                Button {
                    activeSheet = .sleepTimer
                } label: {
                    Label(activeSleepTimerLabel ?? "定时关闭", systemImage: "moon.zzz")
                }
                .buttonStyle(DuoPillButtonStyle(active: activeSleepTimerLabel != nil, accent: accent))

                let actions = controller.session?.actions ?? PlayActions()
                if actions.canCollect {
                    let isXimalaya = (card.source == .ximalaya)
                    let collectTitle = isXimalaya
                        ? (actions.collected ? "已订阅" : "订阅")
                        : (actions.collected ? "已收藏" : "收藏")
                    Button {
                        Task { await controller.toggleInteraction(.collect) }
                    } label: {
                        Label(collectTitle, systemImage: actions.collected ? "star.fill" : "star")
                    }
                    .buttonStyle(DuoPillButtonStyle(active: actions.collected, accent: accent))
                }

                if !isLiveAudio {
                    Button {
                        updateSettings { $0.autoNext.toggle() }
                    } label: {
                        Label(settings.autoNext ? "自动连播" : "单集停止", systemImage: "repeat")
                    }
                    .buttonStyle(DuoPillButtonStyle(active: settings.autoNext, accent: accent))
                }

                if showChaptersButton {
                    Button {
                        activeSheet = .chapters
                    } label: {
                        Label("章节目录", systemImage: "list.bullet")
                    }
                    .buttonStyle(DuoPillButtonStyle(accent: accent))
                }
            }
        }
    }

    private func routeStrip(routes: [RouteRef]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(routes) { route in
                    Button {
                        Task { await controller.selectRoute(route.id) }
                    } label: {
                        Text(route.name)
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(DuoPillButtonStyle(active: route.active, accent: accent))
                }
            }
        }
    }

    private var liveRadioSecondaryPanel: some View {
        let hasError = controller.errorMessage != nil
        let statusDotColor: Color = hasError
            ? DuoTheme.danger
            : (controller.isPlaying ? DuoTheme.ok : (controller.isBuffering ? accent : DuoTheme.textTertiary))
        let statusLabel: String = hasError
            ? "连接失败"
            : (controller.isBuffering ? "连接中…" : (controller.isPlaying ? "LIVE 直播中" : "已暂停"))
        let stationSubtitle: String = {
            let candidates = [controller.session?.subtitle ?? "", card.subtitle]
            return candidates.first(where: { !$0.isEmpty && $0 != displayTitle }) ?? ""
        }()
        let activeQuality = controller.session?.qualities.first(where: \.active)
        let streamFormat = controller.session?.streamType
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased() ?? ""

        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("电台信息")
                    .font(.headline)
                    .foregroundStyle(DuoTheme.textPrimary)
                Spacer()
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 7, height: 7)
                    Text(statusLabel)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(hasError ? DuoTheme.danger : DuoTheme.textSecondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)

            Divider().overlay(DuoTheme.stroke)

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 18) {
                    // Station metadata card
                    VStack(alignment: .leading, spacing: 10) {
                        Text(displayTitle)
                            .font(.headline.weight(.bold))
                            .foregroundStyle(DuoTheme.textPrimary)
                            .lineLimit(2)

                        if !stationSubtitle.isEmpty {
                            Text(stationSubtitle)
                                .font(.subheadline)
                                .foregroundStyle(DuoTheme.textSecondary)
                                .lineLimit(3)
                        }

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                DuoTagBadge(
                                    sourceLabel,
                                    foreground: accent,
                                    background: accent.opacity(0.16)
                                )
                                if !displayAuthor.isEmpty {
                                    DuoTagBadge(displayAuthor)
                                }
                                if !card.badge.isEmpty {
                                    DuoTagBadge(card.badge)
                                }
                                if let activeQuality, !activeQuality.label.isEmpty {
                                    DuoTagBadge(
                                        activeQuality.label,
                                        foreground: accent,
                                        background: accent.opacity(0.14)
                                    )
                                }
                                if !streamFormat.isEmpty {
                                    DuoTagBadge(streamFormat)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(DuoTheme.surfaceElevated.opacity(0.82))
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .stroke(DuoTheme.stroke, lineWidth: 1)
                            )
                    )

                    // Route picker (when multiple routes exist)
                    if let routes = controller.session?.routes, routes.count > 1 {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("切换线路")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(DuoTheme.textSecondary)
                            routeStrip(routes: routes)
                        }
                    }

                    // Broadcast line / quality picker
                    if let qualities = controller.session?.qualities, !qualities.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text(qualities.count > 1 ? "广播线路 / 音质" : "当前广播流")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(DuoTheme.textSecondary)
                                Spacer()
                                if qualities.count > 1 {
                                    Text("共 \(qualities.count) 条")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(DuoTheme.textTertiary)
                                }
                            }

                            PlayerOptionPicker(
                                items: qualities,
                                accent: accent,
                                style: .list,
                                title: \.label,
                                isActive: \.active
                            ) { quality in
                                Task { await controller.selectQuality(quality.id) }
                            }
                        }
                    }

                    // Quick sleep-timer presets
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label("睡眠定时", systemImage: "moon.zzz")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(DuoTheme.textSecondary)
                            Spacer()
                            if let rem = controller.sleepTimerRemainingSec, rem > 0 {
                                Text("剩余 \(DuoFormatters.duration(rem))")
                                    .font(.caption.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(accent)
                            }
                        }

                        let activePreset = activeSleepPresetMinutes
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 84), spacing: 8)],
                            spacing: 8
                        ) {
                            Button {
                                selectedSleepPresetMinutes = nil
                                controller.setSleepTimer(minutes: nil, stopAfterCurrent: false)
                            } label: {
                                Text("不开启")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(DuoPillButtonStyle(
                                active: activeSleepTimerLabel == nil,
                                accent: accent,
                                compact: true
                            ))

                            ForEach(Self.sleepPresetMinutes, id: \.self) { mins in
                                Button {
                                    selectedSleepPresetMinutes = mins
                                    controller.setSleepTimer(minutes: mins, stopAfterCurrent: false)
                                } label: {
                                    Text("\(mins) 分钟")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(DuoPillButtonStyle(
                                    active: activePreset == mins,
                                    accent: accent,
                                    compact: true
                                ))
                            }
                        }
                    }
                }
                .padding(16)
            }
        }
        .background(DuoTheme.surface)
    }

    private struct ChapterEntry: Identifiable {
        let id: String
        let episode: Episode
    }

    nonisolated public static func chapterScrollTargetID(for episodeIndex: Int) -> String {
        "audio-chapter-\(episodeIndex)"
    }

    /// Resolves the active `ScrollViewReader` target ID for the audio chapter playlist.
    nonisolated public static func resolveChapterScrollTarget(
        episodes: [Episode],
        currentEpisodeIndex: Int?
    ) -> String? {
        guard let currentEpisodeIndex,
              episodes.contains(where: { $0.index == currentEpisodeIndex }) else {
            return nil
        }
        return chapterScrollTargetID(for: currentEpisodeIndex)
    }

    private func chapterPlaylistPanel(showHeader: Bool) -> some View {
        VStack(spacing: 0) {
            if showHeader {
                HStack {
                    Text("章节目录")
                        .font(.headline)
                        .foregroundStyle(DuoTheme.textPrimary)
                    Spacer()
                    if let count = controller.session?.episodes.count, count > 0 {
                        Text("共 \(count) 集")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(DuoTheme.textSecondary)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            }

            if let routes = controller.session?.routes, routes.count > 1 {
                routeStrip(routes: routes)
                    .padding(.horizontal, 14)
                    .padding(.top, showHeader ? 0 : 12)
                    .padding(.bottom, 10)
            }

            if showHeader || (controller.session?.routes.count ?? 0) > 1 {
                Divider().overlay(DuoTheme.stroke)
            }

            if let episodes = controller.session?.episodes, !episodes.isEmpty {
                let currentTarget = Self.resolveChapterScrollTarget(
                    episodes: episodes,
                    currentEpisodeIndex: controller.session?.currentEpisodeIndex
                )
                ScrollViewReader { proxy in
                    ScrollView {
                        chapterRows(episodes)
                            .padding(14)
                    }
                    .playerAutoScroll(proxy: proxy, target: currentTarget)
                }
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "music.note.list")
                        .font(.title2)
                        .foregroundStyle(DuoTheme.textTertiary)
                    Text(controller.isLoading ? "加载章节中…" : "暂无章节列表")
                        .font(.subheadline)
                        .foregroundStyle(DuoTheme.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(DuoTheme.surface)
    }

    private func chapterRows(_ episodes: [Episode]) -> some View {
        var counts: [Int: Int] = [:]
        counts.reserveCapacity(episodes.count)
        let entries: [ChapterEntry] = episodes.map { ep in
            let seen = counts[ep.index, default: 0]
            counts[ep.index] = seen + 1
            let base = Self.chapterScrollTargetID(for: ep.index)
            let uniqueID = seen == 0 ? base : "\(base)#\(seen)"
            return ChapterEntry(id: uniqueID, episode: ep)
        }
        return LazyVStack(spacing: 8) {
            ForEach(entries) { entry in
                let ep = entry.episode
                let isCurrent = ep.index == controller.session?.currentEpisodeIndex
                Button {
                    controller.scheduleEpisode(ep.index)
                    activeSheet = nil
                } label: {
                    HStack(spacing: 12) {
                        Text("\(ep.index + 1)")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(isCurrent ? accent : DuoTheme.textTertiary)
                            .frame(width: 28, alignment: .trailing)

                        VStack(alignment: .leading, spacing: 3) {
                            Text(ep.title.isEmpty ? "第 \(ep.index + 1) 集" : ep.title)
                                .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                                .foregroundStyle(isCurrent ? DuoTheme.textPrimary : DuoTheme.textSecondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)

                            if ep.durationSec > 0 {
                                Text(DuoFormatters.duration(ep.durationSec))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(DuoTheme.textTertiary)
                            }
                        }

                        Spacer()

                        if isCurrent {
                            Image(systemName: controller.isPlaying ? "waveform" : "pause.circle.fill")
                                .foregroundStyle(accent)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(isCurrent ? accent.opacity(0.20) : DuoTheme.surfaceElevated.opacity(0.82))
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

    // MARK: - Sheets

    @ViewBuilder
    private func sheetView(for sheet: ActiveSheet) -> some View {
        PlayerSheetChrome(title: sheetTitle(for: sheet), onDismiss: { activeSheet = nil }) {
            switch sheet {
            case .speed:
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        PlayerSpeedPicker(
                            speeds: PlaybackController.availableAudioSpeeds,
                            currentRate: controller.playbackRate,
                            accent: accent,
                            minimumItemWidth: 84
                        ) { rate in
                            controller.setRate(rate)
                            activeSheet = nil
                        }
                        if !isLiveAudio {
                            Divider().overlay(DuoTheme.stroke)
                            PlayerLoudnessToggle(
                                isOn: settings.loudnessNorm,
                                accent: accent
                            ) { newVal in
                                updateSettings { $0.loudnessNorm = newVal }
                            }
                        }
                    }
                    .padding(16)
                }
            case .quality:
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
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
                        if !isLiveAudio {
                            Divider().overlay(DuoTheme.stroke)
                            PlayerLoudnessToggle(
                                isOn: settings.loudnessNorm,
                                accent: accent
                            ) { newVal in
                                updateSettings { $0.loudnessNorm = newVal }
                            }
                        }
                    }
                    .padding(16)
                }
            case .route:
                ScrollView {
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
                    .padding(16)
                }
            case .sleepTimer:
                ScrollView {
                    VStack(spacing: 10) {
                        if let rem = controller.sleepTimerRemainingSec, rem > 0, !controller.sleepAfterCurrentTrack {
                            HStack(spacing: 8) {
                                Image(systemName: "moon.zzz.fill")
                                    .foregroundStyle(accent)
                                Text("剩余定时：\(DuoFormatters.duration(rem))")
                                    .font(.subheadline.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(DuoTheme.textPrimary)
                                Spacer()
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(accent.opacity(0.18))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .stroke(accent.opacity(0.45), lineWidth: 1)
                                    )
                            )
                        }

                        Button {
                            selectedSleepPresetMinutes = nil
                            controller.setSleepTimer(minutes: nil, stopAfterCurrent: false)
                            activeSheet = nil
                        } label: {
                            HStack {
                                Text("不开启定时")
                                Spacer()
                                if activeSleepTimerLabel == nil {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(accent)
                                }
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(DuoPillButtonStyle(active: activeSleepTimerLabel == nil, accent: accent))

                        if !isLiveAudio {
                            Button {
                                selectedSleepPresetMinutes = nil
                                controller.setSleepTimer(minutes: nil, stopAfterCurrent: true)
                                activeSheet = nil
                            } label: {
                                HStack {
                                    Text("播完当前集后暂停")
                                    Spacer()
                                    if controller.sleepAfterCurrentTrack {
                                        Image(systemName: "checkmark")
                                            .foregroundStyle(accent)
                                    }
                                }
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(DuoPillButtonStyle(active: controller.sleepAfterCurrentTrack, accent: accent))
                        }

                        ForEach(Self.sleepPresetMinutes, id: \.self) { mins in
                            let activeRem: Int? = (activeSleepPresetMinutes == mins) ? controller.sleepTimerRemainingSec : nil
                            let isActive = activeRem != nil
                            Button {
                                selectedSleepPresetMinutes = mins
                                controller.setSleepTimer(minutes: mins, stopAfterCurrent: false)
                                activeSheet = nil
                            } label: {
                                HStack {
                                    Text("\(mins) 分钟后暂停")
                                    Spacer()
                                    if let activeRem {
                                        Text("剩余 \(DuoFormatters.duration(activeRem))")
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(DuoTheme.textSecondary)
                                        Image(systemName: "checkmark")
                                            .foregroundStyle(accent)
                                    }
                                }
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(DuoPillButtonStyle(active: isActive, accent: accent))
                        }
                    }
                    .padding(16)
                }
            case .chapters:
                chapterPlaylistPanel(showHeader: false)
            case .externalPlayer:
                ScrollView {
                    PlayerExternalPlayerPicker(controller: controller, accent: accent) {
                        activeSheet = nil
                    }
                    .padding(16)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func sheetTitle(for sheet: ActiveSheet) -> String {
        switch sheet {
        case .speed: return "播放倍速"
        case .quality: return "选择音质"
        case .route: return "选集区间 / 线路"
        case .sleepTimer: return "睡眠定时"
        case .chapters: return "章节目录"
        case .externalPlayer: return "外部播放器"
        }
    }

    // MARK: - Computed Properties & Helpers

    private var displayTitle: String {
        if let s = controller.session, !s.title.isEmpty { return s.title }
        if !card.title.isEmpty { return card.title }
        return isLiveAudio ? "网络电台" : "听书播放"
    }

    private var displayEpisodeTitle: String {
        guard let s = controller.session else { return "" }
        if let ep = s.episodes.first(where: { $0.index == s.currentEpisodeIndex }), !ep.title.isEmpty {
            return ep.title
        }
        return s.subtitle
    }

    private var displayAuthor: String {
        if let s = controller.session, !s.author.isEmpty { return s.author }
        return card.author
    }

    private var displayCover: String {
        if let s = controller.session, !s.cover.isEmpty { return s.cover }
        return card.cover
    }

    private var activeQualityLabel: String {
        controller.session?.qualities.first(where: \.active)?.label ?? "音质"
    }

    private var activeRouteLabel: String {
        controller.session?.routes.first(where: \.active)?.name ?? "选集区间"
    }

    private var activeSleepPresetMinutes: Int? {
        guard !controller.sleepAfterCurrentTrack,
              let rem = controller.sleepTimerRemainingSec,
              rem > 0
        else {
            return nil
        }
        if let selected = selectedSleepPresetMinutes {
            return selected
        }
        return Self.sleepPresetMinutes.first(where: { $0 * 60 >= rem })
    }

    private var activeSleepTimerLabel: String? {
        if controller.sleepAfterCurrentTrack {
            return "本集后停"
        }
        if let rem = controller.sleepTimerRemainingSec, rem > 0 {
            return DuoFormatters.duration(rem)
        }
        return nil
    }

    private func canStepEpisode(delta: Int) -> Bool {
        let episodes = (controller.session?.episodes.isEmpty == false ? controller.session?.episodes : nil)
            ?? controller.backgroundEpisodeQueue
        guard let idx = episodes.firstIndex(where: { $0.index == controller.session?.currentEpisodeIndex }) else {
            return false
        }
        return episodes.indices.contains(idx + delta)
    }

    private func playAdjacentEpisode(delta: Int) {
        _ = controller.advanceBackgroundEpisode(delta: delta)
    }

    private func retryPlayback() async {
        let req = controller.lastRequest ?? initialRequest
        let resumePos: Double? = isLiveAudio
            ? nil
            : (controller.currentTimeSec > 0 ? controller.currentTimeSec : startAtSec)
        await controller.play(
            card: card,
            request: req,
            settings: controller.currentSettings,
            startAtSec: resumePos
        )
    }

    private func wireCallbacks() {
        controller.registerStageCallbacks(
            ownerID: stageOwnerID,
            onPlaybackEnded: {
                if controller.currentSettings.autoNext {
                    _ = controller.advanceBackgroundEpisode(delta: 1, automatic: true)
                }
            },
            canAutoAdvanceNext: { canStepEpisode(delta: 1) },
            canAutoAdvancePrevious: { canStepEpisode(delta: -1) },
            onRemoteNextTrack: { _ = controller.advanceBackgroundEpisode(delta: 1) },
            onRemotePreviousTrack: { _ = controller.advanceBackgroundEpisode(delta: -1) }
        )
    }
}

/// Native iOS AirPlay / Bluetooth audio output route picker for `AudioPlayerStage`.
private struct AirPlayRoutePickerButton: UIViewRepresentable {
    let accent: Color

    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = .white
        picker.activeTintColor = UIColor(accent)
        picker.prioritizesVideoDevices = false
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        uiView.activeTintColor = UIColor(accent)
    }
}
