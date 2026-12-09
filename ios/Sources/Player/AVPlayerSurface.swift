import AVFoundation
import AVKit
import SwiftUI
import UIKit

/// UIKit container view backed directly by an `AVPlayerLayer`.
public final class PlayerContainerView: UIView {
    public override class var layerClass: AnyClass {
        AVPlayerLayer.self
    }

    public var playerLayer: AVPlayerLayer {
        // Safe force-cast guaranteed by `layerClass`.
        layer as! AVPlayerLayer
    }

    public override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }
}

/// SwiftUI video surface bound to a persistent `AVPlayer` owned by `PlaybackController`
/// so fold/unfold/tabletop posture transitions never interrupt or reset playback.
public struct AVPlayerSurface: UIViewRepresentable {
    public let player: AVPlayer
    public var videoGravity: AVLayerVideoGravity
    public var allowsPictureInPicture: Bool
    public var onAttachPiP: ((AVPictureInPictureController?) -> Void)?
    public var onDetachPiP: ((AVPictureInPictureController) -> Void)?
    public var onReadyForDisplayChanged: ((Bool) -> Void)?

    public init(
        player: AVPlayer,
        videoGravity: AVLayerVideoGravity = .resizeAspect,
        allowsPictureInPicture: Bool = true,
        onAttachPiP: ((AVPictureInPictureController?) -> Void)? = nil,
        onDetachPiP: ((AVPictureInPictureController) -> Void)? = nil,
        onReadyForDisplayChanged: ((Bool) -> Void)? = nil
    ) {
        self.player = player
        self.videoGravity = videoGravity
        self.allowsPictureInPicture = allowsPictureInPicture
        self.onAttachPiP = onAttachPiP
        self.onDetachPiP = onDetachPiP
        self.onReadyForDisplayChanged = onReadyForDisplayChanged
    }

    public final class Coordinator {
        var pipController: AVPictureInPictureController?
        var onAttachPiP: ((AVPictureInPictureController?) -> Void)?
        var onDetachPiP: ((AVPictureInPictureController) -> Void)?
        var onReadyForDisplayChanged: ((Bool) -> Void)?
        private var readyForDisplayObservation: NSKeyValueObservation?
        private weak var observedLayer: AVPlayerLayer?
        private var lastReportedReady: Bool?

        deinit {
            readyForDisplayObservation?.invalidate()
        }

        func invalidateObservations() {
            readyForDisplayObservation?.invalidate()
            readyForDisplayObservation = nil
            observedLayer = nil
            lastReportedReady = nil
        }

        func observeReadyForDisplay(on playerLayer: AVPlayerLayer) {
            if observedLayer === playerLayer, readyForDisplayObservation != nil {
                let currentReady = playerLayer.isReadyForDisplay
                if lastReportedReady != currentReady {
                    lastReportedReady = currentReady
                    let callback = onReadyForDisplayChanged
                    DispatchQueue.main.async {
                        callback?(currentReady)
                    }
                }
                return
            }

            readyForDisplayObservation?.invalidate()
            observedLayer = playerLayer
            lastReportedReady = nil

            readyForDisplayObservation = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
                let ready = layer.isReadyForDisplay
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if self.lastReportedReady != ready {
                        self.lastReportedReady = ready
                        self.onReadyForDisplayChanged?(ready)
                    }
                }
            }
        }

        func syncPiP(for playerLayer: AVPlayerLayer, enabled: Bool) {
            let supported = enabled && AVPictureInPictureController.isPictureInPictureSupported()
            if supported {
                if pipController == nil, let controller = AVPictureInPictureController(playerLayer: playerLayer) {
                    controller.canStartPictureInPictureAutomaticallyFromInline = true
                    pipController = controller
                    let attach = onAttachPiP
                    DispatchQueue.main.async {
                        attach?(controller)
                    }
                }
            } else if let existing = pipController {
                pipController = nil
                let detach = onDetachPiP
                let attach = onAttachPiP
                DispatchQueue.main.async {
                    if let detach {
                        detach(existing)
                    } else {
                        attach?(nil)
                    }
                }
            }
        }
    }

    public func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator()
        coordinator.onAttachPiP = onAttachPiP
        coordinator.onDetachPiP = onDetachPiP
        coordinator.onReadyForDisplayChanged = onReadyForDisplayChanged
        return coordinator
    }

    public func makeUIView(context: Context) -> PlayerContainerView {
        let view = PlayerContainerView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = videoGravity
        context.coordinator.onAttachPiP = onAttachPiP
        context.coordinator.onDetachPiP = onDetachPiP
        context.coordinator.onReadyForDisplayChanged = onReadyForDisplayChanged
        context.coordinator.observeReadyForDisplay(on: view.playerLayer)
        context.coordinator.syncPiP(for: view.playerLayer, enabled: allowsPictureInPicture)
        return view
    }

    public func updateUIView(_ uiView: PlayerContainerView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
        if uiView.playerLayer.videoGravity != videoGravity {
            uiView.playerLayer.videoGravity = videoGravity
        }
        context.coordinator.onAttachPiP = onAttachPiP
        context.coordinator.onDetachPiP = onDetachPiP
        context.coordinator.onReadyForDisplayChanged = onReadyForDisplayChanged
        context.coordinator.observeReadyForDisplay(on: uiView.playerLayer)
        context.coordinator.syncPiP(for: uiView.playerLayer, enabled: allowsPictureInPicture)
    }

    public static func dismantleUIView(_ uiView: PlayerContainerView, coordinator: Coordinator) {
        coordinator.invalidateObservations()
        let existingPiP = coordinator.pipController
        let keepForActivePiP = existingPiP?.isPictureInPictureActive ?? false

        if !keepForActivePiP {
            // Detaching `AVPlayerLayer.player` releases the surface cleanly without pausing `AVPlayer`.
            uiView.playerLayer.player = nil
            let readyCallback = coordinator.onReadyForDisplayChanged
            if let existingPiP {
                coordinator.pipController = nil
                let detach = coordinator.onDetachPiP
                let attach = coordinator.onAttachPiP
                DispatchQueue.main.async {
                    readyCallback?(false)
                    if let detach {
                        detach(existingPiP)
                    } else {
                        attach?(nil)
                    }
                }
            } else if let readyCallback {
                DispatchQueue.main.async {
                    readyCallback(false)
                }
            }
        }
    }
}
