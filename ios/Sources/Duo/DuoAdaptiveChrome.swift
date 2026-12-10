import SwiftUI

// MARK: - Posture Status & Override Pill

/// Compact pill displaying the active iPhone Duo posture (`外屏` / `展开` / `悬停`) and
/// live hinge angle when available, with a tap menu to switch between hardware Auto
/// detection and interactive Simulator/developer overrides.
public struct DuoPostureBadge: View {
    @ObservedObject private var postureStore: DuoPostureStore

    public init(postureStore: DuoPostureStore) {
        self.postureStore = postureStore
    }

    private var effectiveMetrics: DuoLayoutMetrics {
        postureStore.effectiveMetrics
    }

    private var isSimulated: Bool {
        effectiveMetrics.isSimulatedPosture
    }

    private var postureLabel: String {
        switch effectiveMetrics.posture {
        case .folded:
            return "外屏"
        case .unfolded:
            return "展开"
        case .tabletop:
            return "悬停"
        }
    }

    private var postureSymbol: String {
        switch effectiveMetrics.posture {
        case .folded:
            return "iphone"
        case .unfolded:
            return "rectangle.split.2x1"
        case .tabletop:
            return "rectangle.split.1x2"
        }
    }

    private var angleLabel: String? {
        guard !isSimulated,
              let radians = effectiveMetrics.hingeAngleRadians,
              radians.isFinite,
              radians >= 0 else {
            return nil
        }
        let degrees = Int((radians * 180.0 / .pi).rounded())
        return "\(degrees)°"
    }

    public var body: some View {
        let metrics = postureStore.effectiveMetrics
        let shouldShow = postureStore.metrics.isFoldableHardware || metrics.isSimulatedPosture
        if shouldShow {
            Menu {
                Section {
                    Text(menuSubtitle)
                }

                Button {
                    postureStore.simulatedPostureOverride = nil
                } label: {
                    menuOptionLabel(title: "Auto", selected: postureStore.simulatedPostureOverride == nil)
                }

                Button {
                    postureStore.simulatedPostureOverride = .folded
                } label: {
                    menuOptionLabel(title: "模拟外屏", selected: postureStore.simulatedPostureOverride == .folded)
                }

                Button {
                    postureStore.simulatedPostureOverride = .unfolded
                } label: {
                    menuOptionLabel(title: "模拟展开", selected: postureStore.simulatedPostureOverride == .unfolded)
                }

                Button {
                    postureStore.simulatedPostureOverride = .tabletop
                } label: {
                    menuOptionLabel(title: "模拟悬停", selected: postureStore.simulatedPostureOverride == .tabletop)
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: postureSymbol)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(isSimulated ? DuoTheme.accent : DuoTheme.textSecondary)

                    Text(postureLabel)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(DuoTheme.textPrimary)

                    if let angleLabel {
                        Text(angleLabel)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(DuoTheme.textSecondary)
                    }

                    if isSimulated {
                        Circle()
                            .fill(DuoTheme.accent)
                            .frame(width: 5, height: 5)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    Capsule()
                        .fill(DuoTheme.surfaceElevated)
                        .overlay(
                            Capsule()
                                .stroke(
                                    isSimulated ? DuoTheme.accent.opacity(0.65) : DuoTheme.stroke,
                                    lineWidth: 1
                                )
                        )
                )
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(accessibilityText)
        } else {
            EmptyView()
        }
    }

    private var menuSubtitle: String {
        let size = effectiveMetrics.containerSize
        let dims = "\(Int(size.width.rounded()))×\(Int(size.height.rounded())) pt"
        if let angleLabel {
            return "当前姿态：\(postureLabel) · \(angleLabel) · \(dims)"
        }
        if isSimulated {
            return "模拟姿态：\(postureLabel) · \(dims)"
        }
        return "自动检测：\(postureLabel) · \(dims)"
    }

    private var accessibilityText: String {
        if let angleLabel {
            return "设备姿态 \(postureLabel) \(angleLabel)"
        }
        return isSimulated ? "设备姿态 模拟\(postureLabel)" : "设备姿态 \(postureLabel)"
    }

    @ViewBuilder
    private func menuOptionLabel(title: String, selected: Bool) -> some View {
        if selected {
            Label(title, systemImage: "checkmark")
        } else {
            Text(title)
        }
    }
}

// MARK: - Adaptive Vertical Bar Navigation Container

/// Adaptive root chrome container that attaches a vertical navigation sidebar to the
/// `.leading` edge by default (including when `metrics.verticalBarEdge == .unspecified`
/// with `preferredVerticalBarBehavior == .disabled`), or `.trailing` when
/// `metrics.verticalBarEdge == .trailing`, while `metrics.supportsSideBySide` is true.
/// Renders `content()` full width when folded, unfolded portrait, or tabletop.
///
/// Uses a single custom `Layout` with `content` fixed at child index 0 so folding,
/// unfolding, or flipping the vertical bar edge never tears down `content()`'s state.
public struct DuoAdaptiveNavigationContainer<Sidebar: View, Content: View>: View {
    private let metrics: DuoLayoutMetrics
    private let sidebarWidth: CGFloat
    private let sidebar: Sidebar
    private let content: Content

    public init(
        metrics: DuoLayoutMetrics,
        sidebarWidth: CGFloat = 88,
        @ViewBuilder sidebar: () -> Sidebar,
        @ViewBuilder content: () -> Content
    ) {
        self.metrics = metrics
        self.sidebarWidth = sidebarWidth
        self.sidebar = sidebar()
        self.content = content()
    }

    private var sidebarOnTrailing: Bool {
        metrics.verticalBarEdge == .trailing
    }

    private var sidebarBackgroundIgnoredEdges: Edge.Set {
        sidebarOnTrailing ? [.top, .bottom, .trailing] : [.top, .bottom, .leading]
    }

    public var body: some View {
        let showsSidebar = metrics.supportsSideBySide
        DuoAdaptiveNavigationLayout(
            showsSidebar: showsSidebar,
            sidebarOnTrailing: sidebarOnTrailing,
            sidebarWidth: sidebarWidth
        ) {
            // Slot 0: ALWAYS content -> preserves SwiftUI & AVPlayer identity across transitions.
            ZStack {
                content
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Rectangle()
                .fill(DuoTheme.stroke)
                .ignoresSafeArea(edges: [.top, .bottom])
                .opacity(showsSidebar ? 1 : 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            ZStack {
                if showsSidebar {
                    DuoTheme.surface
                        .ignoresSafeArea(edges: sidebarBackgroundIgnoredEdges)
                    sidebar
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .opacity(showsSidebar ? 1 : 0)
            .allowsHitTesting(showsSidebar)
            .accessibilityHidden(!showsSidebar)
        }
        .animation(.easeInOut(duration: 0.22), value: showsSidebar)
        .animation(.easeInOut(duration: 0.22), value: metrics.verticalBarEdge)
    }
}

private struct DuoAdaptiveNavigationLayout: Layout {
    let showsSidebar: Bool
    let sidebarOnTrailing: Bool
    let sidebarWidth: CGFloat

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        if let width = proposal.width, let height = proposal.height {
            return CGSize(width: max(0, width), height: max(0, height))
        }

        let contentSize = subviews.first?.sizeThatFits(proposal) ?? .zero
        var fallbackWidth = contentSize.width
        var fallbackHeight = contentSize.height
        if showsSidebar, subviews.count >= 3 {
            let clampedWidth = max(0, sidebarWidth)
            let sidebarSize = subviews[2].sizeThatFits(
                ProposedViewSize(width: clampedWidth, height: proposal.height)
            )
            fallbackWidth += clampedWidth + 1
            fallbackHeight = max(fallbackHeight, sidebarSize.height)
        }

        let resolved = proposal.replacingUnspecifiedDimensions(
            by: CGSize(width: max(0, fallbackWidth), height: max(0, fallbackHeight))
        )
        return CGSize(width: max(0, resolved.width), height: max(0, resolved.height))
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard !subviews.isEmpty else { return }

        guard showsSidebar, subviews.count >= 3 else {
            subviews[0].place(
                at: bounds.origin,
                anchor: .topLeading,
                proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
            )
            for index in 1..<subviews.count {
                subviews[index].place(at: .zero, anchor: .topLeading, proposal: .zero)
            }
            return
        }

        let clampedSidebarWidth = min(max(0, sidebarWidth), max(0, bounds.width * 0.4))
        let dividerWidth = min(1, max(0, bounds.width - clampedSidebarWidth))
        let contentWidth = max(0, bounds.width - clampedSidebarWidth - dividerWidth)

        if sidebarOnTrailing {
            subviews[0].place(
                at: CGPoint(x: bounds.minX, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: contentWidth, height: bounds.height)
            )
            subviews[1].place(
                at: CGPoint(x: bounds.minX + contentWidth, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: dividerWidth, height: bounds.height)
            )
            subviews[2].place(
                at: CGPoint(x: bounds.maxX - clampedSidebarWidth, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: clampedSidebarWidth, height: bounds.height)
            )
        } else {
            subviews[2].place(
                at: CGPoint(x: bounds.minX, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: clampedSidebarWidth, height: bounds.height)
            )
            subviews[1].place(
                at: CGPoint(x: bounds.minX + clampedSidebarWidth, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: dividerWidth, height: bounds.height)
            )
            subviews[0].place(
                at: CGPoint(x: bounds.minX + clampedSidebarWidth + dividerWidth, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: contentWidth, height: bounds.height)
            )
        }

        for index in 3..<subviews.count {
            subviews[index].place(at: .zero, anchor: .topLeading, proposal: .zero)
        }
    }
}
