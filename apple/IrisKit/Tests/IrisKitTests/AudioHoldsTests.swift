import Testing

@testable import IrisKit

/// The holds after `changes` in turn.
private func holds(_ changes: [(inout AudioHolds) -> Void]) -> AudioHolds.Wanted {
    var holds = AudioHolds()
    for change in changes {
        change(&holds)
    }
    return holds.wanted
}

@Test func theAudioThatNobodyHoldsIsInactive() {
    #expect(holds([]) == .inactive)
}

@Test func aQuietHoldMixesWithTheSoundOfOtherApps() {
    #expect(holds([{ $0.hold() }]) == .quiet)
}

@Test func soundThatPlaysTakesTheAudio() {
    #expect(holds([{ $0.take() }]) == .playing)
}

@Test func soundThatPlaysBesideAQuietHoldTakesTheAudio() {
    #expect(holds([{ $0.hold() }, { $0.take() }]) == .playing)
}

@Test func soundThatStopsBesideAQuietHoldLeavesTheHold() {
    #expect(holds([{ $0.hold() }, { $0.take() }, { $0.give() }]) == .quiet)
}

@Test func aQuietHoldThatIsLetGoBesideSoundLeavesTheSound() {
    #expect(holds([{ $0.hold() }, { $0.take() }, { $0.release() }]) == .playing)
}

@Test func theAudioIsInactiveOnceEveryHoldIsLetGo() {
    #expect(holds([{ $0.hold() }, { $0.take() }, { $0.give() }, { $0.release() }]) == .inactive)
}

@Test func twoQuietHoldsLastUntilBothAreLetGo() {
    #expect(holds([{ $0.hold() }, { $0.hold() }, { $0.release() }]) == .quiet)
}

@Test func twoSoundsLastUntilBothStop() {
    #expect(holds([{ $0.take() }, { $0.take() }, { $0.give() }]) == .playing)
}

@Test func aGiveThatNoTakeMatchesChangesNothing() {
    #expect(holds([{ $0.give() }, { $0.take() }]) == .playing)
}

@Test func aReleaseThatNoHoldMatchesChangesNothing() {
    #expect(holds([{ $0.release() }, { $0.hold() }]) == .quiet)
}
