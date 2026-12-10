import SwiftUI
import UIKit

public struct ReaderPreferences: Equatable, Codable, Sendable {
    public var fontSize: CGFloat
    public var lineSpacing: CGFloat
    public var marginPreset: Int // 0 narrow, 1 medium, 2 wide
    public var darkPaper: Bool

    public init(fontSize: CGFloat = 18, lineSpacing: CGFloat = 8, marginPreset: Int = 1, darkPaper: Bool = true) {
        self.fontSize = fontSize
        self.lineSpacing = lineSpacing
        self.marginPreset = marginPreset
        self.darkPaper = darkPaper
    }

    public var horizontalPadding: CGFloat {
        switch marginPreset {
        case 0: return 14
        case 2: return 36
        default: return 22
        }
    }
}

/// Capsule pill button matching DuoFlow's translucent accent active tint (`Components.kt` / `Rail.kt`).
/// Implemented as `PrimitiveButtonStyle` wrapping `.plain` so multiple pills inside a `Form`/`List` row
/// stay independently clickable without SwiftUI's row-wide tap hijack.
public struct DuoPillButtonStyle: PrimitiveButtonStyle {
    public var active: Bool
    public var accent: Color
    public var compact: Bool
    public var destructive: Bool

    public init(
        active: Bool = false,
        accent: Color = DuoTheme.accent,
        compact: Bool = false,
        destructive: Bool = false
    ) {
        self.active = active
        self.accent = accent
        self.compact = compact
        self.destructive = destructive
    }

    public func makeBody(configuration: Configuration) -> some View {
        let effectiveAccent = destructive ? DuoTheme.danger : accent
        let font: Font = compact
            ? .caption.weight(active ? .semibold : .medium)
            : .subheadline.weight(.medium)
        let foreground: Color = {
            if destructive {
                return active ? DuoTheme.textPrimary : DuoTheme.danger
            }
            if compact {
                return active ? DuoTheme.textPrimary : DuoTheme.textSecondary
            }
            return DuoTheme.textPrimary
        }()
        let fill: Color = active ? effectiveAccent.opacity(0.24) : DuoTheme.surfaceElevated
        let stroke: Color = active
            ? effectiveAccent.opacity(0.65)
            : (destructive ? DuoTheme.danger.opacity(0.55) : DuoTheme.stroke)

        return Button(action: configuration.trigger) {
            configuration.label
                .font(font)
                .lineLimit(1)
                .minimumScaleFactor(0.88)
                .foregroundStyle(foreground)
                .padding(.horizontal, compact ? 11 : 14)
                .padding(.vertical, compact ? 6 : 8)
                .background(
                    Capsule()
                        .fill(fill)
                        .overlay(
                            Capsule().stroke(stroke, lineWidth: 1)
                        )
                )
        }
        .buttonStyle(.plain)
    }
}

/// Solid accent CTA button for primary playback/login actions.
public struct DuoSolidButtonStyle: PrimitiveButtonStyle {
    public var accent: Color
    public var onAccent: Color

    public init(accent: Color = DuoTheme.accent, onAccent: Color = DuoTheme.textPrimary) {
        self.accent = accent
        self.onAccent = onAccent
    }

    public func makeBody(configuration: Configuration) -> some View {
        Button(action: configuration.trigger) {
            configuration.label
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.88)
                .foregroundStyle(onAccent)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Capsule().fill(accent))
        }
        .buttonStyle(.plain)
    }
}

public struct DuoErrorBanner: View {
    public let message: String
    public let action: ErrorAction
    public let accent: Color
    public let onRetry: (() -> Void)?
    public let onOpenLogin: (() -> Void)?
    public let onOpenSettings: (() -> Void)?

    public init(
        message: String,
        action: ErrorAction = .none,
        accent: Color = DuoTheme.accent,
        onRetry: (() -> Void)? = nil,
        onOpenLogin: (() -> Void)? = nil,
        onOpenSettings: (() -> Void)? = nil
    ) {
        self.message = message
        self.action = action
        self.accent = accent
        self.onRetry = onRetry
        self.onOpenLogin = onOpenLogin
        self.onOpenSettings = onOpenSettings
    }

    public var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.title2)
                .foregroundStyle(DuoTheme.warning)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(DuoTheme.textPrimary)
                .multilineTextAlignment(.center)
            HStack(spacing: 10) {
                if action == .login, let onOpenLogin {
                    Button("前往登录", action: onOpenLogin)
                        .buttonStyle(DuoPillButtonStyle(active: true, accent: accent))
                }
                if (action == .proxy || action == .companion), let onOpenSettings {
                    Button(action == .proxy ? "配置代理" : "配对伴侣", action: onOpenSettings)
                        .buttonStyle(DuoPillButtonStyle(active: true, accent: accent))
                }
                if let onRetry {
                    Button("重试", action: onRetry)
                        .buttonStyle(DuoPillButtonStyle(active: action == .none || action == .retry, accent: accent))
                }
            }
        }
        .padding(20)
        .frame(maxWidth: 380)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(DuoTheme.surface))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(DuoTheme.stroke, lineWidth: 1))
    }
}

public struct DuoInlineErrorBanner: View {
    public let message: String
    public let onDismiss: (() -> Void)?

    public init(message: String, onDismiss: (() -> Void)? = nil) {
        self.message = message
        self.onDismiss = onDismiss
    }

    public var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(DuoTheme.danger)
                .accessibilityHidden(true)
            Text(message)
                .font(.caption)
                .foregroundStyle(DuoTheme.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(DuoTheme.textTertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭提示")
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(DuoTheme.danger.opacity(0.14))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(DuoTheme.danger.opacity(0.35), lineWidth: 1)
        )
    }
}

public struct DuoToastBanner: View {
    public let text: String
    public init(text: String) { self.text = text }

    public var body: some View {
        Text(text)
            .font(.footnote.weight(.medium))
            .foregroundStyle(DuoTheme.textPrimary)
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .stroke(Color.white.opacity(0.18), lineWidth: 1)
                    )
            )
            .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
            .environment(\.colorScheme, .dark)
            .padding(.horizontal, 16)
    }
}

// MARK: - Identity-Preserving Adaptive Master-Detail Layout

/// Adaptive master-detail container preserving Slot 0 (`detail`) structural identity across
/// fold/unfold posture transitions.
/// - When `isSideBySide == true`: places `sidebar` on the leading edge (clamped to
///   `[minSidebarWidth, maxSidebarWidth]` and `<= 42%` width), a `DuoTheme.stroke` vertical
///   hairline, and `detail` on the trailing edge.
/// - When `isSideBySide == false`: places `topBar` across the top edge (clamped to
///   `maxTopBarHeightRatio` of container height), a `DuoTheme.stroke` horizontal hairline,
///   and `detail` underneath.
public struct DuoAdaptiveSidebarLayout<Sidebar: View, TopBar: View, Detail: View>: View {
    public let isSideBySide: Bool
    public let sidebarRatio: CGFloat
    public let minSidebarWidth: CGFloat
    public let maxSidebarWidth: CGFloat
    public let maxTopBarHeightRatio: CGFloat
    private let sidebar: () -> Sidebar
    private let topBar: () -> TopBar
    private let detail: () -> Detail

    public init(
        isSideBySide: Bool,
        sidebarRatio: CGFloat = 0.34,
        minSidebarWidth: CGFloat = 168,
        maxSidebarWidth: CGFloat = 310,
        maxTopBarHeightRatio: CGFloat = 0.35,
        @ViewBuilder sidebar: @escaping () -> Sidebar,
        @ViewBuilder topBar: @escaping () -> TopBar,
        @ViewBuilder detail: @escaping () -> Detail
    ) {
        self.isSideBySide = isSideBySide
        self.sidebarRatio = sidebarRatio
        self.minSidebarWidth = minSidebarWidth
        self.maxSidebarWidth = maxSidebarWidth
        self.maxTopBarHeightRatio = maxTopBarHeightRatio
        self.sidebar = sidebar
        self.topBar = topBar
        self.detail = detail
    }

    public var body: some View {
        DuoAdaptiveSidebarEngine(
            isSideBySide: isSideBySide,
            sidebarRatio: sidebarRatio,
            minSidebarWidth: minSidebarWidth,
            maxSidebarWidth: maxSidebarWidth,
            maxTopBarHeightRatio: maxTopBarHeightRatio
        ) {
            // Slot 0: ALWAYS active detail pane -> preserves Form / CompanionPairView / Grid identity across fold/unfold.
            detail()
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            // Slot 1: Unfolded leading sidebar.
            ZStack {
                if isSideBySide {
                    sidebar()
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            .clipped()
            .background(DuoTheme.surface)
            .opacity(isSideBySide ? 1 : 0)
            .allowsHitTesting(isSideBySide)
            .accessibilityHidden(!isSideBySide)

            // Slot 2: Hairline divider.
            Rectangle()
                .fill(DuoTheme.stroke)
                .ignoresSafeArea(edges: isSideBySide ? [] : .horizontal)
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            // Slot 3: Folded top horizontal strip.
            ZStack {
                if !isSideBySide {
                    topBar()
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            .clipped()
            .background(DuoTheme.surface.ignoresSafeArea(edges: .horizontal))
            .opacity(isSideBySide ? 0 : 1)
            .allowsHitTesting(!isSideBySide)
            .accessibilityHidden(isSideBySide)
        }
        .animation(.easeInOut(duration: 0.2), value: isSideBySide)
    }
}

private struct DuoAdaptiveSidebarEngine: Layout {
    let isSideBySide: Bool
    let sidebarRatio: CGFloat
    let minSidebarWidth: CGFloat
    let maxSidebarWidth: CGFloat
    let maxTopBarHeightRatio: CGFloat

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        if let w = proposal.width, let h = proposal.height {
            return CGSize(width: max(0, w), height: max(0, h))
        }
        let fallback = subviews.first?.sizeThatFits(proposal) ?? .zero
        let resolved = proposal.replacingUnspecifiedDimensions(by: fallback)
        return CGSize(width: max(0, resolved.width), height: max(0, resolved.height))
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard subviews.count >= 4 else {
            for view in subviews {
                view.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
            }
            return
        }

        if isSideBySide {
            let dividerW: CGFloat = min(1, max(0, bounds.width))
            let availableW = max(0, bounds.width - dividerW)
            let desiredSidebar = floor(availableW * sidebarRatio)
            let maxSidebar = min(maxSidebarWidth, availableW * 0.42)
            let minSidebar = min(min(minSidebarWidth, availableW * 0.36), maxSidebar)
            let sidebarW = min(max(desiredSidebar, minSidebar), maxSidebar)
            let detailW = max(0, availableW - sidebarW)

            // Slot 1: Left sidebar
            subviews[1].place(
                at: CGPoint(x: bounds.minX, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: sidebarW, height: bounds.height)
            )
            // Slot 2: Vertical hairline
            subviews[2].place(
                at: CGPoint(x: bounds.minX + sidebarW, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: dividerW, height: bounds.height)
            )
            // Slot 0: Right detail (always index 0)
            subviews[0].place(
                at: CGPoint(x: bounds.minX + sidebarW + dividerW, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: detailW, height: bounds.height)
            )
            // Slot 3: Hidden compact bar
            subviews[3].place(at: .zero, anchor: .topLeading, proposal: .zero)
        } else {
            let topBarMeasured = subviews[3].sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            let effectiveRatio = bounds.height < 420 ? max(maxTopBarHeightRatio, 0.35) : maxTopBarHeightRatio
            let maxTopBarH = bounds.height < 420
                ? max(bounds.height * effectiveRatio, min(52, bounds.height * 0.45))
                : bounds.height * effectiveRatio
            let topBarH = min(max(0, topBarMeasured.height), maxTopBarH)
            let dividerH: CGFloat = topBarH > 0 ? min(1, max(0, bounds.height - topBarH)) : 0
            let detailH = max(0, bounds.height - topBarH - dividerH)

            // Slot 3: Top strip
            subviews[3].place(
                at: CGPoint(x: bounds.minX, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: bounds.width, height: topBarH)
            )
            // Slot 2: Horizontal hairline
            subviews[2].place(
                at: CGPoint(x: bounds.minX, y: bounds.minY + topBarH),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: bounds.width, height: dividerH)
            )
            // Slot 0: Bottom detail (always index 0)
            subviews[0].place(
                at: CGPoint(x: bounds.minX, y: bounds.minY + topBarH + dividerH),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: bounds.width, height: detailH)
            )
            // Slot 1: Hidden sidebar
            subviews[1].place(at: .zero, anchor: .topLeading, proposal: .zero)
        }
    }
}

// MARK: - Shared Status / Tag Capsule Badge

/// Compact non-wrapping capsule tag badge shared across Settings, TVBox, Disk, Companion, and Auth views.
public struct DuoTagBadge: View {
    public let text: String
    public var foreground: Color
    public var background: Color
    public var font: Font
    public var horizontalPadding: CGFloat
    public var verticalPadding: CGFloat

    public init(
        _ text: String,
        foreground: Color = DuoTheme.textSecondary,
        background: Color = DuoTheme.surfaceElevated,
        font: Font = .caption2.weight(.semibold),
        horizontalPadding: CGFloat = 7,
        verticalPadding: CGFloat = 2
    ) {
        self.text = text
        self.foreground = foreground
        self.background = background
        self.font = font
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
    }

    public var body: some View {
        Text(text)
            .font(font)
            .foregroundStyle(foreground)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .background(Capsule().fill(background))
    }
}

// MARK: - Shared Window Keyboard Overlap Utility

/// Computes software-keyboard overlap against the active application `UIWindowScene` key window,
/// safely ignoring AirPlay / external display scenes and thin hardware-keyboard shortcut bars.
@MainActor
public enum DuoKeyboardMetrics {
    public static let softwareKeyboardThreshold: CGFloat = 60

    public static func overlapHeight(from notification: Notification) -> CGFloat {
        guard let endFrame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
              !endFrame.isNull,
              !endFrame.isInfinite,
              !endFrame.isEmpty
        else {
            return 0
        }
        let appScenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.session.role == .windowApplication }
        let activeScene = appScenes.first(where: { $0.activationState == .foregroundActive })
            ?? appScenes.first
        guard let activeScene,
              let window = activeScene.keyWindow ?? activeScene.windows.first
        else {
            return 0
        }
        let windowFrame = window.convert(endFrame, from: activeScene.screen.coordinateSpace)
        let intersection = window.bounds.intersection(windowFrame)
        guard !intersection.isNull,
              !intersection.isEmpty,
              intersection.maxY >= window.bounds.maxY - 4
        else {
            return 0
        }
        return intersection.height > softwareKeyboardThreshold ? intersection.height : 0
    }
}

// MARK: - Shared Left-Edge Interactive Swipe-Back Modifier

private enum DuoEdgeSwipeLatch {
    case undecided
    case tracking
    case ignored
}

/// Interactive left-bezel swipe-back gesture isolated inside a `ViewModifier` so 60–120Hz drag
/// updates only translate the hosted view without re-evaluating the wrapped screen's `body`.
/// Uses `.global` coordinates (`0...18pt` bezel zone) to avoid colliding with landscape 59pt safe
/// areas or interior horizontal `ScrollView`s, and keeps the view slid out once committed.
private struct DuoEdgeSwipeBackModifier: ViewModifier {
    let enabled: Bool
    let onDismiss: () -> Void

    @Environment(\.layoutDirection) private var layoutDirection
    @State private var dragOffset: CGFloat = 0
    @State private var latch: DuoEdgeSwipeLatch = .undecided
    @State private var isDismissCommitted = false
    @GestureState private var isGestureActive = false

    func body(content: Content) -> some View {
        ZStack {
            content
                .offset(x: layoutDirection == .rightToLeft ? -dragOffset : dragOffset)
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 14, coordinateSpace: .global)
                .updating($isGestureActive) { value, state, _ in
                    if value.startLocation.x >= 0, value.startLocation.x <= 18 {
                        state = true
                    }
                }
                .onChanged { value in
                    guard enabled, !isDismissCommitted else { return }
                    if latch == .undecided {
                        let dx = value.translation.width
                        let dy = value.translation.height
                        if value.startLocation.x >= 0,
                           value.startLocation.x <= 18,
                           dx > 0,
                           dx > abs(dy) * 1.6 {
                            latch = .tracking
                        } else {
                            latch = .ignored
                        }
                    }
                    guard latch == .tracking else { return }
                    dragOffset = max(0, value.translation.width)
                }
                .onEnded { value in
                    let wasTracking = (latch == .tracking)
                    latch = .undecided
                    guard wasTracking, enabled, !isDismissCommitted else {
                        if !isDismissCommitted {
                            resetDragOffset()
                        }
                        return
                    }
                    let dx = value.translation.width
                    let predicted = value.predictedEndTranslation.width
                    if dx > 76 || predicted > 130 {
                        isDismissCommitted = true
                        onDismiss()
                    } else {
                        resetDragOffset()
                    }
                },
            including: enabled ? .all : .subviews
        )
        .onChange(of: isGestureActive) { _, active in
            if !active {
                latch = .undecided
                if !isDismissCommitted {
                    resetDragOffset()
                }
            }
        }
        .onChange(of: enabled) { _, nowEnabled in
            if !nowEnabled && !isDismissCommitted {
                latch = .undecided
                resetDragOffset()
            }
        }
    }

    private func resetDragOffset() {
        guard dragOffset != 0 else { return }
        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
            dragOffset = 0
        }
    }
}

public extension View {
    /// Attaches a window-bezel left-edge swipe-back gesture (`0...18pt` in `.global` coordinates).
    func duoEdgeSwipeBack(enabled: Bool = true, onDismiss: @escaping () -> Void) -> some View {
        modifier(DuoEdgeSwipeBackModifier(enabled: enabled, onDismiss: onDismiss))
    }
}
