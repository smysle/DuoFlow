import SwiftUI

// MARK: - Pure Split Geometry Solver

public enum DuoSplitMode: Equatable, Sendable {
    case foldedSingle
    case sideBySide
    case tabletop
    case stackedVertical
}

/// Pure, unit-testable frame layout computed for `DuoSplitContainer`.
public struct DuoSplitGeometry: Equatable, Sendable {
    public let mode: DuoSplitMode
    public let containerSize: CGSize
    public let primaryFrame: CGRect
    public let dividerFrame: CGRect?
    public let secondaryFrame: CGRect?
    public let usesPhysicalCrease: Bool
    public let isHorizontalDivider: Bool

    public var showsSecondary: Bool {
        secondaryFrame != nil
    }

    public static func resolve(
        metrics: DuoLayoutMetrics,
        containerSize: CGSize,
        originInRoot: CGPoint = .zero,
        splitRatio: CGFloat = 0.52,
        respectsCrease: Bool = true,
        minPrimarySize: CGFloat = 200,
        minSecondarySize: CGFloat = 320,
        hideSecondaryInSplit: Bool = false,
        localDivisionRegion: DuoCreaseRegion? = nil,
        layoutDirection: LayoutDirection = .leftToRight
    ) -> DuoSplitGeometry {
        let width = max(0, containerSize.width)
        let height = max(0, containerSize.height)
        let size = CGSize(width: width, height: height)

        if hideSecondaryInSplit {
            return DuoSplitGeometry(
                mode: .foldedSingle,
                containerSize: size,
                primaryFrame: CGRect(x: 0, y: 0, width: width, height: height),
                dividerFrame: nil,
                secondaryFrame: nil,
                usesPhysicalCrease: false,
                isHorizontalDivider: false
            )
        }

        let clampedRatio = min(max(splitRatio, 0.25), 0.75)
        let safeMinPrimary = max(0, minPrimarySize)
        let safeMinSecondary = max(0, minSecondarySize)

        let activeDivision: DuoCreaseRegion?
        let axisOrigin: CGPoint
        if let local = localDivisionRegion, local.isActive {
            activeDivision = local
            axisOrigin = .zero
        } else if let rootRegion = metrics.divisionRegion, rootRegion.isActive {
            if layoutDirection == .rightToLeft && !rootRegion.isHorizontal {
                // `metrics.divisionRegion` and `originInRoot` use physical LTR window coordinates,
                // while `DuoSplitLayout` uses SwiftUI's default RTL mirroring in `placeSubviews`.
                // Mirror the vertical crease's X bounds within `[originInRoot.x, originInRoot.x + width]`
                // so SwiftUI's mirrored placement aligns the divider precisely on the physical hinge.
                let mirroredLocalMinX = (originInRoot.x + width) - rootRegion.frame.maxX
                let mirroredWidth = max(0, rootRegion.frame.maxX - rootRegion.frame.minX)
                activeDivision = DuoCreaseRegion(
                    frame: CGRect(
                        x: mirroredLocalMinX,
                        y: rootRegion.frame.minY,
                        width: mirroredWidth,
                        height: rootRegion.frame.height
                    ),
                    isHorizontal: false,
                    isActive: true
                )
                axisOrigin = CGPoint(x: 0, y: originInRoot.y)
            } else {
                activeDivision = rootRegion
                axisOrigin = originInRoot
            }
        } else {
            activeDivision = nil
            axisOrigin = originInRoot
        }

        let hasHorizontalCrease = (activeDivision?.isHorizontal == true) || metrics.hasHorizontalCrease

        if metrics.isTabletop {
            let crease = (respectsCrease && activeDivision?.isHorizontal == true) ? activeDivision : nil
            let minVerticalPane = min(120, height * 0.25)
            let split = splitVerticalAxis(
                total: height,
                origin: axisOrigin.y,
                creaseMin: crease?.frame.minY,
                creaseMax: crease?.frame.maxY,
                defaultRatio: 0.5,
                minPrimary: minVerticalPane,
                minSecondary: minVerticalPane
            )
            return DuoSplitGeometry(
                mode: .tabletop,
                containerSize: size,
                primaryFrame: CGRect(x: 0, y: 0, width: width, height: split.firstSize),
                dividerFrame: CGRect(x: 0, y: split.dividerStart, width: width, height: split.dividerSize),
                secondaryFrame: CGRect(x: 0, y: split.secondStart, width: width, height: split.secondSize),
                usesPhysicalCrease: split.usesPhysicalCrease,
                isHorizontalDivider: true
            )
        }

        let disallowHorizontalSideBySide = !metrics.isSimulatedPosture && (hasHorizontalCrease || metrics.isUnfoldedPortrait)
        if metrics.supportsSideBySide && !disallowHorizontalSideBySide {
            let crease = (activeDivision?.isHorizontal == false) ? activeDivision : nil
            let split = splitHorizontalAxis(
                total: width,
                origin: axisOrigin.x,
                creaseMin: crease?.frame.minX,
                creaseMax: crease?.frame.maxX,
                defaultRatio: clampedRatio,
                respectsCrease: respectsCrease,
                minPrimary: safeMinPrimary,
                minSecondary: safeMinSecondary
            )
            return DuoSplitGeometry(
                mode: .sideBySide,
                containerSize: size,
                primaryFrame: CGRect(x: 0, y: 0, width: split.firstSize, height: height),
                dividerFrame: CGRect(x: split.dividerStart, y: 0, width: split.dividerSize, height: height),
                secondaryFrame: CGRect(x: split.secondStart, y: 0, width: split.secondSize, height: height),
                usesPhysicalCrease: split.usesPhysicalCrease,
                isHorizontalDivider: false
            )
        }

        // Unfolded portrait with horizontal crease (e.g. iPhone Duo inner 669×951 pt):
        // stack primary & secondary vertically around the horizontal hinge instead of
        // ever splitting left/right across a horizontal fold.
        if metrics.posture == .unfolded && (hasHorizontalCrease || metrics.isUnfoldedPortrait) && respectsCrease {
            let crease = (activeDivision?.isHorizontal == true) ? activeDivision : nil
            let minVPrimary = min(safeMinPrimary, height * 0.35)
            let minVSecondary = min(safeMinSecondary, height * 0.35)
            let split = splitVerticalAxis(
                total: height,
                origin: axisOrigin.y,
                creaseMin: crease?.frame.minY,
                creaseMax: crease?.frame.maxY,
                defaultRatio: clampedRatio,
                minPrimary: minVPrimary,
                minSecondary: minVSecondary
            )
            return DuoSplitGeometry(
                mode: .stackedVertical,
                containerSize: size,
                primaryFrame: CGRect(x: 0, y: 0, width: width, height: split.firstSize),
                dividerFrame: CGRect(x: 0, y: split.dividerStart, width: width, height: split.dividerSize),
                secondaryFrame: CGRect(x: 0, y: split.secondStart, width: width, height: split.secondSize),
                usesPhysicalCrease: split.usesPhysicalCrease,
                isHorizontalDivider: true
            )
        }

        return DuoSplitGeometry(
            mode: .foldedSingle,
            containerSize: size,
            primaryFrame: CGRect(x: 0, y: 0, width: width, height: height),
            dividerFrame: nil,
            secondaryFrame: nil,
            usesPhysicalCrease: false,
            isHorizontalDivider: false
        )
    }

    private struct AxisSplit {
        let firstSize: CGFloat
        let dividerStart: CGFloat
        let dividerSize: CGFloat
        let secondStart: CGFloat
        let secondSize: CGFloat
        let usesPhysicalCrease: Bool
    }

    private static func snapToCrease(
        total: CGFloat,
        localMin: CGFloat,
        localMax: CGFloat
    ) -> AxisSplit {
        let clampedMin = min(max(0, localMin), total)
        let clampedMax = min(max(clampedMin, localMax), total)
        let first = clampedMin
        let second = max(0, total - clampedMax)
        let rawGap = max(0, clampedMax - clampedMin)
        if rawGap >= 1 {
            return AxisSplit(
                firstSize: first,
                dividerStart: first,
                dividerSize: rawGap,
                secondStart: clampedMax,
                secondSize: second,
                usesPhysicalCrease: true
            )
        } else {
            let hairline: CGFloat = min(1, total)
            let adjustedFirst = max(0, min(total - hairline, first - hairline * 0.5))
            let adjustedSecondStart = min(total, adjustedFirst + hairline)
            let adjustedSecond = max(0, total - adjustedSecondStart)
            return AxisSplit(
                firstSize: adjustedFirst,
                dividerStart: adjustedFirst,
                dividerSize: max(0, adjustedSecondStart - adjustedFirst),
                secondStart: adjustedSecondStart,
                secondSize: adjustedSecond,
                usesPhysicalCrease: true
            )
        }
    }

    private static func splitHorizontalAxis(
        total: CGFloat,
        origin: CGFloat,
        creaseMin: CGFloat?,
        creaseMax: CGFloat?,
        defaultRatio: CGFloat,
        respectsCrease: Bool,
        minPrimary: CGFloat,
        minSecondary: CGFloat
    ) -> AxisSplit {
        let isAsymmetricSidebar = defaultRatio < 0.38

        // Snap directly to the physical crease only when crease-snapping is enabled,
        // the caller isn't requesting an intentionally asymmetric sidebar (< 0.38),
        // and both sides comfortably satisfy minPrimary / minSecondary.
        if respectsCrease, !isAsymmetricSidebar, total > 0, let creaseMin, let creaseMax {
            let localMin = creaseMin - origin
            let localMax = creaseMax - origin
            let leftWidth = localMin
            let rightWidth = total - localMax
            if leftWidth >= minPrimary && rightWidth >= minSecondary {
                return snapToCrease(total: total, localMin: localMin, localMax: localMax)
            }
        }

        let divider = min(1, total)
        let available = max(0, total - divider)
        var first = floor(available * defaultRatio)

        let minFirst: CGFloat
        let maxFirst: CGFloat
        if minPrimary + minSecondary <= available {
            minFirst = minPrimary
            maxFirst = available - minSecondary
            first = min(max(first, minFirst), maxFirst)
        } else if available > 0 {
            let fallbackMin = min(120, available * 0.25)
            minFirst = fallbackMin
            maxFirst = max(fallbackMin, available - fallbackMin)
            first = min(max(first, minFirst), maxFirst)
        } else {
            minFirst = 0
            maxFirst = 0
        }

        // For asymmetric sidebar ratios (< 0.38) with respectsCrease enabled, honor `splitRatio`
        // unless the divider would fall directly inside the crease band; if it does, gently nudge
        // just clear of the crease without crushing the secondary pane.
        if respectsCrease, isAsymmetricSidebar, available > 0, let creaseMin, let creaseMax {
            let localMin = creaseMin - origin
            let localMax = creaseMax - origin
            let bandMin = localMin - 2
            let bandMax = localMax + 2
            let dividerHitsCrease = (first + divider > bandMin) && (first < bandMax)
            if dividerHitsCrease {
                let candidateLeft = floor(localMin - divider)
                let candidateRight = ceil(localMax)
                let leftValid = candidateLeft >= minFirst && candidateLeft <= maxFirst
                let rightValid = candidateRight >= minFirst && candidateRight <= maxFirst
                if leftValid && rightValid {
                    first = abs(candidateLeft - first) <= abs(candidateRight - first)
                        ? candidateLeft
                        : candidateRight
                } else if leftValid {
                    first = candidateLeft
                } else if rightValid {
                    first = candidateRight
                }
            }
        }

        let second = max(0, available - first)
        return AxisSplit(
            firstSize: first,
            dividerStart: first,
            dividerSize: divider,
            secondStart: first + divider,
            secondSize: second,
            usesPhysicalCrease: false
        )
    }

    private static func splitVerticalAxis(
        total: CGFloat,
        origin: CGFloat,
        creaseMin: CGFloat?,
        creaseMax: CGFloat?,
        defaultRatio: CGFloat,
        minPrimary: CGFloat,
        minSecondary: CGFloat
    ) -> AxisSplit {
        if total > 0, let creaseMin, let creaseMax {
            let localMin = creaseMin - origin
            let localMax = creaseMax - origin
            let topHeight = localMin
            let bottomHeight = total - localMax
            if topHeight >= minPrimary && bottomHeight >= minSecondary {
                return snapToCrease(total: total, localMin: localMin, localMax: localMax)
            }
        }

        let divider = min(1, total)
        let available = max(0, total - divider)
        var first = floor(available * defaultRatio)
        if minPrimary + minSecondary <= available {
            first = min(max(first, minPrimary), available - minSecondary)
        } else if available > 0 {
            let fallbackMin = min(120, available * 0.25)
            first = min(max(first, fallbackMin), max(fallbackMin, available - fallbackMin))
        }
        let second = max(0, available - first)
        return AxisSplit(
            firstSize: first,
            dividerStart: first,
            dividerSize: divider,
            secondStart: first + divider,
            secondSize: second,
            usesPhysicalCrease: false
        )
    }
}

// MARK: - Duo Split Container

/// Adaptive two-pane split container for iPhone Duo:
/// - Unfolded landscape (`metrics.supportsSideBySide`): left/right split respecting any active vertical hinge crease
///   (unless `respectsCrease == false` or `splitRatio < 0.38` requests an asymmetric sidebar).
/// - Unfolded portrait (`metrics.hasHorizontalCrease || metrics.isUnfoldedPortrait`): top/bottom vertical split
///   around the horizontal crease when `respectsCrease == true`.
/// - Tabletop (`metrics.isTabletop`): top/bottom stand split respecting any active horizontal hinge crease.
/// - Folded / `hideSecondaryInSplit`: full-screen `primary()`.
///
/// Uses a single custom `Layout` with `primary` permanently anchored at child index 0 so SwiftUI
/// preserves its exact structural identity (preventing `AVPlayerSurface` rebuild/flicker on fold transitions).
public struct DuoSplitContainer<Primary: View, Secondary: View>: View {
    private let metrics: DuoLayoutMetrics
    private let splitRatio: CGFloat
    private let respectsCrease: Bool
    private let minPrimarySize: CGFloat
    private let minSecondarySize: CGFloat
    private let hideSecondaryInSplit: Bool
    private let primary: Primary
    private let secondary: Secondary

    @Environment(\.duoHasRootCoordinateSpace) private var hasRootCoordinateSpace
    @Environment(\.layoutDirection) private var layoutDirection

    public init(
        metrics: DuoLayoutMetrics,
        splitRatio: CGFloat = 0.52,
        respectsCrease: Bool = true,
        minPrimarySize: CGFloat = 200,
        minSecondarySize: CGFloat = 320,
        hideSecondaryInSplit: Bool = false,
        @ViewBuilder primary: () -> Primary,
        @ViewBuilder secondary: () -> Secondary
    ) {
        self.metrics = metrics
        self.splitRatio = splitRatio
        self.respectsCrease = respectsCrease
        self.minPrimarySize = minPrimarySize
        self.minSecondarySize = minSecondarySize
        self.hideSecondaryInSplit = hideSecondaryInSplit
        self.primary = primary()
        self.secondary = secondary()
    }

    public var body: some View {
        GeometryReader { proxy in
            let originInRoot: CGPoint = hasRootCoordinateSpace
                ? proxy.frame(in: .global).origin
                : .zero
            let localDivision = nativeLocalDivisionRegion(proxy: proxy)
            let geometry = DuoSplitGeometry.resolve(
                metrics: metrics,
                containerSize: proxy.size,
                originInRoot: originInRoot,
                splitRatio: splitRatio,
                respectsCrease: respectsCrease,
                minPrimarySize: minPrimarySize,
                minSecondarySize: minSecondarySize,
                hideSecondaryInSplit: hideSecondaryInSplit,
                localDivisionRegion: localDivision,
                layoutDirection: layoutDirection
            )

            DuoSplitLayout(geometry: geometry) {
                // Slot 0: ALWAYS primary -> stable structural identity across folded/unfolded/tabletop/fullscreen.
                // Clip strictly to the pane bounds only when split with secondary; in single-pane/fullscreen
                // mode allow safe-area-ignoring primary content (e.g. fullscreen video) to extend edge-to-edge.
                ZStack {
                    primary
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipShape(DuoOptionalClipShape(clipsToBounds: geometry.showsSecondary))

                // Slot 1: crease/hairline divider.
                DuoCreaseDivider(
                    isHorizontal: geometry.isHorizontalDivider,
                    usesPhysicalCrease: geometry.usesPhysicalCrease,
                    isTabletop: geometry.mode == .tabletop
                )
                .opacity(geometry.showsSecondary ? 1 : 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)

                // Slot 2: secondary pane (inner content mounted only when shown; outer container
                // disables opacity & hit-testing immediately on fold transitions).
                ZStack {
                    if geometry.showsSecondary {
                        secondary
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .opacity(geometry.showsSecondary ? 1 : 0)
                .allowsHitTesting(geometry.showsSecondary)
                .accessibilityHidden(!geometry.showsSecondary)
            }
            .animation(.easeInOut(duration: 0.22), value: geometry.mode)
        }
    }

    private func nativeLocalDivisionRegion(proxy: GeometryProxy) -> DuoCreaseRegion? {
        guard !metrics.isSimulatedPosture else { return nil }
        guard #available(iOS 27.1, *) else { return nil }
        let rawRegions = proxy.reservedRegions(kind: .division).map {
            (frame: $0.frame, isActive: $0.isActive)
        }
        return DuoCreaseRegion.resolvePrimary(from: rawRegions, in: proxy.size)
    }
}

// MARK: - Identity-Preserving Split Layout

private struct DuoSplitLayout: Layout {
    let geometry: DuoSplitGeometry

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        if let width = proposal.width, let height = proposal.height {
            return CGSize(width: max(0, width), height: max(0, height))
        }
        let primarySize = (geometry.containerSize.width > 0 && geometry.containerSize.height > 0)
            ? geometry.containerSize
            : (subviews.first?.sizeThatFits(proposal) ?? .zero)
        let fallback = CGSize(
            width: max(0, geometry.containerSize.width > 0 ? geometry.containerSize.width : primarySize.width),
            height: max(0, geometry.containerSize.height > 0 ? geometry.containerSize.height : primarySize.height)
        )
        let resolved = proposal.replacingUnspecifiedDimensions(by: fallback)
        return CGSize(width: max(0, resolved.width), height: max(0, resolved.height))
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard !subviews.isEmpty else { return }

        let primaryRect = geometry.primaryFrame
        subviews[0].place(
            at: CGPoint(x: bounds.minX + primaryRect.minX, y: bounds.minY + primaryRect.minY),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: primaryRect.width, height: primaryRect.height)
        )

        if geometry.showsSecondary,
           subviews.count >= 3,
           let dividerRect = geometry.dividerFrame,
           let secondaryRect = geometry.secondaryFrame {
            subviews[1].place(
                at: CGPoint(x: bounds.minX + dividerRect.minX, y: bounds.minY + dividerRect.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: dividerRect.width, height: dividerRect.height)
            )
            subviews[2].place(
                at: CGPoint(x: bounds.minX + secondaryRect.minX, y: bounds.minY + secondaryRect.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: secondaryRect.width, height: secondaryRect.height)
            )
            for index in 3..<subviews.count {
                subviews[index].place(at: .zero, anchor: .topLeading, proposal: .zero)
            }
        } else {
            for index in 1..<subviews.count {
                subviews[index].place(at: .zero, anchor: .topLeading, proposal: .zero)
            }
        }
    }
}

// MARK: - Optional Pane Clipping (Identity-Preserving)

private struct DuoOptionalClipShape: Shape {
    let clipsToBounds: Bool

    func path(in rect: CGRect) -> Path {
        if clipsToBounds {
            return Path(rect)
        }
        return Path(rect.insetBy(dx: -4000, dy: -4000))
    }
}

// MARK: - Crease / Hairline Separator

private struct DuoCreaseDivider: View {
    let isHorizontal: Bool
    let usesPhysicalCrease: Bool
    let isTabletop: Bool

    var body: some View {
        ZStack {
            if isHorizontal {
                Rectangle()
                    .fill(DuoTheme.stroke)
                    .frame(height: 1)
                if isTabletop && usesPhysicalCrease {
                    Capsule()
                        .fill(DuoTheme.creaseHandle)
                        .frame(width: 44, height: 3)
                }
            } else {
                Rectangle()
                    .fill(DuoTheme.stroke)
                    .frame(width: 1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
