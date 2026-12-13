import AVFoundation
import CoreMedia
import IrisFFI

/// What became of a sample that a sink was handed.
enum PictureResult: Sendable, Equatable {
    /// The sink took the sample.
    case taken
    /// The sink took the sample, and frames before it failed to decode. The decoder goes on.
    case decodeFailed
    /// The system took the decoder away. The sink must be flushed, and it decodes again from a
    /// sync sample, so the view opens a fresh session
    /// (`docs/research/15-apple-clients.md` §4).
    case decoderLost
    /// The sink did not take the sample, for the reason given. The view drops the sample.
    case refused(String)
}

/// What draws the picture of one view. The model of a view talks to the platform through this
/// protocol, so its tests run without a decoder.
protocol PictureSink: Sendable {
    /// Configures the sink for the stream of `config`, the configuration of an init segment.
    ///
    /// - Throws: a `SampleBufferError` when the platform refuses the configuration. The sink
    ///   then holds none.
    func configure(_ config: LiveConfig) async throws(SampleBufferError)
    /// Takes one sample that the live decoder placed in `message`, to show as `showing`
    /// says, and says what became of it.
    func take(_ sample: LiveSample, in message: Data, showing: Showing) async -> PictureResult
    /// Drops what is queued and resets the decoder. The next sample must be a sync sample.
    func flush() async
}

/// What the answer of a receiver to an enqueue means for a view
/// (`docs/research/15-apple-clients.md` §1 names each answer).
func pictureResult(of result: AVSampleBufferVideoRenderer.Receiver.EnqueueResult) -> PictureResult {
    switch result {
    case .enqueued:
        .taken
    case .enqueuedWithDecodeFailures:
        .decodeFailed
    case .cancelledDueToFlushRequiredToResume:
        .decoderLost
    case .cancelledDueToFlush:
        .refused("flushed")
    case .cancelledDueToError(let error):
        .refused((error as NSError).localizedDescription)
    @unknown default:
        .refused("an answer this viewer does not know")
    }
}

/// A sink that draws into a display layer, which a view hosts. A frame is shown on arrival,
/// as a view without sound shows it, or at a running time, as a view with sound places it
/// (`docs/research/15-apple-clients.md` §4).
///
/// The receiver comes from a render synchronizer, the one way the platform gives one, and
/// belongs to the renderer of the layer: a renderer made by itself takes no sample (§3.9).
/// A sample shown on arrival is marked for immediate display, and the synchronizer stays
/// stopped. The first sample shown at a running time starts the synchronizer on the time of
/// the host clock, which the running times count on.
///
/// The sink lives on the main actor, where the platform keeps a display layer. An enqueue
/// took 0.02 to 0.04 ms at the mean (§3.9), so a grid of sixteen tiles spends a third to two
/// thirds of a millisecond of each frame interval there.
@MainActor
final class LayerSink: PictureSink {
    /// The layer that the picture is drawn in, which a view hosts.
    let layer: AVSampleBufferDisplayLayer

    /// The synchronizer that times the picture, and the sound of the view under it.
    let synchronizer = AVSampleBufferRenderSynchronizer()
    private let receiver: AVSampleBufferVideoRenderer.Receiver
    private var format: CMFormatDescription?

    /// Makes a sink with a layer that fits the picture inside its bounds.
    init() {
        let layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resizeAspect
        self.layer = layer
        receiver = synchronizer.sampleBufferReceiver(adding: layer.sampleBufferRenderer)
    }

    func configure(_ config: LiveConfig) async throws(SampleBufferError) {
        format = nil
        guard case .hevc = config else {
            throw .configuration(kCMFormatDescriptionError_InvalidParameter)
        }
        format = try formatDescription(of: config)
    }

    func take(_ sample: LiveSample, in message: Data, showing: Showing) async -> PictureResult {
        guard let format else {
            return .refused("no configuration")
        }
        do throws(SampleBufferError) {
            let ready = try readySample(sample, in: message, format: format, showing: showing)
            if showing != .onArrival {
                synchronizer.runOnHostTime()
            }
            return pictureResult(of: receiver.enqueueImmediately(ready.buffer))
        } catch {
            switch error {
            case .range:
                return .refused("the sample does not lie in its message")
            case .sample(let status), .configuration(let status):
                return .refused("the platform refused the sample (\(status))")
            }
        }
    }

    func flush() async {
        receiver.flush()
    }
}
