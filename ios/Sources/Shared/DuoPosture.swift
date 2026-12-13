import SwiftUI

/// Physical & adaptive posture of iPhone Duo (and fallback geometry on standard iPhone / iPad).
public enum DuoPosture: String, Equatable, Hashable, Sendable {
    /// Folded cover screen (iPhone Duo 466×678 pt, or standard compact iPhone).
    case folded
    /// Unfolded inner display (iPhone Duo 951×669 pt / 669×951 pt, or iPad regular width).
    case unfolded
    /// Half-folded tabletop / flex stand mode (UIHinge.Status.partiallyOpen with horizontal crease).
    case tabletop
}

public enum DuoHingeStatus: String, Equatable, Hashable, Sendable {
    case unknown
    case closed
    case partiallyOpen
    case fullyOpen
}

public enum DuoVerticalBarEdge: String, Equatable, Hashable, Sendable {
    case unspecified
    case leading
    case trailing
}

/// Normalized division/hinge crease rectangle in window (`.global`) or local container coordinates.
public struct DuoCreaseRegion: Equatable, Sendable {
    public var frame: CGRect
    public var isHorizontal: Bool
    public var isActive: Bool

    public init(frame: CGRect, isHorizontal: Bool, isActive: Bool = true) {
        self.frame = frame
        self.isHorizontal = isHorizontal
        self.isActive = isActive
    }

    /// Selects the primary active division/hinge crease region from raw reserved regions
    /// (e.g. `UIView.reservedRegions(kind: .division)` or `GeometryProxy.reservedRegions(kind: .division)`),
    /// filtering out inactive, null, infinite, non-finite, or zero-extent rects and inferring crease orientation.
    public static func resolvePrimary(
        from regions: [(frame: CGRect, isActive: Bool)],
        in bounds: CGSize
    ) -> DuoCreaseRegion? {
        guard bounds.width > 0 && bounds.height > 0 else { return nil }
        let activeRegions = regions.filter { region in
            guard region.isActive else { return false }
            let frame = region.frame
            guard !frame.isNull, !frame.isInfinite else { return false }
            guard frame.origin.x.isFinite,
                  frame.origin.y.isFinite,
                  frame.size.width.isFinite,
                  frame.size.height.isFinite else {
                return false
            }
            return frame.width >= 0 && frame.height >= 0 && (frame.width > 0 || frame.height > 0)
        }
        guard let primaryRegion = activeRegions.max(by: {
            max($0.frame.width, $0.frame.height) < max($1.frame.width, $1.frame.height)
        }) else {
            return nil
        }

        let frame = primaryRegion.frame
        let isHorizontal: Bool
        if abs(frame.width - frame.height) > 1 {
            isHorizontal = frame.width > frame.height
        } else {
            let dx = abs(frame.midX - bounds.width * 0.5)
            let dy = abs(frame.midY - bounds.height * 0.5)
            isHorizontal = dy < dx
        }

        return DuoCreaseRegion(
            frame: frame,
            isHorizontal: isHorizontal,
            isActive: true
        )
    }
}

/// Pure, unit-testable snapshot of the active iPhone Duo / iOS layout geometry.
public struct DuoLayoutMetrics: Equatable, Sendable {
    public var posture: DuoPosture
    public var hasHardwareHinge: Bool
    public var hingeStatus: DuoHingeStatus
    public var hingeAngleRadians: CGFloat?
    public var containerSize: CGSize
    public var safeAreaInsets: EdgeInsets
    public var isRegularWidth: Bool
    public var isRegularHeight: Bool
    public var verticalBarEdge: DuoVerticalBarEdge
    public var divisionRegion: DuoCreaseRegion?
    /// True when the user picked an explicit Duo posture simulation in Settings/Posture badge.
    public var isSimulatedPosture: Bool

    public init(
        posture: DuoPosture = .folded,
        hasHardwareHinge: Bool = false,
        hingeStatus: DuoHingeStatus = .unknown,
        hingeAngleRadians: CGFloat? = nil,
        containerSize: CGSize = CGSize(width: 466, height: 678),
        isRegularWidth: Bool = false,
        isRegularHeight: Bool = true,
        verticalBarEdge: DuoVerticalBarEdge = .unspecified,
        divisionRegion: DuoCreaseRegion? = nil,
        isSimulatedPosture: Bool = false,
        safeAreaInsets: EdgeInsets = EdgeInsets()
    ) {
        self.posture = posture
        self.hasHardwareHinge = hasHardwareHinge
        self.hingeStatus = hingeStatus
        self.hingeAngleRadians = hingeAngleRadians
        self.containerSize = containerSize
        self.safeAreaInsets = safeAreaInsets
        self.isRegularWidth = isRegularWidth
        self.isRegularHeight = isRegularHeight
        self.verticalBarEdge = verticalBarEdge
        self.divisionRegion = divisionRegion
        self.isSimulatedPosture = isSimulatedPosture
    }

    /// True only when running on genuine foldable hardware (physical hinge sensor, active hardware
    /// crease region, or system vertical bar edge). Remains `false` on standard iPhones and iPads
    /// even when a developer posture simulation (including synthetic tabletop crease) is active.
    public var isFoldableHardware: Bool {
        hasHardwareHinge
            || hingeStatus != .unknown
            || hingeAngleRadians != nil
            || (!isSimulatedPosture && divisionRegion?.isActive == true)
            || verticalBarEdge != .unspecified
    }

    /// Usable content size after subtracting horizontal and vertical safe-area insets.
    public var contentSize: CGSize {
        CGSize(
            width: max(0, containerSize.width - safeAreaInsets.leading - safeAreaInsets.trailing),
            height: max(0, containerSize.height - safeAreaInsets.top - safeAreaInsets.bottom)
        )
    }

    /// True when an active horizontal hinge crease divides the display top-to-bottom
    /// (tabletop posture, explicit horizontal division region, or unfolded portrait hardware hinge).
    public var hasHorizontalCrease: Bool {
        if let divisionRegion, divisionRegion.isActive {
            return divisionRegion.isHorizontal
        }
        if posture == .tabletop {
            return true
        }
        return isUnfoldedPortrait
    }

    /// True when unfolded in portrait orientation on genuine foldable hardware
    /// (e.g. iPhone Duo inner 669×951 pt with horizontal hinge), where layouts should flow
    /// vertically instead of splitting left/right across a horizontal crease.
    public var isUnfoldedPortrait: Bool {
        posture == .unfolded
            && !isSimulatedPosture
            && containerSize.height > containerSize.width
            && isFoldableHardware
    }

    /// True on compact-height landscape phones (e.g. standard iPhones rotated to 667×375, 852×393, 932×430).
    public var isCompactLandscape: Bool {
        !isRegularHeight && containerSize.width > containerSize.height
    }

    /// True when the screen has enough horizontal canvas for side-by-side split panes
    /// (unfolded Duo landscape 951×669 pt, iPad portrait/landscape), or when the user explicitly
    /// simulates Unfolded preview on a narrower display. Never splits across a horizontal crease or portrait Duo inner screen.
    public var supportsSideBySide: Bool {
        guard posture == .unfolded else { return false }
        if isSimulatedPosture { return true }
        guard !hasHorizontalCrease && !isUnfoldedPortrait else { return false }
        return containerSize.width >= 620
    }

    /// True when Fanqie novel reader should render a two-page book spread across a vertical crease.
    /// Returns `false` whenever the display has a horizontal crease or is unfolded in portrait.
    public var supportsBookSpread: Bool {
        guard posture == .unfolded else { return false }
        if isSimulatedPosture { return true }
        guard !hasHorizontalCrease && !isUnfoldedPortrait else { return false }
        return containerSize.width >= 640
    }

    /// True when tabletop top-video / bottom-controls split should activate.
    public var isTabletop: Bool {
        posture == .tabletop
    }

    /// Adaptive grid column count tuned for standard iPhones (375–430 pt), iPhone Duo cover (466 pt),
    /// landscape phones (667–932 pt), and unfolded / iPad canvases, accounting for safe-area insets.
    public func gridColumns(forAspect aspect: String) -> Int {
        let w = contentSize.width > 0 ? contentSize.width : containerSize.width
        let isPortraitCard = (aspect == "2:3" || aspect == "3:4" || aspect == "9:16")
        let targetWidth: CGFloat = isPortraitCard ? 156 : 205
        let available = supportsSideBySide ? max(320, w - 92) : w
        let raw = Int((available - 24) / targetWidth)
        if isPortraitCard {
            return min(max(raw, 2), 6)
        }
        let minCols = (available >= 360 || supportsSideBySide) ? 2 : 1
        return min(max(raw, minCols), 4)
    }

    /// Computes canonical `DuoLayoutMetrics` from live hinge state, window size, size classes,
    /// reserved division rect, and safe-area insets.
    public static func resolve(
        hasHardwareHinge: Bool = false,
        hingeStatus: DuoHingeStatus,
        hingeAngleRadians: CGFloat?,
        containerSize: CGSize,
        isRegularWidth: Bool,
        isRegularHeight: Bool,
        verticalBarEdge: DuoVerticalBarEdge,
        divisionRegion: DuoCreaseRegion?,
        safeAreaInsets: EdgeInsets = EdgeInsets()
    ) -> DuoLayoutMetrics {
        let angleDegrees: CGFloat? = hingeAngleRadians.map { $0 * 180.0 / .pi }
        let isLandscape = containerSize.width > containerSize.height
        let wideCanvas = isRegularWidth || containerSize.width >= 620
        let shortEdge = min(containerSize.width, containerSize.height)
        // Standard iPhones in landscape have short edge <= 440 pt (e.g. 852×393, 932×430),
        // while iPhone Duo unfolded inner (669×951 / 951×669) and iPad full-screen have short edge >= 550 pt.
        let unfoldedFallbackCanvas = shortEdge >= 550 && wideCanvas
        let activeDivision = (divisionRegion?.isActive == true) ? divisionRegion : nil

        let posture: DuoPosture
        switch hingeStatus {
        case .closed:
            posture = .folded
        case .partiallyOpen:
            // Tabletop / flex posture activates when partially open in tabletop range (~45°–155°)
            // and the active crease divides top/bottom (or container is portrait 669×951 where the
            // iPhone Duo physical hinge runs horizontally).
            let inFlexAngle = angleDegrees.map { $0 >= 45 && $0 <= 155 } ?? true
            let horizontalCrease = activeDivision?.isHorizontal ?? !isLandscape
            if inFlexAngle && horizontalCrease && containerSize.height >= 420 {
                posture = .tabletop
            } else if wideCanvas {
                posture = .unfolded
            } else {
                posture = .folded
            }
        case .fullyOpen:
            posture = wideCanvas ? .unfolded : .folded
        case .unknown:
            // Fallback for non-Duo iPhones, iPads, and iOS 17–27.0: keep compact-height landscape
            // phones (shortEdge < 550 pt) in `.folded` posture.
            posture = unfoldedFallbackCanvas ? .unfolded : .folded
        }

        return DuoLayoutMetrics(
            posture: posture,
            hasHardwareHinge: hasHardwareHinge || hingeStatus != .unknown || hingeAngleRadians != nil,
            hingeStatus: hingeStatus,
            hingeAngleRadians: hingeAngleRadians,
            containerSize: containerSize,
            isRegularWidth: isRegularWidth,
            isRegularHeight: isRegularHeight,
            verticalBarEdge: verticalBarEdge,
            divisionRegion: activeDivision,
            isSimulatedPosture: false,
            safeAreaInsets: safeAreaInsets
        )
    }
}

// MARK: - Stage Chrome & Orientation Preferences

/// Desired interface orientation for the active stage.
public enum DuoOrientationPreference: String, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case automatic
    case portrait
    case landscape

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .automatic: return "自动"
        case .portrait: return "默认竖屏"
        case .landscape: return "默认横屏"
        }
    }

    /// Resolves the base orientation for the active posture: hardware foldables stay `.automatic`
    /// while unfolded or tabletop so hinge layouts never lock against the physical crease.
    public func effectiveBaseOrientation(for metrics: DuoLayoutMetrics) -> DuoOrientationPreference {
        if metrics.isFoldableHardware && metrics.posture != .folded {
            return .automatic
        }
        return self
    }
}

/// Desired status-bar foreground style for the active stage.
public enum DuoStatusBarStyle: String, Equatable, Hashable, Sendable {
    /// Light status-bar icons/text for dark surfaces (default).
    case lightContent
    /// Dark status-bar icons/text for light surfaces (e.g. daytime reader paper).
    case darkContent
}

/// System chrome & orientation preferences declared by an active stage (e.g. `LongPlayerStage`,
/// `ShortFeedStage`, `ReaderView`) and consumed by `DuoHingeHostViewController`.
public struct DuoChromePreferences: Equatable, Sendable {
    public var prefersStatusBarHidden: Bool
    public var prefersHomeIndicatorAutoHidden: Bool
    public var deferSystemGestures: Bool
    public var orientation: DuoOrientationPreference
    public var disableVerticalBar: Bool
    public var statusBarStyle: DuoStatusBarStyle

    public static let `default` = DuoChromePreferences()

    public init(
        prefersStatusBarHidden: Bool = false,
        prefersHomeIndicatorAutoHidden: Bool = false,
        deferSystemGestures: Bool = false,
        orientation: DuoOrientationPreference = .automatic,
        disableVerticalBar: Bool = true,
        statusBarStyle: DuoStatusBarStyle = .lightContent
    ) {
        self.prefersStatusBarHidden = prefersStatusBarHidden
        self.prefersHomeIndicatorAutoHidden = prefersHomeIndicatorAutoHidden
        self.deferSystemGestures = deferSystemGestures
        self.orientation = orientation
        self.disableVerticalBar = disableVerticalBar
        self.statusBarStyle = statusBarStyle
    }
}

/// Shared `PreferenceKey` allowing any SwiftUI stage to propagate `DuoChromePreferences`
/// (`prefersStatusBarHidden`, `prefersHomeIndicatorAutoHidden`, `deferSystemGestures`,
/// `orientation`, `disableVerticalBar`, and `statusBarStyle`) to `DuoHingeHost`.
public struct DuoChromePreferencesKey: PreferenceKey {
    public static let defaultValue: DuoChromePreferences = .default

    public static func reduce(value: inout DuoChromePreferences, nextValue: () -> DuoChromePreferences) {
        let next = nextValue()
        if next != defaultValue {
            value = next
        }
    }
}

public extension View {
    /// Declares system chrome and orientation preferences for the active stage.
    func duoChromePreferences(_ preferences: DuoChromePreferences) -> some View {
        preference(key: DuoChromePreferencesKey.self, value: preferences)
    }
}

/// Shared observable posture store owned by the app root and fed by `DuoHingeObserver`.
@MainActor
public final class DuoPostureStore: ObservableObject {
    @Published public private(set) var metrics: DuoLayoutMetrics
    @Published public private(set) var hasLiveMetrics: Bool = false
    /// Optional developer/simulator override so Folded / Unfolded / Tabletop can also be previewed interactively.
    @Published public var simulatedPostureOverride: DuoPosture?

    public init(initial: DuoLayoutMetrics = DuoLayoutMetrics()) {
        self.metrics = initial
    }

    public var effectiveMetrics: DuoLayoutMetrics {
        guard let override = simulatedPostureOverride else { return metrics }
        var copy = metrics
        copy.posture = override
        copy.isSimulatedPosture = true
        if override == .tabletop {
            if copy.divisionRegion?.isActive != true || copy.divisionRegion?.isHorizontal != true {
                copy.divisionRegion = DuoCreaseRegion(
                    frame: CGRect(x: 0, y: copy.containerSize.height * 0.5 - 6, width: copy.containerSize.width, height: 12),
                    isHorizontal: true,
                    isActive: true
                )
            }
        } else if override == .unfolded {
            if copy.divisionRegion?.isHorizontal == true {
                copy.divisionRegion = nil
            }
        } else if override == .folded {
            copy.divisionRegion = nil
        }
        return copy
    }

    public func update(_ newMetrics: DuoLayoutMetrics) {
        if !hasLiveMetrics {
            hasLiveMetrics = true
        }
        if metrics != newMetrics {
            metrics = newMetrics
        }
    }
}
