import Foundation
import IrisFFI
import LiveBytes
import Synchronization
import Testing

@testable import IrisKit

/// A sink that records what it is handed and answers from a list.
final class FakeSink: PictureSink {
    struct Taken: Equatable, Sendable {
        let sample: LiveSample
        let message: Data
        let showing: Showing
    }

    private struct State {
        var configured: [LiveConfig] = []
        var taken: [Taken] = []
        var flushes = 0
        var results: [PictureResult]
        var refusal: SampleBufferError?
    }

    private let state: Mutex<State>

    /// Each configuration the sink was given.
    var configured: [LiveConfig] { state.withLock { $0.configured } }
    /// Each sample the sink was handed, with its message.
    var taken: [Taken] { state.withLock { $0.taken } }
    /// How often the sink was flushed.
    var flushes: Int { state.withLock { $0.flushes } }

    /// Makes a sink that answers each sample with the next of `results`, and with `.taken`
    /// after the last. With `refusing`, it refuses every configuration.
    init(_ results: [PictureResult] = [], refusing refusal: SampleBufferError? = nil) {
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

    func take(_ sample: LiveSample, in message: Data, showing: Showing) async -> PictureResult {
        state.withLock { state in
            state.taken.append(Taken(sample: sample, message: message, showing: showing))
            return state.results.isEmpty ? .taken : state.results.removeFirst()
        }
    }

    func flush() async {
        state.withLock { $0.flushes += 1 }
    }
}

/// A picture over `sink` that has read the HEVC init message.
private func configured(_ sink: FakeSink) async throws -> LivePicture {
    let picture = LivePicture(sink: sink)
    _ = try await picture.take(LiveBytes.hevcInit)
    return picture
}

/// The configuration of the HEVC init message of `LiveBytes`.
private let config = LiveConfig.hevc(
    parameterSets: [Data([64, 1, 0x0c]), Data([66, 1, 0x01]), Data([68, 1, 0xc1])],
    width: 1920, height: 1080)

@Test func anInitMessageConfiguresTheSink() async throws {
    let sink = FakeSink()
    _ = try await configured(sink)
    #expect(sink.configured == [config])
}

@Test func anInitMessageIsNoFragmentTaken() async throws {
    #expect(try await LivePicture(sink: FakeSink()).take(LiveBytes.hevcInit) == false)
}

@Test func aSampleGoesToTheSinkWithItsMessage() async throws {
    let sink = FakeSink()
    _ = try await configured(sink).take(LiveBytes.syncFragment)
    #expect(sink.taken.map(\.message) == [LiveBytes.syncFragment])
}

@Test func theSampleTheSinkIsHandedIsTheOneTheDecoderPlaced() async throws {
    let sink = FakeSink()
    _ = try await configured(sink).take(LiveBytes.syncFragment)
    let sample = try #require(sink.taken.first?.sample)
    let start = Int(sample.offset)
    let range = LiveBytes.syncFragment[start..<start + Int(sample.length)]
    #expect(Data(range) == Data(repeating: 0xab, count: 4))
}

@Test func aSampleTheSinkTookIsAFragmentTaken() async throws {
    #expect(try await configured(FakeSink()).take(LiveBytes.syncFragment))
}

@Test func aFrameBeforeTheSyncFrameNeverReachesTheSink() async throws {
    let sink = FakeSink()
    _ = try await configured(sink).take(LiveBytes.deltaFragment)
    #expect(sink.taken.isEmpty)
}

@Test func aFrameBeforeTheSyncFrameIsNoFragmentTaken() async throws {
    #expect(try await configured(FakeSink()).take(LiveBytes.deltaFragment) == false)
}

@Test func aSampleTheSinkRefusedIsNoFragmentTaken() async throws {
    let picture = try await configured(FakeSink([.refused("no room")]))
    #expect(try await picture.take(LiveBytes.syncFragment) == false)
}

@Test func aSampleTakenAfterFramesThatFailedToDecodeIsAFragmentTaken() async throws {
    let picture = try await configured(FakeSink([.decodeFailed]))
    #expect(try await picture.take(LiveBytes.syncFragment))
}

@Test func aLostDecoderEndsTheSession() async throws {
    let picture = try await configured(FakeSink([.decoderLost]))
    await #expect(throws: LiveRefusal.Ended(message: "the decoder was lost")) {
        try await picture.take(LiveBytes.syncFragment)
    }
}

@Test func aLostDecoderFlushesTheSink() async throws {
    let sink = FakeSink([.decoderLost])
    let picture = try await configured(sink)
    _ = try? await picture.take(LiveBytes.syncFragment)
    #expect(sink.flushes == 1)
}

@Test func aConfigurationThePlatformRefusesEndsTheSession() async {
    let picture = LivePicture(sink: FakeSink(refusing: .configuration(-12714)))
    let refusal = LiveRefusal.Ended(
        message: "the platform refused the configuration of the stream (-12714)")
    await #expect(throws: refusal) {
        try await picture.take(LiveBytes.hevcInit)
    }
}

@Test func anEmptyMessageEndsTheSession() async {
    let picture = LivePicture(sink: FakeSink())
    await #expect(throws: LiveRefusal.Ended(message: "empty live message")) {
        try await picture.take(Data())
    }
}

@Test func aResetFlushesTheSink() async {
    let sink = FakeSink()
    await LivePicture(sink: sink).reset()
    #expect(sink.flushes == 1)
}

@Test func aResetForgetsTheConfiguration() async throws {
    let picture = try await configured(FakeSink())
    await picture.reset()
    await #expect(throws: LiveRefusal.Ended(message: "live decoder has no configuration")) {
        try await picture.take(LiveBytes.syncFragment)
    }
}

/// Nanoseconds in a millisecond.
private let ms: UInt64 = 1_000_000

/// A clock that reads `times` in order, and the last of them after that.
private func clock(_ times: UInt64...) -> @Sendable () -> UInt64 {
    let left = Mutex(times)
    return { left.withLock { $0.count > 1 ? $0.removeFirst() : $0[0] } }
}

/// A pairing whose sound has started: its first sample arrived at 7.04 s.
private func sounding() -> Pairing {
    let pairing = Pairing()
    let first = LiveSample(
        offset: 0, length: 1, decodeTime: 250 * 90_000, duration: 1920, isSync: true, wallUs: nil)
    _ = pairing.place(first, of: .audio, arrivedAt: 7_040 * ms)
    return pairing
}

@Test func aPictureWithoutAPairingShowsEachSampleOnArrival() async throws {
    let sink = FakeSink()
    _ = try await configured(sink).take(LiveBytes.syncFragment)
    #expect(sink.taken.map(\.showing) == [.onArrival])
}

@Test func aPictureWhoseSoundHasNotStartedShowsEachSampleOnArrival() async throws {
    let sink = FakeSink()
    let picture = LivePicture(sink: sink, pairing: Pairing(), now: clock(7_000 * ms))
    _ = try await picture.take(LiveBytes.hevcInit)
    _ = try await picture.take(LiveBytes.syncFragment)
    #expect(sink.taken.map(\.showing) == [.onArrival])
}

@Test func aPictureWhoseSoundHasStartedShowsASampleHalfASecondAfterItsArrival() async throws {
    let sink = FakeSink()
    let picture = LivePicture(sink: sink, pairing: sounding(), now: clock(7_000 * ms))
    _ = try await picture.take(LiveBytes.hevcInit)
    _ = try await picture.take(LiveBytes.syncFragment)
    #expect(sink.taken.map(\.showing) == [.at(runningNs: 7_500_000_000)])
}

@Test func aPictureReadsTheArrivalOfEachMessage() async throws {
    let sink = FakeSink()
    let picture = LivePicture(sink: sink, pairing: sounding(), now: clock(7_000 * ms, 7_010 * ms))
    _ = try await picture.take(LiveBytes.hevcInit)
    _ = try await picture.take(LiveBytes.syncFragment)
    #expect(sink.taken.map(\.showing) == [.at(runningNs: 7_510_000_000)])
}

@Test func aResetPictureIsPlacedAnewInItsPairing() async throws {
    let sink = FakeSink()
    let times = clock(7_000 * ms, 7_000 * ms, 9_000 * ms)
    let picture = LivePicture(sink: sink, pairing: sounding(), now: times)
    _ = try await picture.take(LiveBytes.hevcInit)
    _ = try await picture.take(LiveBytes.syncFragment)
    await picture.reset()
    _ = try await picture.take(LiveBytes.hevcInit)
    _ = try await picture.take(LiveBytes.syncFragment)
    #expect(sink.taken.last?.showing == .at(runningNs: 9_500_000_000))
}
