import AVFoundation
import AVKit
import QuartzCore

/// Picture in Picture of the platform over the layer of a player or of a live view
/// (`docs/research/15-apple-clients.md` §3.14). A live view has no timeline, so its
/// playback delegate says that the content has no start and no end and never pauses. On an
/// iPhone the picture floats when the app leaves the screen, and it is possible only while
/// the audio of the device is held and the app has the audio background mode.
@MainActor
final class LayerFloating: NSObject, Floating, AVPictureInPictureControllerDelegate,
    AVPictureInPictureSampleBufferPlaybackDelegate
{
    var onChange: (@MainActor () -> Void)?

    private var controller: AVPictureInPictureController?
    private var possible: NSKeyValueObservation?

    /// Makes the Picture in Picture of `layer`, or nothing when the layer is neither of
    /// a player nor of a live view, or the system has no Picture in Picture.
    init?(layer: CALayer) {
        super.init()
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            return nil
        }
        if let layer = layer as? AVPlayerLayer {
            controller = AVPictureInPictureController(playerLayer: layer)
        } else if let layer = layer as? AVSampleBufferDisplayLayer {
            let source = AVPictureInPictureController.ContentSource(
                sampleBufferDisplayLayer: layer, playbackDelegate: self)
            controller = AVPictureInPictureController(contentSource: source)
        }
        guard let controller else {
            return nil
        }
        controller.delegate = self
        possible = controller.observe(\.isPictureInPicturePossible) { [weak self] _, _ in
            Task { @MainActor in self?.onChange?() }
        }
    }

    var isPossible: Bool { controller?.isPictureInPicturePossible ?? false }
    var isActive: Bool { controller?.isPictureInPictureActive ?? false }

    func start() {
        controller?.startPictureInPicture()
    }

    func stop() {
        controller?.stopPictureInPicture()
    }

    /// Tells the model that what the platform says changed.
    private nonisolated func changed() {
        Task { @MainActor in self.onChange?() }
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(
        _ controller: AVPictureInPictureController
    ) {
        changed()
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ controller: AVPictureInPictureController
    ) {
        changed()
    }

    nonisolated func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: any Error
    ) {
        changed()
    }

    nonisolated func pictureInPictureController(
        _ controller: AVPictureInPictureController, setPlaying playing: Bool
    ) {}

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(
        _ controller: AVPictureInPictureController
    ) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(
        _ controller: AVPictureInPictureController
    ) -> Bool {
        false
    }

    nonisolated func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {}

    nonisolated func pictureInPictureController(
        _ controller: AVPictureInPictureController, skipByInterval skipInterval: CMTime
    ) async {}
}

/// What floats the picture of `layer` over the other windows: the controller of the platform
/// for the layer of a player and of a live view, and nothing for any other layer.
@MainActor
func floating(over layer: CALayer) -> (any Floating)? {
    LayerFloating(layer: layer)
}
