import IrisFFI
import Testing

@testable import IrisKit

/// Nanoseconds in a millisecond.
private let ms: UInt64 = 1_000_000

/// A sample whose decode time is `seconds` and `ticks` of media time.
private func sample(_ seconds: Int64, ticks: Int64 = 0) -> LiveSample {
    LiveSample(
        offset: 0, length: 1, decodeTime: seconds * 90_000 + ticks, duration: 3000, isSync: true,
        wallUs: nil)
}

/// A pairing that the first sample of the picture, at 7 s, and of the sound, at 7.04 s, have
/// engaged: the picture plays from 7.5 s and the sound from 7.54 s.
private func engaged() -> Pairing {
    let pairing = Pairing()
    _ = pairing.place(sample(100), of: .video, arrivedAt: 7_000 * ms)
    _ = pairing.place(sample(250), of: .audio, arrivedAt: 7_040 * ms)
    return pairing
}

@Test func thePictureAloneIsShownOnArrival() {
    let pairing = Pairing()
    #expect(pairing.place(sample(100), of: .video, arrivedAt: 7_000 * ms) == .onArrival)
}

@Test func thePictureIsShownOnArrivalForAsLongAsNoSoundArrives() {
    let pairing = Pairing()
    _ = pairing.place(sample(100), of: .video, arrivedAt: 7_000 * ms)
    #expect(pairing.place(sample(101), of: .video, arrivedAt: 8_000 * ms) == .onArrival)
}

@Test func theFirstSampleOfTheSoundPlaysHalfASecondAfterItsArrival() {
    let pairing = Pairing()
    let shown = pairing.place(sample(250), of: .audio, arrivedAt: 7_040 * ms)
    #expect(shown == .at(runningNs: 7_540_000_000))
}

@Test func aSampleOfThePictureAfterTheSoundPlaysByTheOffsetOfThePicture() {
    let pairing = engaged()
    // One frame of 3000 ticks after the first, which plays at 7.5 s.
    let shown = pairing.place(sample(100, ticks: 3000), of: .video, arrivedAt: 7_074 * ms)
    #expect(shown == .at(runningNs: 7_533_333_333))
}

@Test func aSampleOfTheSoundPlaysByItsMediaTimeAfterTheFirst() {
    let pairing = engaged()
    // One frame of 1920 ticks after the first, which plays at 7.54 s.
    let shown = pairing.place(sample(250, ticks: 1920), of: .audio, arrivedAt: 7_062 * ms)
    #expect(shown == .at(runningNs: 7_561_333_333))
}

@Test func aSampleThatArrivesEarlyInTheFirstHalfSecondMovesTheSound() {
    let pairing = engaged()
    // It arrives 11.33 ms sooner than the first sample says, so it plays half a second after
    // its arrival.
    let shown = pairing.place(sample(250, ticks: 1920), of: .audio, arrivedAt: 7_050 * ms)
    #expect(shown == .at(runningNs: 7_550_000_000))
}

@Test func aRestartedSoundIsPlacedAnew() {
    let pairing = engaged()
    pairing.restart(.audio)
    let shown = pairing.place(sample(3), of: .audio, arrivedAt: 9_000 * ms)
    #expect(shown == .at(runningNs: 9_500_000_000))
}

@Test func aRestartedPictureIsPlacedAnewOnceTheSoundEngaged() {
    let pairing = engaged()
    pairing.restart(.video)
    let shown = pairing.place(sample(5), of: .video, arrivedAt: 9_000 * ms)
    #expect(shown == .at(runningNs: 9_500_000_000))
}

@Test func aRestartOfThePictureLeavesTheSoundAsItWas() {
    let pairing = engaged()
    pairing.restart(.video)
    let shown = pairing.place(sample(250, ticks: 1920), of: .audio, arrivedAt: 7_062 * ms)
    #expect(shown == .at(runningNs: 7_561_333_333))
}

@Test func aRestartedPictureWithoutSoundIsShownOnArrival() {
    let pairing = Pairing()
    _ = pairing.place(sample(100), of: .video, arrivedAt: 7_000 * ms)
    pairing.restart(.video)
    #expect(pairing.place(sample(5), of: .video, arrivedAt: 9_000 * ms) == .onArrival)
}

@Test func aSampleWithADecodeTimeBelowZeroIsNotPlaced() {
    let pairing = Pairing()
    let below = LiveSample(
        offset: 0, length: 1, decodeTime: -1, duration: 3000, isSync: true, wallUs: nil)
    #expect(pairing.place(below, of: .audio, arrivedAt: 7_000 * ms) == .onArrival)
}

@Test func aSampleThatIsNotPlacedLeavesThePairingAsItWas() {
    let pairing = Pairing()
    let below = LiveSample(
        offset: 0, length: 1, decodeTime: -1, duration: 3000, isSync: true, wallUs: nil)
    _ = pairing.place(below, of: .audio, arrivedAt: 7_000 * ms)
    let shown = pairing.place(sample(250), of: .audio, arrivedAt: 7_040 * ms)
    #expect(shown == .at(runningNs: 7_540_000_000))
}

@Test func anArrivalPastTheRangeOfTheClockIsNotPlaced() {
    let pairing = Pairing()
    #expect(pairing.place(sample(250), of: .audio, arrivedAt: .max) == .onArrival)
}

@Test func anArrivalPastTheRangeOfTheClockLeavesThePairingAsItWas() {
    let pairing = Pairing()
    _ = pairing.place(sample(900), of: .audio, arrivedAt: .max)
    let shown = pairing.place(sample(250), of: .audio, arrivedAt: 7_040 * ms)
    #expect(shown == .at(runningNs: 7_540_000_000))
}

@Test func aDecodeTimeWhoseNanosecondsPassTheRangeIsNotPlaced() {
    let pairing = Pairing()
    let far = LiveSample(
        offset: 0, length: 1, decodeTime: .max, duration: 3000, isSync: true, wallUs: nil)
    #expect(pairing.place(far, of: .audio, arrivedAt: 7_000 * ms) == .onArrival)
}

@Test func theLastDecodeTimeWhoseNanosecondsFitIsPlaced() {
    let pairing = Pairing()
    // The nanoseconds of this many ticks are the last below the range of the clock.
    let last = LiveSample(
        offset: 0, length: 1, decodeTime: 830_103_483_316_929, duration: 3000, isSync: true,
        wallUs: nil)
    #expect(pairing.place(last, of: .audio, arrivedAt: 0) != .onArrival)
}

@Test func aPairingThatHoldsThePictureShowsItHalfASecondAfterItsArrival() {
    let pairing = Pairing(holdsPicture: true)
    #expect(
        pairing.place(sample(100), of: .video, arrivedAt: 7_000 * ms)
            == .at(runningNs: 7_500_000_000))
}

@Test func aFrameThatArrivesLateBehindAKeyframeIsShownAtItsPace() {
    let pairing = Pairing(holdsPicture: true)
    _ = pairing.place(sample(100), of: .video, arrivedAt: 7_000 * ms)
    // Two frames on, 66 ms of media, the frame arrives 300 ms late: it is shown 66 ms after
    // the first, which is 200 ms after its arrival.
    let late = pairing.place(sample(100, ticks: 5_940), of: .video, arrivedAt: 7_366 * ms)
    #expect(late == .at(runningNs: 7_566_000_000))
}

@Test func aRestartedPictureThatIsHeldIsPlacedAnewWithoutSound() {
    let pairing = Pairing(holdsPicture: true)
    _ = pairing.place(sample(100), of: .video, arrivedAt: 7_000 * ms)
    pairing.restart(.video)
    #expect(
        pairing.place(sample(3), of: .video, arrivedAt: 9_000 * ms) == .at(runningNs: 9_500_000_000)
    )
}
