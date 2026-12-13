import SwiftUI
import UIKit

// MARK: - Root Window Host Environment Flag

private struct DuoHasRootCoordinateSpaceKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

extension EnvironmentValues {
    /// Indicates whether the view hierarchy is hosted inside `DuoHingeHost`, guaranteeing
    /// that `.global` window coordinates align with `DuoHingeHostViewController`'s root-window crease frames.
    var duoHasRootCoordinateSpace: Bool {
        get { self[DuoHasRootCoordinateSpaceKey.self] }
        set { self[DuoHasRootCoordinateSpaceKey.self] = newValue }
    }
}

@MainActor
private final class DuoChromeState: ObservableObject {
    @Published var preferences: DuoChromePreferences = .default
}

/// Non-publishing box so `DuoHingeHost.body` does not subscribe to `DuoChromeState.objectWillChange`,
/// ensuring player HUD chrome toggles never re-run `updateUIViewController` or reassign `hostingController.rootView`.
@MainActor
private final class DuoChromeStateOwner: ObservableObject {
    let state = DuoChromeState()
}

// MARK: - App-Wide Orientation Lock Bridge

/// App-wide supported orientation state synchronized from `DuoHingeHostViewController`
/// so `UIApplicationDelegate` / `UIWindowSceneDelegate` enforce stage `.portrait` / `.landscape`
/// orientation locks against physical device rotation.
@MainActor
public enum DuoOrientationLock {
    public private(set) static var supportedInterfaceOrientations: UIInterfaceOrientationMask = .allButUpsideDown

    public static func setPreference(_ preference: DuoOrientationPreference) {
        supportedInterfaceOrientations = mask(for: preference)
    }

    nonisolated public static func mask(for preference: DuoOrientationPreference) -> UIInterfaceOrientationMask {
        switch preference {
        case .automatic:
            return .allButUpsideDown
        case .portrait:
            return .portrait
        case .landscape:
            return .landscape
        }
    }

    /// Computes the geometry-update mask when moving from `previous` to `desired`.
    /// Unlocking `.landscape` -> `.automatic` on non-unfolded hardware while the window is still
    /// landscape and the device is not physically sideways requests a one-shot `.portrait` snap
    /// while `supportedInterfaceOrientations` remains `.allButUpsideDown` for normal autorotation.
    /// Never forces landscape on `.portrait` -> `.automatic` so Control Center Portrait Lock is respected.
    nonisolated public static func geometryUpdateMask(
        from previous: DuoOrientationPreference?,
        to desired: DuoOrientationPreference,
        currentInterfaceOrientation: UIInterfaceOrientation,
        deviceOrientation: UIDeviceOrientation,
        isUnfoldedFoldable: Bool
    ) -> UIInterfaceOrientationMask {
        if desired == .automatic,
           !isUnfoldedFoldable,
           previous == .landscape,
           currentInterfaceOrientation.isLandscape,
           !deviceOrientation.isLandscape {
            return .portrait
        }
        return mask(for: desired)
    }
}

public extension DuoLayoutMetrics {
    /// Quantizes raw hardware hinge radians to whole degrees so sub-degree sensor jitter
    /// does not invalidate every `@ObservedObject var postureStore` screen across the app.
    static func quantizedHingeAngleRadians(_ rawAngle: CGFloat?) -> CGFloat? {
        guard let rawAngle, rawAngle.isFinite, rawAngle >= 0 else {
            return nil
        }
        return (rawAngle * 180.0 / .pi).rounded() * .pi / 180.0
    }
}

private struct DuoChromePreferencesModifier: ViewModifier {
    @ObservedObject var chromeState: DuoChromeState

    @ViewBuilder
    func body(content: Content) -> some View {
        let prefs = chromeState.preferences
        let base = content
            .background(
                Color.clear
                    .preferredColorScheme(prefs.statusBarStyle == .darkContent ? .light : .dark)
            )
            .statusBarHidden(prefs.prefersStatusBarHidden)
            .persistentSystemOverlays(prefs.prefersHomeIndicatorAutoHidden ? .hidden : .automatic)
            .defersSystemGestures(on: prefs.deferSystemGestures ? .all : [])
        if #available(iOS 27.1, *) {
            base.toolbarVerticalBehavior(prefs.disableVerticalBar ? .disabled : .automatic)
        } else {
            base
        }
    }
}

private struct DuoHingeRootContainer<Content: View>: View {
    let content: Content
    let onChromePreferencesChange: (DuoChromePreferences) -> Void

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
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
    @StateObject private var chromeOwner = DuoChromeStateOwner()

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
            chromeState: chromeOwner.state
        )
        .modifier(DuoChromePreferencesModifier(chromeState: chromeOwner.state))
    }
}

private struct DuoHingeHostRepresentable<Content: View>: UIViewControllerRepresentable {
    let postureStore: DuoPostureStore
    let content: Content
    let chromeState: DuoChromeState

    final class Coordinator {
        var hasPendingInitialSync = false
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIViewController(context: Context) -> DuoHingeHostViewController<Content> {
        context.coordinator.hasPendingInitialSync = true
        let controller = DuoHingeHostViewController(postureStore: postureStore, rootView: content)
        controller.onChromePreferencesChange = { [weak chromeState] newPreferences in
            guard let chromeState, chromeState.preferences != newPreferences else { return }
            chromeState.preferences = newPreferences
        }
        return controller
    }

    func updateUIViewController(
        _ uiViewController: DuoHingeHostViewController<Content>,
        context: Context
    ) {
        uiViewController.onChromePreferencesChange = { [weak chromeState] newPreferences in
            guard let chromeState, chromeState.preferences != newPreferences else { return }
            chromeState.preferences = newPreferences
        }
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
    private var hostingController: UIHostingController<DuoHingeRootContainer<Content>>!

    private var chromePreferences: DuoChromePreferences = .default
    private var lastAppliedOrientation: DuoOrientationPreference = .automatic
    var onChromePreferencesChange: ((DuoChromePreferences) -> Void)?

    private var hasHardwareHinge: Bool = false
    private var latestHingeStatus: DuoHingeStatus = .unknown
    private var latestHingeAngleRadians: CGFloat?
    private var hingeInteraction: (any UIInteraction)?
    private var traitChangeRegistration: (any UITraitChangeRegistration)?

    private var pendingMetrics: DuoLayoutMetrics?
    private var isPublishScheduled = false
    private var isTornDown = false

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

        // Let UIKit manage both container and keyboard safe areas natively so keyboard
        // presentation avoids double bottom safe-area gaps and launch/rotation never jumps.
        hostingController.safeAreaRegions = .all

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
        applySystemChromeAppearance()
        if chromePreferences.orientation != lastAppliedOrientation {
            applyOrientationPreferenceIfNeeded()
        }
        recomputeMetrics()
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        recomputeMetrics()
    }

    public override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        recomputeMetrics()
    }

    public override func viewWillTransition(
        to size: CGSize,
        with coordinator: any UIViewControllerTransitionCoordinator
    ) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: { [weak self] _ in
            self?.recomputeMetrics()
        }, completion: { [weak self] _ in
            self?.recomputeMetrics()
        })
    }

    // MARK: - System Chrome & iOS 27.1 Vertical Bar Overrides

    public override var childForStatusBarStyle: UIViewController? { nil }
    public override var preferredStatusBarStyle: UIStatusBarStyle {
        chromePreferences.statusBarStyle == .darkContent ? .darkContent : .lightContent
    }
    public override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation { .fade }

    public override var childForStatusBarHidden: UIViewController? { nil }
    public override var prefersStatusBarHidden: Bool { chromePreferences.prefersStatusBarHidden }

    public override var childForHomeIndicatorAutoHidden: UIViewController? { nil }
    public override var prefersHomeIndicatorAutoHidden: Bool { chromePreferences.prefersHomeIndicatorAutoHidden }

    public override var childForScreenEdgesDeferringSystemGestures: UIViewController? { nil }
    public override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge {
        chromePreferences.deferSystemGestures ? .all : []
    }

    public override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        DuoOrientationLock.mask(for: chromePreferences.orientation)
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

        if previous.orientation != newPreferences.orientation {
            DuoOrientationLock.setPreference(newPreferences.orientation)
        }

        if onChromePreferencesChange != nil {
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isTornDown else { return }
                self.onChromePreferencesChange?(self.chromePreferences)
            }
        }

        guard isViewLoaded else { return }

        if previous.prefersStatusBarHidden != newPreferences.prefersStatusBarHidden
            || previous.statusBarStyle != newPreferences.statusBarStyle {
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
        DuoOrientationLock.setPreference(.automatic)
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
        let desired = chromePreferences.orientation
        DuoOrientationLock.setPreference(desired)
        guard let windowScene = view.window?.windowScene else { return }

        let previous = lastAppliedOrientation
        lastAppliedOrientation = desired

        let isUnfoldedFoldable = postureStore.metrics.isFoldableHardware && postureStore.metrics.posture != .folded
        let mask = DuoOrientationLock.geometryUpdateMask(
            from: previous,
            to: desired,
            currentInterfaceOrientation: windowScene.interfaceOrientation,
            deviceOrientation: UIDevice.current.orientation,
            isUnfoldedFoldable: isUnfoldedFoldable
        )
        setNeedsUpdateOfSupportedInterfaceOrientations()
        let rootVC = view.window?.rootViewController
        if let rootVC, rootVC !== self {
            rootVC.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
        var presented = rootVC?.presentedViewController ?? presentedViewController
        while let current = presented {
            if current !== self && current !== rootVC {
                current.setNeedsUpdateOfSupportedInterfaceOrientations()
            }
            presented = current.presentedViewController
        }
        let geometryPreferences = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: mask)
        windowScene.requestGeometryUpdate(geometryPreferences) { _ in
            // Gracefully ignore orientation update rejections on devices/postures
            // (such as unfolded Duo or Split View) that disallow programmatic rotation.
        }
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
            controller.recomputeMetrics()
        }
    }

    private func attachHingeInteractionIfAvailable() {
        guard hingeInteraction == nil else { return }
        if #available(iOS 27.1, *) {
            let interaction = UIHingeInteraction { [weak self] _, update in
                guard let self, !self.isTornDown else { return }
                self.hasHardwareHinge = (update.hinge != nil)
                if let hinge = update.hinge {
                    self.latestHingeStatus = Self.mapHingeStatus(hinge.status)
                    self.latestHingeAngleRadians = DuoLayoutMetrics.quantizedHingeAngleRadians(hinge.angle)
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
            hasHardwareHinge: hasHardwareHinge,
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
        guard !postureStore.hasLiveMetrics || resolved != baseline else { return }

        if postureStore.hasLiveMetrics && resolved == postureStore.metrics {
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
        // interactive `margins`; convert into window (`.global`) coordinates so downstream
        // `GeometryProxy.frame(in: .global).origin` subtractions align pixel-for-pixel.
        let rawRegions = view.reservedRegions(kind: .division).map { region -> (frame: CGRect, isActive: Bool) in
            let globalFrame = view.window != nil ? view.convert(region.frame, to: nil) : region.frame
            return (frame: globalFrame, isActive: region.isActive)
        }
        return DuoCreaseRegion.resolvePrimary(from: rawRegions, in: view.window?.bounds.size ?? containerSize)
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
