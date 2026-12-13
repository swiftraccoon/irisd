import Foundation
import IrisFFI
import LiveBytes
import Testing

// Each export of `iris-ffi` that a live view calls is called here through the Swift that
// UniFFI generates. The messages are those of `LiveBytes`, and the texts are those the tests
// of the crate assert in Rust.

/// The live URL of the sub stream of the camera `cam1` at `origin`.
private func liveUrl(at origin: String, of kind: StreamKind = .sub) throws -> String {
    try ApiOrigin.parse(text: origin).liveUrl(camera: "cam1", kind: kind)
}

/// A decoder that has read the HEVC init message.
private func configured() throws -> LiveDecoder {
    let decoder = LiveDecoder()
    _ = try decoder.decode(message: LiveBytes.hevcInit)
    return decoder
}

/// The sample that a configured decoder reads from the sync fragment.
private func syncSample() throws -> LiveSample {
    guard case .sample(let sample) = try configured().decode(message: LiveBytes.syncFragment)
    else {
        throw LiveRefusal.Dropped(message: "the sync fragment gave no sample")
    }
    return sample
}

@Test func aPlainOriginGivesAWsUrl() throws {
    let url = try liveUrl(at: "http://127.0.0.1:8554")
    #expect(url == "ws://127.0.0.1:8554/api/streams/cam1/sub/live")
}

@Test func anEncryptedOriginGivesAWssUrl() throws {
    let url = try liveUrl(at: "https://nvr.example:8443")
    #expect(url == "wss://nvr.example:8443/api/streams/cam1/sub/live")
}

@Test func theMainStreamIsNamedMainInTheUrl() throws {
    let url = try liveUrl(at: "https://nvr.example", of: .main)
    #expect(url == "wss://nvr.example/api/streams/cam1/main/live")
}

@Test func theAudioStreamIsNamedAudioInTheUrl() throws {
    let url = try liveUrl(at: "https://nvr.example", of: .audio)
    #expect(url == "wss://nvr.example/api/streams/cam1/audio/live")
}

@Test func aTextThatIsNoCameraIdGivesNoLiveUrl() throws {
    let origin = try ApiOrigin.parse(text: "https://nvr.example")
    let refusal = ClientError.Answer(
        message: "camera id \"cam1/../x\" must be 1-32 characters from [a-z0-9_-]")
    #expect(throws: refusal) {
        try origin.liveUrl(camera: "cam1/../x", kind: .sub)
    }
}

@Test func theLimitOfALiveMessageIs16MibWithOneByteForTheType() {
    #expect(liveMessageBytes() == 16_777_217)
}

@Test func theLimitOfSilenceOfALiveSessionIsTenSeconds() {
    #expect(liveSilence() == 10)
}

@Test func aSecondOfMediaTimeIs90000Ticks() {
    #expect(mediaTimescale() == 90_000)
}

@Test func anHevcInitMessageGivesItsSetsWithTheSizeOfThePicture() throws {
    let sets: [[UInt8]] = [[64, 1, 0x0c], [66, 1, 0x01], [68, 1, 0xc1]]
    let config = LiveConfig.hevc(parameterSets: sets.map { Data($0) }, width: 1920, height: 1080)
    #expect(try LiveDecoder().decode(message: LiveBytes.hevcInit) == .config(config: config))
}

@Test func anAacInitMessageGivesItsConfiguration() throws {
    let config = LiveConfig.aac(
        audioSpecificConfig: Data([0x11, 0x08]), sampleRate: 64_000, channels: 1)
    #expect(try LiveDecoder().decode(message: LiveBytes.aacInit) == .config(config: config))
}

@Test func aSampleLiesInItsMessageAtItsOffsetForItsLength() throws {
    let sample = try syncSample()
    let start = Int(sample.offset)
    let range = LiveBytes.syncFragment[start..<start + Int(sample.length)]
    #expect(Data(range) == Data(repeating: 0xab, count: 4))
}

@Test func aSampleCarriesTheDecodeTimeOfItsFragment() throws {
    #expect(try syncSample().decodeTime == 9_000_003_000)
}

@Test func aSampleCarriesTheDurationOfItsFragment() throws {
    #expect(try syncSample().duration == 3000)
}

@Test func aSyncFrameIsASyncSample() throws {
    #expect(try syncSample().isSync)
}

@Test func aSampleCarriesTheWallTimeOfItsFragment() throws {
    #expect(try syncSample().wallUs == 1_763_294_400_123_456)
}

@Test func aFrameBeforeTheSyncFrameIsDropped() throws {
    let decoder = try configured()
    let refusal = LiveRefusal.Dropped(message: "live decoder awaits a sync sample")
    #expect(throws: refusal) {
        try decoder.decode(message: LiveBytes.deltaFragment)
    }
}

@Test func aFrameAfterTheSyncFrameIsNoSyncSample() throws {
    let decoder = try configured()
    _ = try decoder.decode(message: LiveBytes.syncFragment)
    guard case .sample(let sample) = try decoder.decode(message: LiveBytes.deltaFragment) else {
        Issue.record("the fragment gave no sample")
        return
    }
    #expect(!sample.isSync)
}

@Test func aFragmentBeforeAnyInitSegmentEndsTheSession() {
    let refusal = LiveRefusal.Ended(message: "live decoder has no configuration")
    #expect(throws: refusal) {
        try LiveDecoder().decode(message: LiveBytes.syncFragment)
    }
}

@Test func anEmptyMessageEndsTheSession() {
    #expect(throws: LiveRefusal.Ended(message: "empty live message")) {
        try LiveDecoder().decode(message: Data())
    }
}

@Test func aResetDecoderRefusesAFragmentUntilTheNextInitSegment() throws {
    let decoder = try configured()
    decoder.reset()
    let refusal = LiveRefusal.Ended(message: "live decoder has no configuration")
    #expect(throws: refusal) {
        try decoder.decode(message: LiveBytes.syncFragment)
    }
}

@Test func aClosedSessionConnectsAgainAfterTwoSeconds() {
    #expect(Reconnect(kind: .main).after(end: .closed) == .retry(pause: 2))
}

@Test func thePauseAfterAnOversizedFrameDoubles() {
    let policy = Reconnect(kind: .main)
    let pauses = (0..<3).map { _ in policy.after(end: .oversized) }
    #expect(pauses == [.retry(pause: 2), .retry(pause: 4), .retry(pause: 8)])
}

@Test func aFeedBacksOffAfterAnOversizedFrame() {
    let policy = Reconnect(kind: .main)
    _ = policy.after(end: .oversized)
    #expect(policy.isBackingOff())
}

@Test func aDeliveredFragmentEndsTheBackOff() {
    let policy = Reconnect(kind: .main)
    _ = policy.after(end: .oversized)
    policy.delivered()
    #expect(!policy.isBackingOff())
}

@Test func anAudioFeedAnswered404ConnectsNoMore() {
    #expect(Reconnect(kind: .audio).after(end: .refused(status: 404)) == .stop)
}

@Test func aVideoFeedAnswered404KeepsTrying() {
    #expect(Reconnect(kind: .sub).after(end: .refused(status: 404)) == .retry(pause: 2))
}

/// A clock that the first fragment of the picture, at 7 s, and of the sound, at 7.04 s, have
/// engaged.
private func engagedClock() -> SoundClock {
    let clock = SoundClock()
    _ = clock.fragment(feed: .video, mediaTicks: 100 * 90_000, runningNs: 7_000_000_000)
    _ = clock.fragment(feed: .audio, mediaTicks: 250 * 90_000, runningNs: 7_040_000_000)
    return clock
}

@Test func thePictureAlonePlacesNothing() {
    let clock = SoundClock()
    let placed = clock.fragment(feed: .video, mediaTicks: 100 * 90_000, runningNs: 7_000_000_000)
    #expect(placed == nil)
}

@Test func aClockThatHoldsThePicturePlacesItAlone() {
    let clock = SoundClock.holdingPicture()
    let placed = clock.fragment(feed: .video, mediaTicks: 100 * 90_000, runningNs: 7_000_000_000)
    let alone = Placement(videoOffsetNs: 7_500_000_000, audioOffsetNs: nil, engaged: .engaged)
    #expect(placed == alone)
}

@Test func theFirstFragmentOfTheSoundEngagesBothFeeds() {
    let clock = SoundClock()
    _ = clock.fragment(feed: .video, mediaTicks: 100 * 90_000, runningNs: 7_000_000_000)
    let placed = clock.fragment(feed: .audio, mediaTicks: 250 * 90_000, runningNs: 7_040_000_000)
    let both = Placement(
        videoOffsetNs: 7_500_000_000, audioOffsetNs: 7_540_000_000, engaged: .engaged)
    #expect(placed == both)
}

@Test func aRestartedFeedIsPlacedAnewWhileTheMappingStaysInForce() {
    let clock = engagedClock()
    clock.restart(feed: .audio)
    let placed = clock.fragment(feed: .audio, mediaTicks: 3 * 90_000, runningNs: 9_000_000_000)
    let moved = Placement(
        videoOffsetNs: 7_500_000_000, audioOffsetNs: 9_500_000_000, engaged: .unchanged)
    #expect(placed == moved)
}

@Test func aFeedThatWasNotRestartedIsNotPlacedAnew() {
    let clock = engagedClock()
    let placed = clock.fragment(feed: .audio, mediaTicks: 3 * 90_000, runningNs: 9_000_000_000)
    #expect(placed == nil)
}

@Test func aMediaTimeBelowZeroPlacesNothing() {
    #expect(SoundClock().fragment(feed: .audio, mediaTicks: -1, runningNs: 7_000_000_000) == nil)
}

@Test func aRunningTimePastTheRangeOfTheClockPlacesNothing() {
    #expect(SoundClock().fragment(feed: .audio, mediaTicks: 0, runningNs: .max) == nil)
}
