import AVFoundation
import CoreMedia
import IrisFFI

/// What became of a sample of sound that a sink was handed.
enum SoundResult: Sendable, Equatable {
    /// The sink took the sample.
    case taken
    /// The sink took the sample, and the output it plays through changed: what is queued
    /// was made for another output, and the sink is to be flushed.
    case outputChanged
    /// The sink did not take the sample, for the reason given. The view drops the sample.
    case refused(String)
}

/// What plays the sound of one view. The input of the sound talks to the platform through
/// this protocol, so its tests run without an audio device.
protocol SoundSink: Sendable {
    /// Configures the sink for the stream of `config`, the configuration of an init segment.
    ///
    /// - Throws: a `SampleBufferError` when the platform refuses the configuration. The sink
    ///   then holds none.
    func configure(_ config: LiveConfig) async throws(SampleBufferError)
    /// Takes one sample that the live decoder placed in `message`, to play at the running
    /// time `runningNs` in nanoseconds, and says what became of it.
    func take(_ sample: LiveSample, in message: Data, at runningNs: Int64) async -> SoundResult
    /// Drops what is queued.
    func flush() async
}

/// What the answer of a receiver to an enqueue means for a view. A receiver that suggests a
/// flush gives its reasons. One is that the system flushed what was queued, after which the
/// samples of a live feed go on from the present, so the sample counts as taken. The other
/// is that the output changed.
func soundResult(of result: AVSampleBufferAudioRenderer.Receiver.EnqueueResult) -> SoundResult {
    switch result {
    case .enqueued:
        return .taken
    case .enqueuedWithSuggestedFlush(let reasons):
        let changed = reasons.contains { reason in
            if case .outputConfigurationChanged = reason { true } else { false }
        }
        return changed ? .outputChanged : .taken
    case .cancelledDueToFlush:
        return .refused("flushed")
    case .cancelledDueToError(let error):
        return .refused((error as NSError).localizedDescription)
    @unknown default:
        return .refused("an answer this viewer does not know")
    }
}

/// A sink that plays through an audio renderer, timed by the synchronizer of the picture of
/// its view: one synchronizer gives the receivers of both renderers
/// (`docs/research/15-apple-clients.md` §4). Each sample is enqueued for its running time,
/// and the first starts the synchronizer on the time of the host clock.
@MainActor
final class AudioSink: SoundSink {
    private let renderer = AVSampleBufferAudioRenderer()
    private let synchronizer: AVSampleBufferRenderSynchronizer
    private let receiver: AVSampleBufferAudioRenderer.Receiver
    private var format: CMFormatDescription?

    /// Makes a sink whose renderer plays under `synchronizer`.
    init(under synchronizer: AVSampleBufferRenderSynchronizer) {
        self.synchronizer = synchronizer
        receiver = synchronizer.sampleBufferReceiver(adding: renderer)
    }

    func configure(_ config: LiveConfig) async throws(SampleBufferError) {
        format = nil
        guard case .aac = config else {
            throw .configuration(kCMFormatDescriptionError_InvalidParameter)
        }
        format = try formatDescription(of: config)
    }

    func take(_ sample: LiveSample, in message: Data, at runningNs: Int64) async -> SoundResult {
        guard let format else {
            return .refused("no configuration")
        }
        do throws(SampleBufferError) {
            let ready = try readySample(
                sample, in: message, format: format, showing: .at(runningNs: runningNs))
            synchronizer.runOnHostTime()
            return soundResult(of: receiver.enqueueImmediately(ready.buffer))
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
