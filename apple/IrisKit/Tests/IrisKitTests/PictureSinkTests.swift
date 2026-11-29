import AVFoundation
import CoreMedia
import Foundation
import IrisFFI
import LiveBytes
import Testing

@testable import IrisKit

/// The answer of a receiver to an enqueue.
private typealias Enqueued = AVSampleBufferVideoRenderer.Receiver.EnqueueResult

/// An error of the platform.
private let failure = NSError(domain: NSOSStatusErrorDomain, code: -12909)

/// A configuration that the platform takes, and the sync sample of the fragment of `LiveBytes`.
private func stream() throws -> (config: LiveConfig, sample: LiveSample) {
    let decoder = LiveDecoder()
    _ = try decoder.decode(message: LiveBytes.hevcInit)
    guard case .sample(let sample) = try decoder.decode(message: LiveBytes.syncFragment) else {
        throw LiveRefusal.Dropped(message: "the fragment gave no sample")
    }
    return (hevc, sample)
}

@Test func aSampleThatWasEnqueuedWasTaken() {
    #expect(pictureResult(of: Enqueued.enqueued) == .taken)
}

@Test func aSampleEnqueuedAfterFramesThatFailedToDecodeWasTakenWithThatNote() {
    #expect(pictureResult(of: Enqueued.enqueuedWithDecodeFailures([failure])) == .decodeFailed)
}

@Test func anEnqueueCancelledByAFlushIsRefused() {
    #expect(pictureResult(of: Enqueued.cancelledDueToFlush) == .refused("flushed"))
}

@Test func anEnqueueCancelledByAnErrorIsRefusedWithItsText() {
    let result = pictureResult(of: Enqueued.cancelledDueToError(failure))
    #expect(result == .refused(failure.localizedDescription))
}

@Test func aSinkWithoutAConfigurationRefusesASample() async throws {
    let sample = try stream().sample
    let sink = await LayerSink()
    let result = await sink.take(sample, in: LiveBytes.syncFragment, showing: .onArrival)
    #expect(result == .refused("no configuration"))
}

@Test func aConfiguredSinkTakesASample() async throws {
    let (config, sample) = try stream()
    let sink = await LayerSink()
    try await sink.configure(config)
    #expect(await sink.take(sample, in: LiveBytes.syncFragment, showing: .onArrival) == .taken)
}

@Test func aSinkRefusesASampleThatDoesNotLieInItsMessage() async throws {
    let (config, sample) = try stream()
    let sink = await LayerSink()
    try await sink.configure(config)
    let result = await sink.take(sample, in: Data(count: 8), showing: .onArrival)
    #expect(result == .refused("the sample does not lie in its message"))
}

@Test func aSinkIsNotConfiguredWithTheSoundOfACamera() async throws {
    let sound = LiveConfig.aac(
        audioSpecificConfig: Data([0x11, 0x08]), sampleRate: 64_000, channels: 1)
    let sink = await LayerSink()
    let refusal = SampleBufferError.configuration(kCMFormatDescriptionError_InvalidParameter)
    await #expect(throws: refusal) {
        try await sink.configure(sound)
    }
}

@Test func aSinkKeepsNoConfigurationThatThePlatformRefused() async throws {
    let (config, sample) = try stream()
    let sink = await LayerSink()
    try await sink.configure(config)
    try? await sink.configure(LiveConfig.hevc(parameterSets: [], width: 64, height: 64))
    let result = await sink.take(sample, in: LiveBytes.syncFragment, showing: .onArrival)
    #expect(result == .refused("no configuration"))
}

@Test func aFlushedSinkStillTakesASample() async throws {
    let (config, sample) = try stream()
    let sink = await LayerSink()
    try await sink.configure(config)
    await sink.flush()
    #expect(await sink.take(sample, in: LiveBytes.syncFragment, showing: .onArrival) == .taken)
}

@MainActor @Test func theLayerOfASinkFitsThePictureInsideItsBounds() {
    #expect(LayerSink().layer.videoGravity == .resizeAspect)
}

/// A sink that took the sync sample of `LiveBytes` to show as `showing` says.
@MainActor private func sink(showing: Showing) async throws -> (LayerSink, PictureResult) {
    let (config, sample) = try stream()
    let sink = LayerSink()
    try await sink.configure(config)
    let result = await sink.take(sample, in: LiveBytes.syncFragment, showing: showing)
    return (sink, result)
}

/// A running time one second after the time of the host clock.
private func soon() -> Showing {
    .at(runningNs: Int64(clamping: hostNanoseconds()) + 1_000_000_000)
}

@MainActor @Test func aSinkTakesASampleToShowAtATime() async throws {
    #expect(try await sink(showing: soon()).1 == .taken)
}

@MainActor @Test func aSinkThatShowsOnArrivalLeavesItsSynchronizerStopped() async throws {
    #expect(try await sink(showing: .onArrival).0.synchronizer.rate == 0)
}

@MainActor @Test func aSinkThatTakesASampleToShowAtATimeRunsItsSynchronizer() async throws {
    #expect(try await sink(showing: soon()).0.synchronizer.rate == 1)
}

@MainActor @Test func theSynchronizerOfASinkRunsOnTheTimeOfTheHost() async throws {
    let (sink, _) = try await sink(showing: soon())
    let host = CMClockGetTime(CMClockGetHostTimeClock()).seconds
    #expect(abs(sink.synchronizer.currentTime().seconds - host) < 0.05)
}

@Test func theTimeOfTheHostIsReadInNanoseconds() {
    let host = CMClockGetTime(CMClockGetHostTimeClock()).seconds
    #expect(abs(Double(hostNanoseconds()) / 1_000_000_000 - host) < 0.05)
}

@MainActor @Test func aSynchronizerThatRunsIsNotSetAgain() {
    let synchronizer = AVSampleBufferRenderSynchronizer()
    synchronizer.setRate(1, time: CMTime(value: 5, timescale: 1))
    synchronizer.runOnHostTime()
    #expect(synchronizer.currentTime().seconds < 60)
}
