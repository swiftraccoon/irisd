import AVFoundation
import CoreMedia
import Foundation
import IrisFFI
import LiveBytes
import Testing

@testable import IrisKit

/// The answer of a receiver of sound to an enqueue.
private typealias Enqueued = AVSampleBufferAudioRenderer.Receiver.EnqueueResult

/// The sample of the sync fragment of `LiveBytes`, read as a fragment of sound.
private func sample() throws -> LiveSample {
    let decoder = LiveDecoder()
    _ = try decoder.decode(message: LiveBytes.aacInit)
    guard case .sample(let sample) = try decoder.decode(message: LiveBytes.syncFragment) else {
        throw LiveRefusal.Dropped(message: "the fragment gave no sample")
    }
    return sample
}

/// A running time one second after the time of the host clock.
private func soon() -> Int64 {
    Int64(clamping: hostNanoseconds()) + 1_000_000_000
}

/// A sink under a synchronizer, configured for the AAC stream of the fixtures.
@MainActor private func configured() async throws -> (AudioSink, AVSampleBufferRenderSynchronizer) {
    let synchronizer = AVSampleBufferRenderSynchronizer()
    let sink = AudioSink(under: synchronizer)
    try await sink.configure(aac)
    return (sink, synchronizer)
}

@Test func aSampleOfSoundThatWasEnqueuedWasTaken() {
    #expect(soundResult(of: Enqueued.enqueued) == .taken)
}

@Test func anEnqueueOfSoundCancelledByAFlushIsRefused() {
    #expect(soundResult(of: Enqueued.cancelledDueToFlush) == .refused("flushed"))
}

@Test func anEnqueueOfSoundCancelledByAnErrorIsRefusedWithItsText() {
    let failure = NSError(domain: NSOSStatusErrorDomain, code: -12909)
    let result = soundResult(of: Enqueued.cancelledDueToError(failure))
    #expect(result == .refused(failure.localizedDescription))
}

@Test func aSampleEnqueuedAsTheOutputChangedSaysSo() {
    let result = soundResult(of: Enqueued.enqueuedWithSuggestedFlush([.outputConfigurationChanged]))
    #expect(result == .outputChanged)
}

@Test func aSampleEnqueuedAfterAFlushOfTheSystemWasTaken() {
    let flushed = Enqueued.enqueuedWithSuggestedFlush([.wasFlushedAutomatically(at: .zero)])
    #expect(soundResult(of: flushed) == .taken)
}

@MainActor @Test func aSinkOfSoundWithoutAConfigurationRefusesASample() async throws {
    let sink = AudioSink(under: AVSampleBufferRenderSynchronizer())
    let result = await sink.take(try sample(), in: LiveBytes.syncFragment, at: soon())
    #expect(result == .refused("no configuration"))
}

@MainActor @Test func aConfiguredSinkOfSoundTakesASample() async throws {
    let (sink, _) = try await configured()
    #expect(await sink.take(try sample(), in: LiveBytes.syncFragment, at: soon()) == .taken)
}

@MainActor @Test func aSinkOfSoundRefusesASampleThatDoesNotLieInItsMessage() async throws {
    let (sink, _) = try await configured()
    let result = await sink.take(try sample(), in: Data(count: 8), at: soon())
    #expect(result == .refused("the sample does not lie in its message"))
}

@MainActor @Test func aSinkOfSoundIsNotConfiguredWithThePictureOfACamera() async throws {
    let sink = AudioSink(under: AVSampleBufferRenderSynchronizer())
    let refusal = SampleBufferError.configuration(kCMFormatDescriptionError_InvalidParameter)
    await #expect(throws: refusal) {
        try await sink.configure(hevc)
    }
}

@MainActor @Test func aSinkOfSoundKeepsNoConfigurationThatThePlatformRefused() async throws {
    let (sink, _) = try await configured()
    let none = LiveConfig.aac(audioSpecificConfig: Data([0x11, 0x08]), sampleRate: 0, channels: 1)
    try? await sink.configure(none)
    let result = await sink.take(try sample(), in: LiveBytes.syncFragment, at: soon())
    #expect(result == .refused("no configuration"))
}

@MainActor @Test func aSinkOfSoundThatTakesASampleRunsTheSynchronizerOfItsView() async throws {
    let (sink, synchronizer) = try await configured()
    _ = await sink.take(try sample(), in: LiveBytes.syncFragment, at: soon())
    #expect(synchronizer.rate == 1)
}

@MainActor @Test func aSinkOfSoundThatTookNoSampleLeavesTheSynchronizerStopped() async throws {
    let (_, synchronizer) = try await configured()
    #expect(synchronizer.rate == 0)
}

@MainActor @Test func aFlushedSinkOfSoundStillTakesASample() async throws {
    let (sink, _) = try await configured()
    await sink.flush()
    #expect(await sink.take(try sample(), in: LiveBytes.syncFragment, at: soon()) == .taken)
}
