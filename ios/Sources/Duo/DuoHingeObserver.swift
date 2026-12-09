import SwiftUI
import UIKit

// MARK: - Root Coordinate Space Bridge

enum DuoCoordinateSpace {
    static let rootName = "DuoFlow.DuoHingeHost.Root"
}

private struct DuoHasRootCoordinateSpaceKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

extension EnvironmentValues {
    var duoHasRootCoordinateSpace: Bool {
        get { self[DuoHasRootCoordinateSpaceKey.self] }
        set { self[DuoHasRootCoordinateSpaceKey.self] = newValue }
    }
}

@MainActor
private final class DuoRootSafeAreaState: ObservableObject {
    @Published var insets: EdgeInsets = EdgeInsets()
}

private struct DuoHingeRootContainer<Content: View>: View {
    let content: Content
    @ObservedObject var safeAreaState: DuoRootSafeAreaState
    let onChromePreferencesChange: (DuoChromePreferences) -> Void

    var body: some View {
        ZStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .safeAreaPadding(safeAreaState.insets)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .coordinateSpace(name: DuoCoordinateSpace.rootName)
        .ignoresSafeArea(.container)
        .environment(\.duoHasRootCoordinateSpace, true)
        .onPreferenceChange(DuoChromePreferencesKey.self) { preferences in
            onChromePreferencesChange(preferences)
        }
    }
}

// MARK: - SwiftUI Root Host

/// Root host container that observes iPhone Duo hardware hinge state, vertical bar edge,
/// and reserved division (crease) regions on iOS 27.1+, while gracefully falling back to
/// container geometry and size classes on iOS 17.0–27.0 and non-Duo devices.
///
/// The wrapped `UIHostingController` is reused across all updates so SwiftUI state and
/// embedded media surfaces (`AVPlayer`) stay alive across fold/unfold/tabletop transitions.
public struct DuoHingeHost<Content: View>: View {
    private let postureStore: DuoPostureStore
    private let content: Content
    @State private var chromePreferences: DuoChromePreferences = .default

    public init(
        postureStore: DuoPostureStore,
        @ViewBuilder content: () -> Content
    ) {
        self.postureStore = postureStore
        self.content = content()
    }

    public var body: some View {
        DuoHingeHostRepresentable(
            postureStore: postureStore,
            content: content,
            onChromePreferencesChange: { newPreferences in
                if chromePreferences != newPreferences {
                    chromePreferences = newPreferences
                }
            }
        )
        .statusBarHidden(chromePreferences.prefersStatusBarHidden)
        .persistentSystemOverlays(chromePreferences.prefersHomeIndicatorAutoHidden ? .hidden : .automatic)
        .defersSystemGestures(on: chromePreferences.deferSystemGestures ? .all : [])
    }
}

private struct DuoHingeHostRepresentable<Content: View>: UIViewControllerRepresentable {
    let postureStore: DuoPostureStore
    let content: Content
    let onChromePreferencesChange: (DuoChromePreferences) -> Void

    final class Coordinator {
        var hasPendingInitialSync = false
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIViewController(context: Context) -> DuoHingeHostViewController<Content> {
        context.coordinator.hasPendingInitialSync = true
        let controller = DuoHingeHostViewController(postureStore: postureStore, rootView: content)
        controller.onChromePreferencesChange = onChromePreferencesChange
        return controller
    }

    func updateUIViewController(
        _ uiViewController: DuoHingeHostViewController<Content>,
        context: Context
    ) {
        uiViewController.onChromePreferencesChange = onChromePreferencesChange
        if context.coordinator.hasPendingInitialSync {
            context.coordinator.hasPendingInitialSync = false
            uiViewController.updatePostureStore(postureStore)
            return
        }
        uiViewController.update(postureStore: postureStore, rootView: content)
    }

    static func dismantleUIViewController(
        _ uiViewController: DuoHingeHostViewController<Content>,
        coordinator: Coordinator
    ) {
        uiViewController.tearDown()
    }
}

// MARK: - UIKit Container View Controller

/// Container controller that hosts the SwiftUI root without recreating `UIHostingController`
/// while observing `UIHingeInteraction`, `UITraitCollection.verticalBarEdge`, and
/// `UIView.reservedRegions(kind: .division)` on iOS 27.1+, and enforcing stage-declared
/// `DuoChromePreferences` (status bar, home indicator, system gestures, vertical bar, orientation).
public final class DuoHingeHostViewController<Content: View>: UIViewController {
    private var postureStore: DuoPostureStore
    private let safeAreaState = DuoRootSafeAreaState()
    private var hostingController: UIHostingController<DuoHingeRootContainer<Content>>!

    private var chromePreferences: DuoChromePreferences = .default
    private var lastAppliedOrientation: DuoOrientationPreference = .automatic
    var onChromePreferencesChange: ((DuoChromePreferences) -> Void)?

    private var latestHingeStatus: DuoHingeStatus = .unknown
    private var latestHingeAngleRadians: CGFloat?
    private var hingeInteraction: (any UIInteraction)?
    private var traitChangeRegistration: (any UITraitChangeRegistration)?

    private var pendingMetrics: DuoLayoutMetrics?
    private var isPublishScheduled = false
    private var isUpdatingFromSwiftUI = false
    private var isTornDown = false

    /// Active chrome preferences last reported by the hosted SwiftUI hierarchy.
    public var currentChromePreferences: DuoChromePreferences {
        chromePreferences
    }

    public init(postureStore: DuoPostureStore, rootView: Content) {
        self.postureStore = postureStore
        super.init(nibName: nil, bundle: nil)
        self.hostingController = UIHostingController(
            rootView: makeRootContainer(content: rootView)
        )
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        guard !isTornDown else { return }

        view.backgroundColor = .clear

        // Keep container safe areas managed via `safeAreaState` inside the full-bounds
        // `DuoCoordinateSpace.rootName` container so root `(0, 0)` matches `view.bounds` `(0, 0)`,
        // while preserving native `.keyboard` safe area avoidance.
        hostingController.safeAreaRegions = [.keyboard]

        addChild(hostingController)
        hostingController.view.translatesAutoresizingMaskIntoConstraints = false
        hostingController.view.backgroundColor = .clear
        view.addSubview(hostingController.view)
        NSLayoutConstraint.activate([
            hostingController.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hostingController.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            hostingController.view.topAnchor.constraint(equalTo: view.topAnchor),
            hostingController.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        hostingController.didMove(toParent: self)

        syncRootSafeAreaInsets()
        registerTraitObservers()
        attachHingeInteractionIfAvailable()
        applySystemChromeAppearance()
        recomputeMetrics()
    }

    public override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        guard !isTornDown, parent != nil, isViewLoaded else { return }
        applySystemChromeAppearance()
    }

    public override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        syncRootSafeAreaInsets()
        applySystemChromeAppearance()
        if chromePreferences.orientation != lastAppliedOrientation {
            applyOrientationPreferenceIfNeeded()
        }
        recomputeMetrics()
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        syncRootSafeAreaInsets()
        recomputeMetrics()
    }

    public override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        syncRootSafeAreaInsets()
        recomputeMetrics()
    }

    public override func viewWillTransition(
        to size: CGSize,
        with coordinator: any UIViewControllerTransitionCoordinator
    ) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: { [weak self] _ in
            self?.syncRootSafeAreaInsets()
            self?.recomputeMetrics()
        }, completion: { [weak self] _ in
            self?.syncRootSafeAreaInsets()
            self?.recomputeMetrics()
        })
    }

    // MARK: - System Chrome & iOS 27.1 Vertical Bar Overrides

    public override var childForStatusBarStyle: UIViewController? { hostingController }
    public override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation { .fade }

    public override var childForStatusBarHidden: UIViewController? { nil }
    public override var prefersStatusBarHidden: Bool { chromePreferences.prefersStatusBarHidden }

    public override var childForHomeIndicatorAutoHidden: UIViewController? { nil }
    public override var prefersHomeIndicatorAutoHidden: Bool { chromePreferences.prefersHomeIndicatorAutoHidden }

    public override var childForScreenEdgesDeferringSystemGestures: UIViewController? { nil }
    public override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge {
        chromePreferences.deferSystemGestures ? .all : []
    }

    @available(iOS 27.1, *)
    public override var childForPreferredVerticalBarBehavior: UIViewController? { nil }

    @available(iOS 27.1, *)
    public override var preferredVerticalBarBehavior: UIVerticalBarBehavior {
        chromePreferences.disableVerticalBar ? .disabled : .automatic
    }

    /// Applies updated chrome and orientation preferences propagated from SwiftUI stages.
    public func updateChromePreferences(_ newPreferences: DuoChromePreferences) {
        guard !isTornDown else { return }
        let previous = chromePreferences
        guard previous != newPreferences else { return }
        chromePreferences = newPreferences

        if onChromePreferencesChange != nil {
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isTornDown else { return }
                self.onChromePreferencesChange?(self.chromePreferences)
            }
        }

        guard isViewLoaded else { return }

        if previous.prefersStatusBarHidden != newPreferences.prefersStatusBarHidden {
            setNeedsStatusBarAppearanceUpdate()
        }
        if previous.prefersHomeIndicatorAutoHidden != newPreferences.prefersHomeIndicatorAutoHidden {
            setNeedsUpdateOfHomeIndicatorAutoHidden()
        }
        if previous.deferSystemGestures != newPreferences.deferSystemGestures {
            setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
        }
        if previous.disableVerticalBar != newPreferences.disableVerticalBar {
            if #available(iOS 27.1, *) {
                setNeedsUpdateOfVerticalBarConfiguration()
            }
        }
        if previous.orientation != newPreferences.orientation {
            applyOrientationPreferenceIfNeeded()
        }
    }

    /// Updates hosted SwiftUI root in place without rebuilding the child `UIHostingController`.
    public func update(postureStore: DuoPostureStore, rootView: Content) {
        guard !isTornDown else { return }
        isUpdatingFromSwiftUI = true
        defer { isUpdatingFromSwiftUI = false }
        updatePostureStore(postureStore)
        hostingController.rootView = makeRootContainer(content: rootView)
    }

    func updatePostureStore(_ postureStore: DuoPostureStore) {
        guard !isTornDown else { return }
        guard self.postureStore !== postureStore else { return }
        self.postureStore = postureStore
        pendingMetrics = nil
        if isViewLoaded {
            recomputeMetrics()
        }
    }

    func tearDown() {
        guard !isTornDown else { return }
        isTornDown = true
        pendingMetrics = nil
        isPublishScheduled = false
        onChromePreferencesChange = nil

        if let registration = traitChangeRegistration {
            unregisterForTraitChanges(registration)
            traitChangeRegistration = nil
        }

        if let interaction = hingeInteraction {
            if isViewLoaded {
                view.removeInteraction(interaction)
            }
            hingeInteraction = nil
        }

        if hostingController.parent === self {
            hostingController.willMove(toParent: nil)
            if hostingController.isViewLoaded {
                hostingController.view.removeFromSuperview()
            }
            hostingController.removeFromParent()
        }
    }

    // MARK: - Root Container & Chrome Helpers

    private func makeRootContainer(content: Content) -> DuoHingeRootContainer<Content> {
        DuoHingeRootContainer(
            content: content,
            safeAreaState: safeAreaState,
            onChromePreferencesChange: { [weak self] preferences in
                self?.updateChromePreferences(preferences)
            }
        )
    }

    private func applySystemChromeAppearance() {
        guard !isTornDown, isViewLoaded else { return }
        setNeedsStatusBarAppearanceUpdate()
        setNeedsUpdateOfHomeIndicatorAutoHidden()
        setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
        if #available(iOS 27.1, *) {
            setNeedsUpdateOfVerticalBarConfiguration()
        }
    }

    private func applyOrientationPreferenceIfNeeded() {
        guard !isTornDown, isViewLoaded else { return }
        guard let windowScene = view.window?.windowScene else { return }

        let desired = chromePreferences.orientation
        lastAppliedOrientation = desired

        let mask: UIInterfaceOrientationMask
        switch desired {
        case .automatic:
            mask = .allButUpsideDown
        case .portrait:
            mask = .portrait
        case .landscape:
            mask = .landscape
        }

        let geometryPreferences = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: mask)
        windowScene.requestGeometryUpdate(geometryPreferences) { _ in
            // Gracefully ignore orientation update rejections on devices/postures
            // (such as unfolded Duo or Split View) that disallow programmatic rotation.
        }
        setNeedsUpdateOfSupportedInterfaceOrientations()
    }

    // MARK: - Observation Setup

    private func registerTraitObservers() {
        guard traitChangeRegistration == nil else { return }
        var traits: [UITrait] = [
            UITraitHorizontalSizeClass.self,
            UITraitVerticalSizeClass.self,
            UITraitLayoutDirection.self,
        ]
        if #available(iOS 27.1, *) {
            traits.append(contentsOf: UITraitCollection.systemTraitsAffectingVerticalBarEdge)
        }
        traitChangeRegistration = registerForTraitChanges(traits) { (controller: Self, _) in
            controller.syncRootSafeAreaInsets()
            controller.recomputeMetrics()
        }
    }

    private func attachHingeInteractionIfAvailable() {
        guard hingeInteraction == nil else { return }
        if #available(iOS 27.1, *) {
            let interaction = UIHingeInteraction { [weak self] _, update in
                guard let self, !self.isTornDown else { return }
                if let hinge = update.hinge {
                    self.latestHingeStatus = Self.mapHingeStatus(hinge.status)
                    self.latestHingeAngleRadians = (hinge.angle.isFinite && hinge.angle >= 0)
                        ? hinge.angle
                        : nil
                } else {
                    self.latestHingeStatus = .unknown
                    self.latestHingeAngleRadians = nil
                }
                self.recomputeMetrics()
            }
            view.addInteraction(interaction)
            hingeInteraction = interaction
        }
    }

    // MARK: - Safe Area & Metrics Resolution

    private func currentSafeAreaInsets() -> EdgeInsets {
        let raw = view.safeAreaInsets
        let isRTL = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        return EdgeInsets(
            top: max(0, raw.top),
            leading: max(0, isRTL ? raw.right : raw.left),
            bottom: max(0, raw.bottom),
            trailing: max(0, isRTL ? raw.left : raw.right)
        )
    }

    private func syncRootSafeAreaInsets() {
        guard !isTornDown, isViewLoaded else { return }
        let insets = currentSafeAreaInsets()
        guard safeAreaState.insets != insets else { return }
        if isUpdatingFromSwiftUI {
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isTornDown, self.isViewLoaded else { return }
                let latest = self.currentSafeAreaInsets()
                if self.safeAreaState.insets != latest {
                    self.safeAreaState.insets = latest
                }
            }
        } else {
            safeAreaState.insets = insets
        }
    }

    private func recomputeMetrics() {
        guard !isTornDown, isViewLoaded else { return }

        let candidateSize = view.bounds.size
        let containerSize: CGSize
        if candidateSize.width > 0 && candidateSize.height > 0 {
            containerSize = candidateSize
        } else if let windowSize = view.window?.bounds.size,
                  windowSize.width > 0 && windowSize.height > 0 {
            containerSize = windowSize
        } else {
            return
        }

        let safeAreaInsets = currentSafeAreaInsets()
        let resolved = DuoLayoutMetrics.resolve(
            hingeStatus: latestHingeStatus,
            hingeAngleRadians: latestHingeAngleRadians,
            containerSize: containerSize,
            isRegularWidth: traitCollection.horizontalSizeClass == .regular,
            isRegularHeight: traitCollection.verticalSizeClass == .regular,
            verticalBarEdge: currentVerticalBarEdge(),
            divisionRegion: currentDivisionRegion(containerSize: containerSize),
            safeAreaInsets: safeAreaInsets
        )

        let baseline = pendingMetrics ?? postureStore.metrics
        guard resolved != baseline else { return }

        if resolved == postureStore.metrics {
            pendingMetrics = nil
            return
        }

        pendingMetrics = resolved
        guard !isPublishScheduled else { return }
        isPublishScheduled = true

        // Coalesce onto the next main runloop turn so layout-driven updates never publish
        // synchronously inside an active SwiftUI view update pass.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isTornDown else { return }
            self.isPublishScheduled = false
            guard let latest = self.pendingMetrics else { return }
            self.pendingMetrics = nil
            self.postureStore.update(latest)
        }
    }

    private func currentVerticalBarEdge() -> DuoVerticalBarEdge {
        if #available(iOS 27.1, *) {
            return Self.mapVerticalBarEdge(traitCollection.verticalBarEdge)
        }
        return .unspecified
    }

    private func currentDivisionRegion(containerSize: CGSize) -> DuoCreaseRegion? {
        guard #available(iOS 27.1, *) else { return nil }
        // `UIView.ReservedRegion.frame` is in `view.bounds` coordinates and already includes
        // interactive `margins`; downstream split dividers avoid painting opaque bars across it.
        let activeRegions = view.reservedRegions(kind: .division).filter { region in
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
            let dx = abs(frame.midX - containerSize.width * 0.5)
            let dy = abs(frame.midY - containerSize.height * 0.5)
            isHorizontal = dy < dx
        }

        return DuoCreaseRegion(
            frame: frame,
            isHorizontal: isHorizontal,
            isActive: true
        )
    }

    @available(iOS 27.1, *)
    private static func mapHingeStatus(_ status: UIHinge.Status) -> DuoHingeStatus {
        switch status {
        case .unknown:
            return .unknown
        case .closed:
            return .closed
        case .partiallyOpen:
            return .partiallyOpen
        case .fullyOpen:
            return .fullyOpen
        @unknown default:
            return .unknown
        }
    }

    @available(iOS 27.1, *)
    private static func mapVerticalBarEdge(_ edge: UIVerticalBarEdge) -> DuoVerticalBarEdge {
        switch edge {
        case .unspecified:
            return .unspecified
        case .leading:
            return .leading
        case .trailing:
            return .trailing
        @unknown default:
            return .unspecified
        }
    }
}
