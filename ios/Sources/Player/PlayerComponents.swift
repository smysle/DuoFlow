import AVFoundation
import MediaPlayer
import SwiftUI
import UIKit

// MARK: - Video Aspect Scaling (TouchPlayback.kt #519 parity)

public struct ShortVideoStageLayout: Equatable, Sendable {
    public let mode: VideoScaleMode
    public let videoGravity: AVLayerVideoGravity
    public let coverContentMode: ContentMode
    public let coverStretchToFill: Bool
    /// Frame for mounting `AVPlayerSurface` inside the stage coordinate space.
    /// Fills the full stage for `.fitCenter`, `.cropZoom`, and `.stretchFill`;
    /// anchored below `topSafeInset` for `.fitTop`.
    public let surfaceFrame: CGRect
    /// Actual rendered video frame inside the stage (used by `CoverAsyncImage` and `DanmakuOverlay` so shutter backdrop & danmaku hug the picture).
    public let mediaRect: CGRect
    public let topPadding: CGFloat
}

public enum PlayerVideoScale {
    public static func videoGravity(for mode: VideoScaleMode) -> AVLayerVideoGravity {
        switch mode {
        case .fitCenter, .fitTop:
            return .resizeAspect
        case .cropZoom:
            return .resizeAspectFill
        case .stretchFill:
            return .resize
        }
    }

    public static func coverContentMode(for mode: VideoScaleMode) -> ContentMode {
        switch mode {
        case .fitCenter, .fitTop:
            return .fit
        case .cropZoom, .stretchFill:
            return .fill
        }
    }

    public static func coverStretchToFill(for mode: VideoScaleMode) -> Bool {
        mode == .stretchFill
    }

    /// Computes aspect-fitted dimensions inside `containerSize` for `videoAspect`, matching
    /// `fittedVideoSize` in `TouchPlayback.kt`.
    public static func fittedVideoSize(in containerSize: CGSize, videoAspect: CGFloat) -> CGSize {
        guard containerSize.width > 0, containerSize.height > 0 else { return .zero }
        guard videoAspect.isFinite, videoAspect > 0.05 else { return containerSize }
        let containerAspect = containerSize.width / containerSize.height
        if videoAspect >= containerAspect {
            return CGSize(width: containerSize.width, height: containerSize.width / videoAspect)
        } else {
            return CGSize(width: containerSize.height * videoAspect, height: containerSize.height)
        }
    }

    /// Resolves the mobile short-video stage geometry and `AVLayerVideoGravity` for a user-selected
    /// `VideoScaleMode` (`#519`), matching `resolveTouchStageLayout` in `TouchPlayback.kt`.
    public static func resolveShortStageLayout(
        mode: VideoScaleMode,
        stageSize: CGSize,
        videoAspect: CGFloat,
        topSafeInset: CGFloat = 0
    ) -> ShortVideoStageLayout {
        let safeW = max(0, stageSize.width)
        let safeH = max(0, stageSize.height)
        let fullRect = CGRect(origin: .zero, size: CGSize(width: safeW, height: safeH))
        let gravity = videoGravity(for: mode)
        let coverMode = coverContentMode(for: mode)
        let coverStretch = coverStretchToFill(for: mode)

        switch mode {
        case .fitCenter:
            let fitted = fittedVideoSize(in: fullRect.size, videoAspect: videoAspect)
            let mediaRect = CGRect(
                x: (safeW - fitted.width) * 0.5,
                y: (safeH - fitted.height) * 0.5,
                width: fitted.width,
                height: fitted.height
            )
            return ShortVideoStageLayout(
                mode: mode,
                videoGravity: gravity,
                coverContentMode: coverMode,
                coverStretchToFill: coverStretch,
                surfaceFrame: fullRect,
                mediaRect: mediaRect,
                topPadding: 0
            )
        case .fitTop:
            let portrait = safeH >= safeW
            let topPad = portrait ? min(max(0, topSafeInset), safeH) : 0
            let availH = max(0, safeH - topPad)
            let fitted = fittedVideoSize(in: CGSize(width: safeW, height: availH), videoAspect: videoAspect)
            let mediaRect = CGRect(
                x: (safeW - fitted.width) * 0.5,
                y: topPad,
                width: fitted.width,
                height: fitted.height
            )
            return ShortVideoStageLayout(
                mode: mode,
                videoGravity: gravity,
                coverContentMode: coverMode,
                coverStretchToFill: coverStretch,
                surfaceFrame: mediaRect,
                mediaRect: mediaRect,
                topPadding: topPad
            )
        case .cropZoom, .stretchFill:
            return ShortVideoStageLayout(
                mode: mode,
                videoGravity: gravity,
                coverContentMode: coverMode,
                coverStretchToFill: coverStretch,
                surfaceFrame: fullRect,
                mediaRect: fullRect,
                topPadding: 0
            )
        }
    }
}

// MARK: - Touch Screen Lock State Machine (TouchPlayback.kt parity)

internal enum PlayerTouchLock: Equatable {
    case open
    case locked
    case lockedIconVisible

    var isLocked: Bool { self != .open }

    func screenTapped() -> PlayerTouchLock {
        isLocked ? .lockedIconVisible : .open
    }

    func iconTapped() -> PlayerTouchLock {
        isLocked ? .open : .lockedIconVisible
    }

    func iconTimedOut() -> PlayerTouchLock {
        self == .lockedIconVisible ? .locked : self
    }
}

/// Touch lock layer matching `TouchLockLayer` in `TouchPlayback.kt`:
/// - When unlocked and controls are shown, displays a subtle lock button on the leading edge.
/// - When locked, captures all touches over the stage and shows the unlock pill for 3s on tap.
internal struct PlayerTouchLockOverlay: View {
    @Binding var lock: PlayerTouchLock
    let controlsVisible: Bool
    var leadingSafeInset: CGFloat = 0
    var onUnlock: (() -> Void)? = nil

    @State private var tapNonce: Int = 0

    var body: some View {
        ZStack(alignment: .leading) {
            if lock.isLocked {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        tapNonce &+= 1
                        withAnimation(.easeInOut(duration: 0.18)) {
                            lock = lock.screenTapped()
                        }
                    }
            }

            if lock == .lockedIconVisible || (lock == .open && controlsVisible) {
                HStack(spacing: 10) {
                    Button {
                        let wasLocked = lock.isLocked
                        withAnimation(.easeInOut(duration: 0.18)) {
                            lock = lock.iconTapped()
                        }
                        if wasLocked {
                            onUnlock?()
                        }
                    } label: {
                        Image(systemName: lock.isLocked ? "lock.fill" : "lock.open")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .background(
                                Circle()
                                    .fill(Color.black.opacity(0.58))
                                    .overlay(Circle().stroke(Color.white.opacity(0.16), lineWidth: 1))
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(lock.isLocked ? "解锁屏幕" : "锁定屏幕")

                    if lock.isLocked {
                        Text("已锁屏，点锁头解锁")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(
                                Capsule()
                                    .fill(Color.black.opacity(0.64))
                                    .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1))
                            )
                            .transition(.opacity)
                    }
                }
                .padding(.leading, 14 + leadingSafeInset)
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .task(id: "\(lock)-\(tapNonce)") {
            guard lock == .lockedIconVisible else { return }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.22)) {
                lock = lock.iconTimedOut()
            }
        }
    }
}

// MARK: - Interactive Scrub Bar

/// Shared interactive scrub bar using `@GestureState` so interrupted gestures or Duo posture
/// transitions can never leave drag state stuck. Provides a 44pt minimum vertical hit target,
/// accent-colored active track, and glowing thumb (`TouchPlayback.kt` style).
internal struct PlayerScrubBar: View {
    let currentSec: Double
    let durationSec: Double
    let accent: Color
    var compact: Bool = false
    let onSeek: (Double) -> Void
    var onDraggingChanged: ((Bool) -> Void)? = nil

    @GestureState private var dragSec: Double? = nil

    private var isDragging: Bool { dragSec != nil }

    private var displaySec: Double {
        dragSec ?? currentSec
    }

    private var safeDuration: Double {
        max(durationSec, 1.0)
    }

    private var progress: Double {
        min(max(displaySec / safeDuration, 0.0), 1.0)
    }

    var body: some View {
        VStack(spacing: compact ? 0 : 2) {
            GeometryReader { geo in
                let totalWidth = max(geo.size.width, 1)
                let horizontalInset: CGFloat = 8
                let trackWidth = max(totalWidth - horizontalInset * 2, 1)
                let trackHeight: CGFloat = isDragging ? 5.5 : (compact ? 3.5 : 4.5)
                let thumbSize: CGFloat = isDragging ? 16 : (compact ? 11 : 14)
                let activeWidth = trackWidth * progress
                let thumbCenterX = horizontalInset + activeWidth

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.28))
                        .frame(width: trackWidth, height: trackHeight)
                        .offset(x: horizontalInset)

                    Capsule()
                        .fill(accent)
                        .frame(width: max(0, activeWidth), height: trackHeight)
                        .offset(x: horizontalInset)

                    Circle()
                        .fill(accent)
                        .overlay(
                            Circle()
                                .stroke(Color.white.opacity(0.92), lineWidth: isDragging ? 2.5 : 1.8)
                        )
                        .shadow(color: accent.opacity(isDragging ? 0.85 : 0.55), radius: isDragging ? 8 : 5, y: 0)
                        .frame(width: thumbSize, height: thumbSize)
                        .offset(x: thumbCenterX - thumbSize * 0.5)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .updating($dragSec) { value, state, _ in
                            guard durationSec > 0 else { return }
                            let ratio = min(max((value.location.x - horizontalInset) / trackWidth, 0), 1)
                            state = ratio * durationSec
                        }
                        .onEnded { value in
                            guard durationSec > 0 else { return }
                            let ratio = min(max((value.location.x - horizontalInset) / trackWidth, 0), 1)
                            onSeek(ratio * durationSec)
                        }
                )
            }
            .frame(minHeight: 44, maxHeight: 44)
            .onChange(of: isDragging) { _, dragging in
                onDraggingChanged?(dragging)
            }

            HStack {
                Text(DuoFormatters.duration(Int(displaySec)))
                    .foregroundStyle(isDragging ? DuoTheme.textPrimary : DuoTheme.textSecondary)
                Spacer()
                Text(DuoFormatters.duration(Int(durationSec)))
                    .foregroundStyle(DuoTheme.textSecondary)
            }
            .font((compact ? Font.caption2 : Font.caption).monospacedDigit())
            .padding(.horizontal, 4)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("播放进度")
        .accessibilityValue("\(DuoFormatters.duration(Int(displaySec))) / \(DuoFormatters.duration(Int(durationSec)))")
        .accessibilityAdjustableAction { direction in
            guard durationSec > 0 else { return }
            let step = max(5.0, min(15.0, durationSec * 0.05))
            switch direction {
            case .increment:
                onSeek(min(durationSec, currentSec + step))
            case .decrement:
                onSeek(max(0, currentSec - step))
            @unknown default:
                break
            }
        }
    }
}

/// Lightweight wrapper observing ONLY `PlaybackProgressState` so 4Hz periodic playback ticks
/// redraw only the scrub bar instead of invalidating the entire player stage hierarchy.
internal struct PlayerLiveScrubBar: View {
    @ObservedObject var progressState: PlaybackProgressState
    let accent: Color
    var compact: Bool = false
    let onSeek: (Double) -> Void
    var onDraggingChanged: ((Bool) -> Void)? = nil

    var body: some View {
        PlayerScrubBar(
            currentSec: progressState.currentTimeSec,
            durationSec: progressState.durationSec,
            accent: accent,
            compact: compact,
            onSeek: onSeek,
            onDraggingChanged: onDraggingChanged
        )
    }
}

// MARK: - Shared Stage Chrome (Circle Icon Button, 2x Boost Badge, Error Overlay)

/// Standardized 36×36 overlay circle icon button with a 44×44 HIG tap target and `0.52` dark scrim.
internal struct PlayerCircleIconButton: View {
    let systemName: String
    var foreground: Color = .white
    var background: Color = Color.black.opacity(0.52)
    var font: Font = .subheadline.weight(.semibold)
    var accessibilityLabel: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(font)
                .foregroundStyle(foreground)
                .frame(width: 36, height: 36)
                .background(Circle().fill(background))
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
    }
}

/// Shared 2.0× long-press speed boost indicator pill.
internal struct PlayerBoost2xBadge: View {
    let topPadding: CGFloat

    var body: some View {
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
            .padding(.top, topPadding)
            Spacer()
        }
        .allowsHitTesting(false)
    }
}

/// Shared playback error banner + optional external player fallback CTA.
internal struct PlayerErrorOverlay: View {
    let message: String
    let action: ErrorAction
    let accent: Color
    var needsExternalPlayer: Bool = false
    var compact: Bool = false
    let onRetry: () -> Void
    var onOpenLogin: (() -> Void)? = nil
    var onOpenSettings: (() -> Void)? = nil
    var onOpenExternalPlayer: (() -> Void)? = nil

    var body: some View {
        let content = Group {
            if compact {
                compactCard
            } else {
                standardCard
            }
        }
        return ViewThatFits(in: .vertical) {
            content
            ScrollView(.vertical, showsIndicators: false) {
                content
            }
        }
    }

    private var standardCard: some View {
        VStack(spacing: 12) {
            DuoErrorBanner(
                message: message,
                action: action,
                accent: accent,
                onRetry: onRetry,
                onOpenLogin: onOpenLogin,
                onOpenSettings: onOpenSettings
            )
            if needsExternalPlayer, let onOpenExternalPlayer {
                Button(action: onOpenExternalPlayer) {
                    Label("使用外部播放器打开", systemImage: "arrow.up.forward.app.fill")
                }
                .buttonStyle(DuoPillButtonStyle(active: true, accent: DuoTheme.warning))
            }
        }
    }

    private var compactCard: some View {
        VStack(spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.subheadline)
                    .foregroundStyle(DuoTheme.warning)
                    .padding(.top, 1)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(DuoTheme.textPrimary)
                    .multilineTextAlignment(.leading)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if action == .login, let onOpenLogin {
                        Button("前往登录", action: onOpenLogin)
                            .buttonStyle(DuoPillButtonStyle(active: true, accent: accent, compact: true))
                    }
                    if (action == .proxy || action == .companion), let onOpenSettings {
                        Button(action == .proxy ? "配置代理" : "配对伴侣", action: onOpenSettings)
                            .buttonStyle(DuoPillButtonStyle(active: true, accent: accent, compact: true))
                    }
                    Button("重试", action: onRetry)
                        .buttonStyle(DuoPillButtonStyle(active: action == .none || action == .retry, accent: accent, compact: true))
                    if needsExternalPlayer, let onOpenExternalPlayer {
                        Button(action: onOpenExternalPlayer) {
                            Label("外部播放器", systemImage: "arrow.up.forward.app.fill")
                        }
                        .buttonStyle(DuoPillButtonStyle(active: true, accent: DuoTheme.warning, compact: true))
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: 380)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(DuoTheme.surface.opacity(0.96)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(DuoTheme.stroke, lineWidth: 1))
    }
}

// MARK: - Shared Spatial Tap, 4.0s HUD Auto-Hide & Gesture Badge Controller

/// Unifies instant single-tap HUD toggling, double-tap play/pause & ±10s seek, 4.0s HUD auto-hide
/// (matching Android `PlayerScreens.kt:354`), and transient gesture badges across video player stages.
@MainActor
internal final class PlayerHUDController: ObservableObject {
    static let autoHideDelayNs: UInt64 = 4_000_000_000

    @Published var showHUD: Bool = true
    @Published var gestureOverlay: PlayerGestureOverlayState? = nil

    private var hudHideTask: Task<Void, Never>?
    private var gestureBadgeHideTask: Task<Void, Never>?
    private var lastTapClock: CFTimeInterval = 0
    private var lastTapLocation: CGPoint = .zero
    private var preTapShowHUD: Bool = true
    private var lastBoostEndedClock: CFTimeInterval = 0

    deinit {
        hudHideTask?.cancel()
        gestureBadgeHideTask?.cancel()
    }

    func cancelAll() {
        hudHideTask?.cancel()
        hudHideTask = nil
        gestureBadgeHideTask?.cancel()
        gestureBadgeHideTask = nil
    }

    func cancelAutoHide() {
        hudHideTask?.cancel()
        hudHideTask = nil
    }

    func noteBoostEnded() {
        lastBoostEndedClock = ProcessInfo.processInfo.systemUptime
    }

    func forceShowHUD() {
        cancelAutoHide()
        showHUD = true
    }

    func revealHUD(canAutoHide: @escaping () -> Bool) {
        withAnimation(.easeInOut(duration: 0.16)) {
            showHUD = true
        }
        scheduleAutoHide(canAutoHide: canAutoHide)
    }

    func scheduleAutoHide(canAutoHide: @escaping () -> Bool) {
        hudHideTask?.cancel()
        guard canAutoHide() else {
            hudHideTask = nil
            return
        }
        hudHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.autoHideDelayNs)
            guard !Task.isCancelled, let self, canAutoHide() else { return }
            withAnimation(.easeInOut(duration: 0.22)) {
                self.showHUD = false
            }
        }
    }

    func showTransientGestureBadge(_ state: PlayerGestureOverlayState, durationNs: UInt64 = 750_000_000) {
        gestureBadgeHideTask?.cancel()
        withAnimation(.easeOut(duration: 0.12)) {
            gestureOverlay = state
        }
        gestureBadgeHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: durationNs)
            guard !Task.isCancelled, let self else { return }
            withAnimation(.easeOut(duration: 0.18)) {
                self.gestureOverlay = nil
            }
        }
    }

    func setLiveGestureOverlay(_ state: PlayerGestureOverlayState?) {
        gestureBadgeHideTask?.cancel()
        gestureBadgeHideTask = nil
        gestureOverlay = state
    }

    func scheduleGestureBadgeHide(afterNs durationNs: UInt64 = 700_000_000) {
        gestureBadgeHideTask?.cancel()
        gestureBadgeHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: durationNs)
            guard !Task.isCancelled, let self else { return }
            withAnimation(.easeOut(duration: 0.18)) {
                self.gestureOverlay = nil
            }
        }
    }

    func clearGestureOverlay() {
        gestureBadgeHideTask?.cancel()
        gestureBadgeHideTask = nil
        gestureOverlay = nil
    }

    func handleSpatialTap(
        at location: CGPoint,
        stageSize: CGSize,
        isBlocked: Bool,
        isLive: Bool,
        controller: PlaybackController,
        canAutoHide: @escaping () -> Bool
    ) {
        let now = ProcessInfo.processInfo.systemUptime
        guard !isBlocked && (now - lastBoostEndedClock) > 0.25 else {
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
                    scheduleAutoHide(canAutoHide: canAutoHide)
                } else {
                    cancelAutoHide()
                }
            } else if !isLive && location.x > width * 0.70 {
                controller.seekBy(10)
                showTransientGestureBadge(.seekStep(10))
                if showHUD {
                    scheduleAutoHide(canAutoHide: canAutoHide)
                } else {
                    cancelAutoHide()
                }
            } else {
                controller.togglePlayPause()
                revealHUD(canAutoHide: canAutoHide)
            }
            return
        }

        // Single tap: instant HUD show/hide toggle with ZERO 300ms delay.
        preTapShowHUD = showHUD
        lastTapClock = now
        lastTapLocation = location
        withAnimation(.easeInOut(duration: 0.16)) {
            showHUD.toggle()
        }
        if showHUD {
            scheduleAutoHide(canAutoHide: canAutoHide)
        } else {
            cancelAutoHide()
        }
    }
}

// MARK: - Debounced Player Settings Buffer

/// Coordinates instant live preview of playback/danmaku/subtitle slider changes with 300ms debounced persistence.
@MainActor
internal final class PlayerDebouncedSettingsBuffer: ObservableObject {
    @Published private(set) var draft: CoreSettings?
    private var debounceTask: Task<Void, Never>?

    deinit {
        debounceTask?.cancel()
    }

    var hasPendingDraft: Bool {
        draft != nil
    }

    func effectiveSettings(base: CoreSettings) -> CoreSettings {
        draft ?? base
    }

    func updateImmediate(
        base: CoreSettings,
        controller: PlaybackController,
        autoSelectSubtitle: Bool = true,
        onCommit: (CoreSettings) -> Void,
        _ mutate: (inout CoreSettings) -> Void
    ) {
        debounceTask?.cancel()
        debounceTask = nil
        var copy = draft ?? base
        if draft != nil {
            draft = nil
        }
        mutate(&copy)
        controller.applySettings(copy, autoSelectSubtitleIfNeeded: autoSelectSubtitle)
        onCommit(copy)
    }

    func updateDebounced(
        base: CoreSettings,
        controller: PlaybackController,
        onCommit: @escaping (CoreSettings) -> Void,
        _ mutate: (inout CoreSettings) -> Void
    ) {
        var copy = draft ?? base
        mutate(&copy)
        draft = copy
        controller.applySettings(copy, autoSelectSubtitleIfNeeded: false)
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, let self, let pending = self.draft else { return }
            self.draft = nil
            onCommit(pending)
        }
    }

    func flush(onCommit: (CoreSettings) -> Void) {
        debounceTask?.cancel()
        debounceTask = nil
        if let pending = draft {
            draft = nil
            onCommit(pending)
        }
    }

    func bindings(
        base: CoreSettings,
        controller: PlaybackController,
        onCommit: @escaping (CoreSettings) -> Void
    ) -> PlayerSettingsBindings {
        PlayerSettingsBindings(buffer: self, base: base, controller: controller, onCommit: onCommit)
    }
}

/// Lightweight value-type helper eliminating duplicated debounced-settings wrappers across stages.
@MainActor
internal struct PlayerSettingsBindings {
    let buffer: PlayerDebouncedSettingsBuffer
    let base: CoreSettings
    let controller: PlaybackController
    let onCommit: (CoreSettings) -> Void

    func immediate(autoSelectSubtitle: Bool = true, _ mutate: (inout CoreSettings) -> Void) {
        buffer.updateImmediate(
            base: base,
            controller: controller,
            autoSelectSubtitle: autoSelectSubtitle,
            onCommit: onCommit,
            mutate
        )
    }

    func debounced(_ mutate: (inout CoreSettings) -> Void) {
        buffer.updateDebounced(
            base: base,
            controller: controller,
            onCommit: onCommit,
            mutate
        )
    }

    func flush() {
        buffer.flush(onCommit: onCommit)
    }
}

// MARK: - Shared Slider Row & Danmaku Settings Content

internal struct PlayerSliderRow: View {
    let title: String
    let valueText: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double? = nil
    let accent: Color

    var body: some View {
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
            if let step {
                Slider(value: $value, in: range, step: step)
                    .tint(accent)
            } else {
                Slider(value: $value, in: range)
                    .tint(accent)
            }
        }
    }
}

/// Unified danmaku settings panel (toggle, density, opacity, font scale, area, and case-insensitive blocklist)
/// shared across `ShortFeedStage` and `LongPlayerStage`, aligned with `SettingsView`.
internal struct PlayerDanmakuSettingsContent: View {
    let settings: CoreSettings
    let accent: Color
    let onImmediateChange: ((inout CoreSettings) -> Void) -> Void
    let onDebouncedSliderChange: ((inout CoreSettings) -> Void) -> Void
    var onBlockFieldFocusChanged: ((Bool) -> Void)? = nil

    @State private var newBlockKeyword: String = ""
    @FocusState private var isBlockKeywordFocused: Bool

    var body: some View {
        let clampedDensity = DuoPlaybackLimits.clamp(settings.danmakuDensity, to: DuoPlaybackLimits.danmakuDensity)
        let clampedOpacity = DuoPlaybackLimits.clamp(settings.danmakuOpacity, to: DuoPlaybackLimits.danmakuOpacity)
        let clampedSize = DuoPlaybackLimits.clamp(settings.danmakuSize, to: DuoPlaybackLimits.danmakuSize)
        let clampedArea = DuoPlaybackLimits.clamp(settings.danmakuArea, to: DuoPlaybackLimits.danmakuArea)
        let trimmedKeyword = newBlockKeyword.trimmingCharacters(in: .whitespacesAndNewlines)

        return VStack(alignment: .leading, spacing: 12) {
            Toggle(
                "开启弹幕",
                isOn: Binding(
                    get: { settings.danmaku },
                    set: { val in onImmediateChange { $0.danmaku = val } }
                )
            )
            .tint(accent)

            PlayerSliderRow(
                title: "弹幕密度",
                valueText: "\(Int((clampedDensity * 100).rounded()))%",
                value: Binding(
                    get: { clampedDensity },
                    set: { val in onDebouncedSliderChange { $0.danmakuDensity = val } }
                ),
                range: DuoPlaybackLimits.danmakuDensity,
                step: 0.1,
                accent: accent
            )

            PlayerSliderRow(
                title: "弹幕字号",
                valueText: "\(Int((clampedSize * 100).rounded()))%",
                value: Binding(
                    get: { clampedSize },
                    set: { val in onDebouncedSliderChange { $0.danmakuSize = val } }
                ),
                range: DuoPlaybackLimits.danmakuSize,
                step: 0.1,
                accent: accent
            )

            PlayerSliderRow(
                title: "弹幕不透明度",
                valueText: "\(Int((clampedOpacity * 100).rounded()))%",
                value: Binding(
                    get: { clampedOpacity },
                    set: { val in onDebouncedSliderChange { $0.danmakuOpacity = val } }
                ),
                range: DuoPlaybackLimits.danmakuOpacity,
                step: 0.05,
                accent: accent
            )

            PlayerSliderRow(
                title: "弹幕显示区域",
                valueText: "\(Int((clampedArea * 100).rounded()))%",
                value: Binding(
                    get: { clampedArea },
                    set: { val in onDebouncedSliderChange { $0.danmakuArea = val } }
                ),
                range: DuoPlaybackLimits.danmakuArea,
                step: 0.05,
                accent: accent
            )

            VStack(alignment: .leading, spacing: 8) {
                Text("屏蔽词")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(DuoTheme.textSecondary)
                HStack(spacing: 8) {
                    TextField("添加弹幕屏蔽词", text: $newBlockKeyword)
                        .font(.subheadline)
                        .foregroundStyle(DuoTheme.textPrimary)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .focused($isBlockKeywordFocused)
                        .submitLabel(.done)
                        .onSubmit {
                            addBlockKeyword()
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(DuoTheme.surfaceElevated)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .stroke(DuoTheme.stroke, lineWidth: 1)
                                )
                        )

                    Button("添加") {
                        addBlockKeyword()
                    }
                    .buttonStyle(DuoPillButtonStyle(active: !trimmedKeyword.isEmpty, accent: accent))
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(trimmedKeyword.isEmpty)
                }
                if !settings.danmakuBlock.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(settings.danmakuBlock, id: \.self) { kw in
                                Button {
                                    onImmediateChange { $0.danmakuBlock.removeAll { $0 == kw } }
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
        .onChange(of: isBlockKeywordFocused) { _, focused in
            onBlockFieldFocusChanged?(focused)
        }
        .onDisappear {
            onBlockFieldFocusChanged?(false)
        }
    }

    private func addBlockKeyword() {
        let cleaned = newBlockKeyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty,
              !settings.danmakuBlock.contains(where: { $0.caseInsensitiveCompare(cleaned) == .orderedSame })
        else {
            isBlockKeywordFocused = false
            return
        }
        onImmediateChange { $0.danmakuBlock.append(cleaned) }
        newBlockKeyword = ""
        isBlockKeywordFocused = false
    }
}

// MARK: - Segmented Translucent-Accent Panel Tabs

/// Shared capsule tab strip styled with DuoFlow's translucent accent tint (`DuoPillButtonStyle` language).
internal struct PlayerPanelTabs<Tab: Hashable & Identifiable>: View {
    let tabs: [Tab]
    @Binding var selection: Tab
    let accent: Color
    var compact: Bool = false
    let title: (Tab) -> String

    var body: some View {
        HStack(spacing: compact ? 6 : 8) {
            ForEach(tabs) { tab in
                let active = selection == tab
                Button {
                    selection = tab
                } label: {
                    Text(title(tab))
                        .font((compact ? Font.caption : Font.subheadline).weight(.semibold))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, compact ? 8 : 9)
                        .background(
                            Capsule()
                                .fill(active ? accent.opacity(0.24) : DuoTheme.surfaceElevated)
                                .overlay(
                                    Capsule().stroke(
                                        active ? accent.opacity(0.65) : DuoTheme.stroke,
                                        lineWidth: 1
                                    )
                                )
                        )
                        .foregroundStyle(active ? DuoTheme.textPrimary : DuoTheme.textSecondary)
                }
                .buttonStyle(.plain)
            }
        }
    }
}

// MARK: - Shared Sheet Chrome

/// Unified NavigationStack sheet container used by all player stages.
internal struct PlayerSheetChrome<Content: View>: View {
    let title: String
    let onDismiss: () -> Void
    let content: Content

    init(title: String, onDismiss: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        self.title = title
        self.onDismiss = onDismiss
        self.content = content()
    }

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(DuoTheme.surface)
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("完成", action: onDismiss)
                            .foregroundStyle(DuoTheme.textPrimary)
                    }
                }
        }
        .preferredColorScheme(.dark)
    }
}

// MARK: - Shared Episode Grid

/// Adaptive episode grid shared across ShortFeedStage and LongPlayerStage.
internal struct PlayerEpisodeGrid: View {
    internal struct EpisodeEntry: Identifiable, Sendable {
        let id: String
        let episode: Episode
    }

    nonisolated static func scrollTargetID(for episodeIndex: Int) -> String {
        "player-episode-\(episodeIndex)"
    }

    nonisolated static func makeEntries(from episodes: [Episode]) -> [EpisodeEntry] {
        var counts: [Int: Int] = [:]
        counts.reserveCapacity(episodes.count)
        return episodes.map { ep in
            let seen = counts[ep.index, default: 0]
            counts[ep.index] = seen + 1
            let base = scrollTargetID(for: ep.index)
            let uniqueID = seen == 0 ? base : "\(base)#\(seen)"
            return EpisodeEntry(id: uniqueID, episode: ep)
        }
    }

    let episodes: [Episode]
    let currentEpisodeIndex: Int?
    let accent: Color
    var minimumItemWidth: CGFloat = 84
    var numbered = false
    let onSelect: (Int) -> Void

    @State private var groupStart: Int?
    @State private var descending = false

    var body: some View {
        let groups = DetailView.episodeGroupDescriptors(count: episodes.count, reversed: descending)
        let current = episodes.firstIndex(where: { $0.index == currentEpisodeIndex }) ?? 0
        let position = groupStart ?? current
        let selected = groups.firstIndex { ($0.startIndex...$0.endIndex).contains(position) } ?? 0
        VStack(alignment: .leading, spacing: 10) {
            if groups.count > 1 {
                HStack(spacing: 10) {
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack {
                                ForEach(groups.indices, id: \.self) { idx in
                                    Button(groups[idx].label) { groupStart = groups[idx].startIndex }
                                        .buttonStyle(DuoPillButtonStyle(active: selected == idx, accent: accent, compact: true))
                                        .id(groups[idx].id)
                                }
                            }
                        }
                        .task(id: groups[selected].id) { proxy.scrollTo(groups[selected].id, anchor: .center) }
                    }
                    Button(descending ? "倒序" : "正序") { descending.toggle() }
                        .font(.caption).foregroundStyle(accent)
                }
            }
            grid(DetailView.episodeSlice(episodes: episodes, groupOffset: selected, reversed: descending))
        }
        .onChange(of: currentEpisodeIndex) { _, _ in groupStart = nil }
        .onChange(of: episodes.first?.id) { _, _ in groupStart = nil }
    }

    private func grid(_ visible: [Episode]) -> some View {
        let entries = Self.makeEntries(from: visible)
        let columns = numbered
            ? Array(repeating: GridItem(.flexible(minimum: 32), spacing: 7), count: 5)
            : [GridItem(.adaptive(minimum: minimumItemWidth), spacing: 8)]
        return LazyVGrid(columns: columns, spacing: 8) {
            ForEach(entries) { entry in
                let ep = entry.episode
                let isCurrent = ep.index == currentEpisodeIndex
                Button {
                    onSelect(ep.index)
                } label: {
                    Text(numbered ? (isCurrent ? "▶ " : "") + String(ep.index + 1)
                         : (ep.title.isEmpty ? "第 \(ep.index + 1) 集" : ep.title))
                        .font((numbered ? Font.subheadline : .caption).weight(isCurrent ? .semibold : .medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .padding(.horizontal, numbered ? 2 : 10)
                        .frame(maxWidth: .infinity, minHeight: numbered ? 44 : 34)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(isCurrent ? accent.opacity(numbered ? 1 : 0.24) : DuoTheme.surfaceElevated)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .stroke(isCurrent ? accent.opacity(0.65) : DuoTheme.stroke, lineWidth: 1)
                                )
                        )
                        .foregroundStyle(isCurrent ? DuoTheme.textPrimary : DuoTheme.textSecondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(ep.title.isEmpty ? "第 \(ep.index + 1) 集" : ep.title)
                .accessibilityAddTraits(isCurrent ? .isSelected : [])
            }
        }
    }
}

// MARK: - Shared Auto-Scroll Modifier

/// Scrolls a `ScrollViewReader` to `target` using structured concurrency (`.task(id:)`) so
/// pending layout yields auto-cancel on disappear or rapid target changes. Jumps without animation
/// on initial appear / first resolved target (avoiding animated lazy-list sweeps across off-screen
/// rows) and animates subsequent in-place target changes.
internal struct PlayerAutoScrollModifier: ViewModifier {
    let proxy: ScrollViewProxy
    let target: String?
    var anchor: UnitPoint = .center

    @State private var lastScrolledTarget: String?

    func body(content: Content) -> some View {
        content
            .task(id: target) {
                guard let target else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                if lastScrolledTarget == nil {
                    proxy.scrollTo(target, anchor: anchor)
                } else if lastScrolledTarget != target {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        proxy.scrollTo(target, anchor: anchor)
                    }
                }
                lastScrolledTarget = target
            }
    }
}

internal extension View {
    func playerAutoScroll(
        proxy: ScrollViewProxy,
        target: String?,
        anchor: UnitPoint = .center
    ) -> some View {
        modifier(
            PlayerAutoScrollModifier(
                proxy: proxy,
                target: target,
                anchor: anchor
            )
        )
    }
}

// MARK: - Shared Option & Speed Pickers

internal struct PlayerOptionPicker<Item: Identifiable>: View {
    enum LayoutStyle {
        case grid
        case list
    }

    let items: [Item]
    let accent: Color
    var style: LayoutStyle = .grid
    var gridMinimumWidth: CGFloat = 92
    let title: (Item) -> String
    let isActive: (Item) -> Bool
    let onSelect: (Item) -> Void

    var body: some View {
        switch style {
        case .grid:
            LazyVGrid(columns: [GridItem(.adaptive(minimum: gridMinimumWidth), spacing: 8)], spacing: 8) {
                ForEach(items) { item in
                    let active = isActive(item)
                    Button {
                        onSelect(item)
                    } label: {
                        Text(title(item))
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(DuoPillButtonStyle(active: active, accent: accent))
                }
            }
        case .list:
            VStack(spacing: 10) {
                ForEach(items) { item in
                    let active = isActive(item)
                    Button {
                        onSelect(item)
                    } label: {
                        HStack {
                            Text(title(item))
                            Spacer()
                            if active {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(accent)
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(DuoPillButtonStyle(active: active, accent: accent))
                }
            }
        }
    }
}

internal struct PlayerSpeedPicker: View {
    let speeds: [Float]
    let currentRate: Float
    let accent: Color
    var minimumItemWidth: CGFloat = 72
    let onSelect: (Float) -> Void

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: minimumItemWidth), spacing: 8)], spacing: 8) {
            ForEach(speeds, id: \.self) { rate in
                let active = abs(currentRate - rate) < 0.01
                Button {
                    onSelect(rate)
                } label: {
                    Text(DuoPlaybackLimits.formatSpeed(rate))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(DuoPillButtonStyle(active: active, accent: accent))
            }
        }
    }
}

/// Shared VOD loudness normalization toggle used inside playback options sheets across all player stages.
internal struct PlayerLoudnessToggle: View {
    let isOn: Bool
    let accent: Color
    let onChange: (Bool) -> Void

    var body: some View {
        Toggle(
            isOn: Binding(
                get: { isOn },
                set: { onChange($0) }
            )
        ) {
            VStack(alignment: .leading, spacing: 2) {
                Text("音量均衡")
                    .font(.subheadline)
                    .foregroundStyle(DuoTheme.textPrimary)
                Text("平衡不同内容响度，减少切换音量骤变")
                    .font(.caption2)
                    .foregroundStyle(DuoTheme.textTertiary)
            }
        }
        .tint(accent)
    }
}

// MARK: - Shared Live Comments Panel

/// Reusable live comments list shared by `ShortFeedStage` and `LongPlayerStage`.
internal struct PlayerCommentsPanel: View {
    @ObservedObject var controller: PlaybackController
    let imageLoader: any CoverImageLoaderProtocol
    let source: CoreMode
    var accent: Color = DuoTheme.accent

    @State private var searchText = ""
    @FocusState private var composing: Bool
    @State private var showEmotes = false
    @State private var packages: [EmotePackage] = []
    @State private var packageIndex = 0
    @State private var byHeat = false

    private var query: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var commentSearch: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
            TextField("搜索已加载的评论和回复", text: $searchText)
                .foregroundStyle(DuoTheme.textPrimary)
                .autocorrectionDisabled()
                .submitLabel(.search)
            if !searchText.isEmpty {
                Button { searchText = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .accessibilityLabel("清除搜索")
            }
        }
        .font(.subheadline)
        .foregroundStyle(DuoTheme.textSecondary)
        .padding(10)
        .background(DuoTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 14)
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                if let ep = controller.session?.hongguoEpisode {
                    Picker("讨论范围", selection: Binding(
                        get: { controller.episodeDiscussion },
                        set: { value in Task { await controller.switchDiscussion(episode: value) } }
                    )) {
                        Text("剧评").tag(false)
                        Text("第 \(ep.index + 1) 集").tag(true)
                    }.pickerStyle(.segmented)
                } else {
                    Text(controller.commentTotal > 0 ? "评论 \(DuoFormatters.count(controller.commentTotal))" : "评论")
                        .font(.subheadline.bold())
                    Spacer()
                }
                Button(byHeat ? "按热度" : "默认排序") { byHeat.toggle() }
                    .font(.caption).foregroundStyle(accent)
                    .accessibilityHint("切换已加载评论的排序")
            }.padding(.horizontal, 14)
            commentBody
            if controller.canSubmitComment { composer }
        }
        .onChange(of: controller.discussionID) { _, _ in
            packages = []
            packageIndex = 0
            showEmotes = false
            searchText = ""
            composing = false
        }
    }

    private var composer: some View {
        VStack(spacing: 6) {
            if let reply = controller.replyRecipient {
                HStack {
                    Text("回复 " + reply.name).lineLimit(1)
                    Spacer()
                    Button("取消回复") { controller.replyRecipient = nil }
                }.font(.caption)
            }
            HStack(alignment: .center, spacing: 10) {
                Button {
                    showEmotes.toggle()
                    composing = !showEmotes
                } label: {
                    Image(systemName: showEmotes ? "keyboard" : "face.smiling").font(.title3)
                }.accessibilityLabel(showEmotes ? "键盘" : "表情")
                TextField("写评论…", text: $controller.commentDraft, axis: .vertical)
                    .lineLimit(1...4).focused($composing)
                    .padding(9).background(DuoTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 12))
                    .onChange(of: composing) { _, active in if active { showEmotes = false } }
                Button {
                    Task {
                        if await controller.sendDraft() {
                            composing = false
                            showEmotes = false
                            searchText = ""
                        }
                    }
                } label: {
                    if controller.submittingComment { ProgressView() }
                    else { Image(systemName: "arrow.up.circle.fill").font(.title).foregroundStyle(accent) }
                }
                .disabled(controller.commentDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel("发送")
            }
            if showEmotes { emotePanel }
        }
        .disabled(controller.submittingComment)
        .foregroundStyle(DuoTheme.textPrimary)
        .padding(.horizontal, 14).padding(.vertical, 6)
    }

    private var emotePanel: some View {
        VStack(spacing: 6) {
            if !packages.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(packages.indices, id: \.self) { idx in
                            Button(packages[idx].title) { packageIndex = idx }
                                .foregroundStyle(idx == packageIndex ? accent : DuoTheme.textSecondary)
                        }
                    }
                }.font(.caption)
            }
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 42))]) {
                    if packages.indices.contains(packageIndex), let items = packages[packageIndex].emotes {
                        ForEach(items.indices, id: \.self) { idx in
                            let item = items[idx]
                            Button { controller.commentDraft += item.text } label: {
                                if let url = item.url, !url.isEmpty {
                                    CoverAsyncImage(urlString: url, source: source, loader: imageLoader, contentMode: .fit)
                                        .frame(width: 36, height: 36)
                                } else { Text(item.text).font(.caption) }
                            }.accessibilityLabel(item.text)
                        }
                    } else {
                        ForEach(["😀","😆","🥹","👏","👍","❤️","🎉","🤔","😅","🌹","😂","🥰"], id: \.self) { emoji in
                            Button(emoji) { controller.commentDraft += emoji }.font(.title2)
                        }
                    }
                }
            }.frame(maxHeight: 128)
        }
        .task(id: controller.discussionID) {
            guard packages.isEmpty, [.douyin, .bili].contains(source) else { return }
            let result = try? await controller.emotePackages()
            if !Task.isCancelled { packages = result ?? [] }
        }
    }

    @ViewBuilder
    private func interactions(_ item: Comment, parent: Comment? = nil) -> some View {
        if controller.canSubmitComment {
            Button("回复") {
                controller.replyRecipient = .init(parent: parent?.id ?? item.id,
                                                   child: parent == nil ? nil : item.id, name: item.author)
                composing = true
            }.foregroundStyle(accent).disabled(controller.submittingComment)
        }
        if source == .bili {
            Button { Task { await controller.toggleCommentLike(item, parent: parent?.id) } } label: {
                Label(DuoFormatters.count(item.likeCount), systemImage: item.liked ? "heart.fill" : "heart")
            }
            .disabled(controller.pendingLikes.contains(item.id))
            .foregroundStyle(item.liked ? accent : DuoTheme.textSecondary)
        } else if item.likeCount > 0 {
            Label(DuoFormatters.count(item.likeCount), systemImage: "heart").foregroundStyle(DuoTheme.textTertiary)
        }
    }

    private var commentBody: some View {
        Group {
            if controller.comments.isEmpty && controller.isLoadingComments {
                VStack(spacing: 10) {
                    ProgressView().tint(.white)
                    Text("加载评论中…")
                        .font(.footnote)
                        .foregroundStyle(DuoTheme.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if controller.comments.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .font(.title2)
                        .foregroundStyle(DuoTheme.textTertiary)
                    Text(controller.commentPageFailed ? "评论加载失败" : "暂无评论")
                        .font(.subheadline)
                        .foregroundStyle(DuoTheme.textSecondary)
                    Button(controller.commentPageFailed ? "重新加载" : "刷新评论") {
                        Task { await controller.loadComments(reset: true) }
                    }
                    .buttonStyle(DuoPillButtonStyle(active: false, accent: accent))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let filtered = controller.comments.filter { controller.commentMatches($0, query: query) }
                let matches = byHeat ? filtered.sorted { $0.likeCount > $1.likeCount } : filtered
                VStack(spacing: 0) {
                    commentSearch
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            if matches.isEmpty {
                                Text("已加载的评论和回复中没有匹配项")
                                    .font(.footnote)
                                    .foregroundStyle(DuoTheme.textSecondary)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical)
                            }
                            ForEach(matches) { item in
                                commentCard(item)
                            }

                            if controller.commentsHasMore {
                                Button {
                                    Task { await controller.loadComments(reset: false) }
                                } label: {
                                    HStack {
                                        if controller.isLoadingComments {
                                            ProgressView().tint(.white)
                                        }
                                        Text(controller.isLoadingComments ? "加载中…" :
                                             (controller.commentPageFailed ? "加载失败，点此重试" : "加载更多评论"))
                                    }
                                    .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(DuoPillButtonStyle(active: false, accent: accent))
                                .disabled(controller.isLoadingComments)
                                .padding(.top, 4)
                            }
                        }
                        .padding(14)
                    }
                    .scrollDismissesKeyboard(.interactively)
                }
            }
        }
        .task(id: "\(controller.session?.sessionId ?? "")|\(controller.session?.commentTargetId ?? "")") {
            searchText = ""
            guard controller.session != nil,
                  controller.comments.isEmpty,
                  controller.commentsHasMore,
                  !controller.isLoadingComments
            else {
                return
            }
            await controller.loadComments(reset: false)
        }
    }

    private func commentCard(_ item: Comment) -> some View {
        HStack(alignment: .top, spacing: 10) {
            if !item.avatar.isEmpty {
                CoverAsyncImage(
                    urlString: item.avatar,
                    source: source,
                    loader: imageLoader,
                    contentMode: .fill
                )
                .frame(width: 32, height: 32)
                .clipShape(Circle())
            } else {
                Circle()
                    .fill(DuoTheme.surfaceElevated)
                    .frame(width: 32, height: 32)
                    .overlay(
                        Text(String(item.author.prefix(1)))
                            .font(.caption.bold())
                            .foregroundStyle(DuoTheme.textSecondary)
                    )
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(item.author.isEmpty ? "匿名用户" : item.author)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(DuoTheme.textSecondary)
                    Spacer()
                    if !item.timeText.isEmpty {
                        Text(item.timeText)
                            .font(.caption2)
                            .foregroundStyle(DuoTheme.textTertiary)
                    }
                }

                Text(item.text)
                    .font(.subheadline)
                    .foregroundStyle(DuoTheme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 14) {
                    Group { interactions(item) }.font(.caption)
                    if !item.location.isEmpty {
                        Text(item.location).font(.caption2).foregroundStyle(DuoTheme.textTertiary)
                    }
                }
                replies(for: item)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(DuoTheme.surfaceElevated.opacity(0.75))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(DuoTheme.stroke, lineWidth: 1)
                )
        )
    }

    @ViewBuilder
    private func replies(for item: Comment) -> some View {
        let thread = controller.replyThreads[item.id]
        let replies = thread?.items ?? item.replies
        let searching = !query.isEmpty
        let count = max(item.replyCount, Int64(replies.count))
        if count > 0 && !searching {
            if !replies.isEmpty || controller.canFetchReplies(for: item) {
                Button {
                    Task { await controller.toggleReplies(for: item) }
                } label: {
                    Label(thread?.expanded == true ? "收起回复" : "展开 \(count) 条回复",
                          systemImage: thread?.expanded == true ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(accent)
                        .padding(.vertical, 5)
                }
                .buttonStyle(.plain)
            } else {
                Text("\(count) 条回复").font(.caption2).foregroundStyle(DuoTheme.textTertiary)
            }
        }
        if thread?.expanded == true || searching {
            ForEach(replies.filter { $0.matches(query) }) { reply in
                let recipient = reply.replyTo.isEmpty ? "" : " 回复 " + reply.replyTo
                VStack(alignment: .leading, spacing: 3) {
                    Text((reply.author.isEmpty ? "匿名用户" : reply.author) + recipient)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(DuoTheme.textSecondary)
                    Text(reply.text)
                        .font(.footnote)
                        .foregroundStyle(DuoTheme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 12) { interactions(reply, parent: item) }.font(.caption)
                }
                .padding(.leading, 10)
                .padding(.vertical, 4)
                .overlay(alignment: .leading) { Rectangle().fill(DuoTheme.stroke).frame(width: 2) }
            }
            if let thread, !searching {
                if thread.isLoading {
                    ProgressView().controlSize(.small)
                } else if thread.hasMore {
                    Button(thread.failed ? "加载失败，重试" : "加载更多回复") {
                        Task { await controller.loadMoreReplies(for: item) }
                    }
                    .font(.caption)
                    .foregroundStyle(accent)
                    .padding(.vertical, 5)
                } else if thread.items.isEmpty {
                    Text("暂无可见回复").font(.caption).foregroundStyle(DuoTheme.textSecondary)
                }
            }
        }
    }
}

// MARK: - Shared External Player Picker (Installed First)

internal struct PlayerExternalPlayerPicker: View {
    @ObservedObject var controller: PlaybackController
    let accent: Color
    var onPicked: (() -> Void)? = nil

    var body: some View {
        let entries = controller.sortedExternalPlayerApps.map { (app: $0, installed: controller.isExternalPlayerInstalled($0)) }
        VStack(spacing: 10) {
            ForEach(entries, id: \.app.id) { entry in
                let app = entry.app
                let installed = entry.installed
                Button {
                    controller.openInExternalPlayer(scheme: app.rawValue)
                    onPicked?()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: app.symbolName)
                        Text("在 \(app.displayName) 中打开")
                        if installed {
                            Text("已安装")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(DuoTheme.ok)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(DuoTheme.ok.opacity(0.18)))
                        }
                        Spacer()
                        Image(systemName: "arrow.up.forward")
                            .font(.caption)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(DuoPillButtonStyle(active: installed, accent: accent))
            }
        }
    }
}

// MARK: - Shared Subtitle Settings Content

internal struct PlayerSubtitleSettingsContent: View {
    @ObservedObject var controller: PlaybackController
    let tracks: [SubtitleTrack]
    let settings: CoreSettings
    let accent: Color
    let onImmediateChange: (_ autoSelectSubtitle: Bool, _ mutate: (inout CoreSettings) -> Void) -> Void
    let onDebouncedSliderChange: ((inout CoreSettings) -> Void) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle(
                "显示字幕",
                isOn: Binding(
                    get: { settings.subtitles },
                    set: { val in onImmediateChange(true) { $0.subtitles = val } }
                )
            )
            .tint(accent)

            Toggle(
                "双语字幕",
                isOn: Binding(
                    get: { settings.subtitleBilingual },
                    set: { val in onImmediateChange(true) { $0.subtitleBilingual = val } }
                )
            )
            .tint(accent)

            let clampedSubtitleSize = DuoPlaybackLimits.clamp(settings.subtitleSize, to: DuoPlaybackLimits.subtitleSize)
            PlayerSliderRow(
                title: "字幕字号",
                valueText: "\(Int((clampedSubtitleSize * 100).rounded()))%",
                value: Binding(
                    get: { clampedSubtitleSize },
                    set: { val in onDebouncedSliderChange { $0.subtitleSize = val } }
                ),
                range: DuoPlaybackLimits.subtitleSize,
                step: 0.1,
                accent: accent
            )

            if let err = controller.subtitleErrorMessage, !err.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(DuoTheme.danger)
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(DuoTheme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(DuoTheme.danger.opacity(0.14))
                )
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("字幕轨道")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(DuoTheme.textSecondary)

                let isOff = !settings.subtitles || controller.selectedSubtitleTrack == nil
                Button {
                    onImmediateChange(false) { $0.subtitles = false }
                    Task { await controller.selectSubtitleTrack(nil) }
                } label: {
                    HStack {
                        Text("关闭字幕")
                        Spacer()
                        if isOff {
                            Image(systemName: "checkmark")
                                .foregroundStyle(accent)
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(DuoPillButtonStyle(active: isOff, accent: accent))

                ForEach(tracks) { track in
                    let isSelected = settings.subtitles && controller.selectedSubtitleTrack?.id == track.id
                    Button {
                        if !settings.subtitles {
                            onImmediateChange(false) { $0.subtitles = true }
                        }
                        Task { await controller.selectSubtitleTrack(track) }
                    } label: {
                        HStack {
                            Text(track.label)
                            if track.bilingual {
                                Text("双语")
                                    .font(.caption2)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(Color.white.opacity(0.16)))
                            }
                            Spacer()
                            if isSelected {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(accent)
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(DuoPillButtonStyle(active: isSelected, accent: accent))
                }
            }
        }
    }
}

// MARK: - Brightness & System Volume Gesture Controller

@MainActor
internal final class PlayerHardwareAdjuster {
    static let shared = PlayerHardwareAdjuster()

    private var hiddenVolumeView: MPVolumeView?
    private var detachWorkItem: DispatchWorkItem?
    private var isAdjustingVolume: Bool = false
    private var pendingVolumeTarget: Float?

    private var activeWindowScene: UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
    }

    private var activeScreen: UIScreen? {
        activeWindowScene?.screen
    }

    private func makeOrGetVolumeView() -> MPVolumeView {
        if let existing = hiddenVolumeView {
            return existing
        }
        let view = MPVolumeView(frame: CGRect(x: -2000, y: -2000, width: 1, height: 1))
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        view.accessibilityElementsHidden = true
        hiddenVolumeView = view
        return view
    }

    @discardableResult
    private func ensureVolumeViewAttached() -> Bool {
        let view = makeOrGetVolumeView()
        guard view.window == nil else { return false }
        guard let window = activeWindowScene?.windows.first(where: { $0.isKeyWindow }) ?? activeWindowScene?.windows.first else {
            return false
        }
        window.insertSubview(view, at: 0)
        return true
    }

    private func applyVolumeToSlider(_ target: Float) {
        guard let slider = hiddenVolumeView?.subviews.first(where: { $0 is UISlider }) as? UISlider else {
            return
        }
        slider.setValue(target, animated: false)
        slider.sendActions(for: .valueChanged)
    }

    func currentBrightness() -> CGFloat {
        activeScreen?.brightness ?? 0.5
    }

    func setBrightness(_ value: CGFloat) {
        let clamped = min(max(value, 0.02), 1.0)
        activeScreen?.brightness = clamped
    }

    func currentVolume() -> Float {
        AVAudioSession.sharedInstance().outputVolume
    }

    func setVolume(_ value: Float) {
        detachWorkItem?.cancel()
        detachWorkItem = nil

        let clamped = min(max(value, 0.0), 1.0)
        isAdjustingVolume = true
        pendingVolumeTarget = clamped

        let didAttachNow = ensureVolumeViewAttached()
        if didAttachNow {
            hiddenVolumeView?.layoutIfNeeded()
        }
        applyVolumeToSlider(clamped)

        if didAttachNow {
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self,
                          self.hiddenVolumeView?.superview != nil,
                          let target = self.pendingVolumeTarget
                    else { return }
                    self.hiddenVolumeView?.layoutIfNeeded()
                    self.applyVolumeToSlider(target)
                    if !self.isAdjustingVolume {
                        self.pendingVolumeTarget = nil
                    }
                }
            }
        }
    }

    func endVolumeAdjustment() {
        isAdjustingVolume = false
        detachWorkItem?.cancel()
        detachWorkItem = nil

        guard hiddenVolumeView?.superview != nil else {
            pendingVolumeTarget = nil
            return
        }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isAdjustingVolume else { return }
                self.detachWorkItem = nil
                self.pendingVolumeTarget = nil
                self.hiddenVolumeView?.removeFromSuperview()
            }
        }
        detachWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: work)
    }
}

// MARK: - Gesture HUD Feedback Pill

internal enum PlayerGestureOverlayState: Equatable {
    case scrub(targetSec: Double, durationSec: Double, deltaSec: Double)
    case brightness(Double)
    case volume(Double)
    case seekStep(Int)
}

internal struct PlayerGestureOverlayBadge: View {
    let state: PlayerGestureOverlayState
    let accent: Color

    var body: some View {
        Group {
            switch state {
            case .scrub(let targetSec, let durationSec, let deltaSec):
                VStack(spacing: 4) {
                    HStack(spacing: 6) {
                        Image(systemName: deltaSec >= 0 ? "goforward" : "gobackward")
                            .foregroundStyle(accent)
                        Text("\(DuoFormatters.duration(Int(targetSec))) / \(DuoFormatters.duration(Int(durationSec)))")
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.white)
                    }
                    let sign = deltaSec >= 0 ? "+" : "-"
                    Text("\(sign)\(Int(abs(deltaSec).rounded())) 秒")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.78))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.black.opacity(0.76))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 1))
                )

            case .brightness(let level):
                meterPill(icon: level < 0.35 ? "sun.min.fill" : "sun.max.fill", label: "亮度", level: level)

            case .volume(let level):
                let icon = level <= 0.01 ? "speaker.slash.fill" : (level < 0.5 ? "speaker.wave.1.fill" : "speaker.wave.2.fill")
                meterPill(icon: icon, label: "音量", level: level)

            case .seekStep(let delta):
                HStack(spacing: 6) {
                    Image(systemName: delta >= 0 ? "goforward.10" : "gobackward.10")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(accent)
                    Text(delta >= 0 ? "快进 \(delta) 秒" : "快退 \(abs(delta)) 秒")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(
                    Capsule()
                        .fill(Color.black.opacity(0.76))
                        .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1))
                )
            }
        }
        .allowsHitTesting(false)
    }

    private func meterPill(icon: String, label: String, level: Double) -> some View {
        let clamped = min(max(level, 0), 1)
        return HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(accent)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(label)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.85))
                    Spacer()
                    Text("\(Int((clamped * 100).rounded()))%")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white)
                }
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.24))
                        Capsule().fill(accent).frame(width: geo.size.width * clamped)
                    }
                }
                .frame(height: 5)
            }
            .frame(width: 112)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.black.opacity(0.76))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 1))
        )
    }
}

// MARK: - Shared Landscape Orientation State Machine & Device Orientation Observer

/// Pure, unit-testable state machine managing folded-mode landscape fullscreen & portrait-exit overrides
/// shared across `LongPlayerStage` and `ShortFeedStage`.
public struct PlayerLandscapeOrientationState: Equatable, Sendable {
    public var isForcedLandscape: Bool
    public var wantsPortraitExit: Bool

    public init(isForcedLandscape: Bool = false, wantsPortraitExit: Bool = false) {
        self.isForcedLandscape = isForcedLandscape
        self.wantsPortraitExit = wantsPortraitExit
    }

    public func desiredOrientation(
        isFolded: Bool,
        defaultOrientation: DuoOrientationPreference = .automatic
    ) -> DuoOrientationPreference {
        guard isFolded else { return defaultOrientation }
        if isForcedLandscape { return .landscape }
        if wantsPortraitExit { return .portrait }
        return defaultOrientation
    }

    public mutating func exitLandscape(
        isCurrentlyLandscape: Bool,
        deviceOrientation: UIDeviceOrientation,
        defaultOrientation: DuoOrientationPreference = .automatic
    ) {
        isForcedLandscape = false
        wantsPortraitExit = (defaultOrientation == .landscape)
            || (defaultOrientation == .automatic && (isCurrentlyLandscape || deviceOrientation.isLandscape))
    }

    public mutating func toggleLandscape(
        isCurrentlyLandscape: Bool,
        deviceOrientation: UIDeviceOrientation,
        defaultOrientation: DuoOrientationPreference = .automatic
    ) {
        if isForcedLandscape || isCurrentlyLandscape {
            exitLandscape(
                isCurrentlyLandscape: isCurrentlyLandscape,
                deviceOrientation: deviceOrientation,
                defaultOrientation: defaultOrientation
            )
        } else {
            wantsPortraitExit = false
            isForcedLandscape = true
        }
    }

    public mutating func handleClipBecameNonLandscape(
        isCurrentlyLandscape: Bool,
        deviceOrientation: UIDeviceOrientation,
        defaultOrientation: DuoOrientationPreference = .automatic
    ) {
        guard isForcedLandscape else { return }
        isForcedLandscape = false
        wantsPortraitExit = (defaultOrientation == .automatic) && isCurrentlyLandscape
    }

    public mutating func reconcile(
        isCurrentlyLandscape: Bool,
        deviceOrientation: UIDeviceOrientation,
        defaultOrientation: DuoOrientationPreference = .automatic
    ) {
        if wantsPortraitExit && defaultOrientation != .landscape && !isCurrentlyLandscape && !deviceOrientation.isLandscape {
            wantsPortraitExit = false
        }
    }

    public func shouldExitLandscapeOnBack(
        isFolded: Bool,
        isCurrentlyLandscape: Bool,
        defaultOrientation: DuoOrientationPreference = .automatic
    ) -> Bool {
        guard isFolded else { return false }
        return isForcedLandscape || (defaultOrientation != .landscape && isCurrentlyLandscape)
    }

    /// Resets per-card manual orientation overrides back to `defaultOrientation` when switching Douyin short cards.
    public mutating func resetForNextDouyinShortCard(
        isCurrentlyLandscape: Bool,
        defaultOrientation: DuoOrientationPreference = .automatic
    ) {
        if isForcedLandscape {
            isForcedLandscape = false
            wantsPortraitExit = (defaultOrientation == .automatic) && isCurrentlyLandscape
        } else if wantsPortraitExit {
            wantsPortraitExit = false
        }
    }

    public mutating func reset() {
        if isForcedLandscape {
            isForcedLandscape = false
        }
        if wantsPortraitExit {
            wantsPortraitExit = false
        }
    }
}

/// Balances `UIDevice` orientation notification generation and reconciles `PlayerLandscapeOrientationState`
/// across window rotations and physical device orientation changes.
internal struct PlayerDeviceOrientationObserverModifier: ViewModifier {
    let isFoldedLandscape: Bool
    let defaultOrientation: DuoOrientationPreference
    @Binding var state: PlayerLandscapeOrientationState

    @State private var isObserving: Bool = false

    func body(content: Content) -> some View {
        content
            .onAppear {
                if !isObserving {
                    UIDevice.current.beginGeneratingDeviceOrientationNotifications()
                    isObserving = true
                }
                state.reconcile(
                    isCurrentlyLandscape: isFoldedLandscape,
                    deviceOrientation: UIDevice.current.orientation,
                    defaultOrientation: defaultOrientation
                )
            }
            .onChange(of: isFoldedLandscape) { _, landscape in
                state.reconcile(
                    isCurrentlyLandscape: landscape,
                    deviceOrientation: UIDevice.current.orientation,
                    defaultOrientation: defaultOrientation
                )
            }
            .onChange(of: defaultOrientation) { _, _ in
                state.reset()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
                state.reconcile(
                    isCurrentlyLandscape: isFoldedLandscape,
                    deviceOrientation: UIDevice.current.orientation,
                    defaultOrientation: defaultOrientation
                )
            }
            .onDisappear {
                if isObserving {
                    UIDevice.current.endGeneratingDeviceOrientationNotifications()
                    isObserving = false
                }
            }
    }
}

internal extension View {
    func observePlayerLandscapeOrientation(
        isFoldedLandscape: Bool,
        defaultOrientation: DuoOrientationPreference = .automatic,
        state: Binding<PlayerLandscapeOrientationState>
    ) -> some View {
        modifier(
            PlayerDeviceOrientationObserverModifier(
                isFoldedLandscape: isFoldedLandscape,
                defaultOrientation: defaultOrientation,
                state: state
            )
        )
    }
}

// MARK: - Stage Local Toast Fallback

internal struct PlayerStageToastOverlay: View {
    @ObservedObject var controller: PlaybackController
    var topPadding: CGFloat = 16

    var body: some View {
        if controller.onToast == nil, let message = controller.transientToast, !message.isEmpty {
            VStack {
                DuoToastBanner(text: message)
                    .padding(.top, topPadding)
                Spacer()
            }
            .allowsHitTesting(false)
            .transition(.opacity)
            .animation(.easeInOut(duration: 0.2), value: controller.transientToast)
        }
    }
}
