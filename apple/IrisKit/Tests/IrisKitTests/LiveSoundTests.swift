import Foundation
import IrisFFI
import LiveBytes
import Synchronization
import Testing

@testable import IrisKit

/// A sink of sound that records what it is handed and answers from a list.
private final class FakeSoundSink: SoundSink {
    private struct State {
        var configured: [LiveConfig] = []
        var times: [Int64] = []
        var messages: [Data] = []
        var flushes = 0
        var results: [SoundResult]
        var refusal: SampleBufferError?
    }

    private let state: Mutex<State>

    /// Each configuration the sink was given.
    var configured: [LiveConfig] { state.withLock { $0.configured } }
    /// The running time of each sample the sink was handed.
    var times: [Int64] { state.withLock { $0.times } }
    /// The message of each sample the sink was handed.
    var messages: [Data] { state.withLock { $0.messages } }
    /// How often the sink was flushed.
    var flushes: Int { state.withLock { $0.flushes } }

    /// Makes a sink that answers each sample with the next of `results`, and with `.taken`
    /// after the last. With `refusing`, it refuses every configuration.
    init(_ results: [SoundResult] = [], refusing refusal: SampleBufferError? = nil) {
        state = Mutex(State(results: results, refusal: refusal))
    }

    func configure(_ config: LiveConfig) async throws(SampleBufferError) {
        let refusal = state.withLock { state in
            state.configured.append(config)
            return state.refusal
        }
        if let refusal {
            throw refusal
        }
    }

    func take(_ sample: LiveSample, in message: Data, at runningNs: Int64) async -> SoundResult {
        state.withLock { state in
            state.times.append(runningNs)
            state.messages.append(message)
            return state.results.isEmpty ? .taken : state.results.removeFirst()
        }
    }

    func flush() async {
        state.withLock { $0.flushes += 1 }
    }
}

/// Nanoseconds in a millisecond.
private let ms: UInt64 = 1_000_000

/// A clock that reads `times` in order, and the last of them after that.
private func clock(_ times: UInt64...) -> @Sendable () -> UInt64 {
    let left = Mutex(times)
    return { left.withLock { $0.count > 1 ? $0.removeFirst() : $0[0] } }
}

/// The input of a sound over `sink` whose messages arrive at 7.04 s, after its init message.
private func configured(
    _ sink: FakeSoundSink, now: @escaping @Sendable () -> UInt64 = clock(7_040 * ms)
) async throws -> LiveSound {
    let sound = LiveSound(sink: sink, pairing: Pairing(), now: now)
    _ = try await sound.take(LiveBytes.aacInit)
    return sound
}

@Test func anInitMessageConfiguresTheSinkOfTheSound() async throws {
    let sink = FakeSoundSink()
    _ = try await configured(sink)
    let config = LiveConfig.aac(
        audioSpecificConfig: Data([0x11, 0x08]), sampleRate: 64_000, channels: 1)
    #expect(sink.configured == [config])
}

@Test func anInitMessageOfTheSoundIsNoFragmentTaken() async throws {
    let sound = LiveSound(sink: FakeSoundSink(), pairing: Pairing())
    #expect(try await sound.take(LiveBytes.aacInit) == false)
}

@Test func theFirstSampleOfTheSoundIsPlayedHalfASecondAfterItsArrival() async throws {
    let sink = FakeSoundSink()
    _ = try await configured(sink).take(LiveBytes.syncFragment)
    #expect(sink.times == [7_540_000_000])
}

@Test func aSampleOfTheSoundGoesToTheSinkWithItsMessage() async throws {
    let sink = FakeSoundSink()
    _ = try await configured(sink).take(LiveBytes.syncFragment)
    #expect(sink.messages == [LiveBytes.syncFragment])
}

@Test func aSampleOfTheSoundTheSinkTookIsAFragmentTaken() async throws {
    #expect(try await configured(FakeSoundSink()).take(LiveBytes.syncFragment))
}

@Test func aSampleOfTheSoundTheSinkRefusedIsNoFragmentTaken() async throws {
    let sound = try await configured(FakeSoundSink([.refused("no room")]))
    #expect(try await sound.take(LiveBytes.syncFragment) == false)
}

@Test func aChangedOutputFlushesTheSink() async throws {
    let sink = FakeSoundSink([.outputChanged])
    _ = try await configured(sink).take(LiveBytes.syncFragment)
    #expect(sink.flushes == 1)
}

@Test func aSampleTakenAsTheOutputChangedIsAFragmentTaken() async throws {
    let sound = try await configured(FakeSoundSink([.outputChanged]))
    #expect(try await sound.take(LiveBytes.syncFragment))
}

@Test func aSampleTheSinkTookFlushesNothing() async throws {
    let sink = FakeSoundSink()
    _ = try await configured(sink).take(LiveBytes.syncFragment)
    #expect(sink.flushes == 0)
}

@Test func aSampleOfTheSoundThatIsNotPlacedIsDropped() async throws {
    let sink = FakeSoundSink()
    let sound = try await configured(sink, now: clock(.max))
    let taken = try await sound.take(LiveBytes.syncFragment)
    #expect(!taken && sink.times.isEmpty)
}

@Test func aFrameOfTheSoundBeforeTheSyncFrameNeverReachesTheSink() async throws {
    let sink = FakeSoundSink()
    let taken = try await configured(sink).take(LiveBytes.deltaFragment)
    #expect(!taken && sink.times.isEmpty)
}

@Test func aResetSoundIsPlacedAnewInItsPairing() async throws {
    let sink = FakeSoundSink()
    let sound = try await configured(sink, now: clock(7_040 * ms, 7_040 * ms, 9_000 * ms))
    _ = try await sound.take(LiveBytes.syncFragment)
    await sound.reset()
    _ = try await sound.take(LiveBytes.aacInit)
    _ = try await sound.take(LiveBytes.syncFragment)
    #expect(sink.times == [7_540_000_000, 9_500_000_000])
}

@Test func aResetSoundFlushesItsSink() async throws {
    let sink = FakeSoundSink()
    try await configured(sink).reset()
    #expect(sink.flushes == 1)
}

@Test func aResetSoundRefusesAFragmentUntilTheNextInitMessage() async throws {
    let sound = try await configured(FakeSoundSink())
    await sound.reset()
    let refusal = LiveRefusal.Ended(message: "live decoder has no configuration")
    await #expect(throws: refusal) {
        try await sound.take(LiveBytes.syncFragment)
    }
}

@Test func aConfigurationOfTheSoundThatThePlatformRefusesEndsTheSession() async throws {
    let sound = LiveSound(
        sink: FakeSoundSink(refusing: .configuration(-12710)), pairing: Pairing())
    let text = "the platform refused the configuration of the stream (-12710)"
    await #expect(throws: LiveRefusal.Ended(message: text)) {
        try await sound.take(LiveBytes.aacInit)
    }
}

@Test func anEmptyMessageOfTheSoundEndsTheSession() async throws {
    let sound = LiveSound(sink: FakeSoundSink(), pairing: Pairing())
    await #expect(throws: LiveRefusal.self) {
        try await sound.take(Data())
    }
}

@Test func theSoundSharesThePairingOfItsPicture() async throws {
    let pairing = Pairing()
    let sound = LiveSound(sink: FakeSoundSink(), pairing: pairing, now: clock(7_040 * ms))
    _ = try await sound.take(LiveBytes.aacInit)
    _ = try await sound.take(LiveBytes.syncFragment)
    let frame = LiveSample(
        offset: 0, length: 1, decodeTime: 100 * 90_000, duration: 3000, isSync: true, wallUs: nil)
    let shown = pairing.place(frame, of: .video, arrivedAt: 7_100 * ms)
    #expect(shown == .at(runningNs: 7_600_000_000))
}

@Test func thePictureOfPairedInputsIsHeldOnceTheirSoundPlays() async throws {
    let sink = FakeSink()
    let inputs = pairedInputs(picture: sink, sound: FakeSoundSink(), now: clock(7_000 * ms))
    _ = try await inputs.sound.take(LiveBytes.aacInit)
    _ = try await inputs.sound.take(LiveBytes.syncFragment)
    _ = try await inputs.picture.take(LiveBytes.hevcInit)
    _ = try await inputs.picture.take(LiveBytes.syncFragment)
    #expect(sink.taken.map(\.showing) == [.at(runningNs: 7_500_000_000)])
}

@Test func thePictureOfPairedInputsIsHeldBeforeTheirSound() async throws {
    let sink = FakeSink()
    let inputs = pairedInputs(picture: sink, sound: FakeSoundSink(), now: clock(7_000 * ms))
    _ = try await inputs.picture.take(LiveBytes.hevcInit)
    _ = try await inputs.picture.take(LiveBytes.syncFragment)
    #expect(sink.taken.map(\.showing) == [.at(runningNs: 7_500_000_000)])
}

@Test func theViewOfAMainStreamWithoutSoundHoldsItsPicture() async throws {
    let sink = FakeSink()
    let picture = pictureInput(of: .main, into: sink, now: clock(7_000 * ms))
    _ = try await picture.take(LiveBytes.hevcInit)
    _ = try await picture.take(LiveBytes.syncFragment)
    #expect(sink.taken.map(\.showing) == [.at(runningNs: 7_500_000_000)])
}

@Test func aTileOfASubStreamShowsItsPictureOnArrival() async throws {
    let sink = FakeSink()
    let picture = pictureInput(of: .sub, into: sink, now: clock(7_000 * ms))
    _ = try await picture.take(LiveBytes.hevcInit)
    _ = try await picture.take(LiveBytes.syncFragment)
    #expect(sink.taken.map(\.showing) == [.onArrival])
}

@Test func thePictureOfATileWithSoundIsShownOnArrivalBeforeItsSound() async throws {
    let sink = FakeSink()
    let inputs = tileInputs(picture: sink, sound: FakeSoundSink(), now: clock(7_000 * ms))
    _ = try await inputs.picture.take(LiveBytes.hevcInit)
    _ = try await inputs.picture.take(LiveBytes.syncFragment)
    #expect(sink.taken.map(\.showing) == [.onArrival])
}

@Test func theSoundOfATilePlaysHalfASecondAfterItsArrival() async throws {
    let sink = FakeSoundSink()
    let inputs = tileInputs(picture: FakeSink(), sound: sink, now: clock(7_000 * ms))
    _ = try await inputs.sound.take(LiveBytes.aacInit)
    _ = try await inputs.sound.take(LiveBytes.syncFragment)
    #expect(sink.times == [7_500_000_000])
}

@Test func thePictureOfATileIsHeldOnceItsSoundPlays() async throws {
    let sink = FakeSink()
    let inputs = tileInputs(picture: sink, sound: FakeSoundSink(), now: clock(7_000 * ms))
    _ = try await inputs.sound.take(LiveBytes.aacInit)
    _ = try await inputs.sound.take(LiveBytes.syncFragment)
    _ = try await inputs.picture.take(LiveBytes.hevcInit)
    _ = try await inputs.picture.take(LiveBytes.syncFragment)
    #expect(sink.taken.map(\.showing) == [.at(runningNs: 7_500_000_000)])
}

@Test func thePictureOfATileStaysHeldOnceItsSoundHasStopped() async throws {
    let sink = FakeSink()
    let inputs = tileInputs(picture: sink, sound: FakeSoundSink(), now: clock(7_000 * ms))
    _ = try await inputs.sound.take(LiveBytes.aacInit)
    _ = try await inputs.sound.take(LiveBytes.syncFragment)
    await inputs.sound.reset()
    _ = try await inputs.picture.take(LiveBytes.hevcInit)
    _ = try await inputs.picture.take(LiveBytes.syncFragment)
    #expect(sink.taken.map(\.showing) == [.at(runningNs: 7_500_000_000)])
}

/// A deferred sink over the sinks that it makes, which the list keeps.
@MainActor private func deferred(
    refusing refusal: SampleBufferError? = nil
) -> (DeferredSink, made: () -> [FakeSoundSink]) {
    let made = Mutex<[FakeSoundSink]>([])
    let sink = DeferredSink {
        let sink = FakeSoundSink(refusing: refusal)
        made.withLock { $0.append(sink) }
        return sink
    }
    return (sink, { made.withLock { $0 } })
}

@MainActor @Test func aDeferredSinkMakesNoSinkBeforeAConfiguration() async {
    let (sink, made) = deferred()
    await sink.flush()
    #expect(made().isEmpty)
}

@MainActor @Test func aDeferredSinkRefusesASampleBeforeAConfiguration() async throws {
    let (sink, made) = deferred()
    let sample = LiveSample(
        offset: 0, length: 1, decodeTime: 0, duration: 1920, isSync: true, wallUs: nil)
    let result = await sink.take(sample, in: Data([0]), at: 7_500_000_000)
    #expect(result == .refused("no configuration") && made().isEmpty)
}

@MainActor @Test func aDeferredSinkMakesItsSinkAtTheFirstConfiguration() async throws {
    let (sink, made) = deferred()
    let config = LiveConfig.aac(
        audioSpecificConfig: Data([0x11, 0x08]), sampleRate: 64_000, channels: 1)
    try await sink.configure(config)
    #expect(made().map(\.configured) == [[config]])
}

@MainActor @Test func aDeferredSinkKeepsTheSinkItMade() async throws {
    let (sink, made) = deferred()
    let config = LiveConfig.aac(
        audioSpecificConfig: Data([0x11, 0x08]), sampleRate: 64_000, channels: 1)
    try await sink.configure(config)
    try await sink.configure(config)
    #expect(made().map(\.configured) == [[config, config]])
}

@MainActor @Test func aDeferredSinkHandsItsSamplesToTheSinkItMade() async throws {
    let (sink, made) = deferred()
    let sample = LiveSample(
        offset: 0, length: 1, decodeTime: 0, duration: 1920, isSync: true, wallUs: nil)
    try await sink.configure(
        .aac(audioSpecificConfig: Data([0x11, 0x08]), sampleRate: 64_000, channels: 1))
    let result = await sink.take(sample, in: Data([0]), at: 7_500_000_000)
    #expect(result == .taken && made().map(\.times) == [[7_500_000_000]])
}

@MainActor @Test func aDeferredSinkFlushesTheSinkItMade() async throws {
    let (sink, made) = deferred()
    try await sink.configure(
        .aac(audioSpecificConfig: Data([0x11, 0x08]), sampleRate: 64_000, channels: 1))
    await sink.flush()
    #expect(made().map(\.flushes) == [1])
}

@MainActor @Test func aDeferredSinkPassesOnAConfigurationThatIsRefused() async {
    let (sink, _) = deferred(refusing: .configuration(-12710))
    await #expect(throws: SampleBufferError.configuration(-12710)) {
        try await sink.configure(
            .aac(audioSpecificConfig: Data([0x11, 0x08]), sampleRate: 64_000, channels: 1))
    }
}

@MainActor @Test func aDeferredSinkWhoseFirstConfigurationIsRefusedMakesOneSink() async {
    let (sink, made) = deferred(refusing: .configuration(-12710))
    let config = LiveConfig.aac(
        audioSpecificConfig: Data([0x11, 0x08]), sampleRate: 64_000, channels: 1)
    for _ in 0..<2 {
        await #expect(throws: SampleBufferError.configuration(-12710)) {
            try await sink.configure(config)
        }
    }
    #expect(made().map(\.configured) == [[config, config]])
}

/// How many renderers `sink` has under its synchronizer: the one of its picture, and the one
/// of its sound once that is made. The SDK bars the list from Swift, since readers on several
/// threads would race. This reader is on the main actor and reads the list by its key.
@MainActor private func renderers(under sink: LayerSink) throws -> Int {
    try #require(sink.synchronizer.value(forKey: "renderers") as? [Any]).count
}

@MainActor @Test func aTileHoldsNoAudioRendererBeforeItsSound() throws {
    let sink = LayerSink()
    _ = tileInputs(over: sink)
    #expect(try renderers(under: sink) == 1)
}

@MainActor @Test func aTileMakesItsAudioRendererWhenItsSoundIsConfigured() async throws {
    let sink = LayerSink()
    let inputs = tileInputs(over: sink)
    _ = try await inputs.sound.take(LiveBytes.aacInit)
    #expect(try renderers(under: sink) == 2)
}

@MainActor @Test func theSoundOfATileRunsTheSynchronizerOfItsPicture() async throws {
    let sink = LayerSink()
    let inputs = tileInputs(over: sink)
    _ = try await inputs.sound.take(LiveBytes.aacInit)
    #expect(sink.synchronizer.rate == 0)
    _ = try await inputs.sound.take(LiveBytes.syncFragment)
    #expect(sink.synchronizer.rate == 1)
}
