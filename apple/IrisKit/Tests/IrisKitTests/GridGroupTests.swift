import Foundation
import IrisFFI
import Synchronization
import Testing

@testable import IrisKit

/// An audio session that keeps who holds it, as the audio of the device does.
private final class HoldingSession: AudioSession {
    private let holds = Mutex(AudioHolds())

    /// What the session should be.
    var wanted: AudioHolds.Wanted { holds.withLock { $0.wanted } }

    func take() { holds.withLock { $0.take() } }
    func give() { holds.withLock { $0.give() } }
    func hold() { holds.withLock { $0.hold() } }
    func release() { holds.withLock { $0.release() } }
}

/// A playback of `camera` whose window is refused as offline.
@MainActor private func playback(of camera: Camera) -> Playback? {
    guard let export = try? sampleExport(of: camera),
        let thumbnails = try? sampleThumbnails(of: camera)
    else {
        return nil
    }
    return Playback(
        camera: camera, load: { _, _, _ in .failure(.offline) }, player: FakePlayer(),
        export: export, thumbnails: thumbnails,
        keep: { _, _, recording in .success(recording) }, now: { 3_600_000_000 })
}

// Opening a group.

@MainActor @Test func noGroupIsOpenAtFirst() throws {
    let fixture = GridFixture()
    _ = try fixture.group(of: ["a", "b"])
    #expect(fixture.grid.group == nil && fixture.members.isEmpty)
}

@MainActor @Test func anOpenGroupShowsItsCamerasInTheOrderOfTheGroup() throws {
    let fixture = GridFixture(layout: try GridFixture.layout(order: ["c", "a"]))
    let id = try fixture.opened(of: ["d", "a", "z", "c"])
    #expect(fixture.grid.group?.id == id && fixture.grid.tiles.map(\.id) == ["c", "a", "b", "d"])
    #expect(fixture.grid.group?.tiles.map(\.id) == ["d", "a", "c"])
}

@MainActor @Test func anOpenGroupHasTheNameOfItsGroup() throws {
    let fixture = GridFixture()
    _ = try fixture.opened("Outside", of: ["a"])
    #expect(fixture.grid.group?.name == "Outside")
}

@MainActor @Test func aGroupOfFourCamerasPlaysTheMainStreamOfEach() throws {
    let fixture = GridFixture()
    _ = try fixture.opened(of: ["a", "b", "c", "d"])
    #expect(fixture.grid.group?.stream == .main)
    #expect(fixture.grid.group?.tiles.map(\.kind) == [.main, .main, .main, .main])
}

@MainActor @Test func aGroupOfFiveCamerasPlaysTheSubStreamOfEach() throws {
    let fixture = GridFixture(["a", "b", "c", "d", "e"])
    _ = try fixture.opened(of: ["a", "b", "c", "d", "e"])
    #expect(fixture.grid.group?.stream == .sub)
    #expect(fixture.grid.group?.tiles.map(\.kind) == [.sub, .sub, .sub, .sub, .sub])
}

@MainActor @Test func theViewsOfAnOpenGroupAreMadeForTheGroup() throws {
    let fixture = GridFixture()
    _ = try fixture.opened(of: ["a", "b"])
    let views = try #require(fixture.grid.group?.tiles)
    #expect(views.count == 2 && fixture.members.count == 2)
    #expect(views.allSatisfy { view in fixture.members.contains { $0 === view } })
}

@MainActor @Test func aViewOfAnOpenGroupOffersNoPictureInPicture() throws {
    let fixture = GridFixture()
    _ = try fixture.opened(of: ["a", "b"])
    let views = try #require(fixture.grid.group?.tiles)
    #expect(views.allSatisfy { !$0.pictureInPicture.isOffered && !$0.pictureInPicture.isOpen })
}

@MainActor @Test func aGroupThatTheLayoutLacksIsNotOpened() {
    let fixture = GridFixture()
    fixture.grid.openGroup(UUID())
    #expect(fixture.grid.group == nil)
}

@MainActor @Test func aGroupThatShowsNoCameraIsNotOpened() throws {
    let fixture = GridFixture()
    fixture.grid.openGroup(try fixture.group(of: ["z"]))
    #expect(fixture.grid.group == nil)
}

@MainActor @Test func aGroupThatIsNotOpenedLeavesTheTilesRunning() throws {
    let fixture = GridFixture()
    fixture.showTiles()
    fixture.grid.openGroup(try fixture.group(of: ["z"]))
    #expect(fixture.started == ["a", "b", "c", "d"])
}

@MainActor @Test func aClosedGridOpensNoGroup() throws {
    let fixture = GridFixture()
    let id = try fixture.group(of: ["a"])
    fixture.grid.close()
    fixture.grid.openGroup(id)
    #expect(fixture.grid.group == nil && fixture.members.isEmpty)
}

// Which views run while a group is open.

@MainActor @Test func anOpenGroupStopsTheTilesOfTheGrid() throws {
    let fixture = GridFixture()
    fixture.showTiles()
    _ = try fixture.opened(of: ["a", "b"])
    #expect(fixture.started.isEmpty)
}

@MainActor @Test func anOpenGroupStopsTheTilesBeforeAViewOfItIsOnScreen() throws {
    let fixture = GridFixture()
    fixture.showTiles()
    try fixture.sound(of: "c").toggle()
    fixture.grid.openGroup(try fixture.group(of: ["a", "b"]))
    #expect(fixture.grid.group != nil && fixture.started.isEmpty && fixture.sounding.isEmpty)
}

@MainActor @Test func aViewOfAnOpenGroupThatIsNotOnScreenIsNotStarted() throws {
    let fixture = GridFixture()
    fixture.grid.openGroup(try fixture.group(of: ["a", "b"]))
    #expect(fixture.grid.group != nil && fixture.startedInGroup.isEmpty)
}

@MainActor @Test func aViewOfAnOpenGroupThatComesOnScreenIsStarted() throws {
    let fixture = GridFixture()
    let id = try fixture.group(of: ["a", "b"])
    fixture.grid.openGroup(id)
    fixture.grid.appeared("b", in: id)
    #expect(fixture.startedInGroup == ["b"])
}

@MainActor @Test func aViewOfAnOpenGroupThatLeavesTheScreenIsStopped() throws {
    let fixture = GridFixture()
    let id = try fixture.opened(of: ["a", "b"])
    fixture.grid.disappeared("a", in: id)
    #expect(fixture.startedInGroup == ["b"])
}

@MainActor @Test func aTileThatComesOnScreenBehindAnOpenGroupWaits() throws {
    let fixture = GridFixture()
    _ = try fixture.opened(of: ["a", "b"])
    fixture.grid.appeared("c")
    #expect(fixture.started.isEmpty)
}

@MainActor @Test func aTileOnScreenDoesNotStartTheViewOfItsCameraInAnOpenGroup() throws {
    let fixture = GridFixture()
    fixture.showTiles()
    fixture.grid.openGroup(try fixture.group(of: ["a", "b"]))
    #expect(fixture.startedInGroup.isEmpty)
}

@MainActor @Test func aViewThatLeavesTheGridDoesNotStopTheViewOfItsCameraInAnOpenGroup() throws {
    let fixture = GridFixture()
    fixture.showTiles()
    _ = try fixture.opened(of: ["a", "b"])
    fixture.grid.disappeared("a")
    #expect(fixture.startedInGroup == ["a", "b"])
}

@MainActor @Test func aViewOfAGroupThatIsNotOpenChangesNothing() throws {
    let fixture = GridFixture()
    let other = try fixture.group("Night", of: ["a", "b"])
    let id = try fixture.group(of: ["a", "b"])
    fixture.grid.openGroup(id)
    fixture.grid.appeared("a", in: id)
    fixture.grid.appeared("b", in: other)
    fixture.grid.disappeared("a", in: other)
    #expect(fixture.startedInGroup == ["a"])
}

@MainActor @Test func aViewOfAGroupThatWasLeftStartsNothing() throws {
    let fixture = GridFixture()
    let id = try fixture.opened(of: ["a", "b"])
    fixture.grid.leaveGroup()
    fixture.grid.appeared("a", in: id)
    #expect(fixture.started.isEmpty && fixture.members.allSatisfy { $0.view.phase == .idle })
}

@MainActor @Test func theCapCountsTheViewsOfAnOpenGroup() throws {
    let fixture = GridFixture(cap: 2)
    _ = try fixture.opened(of: ["a", "b", "c"])
    #expect(fixture.startedInGroup == ["a", "b"])
}

@MainActor @Test func aViewOfAnOpenGroupPastTheCapIsOverIt() throws {
    let fixture = GridFixture(cap: 2)
    let id = try fixture.opened(of: ["a", "b", "c"])
    #expect(fixture.grid.isOverTheCap("c", in: id) && !fixture.grid.isOverTheCap("b", in: id))
}

@MainActor @Test func aViewOfAGroupThatIsNotOpenIsNotOverTheCap() throws {
    let fixture = GridFixture(cap: 2)
    let other = try fixture.group("Night", of: ["a", "b", "c"])
    _ = try fixture.opened(of: ["a", "b", "c"])
    #expect(!fixture.grid.isOverTheCap("c", in: other))
}

@MainActor @Test func theBackgroundStopsTheViewsOfAnOpenGroup() throws {
    let fixture = GridFixture()
    _ = try fixture.opened(of: ["a", "b"])
    fixture.grid.moved(to: .background)
    #expect(fixture.startedInGroup.isEmpty)
}

@MainActor @Test func theViewsOfAnOpenGroupRunAgainOnceTheSceneIsActive() throws {
    let fixture = GridFixture()
    _ = try fixture.opened(of: ["a", "b"])
    fixture.grid.moved(to: .background)
    fixture.grid.moved(to: .active)
    #expect(fixture.startedInGroup == ["a", "b"] && fixture.started.isEmpty)
}

// Leaving a group.

@MainActor @Test func leavingAGroupStopsItsViews() throws {
    let fixture = GridFixture()
    _ = try fixture.opened(of: ["a", "b"])
    fixture.grid.leaveGroup()
    #expect(fixture.grid.group == nil && fixture.members.allSatisfy { $0.view.phase == .idle })
}

@MainActor @Test func leavingAGroupStartsTheTilesOnScreenAgain() throws {
    let fixture = GridFixture()
    fixture.showTiles()
    _ = try fixture.opened(of: ["a", "b"])
    fixture.grid.leaveGroup()
    #expect(fixture.started == ["a", "b", "c", "d"])
}

@MainActor @Test func openingAnotherGroupStopsTheViewsOfTheFirst() throws {
    let fixture = GridFixture()
    _ = try fixture.opened("Outside", of: ["a", "b"])
    let first = fixture.members
    let night = try fixture.opened("Night", of: ["c"])
    #expect(fixture.grid.group?.id == night && fixture.startedInGroup == ["c"])
    #expect(first.allSatisfy { $0.view.phase == .idle })
}

@MainActor @Test func aViewOfTheGroupBeforeIsNotOnScreenInTheNext() throws {
    let fixture = GridFixture()
    _ = try fixture.opened("Outside", of: ["a", "b"])
    fixture.grid.openGroup(try fixture.group("Night", of: ["a", "c"]))
    #expect(fixture.startedInGroup.isEmpty)
}

@MainActor @Test func aGroupThatIsOpenedAgainKeepsItsViews() throws {
    let fixture = GridFixture()
    let id = try fixture.opened(of: ["a", "b"])
    fixture.grid.openGroup(id)
    #expect(fixture.members.count == 2 && fixture.startedInGroup == ["a", "b"])
}

@MainActor @Test func aClosedGridLeavesItsGroup() throws {
    let fixture = GridFixture()
    _ = try fixture.opened(of: ["a", "b"])
    fixture.grid.close()
    #expect(fixture.grid.group == nil && fixture.members.allSatisfy { $0.view.phase == .idle })
}

// A focus and the recordings over a group.

@MainActor @Test func aCameraOfAnOpenGroupIsFocusedOnItsMainStream() throws {
    let fixture = GridFixture(["a", "b", "c", "d", "e"])
    _ = try fixture.opened(of: ["a", "b", "c", "d", "e"])
    fixture.grid.focus("b")
    #expect(fixture.grid.focused?.id == "b" && fixture.grid.focused?.kind == .main)
    #expect(fixture.grid.focused?.view.phase == .connecting)
}

@MainActor @Test func aFocusStopsTheViewsOfAnOpenGroup() throws {
    let fixture = GridFixture()
    _ = try fixture.opened(of: ["a", "b"])
    fixture.grid.focus("b")
    #expect(fixture.grid.group != nil && fixture.startedInGroup.isEmpty)
}

@MainActor @Test func aFocusOverAGroupIsNoViewOfTheGroup() throws {
    let fixture = GridFixture()
    _ = try fixture.opened(of: ["a", "b"])
    fixture.grid.focus("b")
    let focused = try #require(fixture.grid.focused)
    #expect(!fixture.members.contains { $0 === focused })
    #expect(focused.pictureInPicture.isOffered)
}

@MainActor @Test func leavingAFocusReturnsToTheOpenGroup() throws {
    let fixture = GridFixture()
    fixture.showTiles()
    let id = try fixture.opened(of: ["a", "b"])
    fixture.grid.focus("b")
    fixture.grid.unfocus()
    #expect(fixture.grid.group?.id == id && fixture.startedInGroup == ["a", "b"])
    #expect(fixture.started.isEmpty)
}

@MainActor @Test func recordingsStopTheViewsOfAnOpenGroup() throws {
    let fixture = GridFixture(recordings: playback)
    _ = try fixture.opened(of: ["a", "b"])
    fixture.grid.openRecordings(of: "b")
    #expect(fixture.grid.playback != nil && fixture.startedInGroup.isEmpty)
}

@MainActor @Test func leavingTheRecordingsReturnsToTheOpenGroup() throws {
    let fixture = GridFixture(recordings: playback)
    let id = try fixture.opened(of: ["a", "b"])
    fixture.grid.openRecordings(of: "b")
    fixture.grid.leaveRecordings()
    #expect(fixture.grid.group?.id == id && fixture.startedInGroup == ["a", "b"])
}

@MainActor @Test func aGroupOpenedUnderAFocusStartsNoViewUntilTheFocusIsLeft() throws {
    let fixture = GridFixture()
    let id = try fixture.group(of: ["a", "b"])
    fixture.grid.focus("c")
    fixture.grid.openGroup(id)
    fixture.grid.appeared("a", in: id)
    #expect(fixture.grid.focused?.view.phase == .connecting && fixture.startedInGroup.isEmpty)
    fixture.grid.unfocus()
    #expect(fixture.startedInGroup == ["a"])
}

@MainActor @Test func aGroupThatIsLeftUnderAFocusLeavesTheFocusRunning() throws {
    let fixture = GridFixture()
    fixture.showTiles()
    _ = try fixture.opened(of: ["a", "b"])
    fixture.grid.focus("b")
    fixture.grid.leaveGroup()
    #expect(fixture.grid.focused?.view.phase == .connecting && fixture.started.isEmpty)
    fixture.grid.unfocus()
    #expect(fixture.started == ["a", "b", "c", "d"])
}

// A change of the layout while a group is open.

@MainActor @Test func aGroupThatIsRemovedWhileItIsOpenIsLeft() throws {
    let fixture = GridFixture()
    fixture.showTiles()
    let id = try fixture.opened(of: ["a", "b"])
    fixture.grid.removeGroup(id)
    #expect(fixture.grid.group == nil && fixture.members.allSatisfy { $0.view.phase == .idle })
    #expect(fixture.started == ["a", "b", "c", "d"])
}

@MainActor @Test func aGroupThatIsEmptiedWhileItIsOpenIsLeft() throws {
    let fixture = GridFixture()
    fixture.showTiles()
    let id = try fixture.opened(of: ["a"])
    fixture.grid.take("a", from: id)
    #expect(fixture.grid.group == nil && fixture.members.allSatisfy { $0.view.phase == .idle })
    #expect(fixture.started == ["a", "b", "c", "d"])
}

@MainActor @Test func aCameraPutInAnOpenGroupGetsAView() throws {
    let fixture = GridFixture()
    let id = try fixture.opened(of: ["a", "c"])
    fixture.grid.put("b", in: id)
    #expect(fixture.grid.group?.tiles.map(\.id) == ["a", "c", "b"])
    fixture.grid.appeared("b", in: id)
    #expect(fixture.startedInGroup == ["a", "c", "b"])
}

@MainActor @Test func aViewOfAnOpenGroupStaysWhenAnotherCameraJoins() throws {
    let fixture = GridFixture()
    let id = try fixture.opened(of: ["a", "c"])
    let before = try #require(fixture.grid.group?.tiles)
    fixture.grid.put("b", in: id)
    let after = try #require(fixture.grid.group?.tiles)
    #expect(after.count == 3 && after[0] === before[0] && after[1] === before[1])
    #expect(fixture.members.count == 3 && before.allSatisfy { $0.view.phase == .connecting })
}

@MainActor @Test func aCameraTakenOutOfAnOpenGroupLosesItsView() throws {
    let fixture = GridFixture()
    let id = try fixture.opened(of: ["a", "b"])
    let taken = try #require(fixture.grid.group?.tiles.last)
    fixture.grid.take("b", from: id)
    #expect(fixture.grid.group?.tiles.map(\.id) == ["a"] && taken.view.phase == .idle)
    #expect(fixture.startedInGroup == ["a"])
}

@MainActor @Test func aFifthCameraMovesAnOpenGroupToTheSubStream() throws {
    let fixture = GridFixture(["a", "b", "c", "d", "e"])
    let id = try fixture.opened(of: ["a", "b", "c", "d"])
    let mains = try #require(fixture.grid.group?.tiles)
    fixture.grid.put("e", in: id)
    #expect(fixture.grid.group?.stream == .sub)
    #expect(fixture.grid.group?.tiles.map(\.kind) == [.sub, .sub, .sub, .sub, .sub])
    #expect(mains.allSatisfy { $0.view.phase == .idle })
    #expect(fixture.startedInGroup == ["a", "b", "c", "d"])
}

@MainActor @Test func anOpenGroupOfFiveThatLosesACameraReturnsToTheMainStreams() throws {
    let fixture = GridFixture(["a", "b", "c", "d", "e"])
    let id = try fixture.opened(of: ["a", "b", "c", "d", "e"])
    let subs = try #require(fixture.grid.group?.tiles)
    fixture.grid.take("e", from: id)
    #expect(fixture.grid.group?.stream == .main)
    #expect(fixture.grid.group?.tiles.map(\.kind) == [.main, .main, .main, .main])
    #expect(subs.allSatisfy { $0.view.phase == .idle })
    #expect(fixture.startedInGroup == ["a", "b", "c", "d"])
}

@MainActor @Test func aGroupThatIsRenamedWhileItIsOpenShowsItsName() throws {
    let fixture = GridFixture()
    let id = try fixture.opened("Outside", of: ["a", "b"])
    try fixture.grid.renameGroup(id, to: "Garden")
    #expect(fixture.grid.group?.name == "Garden" && fixture.members.count == 2)
}

@MainActor @Test func aMoveInTheGridLeavesTheViewsOfAnOpenGroupInTheirOrder() throws {
    let fixture = GridFixture()
    _ = try fixture.opened(of: ["a", "b"])
    fixture.grid.moveCameras(fromOffsets: [1], toOffset: 0)
    #expect(fixture.grid.tiles.map(\.id) == ["b", "a", "c", "d"])
    #expect(fixture.grid.group?.tiles.map(\.id) == ["a", "b"])
    #expect(fixture.members.count == 2 && fixture.startedInGroup == ["a", "b"])
}

// A move of the cameras of a group.

@MainActor @Test func aMoveInAnOpenGroupReordersItsViews() throws {
    let fixture = GridFixture()
    let id = try fixture.opened(of: ["a", "b", "c"])
    fixture.grid.moveCameras(in: id, fromOffsets: [2], toOffset: 0)
    #expect(fixture.grid.group?.tiles.map(\.id) == ["c", "a", "b"])
    #expect(fixture.startedInGroup == ["c", "a", "b"])
}

@MainActor @Test func aMoveInAnOpenGroupKeepsEachViewThatWasMade() throws {
    let fixture = GridFixture()
    let id = try fixture.opened(of: ["a", "b", "c"])
    let before = try #require(fixture.grid.group?.tiles)
    fixture.grid.moveCameras(in: id, fromOffsets: [2], toOffset: 0)
    let after = try #require(fixture.grid.group?.tiles)
    #expect(fixture.members.count == 3)
    #expect(after.count == 3 && after.allSatisfy { view in before.contains { $0 === view } })
}

@MainActor @Test func aViewThatStaysOnScreenThroughAMoveInItsGroupKeepsItsSession() async throws {
    let fixture = GridFixture()
    let id = try fixture.opened(of: ["a", "b", "c"])
    await fixture.sessions(3)
    fixture.grid.moveCameras(in: id, fromOffsets: [2], toOffset: 0)
    // Long enough for a session to close and another to open, were a view started again.
    try? await Task.sleep(for: .milliseconds(100))
    #expect(fixture.startedInGroup == ["c", "a", "b"])
    #expect(fixture.record.opened.count == 3 && fixture.record.closes == 0)
}

@MainActor @Test func aMoveInAnOpenGroupKeepsTheSoundOfEachView() throws {
    let session = CountingSession()
    let fixture = GridFixture(session: session)
    let id = try fixture.opened(of: ["a", "b", "c"])
    try fixture.soundInGroup(of: "a").toggle()
    fixture.grid.moveCameras(in: id, fromOffsets: [2], toOffset: 0)
    #expect(fixture.soundingInGroup == ["a"])
    #expect(session.takes == 1 && session.gives == 0)
}

@MainActor @Test func aMoveInAnOpenGroupLeavesTheSoundOfEachTile() throws {
    let fixture = GridFixture()
    fixture.showTiles()
    try fixture.sound(of: "d").toggle()
    let id = try fixture.opened(of: ["a", "b", "c"])
    try fixture.soundInGroup(of: "a").toggle()
    fixture.grid.moveCameras(in: id, fromOffsets: [2], toOffset: 0)
    fixture.grid.leaveGroup()
    #expect(fixture.sounding == ["a", "d"])
}

@MainActor @Test func theCapCountsTheViewsOfAnOpenGroupInTheOrderOfTheGroup() throws {
    let fixture = GridFixture(cap: 2)
    let id = try fixture.opened(of: ["a", "b", "c"])
    fixture.grid.moveCameras(in: id, fromOffsets: [2], toOffset: 0)
    #expect(fixture.startedInGroup == ["c", "a"])
    #expect(fixture.grid.isOverTheCap("b", in: id) && !fixture.grid.isOverTheCap("c", in: id))
}

@MainActor @Test func aMoveInAGroupLeavesTheTilesInTheirOrder() throws {
    let fixture = GridFixture()
    let id = try fixture.group(of: ["a", "b", "c"])
    fixture.grid.moveCameras(in: id, fromOffsets: [2], toOffset: 0)
    #expect(fixture.grid.tiles.map(\.id) == ["a", "b", "c", "d"])
    #expect(fixture.grid.cameras.map(\.id) == ["a", "b", "c", "d"])
}

@MainActor @Test func aMoveInAGroupThatIsNotOpenLeavesTheOpenGroupAsItWas() throws {
    let fixture = GridFixture()
    let night = try fixture.group("Night", of: ["a", "b", "c"])
    _ = try fixture.opened(of: ["a", "b", "c"])
    fixture.grid.moveCameras(in: night, fromOffsets: [2], toOffset: 0)
    #expect(fixture.grid.group?.tiles.map(\.id) == ["a", "b", "c"])
    #expect(fixture.members.count == 3 && fixture.startedInGroup == ["a", "b", "c"])
}

@MainActor @Test func aGroupThatWasMovedInOpensInItsOrder() throws {
    let fixture = GridFixture()
    let id = try fixture.group(of: ["a", "b", "c"])
    fixture.grid.moveCameras(in: id, fromOffsets: [0], toOffset: 3)
    fixture.grid.openGroup(id)
    #expect(fixture.grid.group?.tiles.map(\.id) == ["b", "c", "a"])
}

// The sound of the views of a group.

@MainActor @Test func aViewOfAGroupOpensWithItsSoundOnWhenTheTileOfItsCameraSounds() throws {
    let fixture = GridFixture()
    fixture.showTiles()
    try fixture.sound(of: "a").toggle()
    _ = try fixture.opened(of: ["a", "b"])
    #expect(try fixture.soundInGroup(of: "a").isOn && fixture.soundingInGroup == ["a"])
}

@MainActor @Test func aViewOfAGroupOpensSilentWhenTheTileOfItsCameraIs() throws {
    let fixture = GridFixture()
    fixture.showTiles()
    try fixture.sound(of: "a").toggle()
    _ = try fixture.opened(of: ["a", "b"])
    #expect(try !fixture.soundInGroup(of: "b").isOn)
}

@MainActor @Test func aViewOfAGroupThatOpensWithItsSoundOnWaitsUntilItIsOnScreen() throws {
    let fixture = GridFixture()
    fixture.showTiles()
    try fixture.sound(of: "a").toggle()
    let id = try fixture.group(of: ["a", "b"])
    fixture.grid.openGroup(id)
    #expect(try fixture.soundInGroup(of: "a").isOn && fixture.soundingInGroup.isEmpty)
    fixture.grid.appeared("a", in: id)
    #expect(fixture.soundingInGroup == ["a"])
}

@MainActor @Test func aViewOfAGroupThatOpensWithItsSoundOnTakesNoAudioBeforeItIsOnScreen() throws {
    let session = CountingSession()
    let fixture = GridFixture(session: session)
    try fixture.sound(of: "a").toggle()
    let id = try fixture.group(of: ["a", "b"])
    fixture.grid.openGroup(id)
    #expect(try fixture.soundInGroup(of: "a").isOn && session.takes == 0)
    fixture.grid.appeared("a", in: id)
    #expect(session.takes == 1)
}

@MainActor @Test func aSoundTurnedOnInAViewOfAGroupThatRunsPlays() throws {
    let fixture = GridFixture()
    _ = try fixture.opened(of: ["a", "b"])
    try fixture.soundInGroup(of: "a").toggle()
    try fixture.soundInGroup(of: "b").toggle()
    #expect(fixture.soundingInGroup == ["a", "b"])
}

@MainActor @Test func aSoundTurnedOnInAViewOfAGroupThatIsNotOnScreenWaits() throws {
    let fixture = GridFixture()
    let id = try fixture.group(of: ["a", "b"])
    fixture.grid.openGroup(id)
    try fixture.soundInGroup(of: "a").toggle()
    #expect(fixture.soundingInGroup.isEmpty)
    fixture.grid.appeared("a", in: id)
    #expect(fixture.soundingInGroup == ["a"])
}

@MainActor @Test func aViewOfAGroupThatLeavesTheScreenStopsItsSoundWhichStaysOn() throws {
    let fixture = GridFixture()
    let id = try fixture.opened(of: ["a", "b"])
    try fixture.soundInGroup(of: "a").toggle()
    fixture.grid.disappeared("a", in: id)
    #expect(try fixture.soundInGroup(of: "a").isOn && fixture.soundingInGroup.isEmpty)
}

@MainActor @Test func anOpenGroupStopsTheSoundsOfTheTilesWhichStayOn() throws {
    let fixture = GridFixture()
    fixture.showTiles()
    try fixture.sound(of: "c").toggle()
    _ = try fixture.opened(of: ["a", "b"])
    #expect(try fixture.sound(of: "c").isOn && fixture.sounding.isEmpty)
}

@MainActor @Test func leavingAGroupPlaysTheSoundsOfTheTilesAgain() throws {
    let fixture = GridFixture()
    fixture.showTiles()
    try fixture.sound(of: "c").toggle()
    _ = try fixture.opened(of: ["a", "b"])
    fixture.grid.leaveGroup()
    #expect(fixture.sounding == ["c"])
}

@MainActor @Test func leavingAGroupTurnsTheSoundsOfItsViewsOff() throws {
    let session = HoldingSession()
    let fixture = GridFixture(session: session)
    _ = try fixture.opened(of: ["a", "b"])
    try fixture.soundInGroup(of: "a").toggle()
    #expect(session.wanted == .playing)
    fixture.grid.leaveGroup()
    #expect(fixture.members.allSatisfy { $0.sound?.isOn == false })
    #expect(fixture.members.allSatisfy { $0.sound?.view.phase == .idle })
    #expect(session.wanted == .inactive)
}

@MainActor @Test func leavingAGroupGivesTheTileOfACameraTheSoundOfItsView() throws {
    let fixture = GridFixture()
    fixture.showTiles()
    _ = try fixture.opened(of: ["a", "b"])
    try fixture.soundInGroup(of: "a").toggle()
    fixture.grid.leaveGroup()
    #expect(fixture.sounding == ["a"])
}

@MainActor @Test func leavingAGroupSilencesTheTileOfACameraWhoseViewWasSilenced() throws {
    let fixture = GridFixture()
    fixture.showTiles()
    try fixture.sound(of: "a").toggle()
    try fixture.sound(of: "b").toggle()
    _ = try fixture.opened(of: ["a", "b"])
    try fixture.soundInGroup(of: "a").toggle()
    fixture.grid.leaveGroup()
    #expect(try !fixture.sound(of: "a").isOn && fixture.sounding == ["b"])
}

@MainActor @Test func aViewOfAGroupWithoutSoundLeavesTheSoundOfItsTileAsItWas() throws {
    let fixture = GridFixture(silent: ["a"])
    fixture.showTiles()
    try fixture.sound(of: "a").toggle()
    _ = try fixture.opened(of: ["a", "b"])
    fixture.grid.leaveGroup()
    #expect(fixture.sounding == ["a"])
}

@MainActor @Test func aTileWhoseSoundHasNoFeedStaysSilentWhenItsGroupIsLeft() async throws {
    let session = HoldingSession()
    let fixture = GridFixture(session: session, refused: ["a"])
    fixture.showTiles()
    let tile = try fixture.sound(of: "a")
    tile.toggle()
    for _ in 0..<200 where !tile.hasNoFeed {
        try? await Task.sleep(for: .milliseconds(10))
    }
    try #require(tile.hasNoFeed)
    _ = try fixture.opened(of: ["a", "b"])
    try fixture.soundInGroup(of: "a").toggle()
    #expect(session.wanted == .playing)
    fixture.grid.leaveGroup()
    #expect(!tile.isOn && !fixture.grid.isAnySoundOn && session.wanted == .inactive)
}

@MainActor @Test func openingAnotherGroupCarriesTheSoundOfACameraToItsViewThere() throws {
    let fixture = GridFixture()
    _ = try fixture.opened("Outside", of: ["a", "b"])
    try fixture.soundInGroup(of: "a").toggle()
    _ = try fixture.opened("Night", of: ["a", "c"])
    #expect(fixture.soundingInGroup == ["a"])
}

@MainActor @Test func aViewTakenOutOfAnOpenGroupHasItsSwitchTurnedOff() throws {
    let session = HoldingSession()
    let fixture = GridFixture(session: session)
    let id = try fixture.opened(of: ["a", "b"])
    let sound = try fixture.soundInGroup(of: "b")
    sound.toggle()
    fixture.grid.take("b", from: id)
    #expect(!sound.isOn && sound.view.phase == .idle && session.wanted == .inactive)
}

@MainActor @Test func aCameraTakenOutOfAnOpenGroupKeepsItsSoundInItsTile() throws {
    let fixture = GridFixture()
    fixture.showTiles()
    let id = try fixture.opened(of: ["a", "b"])
    try fixture.soundInGroup(of: "b").toggle()
    fixture.grid.take("b", from: id)
    #expect(try fixture.sound(of: "b").isOn && fixture.sounding.isEmpty)
    fixture.grid.leaveGroup()
    #expect(fixture.sounding == ["b"])
}

@MainActor @Test func aCameraPutInAnOpenGroupGetsAViewWithTheSoundOfItsTile() throws {
    let fixture = GridFixture()
    fixture.showTiles()
    try fixture.sound(of: "b").toggle()
    let id = try fixture.opened(of: ["a", "c"])
    fixture.grid.put("b", in: id)
    #expect(try fixture.soundInGroup(of: "b").isOn && fixture.soundingInGroup.isEmpty)
    fixture.grid.appeared("b", in: id)
    #expect(fixture.soundingInGroup == ["b"])
}

@MainActor @Test func aViewOfAnOpenGroupKeepsItsSoundWhenAnotherCameraJoins() throws {
    let fixture = GridFixture()
    let id = try fixture.opened(of: ["a", "c"])
    try fixture.soundInGroup(of: "a").toggle()
    fixture.grid.put("b", in: id)
    #expect(fixture.soundingInGroup == ["a"])
}

@MainActor @Test func aGroupThatMovesToTheSubStreamKeepsTheSoundOfEachCamera() throws {
    let fixture = GridFixture(["a", "b", "c", "d", "e"])
    let id = try fixture.opened(of: ["a", "b", "c", "d"])
    try fixture.soundInGroup(of: "b").toggle()
    fixture.grid.put("e", in: id)
    #expect(fixture.grid.group?.stream == .sub && fixture.soundingInGroup == ["b"])
    #expect(fixture.members.prefix(4).allSatisfy { $0.sound?.isOn == false })
}

@MainActor @Test func aGroupThatIsRemovedWhileItIsOpenGivesItsSoundsToTheTiles() throws {
    let fixture = GridFixture()
    fixture.showTiles()
    let id = try fixture.opened(of: ["a", "b"])
    try fixture.soundInGroup(of: "a").toggle()
    fixture.grid.removeGroup(id)
    #expect(fixture.sounding == ["a"] && fixture.members.allSatisfy { $0.sound?.isOn == false })
}

@MainActor @Test func aGroupThatIsEmptiedWhileItIsOpenGivesItsSoundToTheTile() throws {
    let fixture = GridFixture()
    fixture.showTiles()
    let id = try fixture.opened(of: ["a"])
    try fixture.soundInGroup(of: "a").toggle()
    fixture.grid.take("a", from: id)
    #expect(fixture.grid.group == nil && fixture.sounding == ["a"])
}

@MainActor @Test func aFocusStopsTheSoundsOfAnOpenGroupWhichStayOn() throws {
    let fixture = GridFixture()
    _ = try fixture.opened(of: ["a", "b"])
    try fixture.soundInGroup(of: "a").toggle()
    fixture.grid.focus("b")
    #expect(try fixture.soundInGroup(of: "a").isOn && fixture.soundingInGroup.isEmpty)
    fixture.grid.unfocus()
    #expect(fixture.soundingInGroup == ["a"])
}

@MainActor @Test func theBackgroundStopsTheSoundsOfAnOpenGroup() throws {
    let session = HoldingSession()
    let fixture = GridFixture(session: session)
    _ = try fixture.opened(of: ["a", "b"])
    try fixture.soundInGroup(of: "a").toggle()
    fixture.grid.moved(to: .background)
    #expect(fixture.soundingInGroup.isEmpty && session.wanted == .inactive)
}

@MainActor @Test func aClosedGridTurnsOffTheSoundsOfItsGroup() throws {
    let session = HoldingSession()
    let fixture = GridFixture(session: session)
    fixture.showTiles()
    try fixture.sound(of: "c").toggle()
    _ = try fixture.opened(of: ["a", "b"])
    try fixture.soundInGroup(of: "a").toggle()
    fixture.grid.close()
    #expect(fixture.members.allSatisfy { $0.sound?.isOn == false })
    #expect(fixture.grid.tiles.allSatisfy { $0.sound?.isOn != true })
    #expect(session.wanted == .inactive)
}

// One state of sound through a focus over a group.

@MainActor @Test func aFocusOverAGroupStartsWithTheSoundOfTheViewOfTheGroup() throws {
    let fixture = GridFixture()
    _ = try fixture.opened(of: ["a", "b"])
    try fixture.soundInGroup(of: "b").toggle()
    fixture.grid.focus("b")
    #expect(fixture.grid.focused?.sound?.isOn == true)
    #expect(fixture.grid.focused?.sound?.view.phase == .connecting)
}

@MainActor @Test func aFocusOverAGroupStartsSilentWhenTheViewOfTheGroupIs() throws {
    let fixture = GridFixture()
    fixture.showTiles()
    try fixture.sound(of: "b").toggle()
    _ = try fixture.opened(of: ["a", "b"])
    try fixture.soundInGroup(of: "b").toggle()
    fixture.grid.focus("b")
    #expect(fixture.grid.focused?.sound?.isOn == false)
}

@MainActor @Test func aTileThatSoundsStillSoundsAfterAFocusOverAGroupOfItsCamera() throws {
    let fixture = GridFixture()
    fixture.showTiles()
    try fixture.sound(of: "b").toggle()
    _ = try fixture.opened(of: ["a", "b"])
    fixture.grid.focus("b")
    #expect(fixture.grid.focused?.sound?.isOn == true)
    fixture.grid.unfocus()
    fixture.grid.leaveGroup()
    #expect(fixture.sounding == ["b"])
}

@MainActor @Test func aTileThatIsSilentIsStillSilentAfterAFocusOverAGroupOfItsCamera() throws {
    let fixture = GridFixture()
    fixture.showTiles()
    _ = try fixture.opened(of: ["a", "b"])
    fixture.grid.focus("b")
    fixture.grid.unfocus()
    fixture.grid.leaveGroup()
    #expect(fixture.sounding.isEmpty && fixture.grid.tiles.allSatisfy { $0.sound?.isOn == false })
}

@MainActor @Test func aSoundTurnedOnInAFocusOverAGroupIsOnInTheViewOfTheGroup() throws {
    let fixture = GridFixture()
    _ = try fixture.opened(of: ["a", "b"])
    fixture.grid.focus("b")
    fixture.grid.focused?.sound?.toggle()
    fixture.grid.unfocus()
    #expect(fixture.soundingInGroup == ["b"])
}

@MainActor @Test func aSoundTurnedOffInAFocusOverAGroupIsOffInTheViewOfTheGroup() throws {
    let fixture = GridFixture()
    _ = try fixture.opened(of: ["a", "b"])
    try fixture.soundInGroup(of: "b").toggle()
    fixture.grid.focus("b")
    fixture.grid.focused?.sound?.toggle()
    fixture.grid.unfocus()
    #expect(try !fixture.soundInGroup(of: "b").isOn && fixture.soundingInGroup.isEmpty)
}

@MainActor @Test func aFocusOverAGroupGivesItsSoundToTheTileOfItsCameraToo() throws {
    let fixture = GridFixture()
    fixture.showTiles()
    _ = try fixture.opened(of: ["a", "b"])
    fixture.grid.focus("b")
    fixture.grid.focused?.sound?.toggle()
    fixture.grid.unfocus()
    #expect(try fixture.sound(of: "b").isOn && fixture.sounding.isEmpty)
    fixture.grid.leaveGroup()
    #expect(fixture.sounding == ["b"])
}

// The sound of all.

@MainActor @Test func theSoundOfAllIsThatOfTheViewsOfAnOpenGroup() throws {
    let fixture = GridFixture(["a", "quiet"])
    try fixture.sound(of: "a").toggle()
    #expect(fixture.grid.hasSound && fixture.grid.isAnySoundOn)
    _ = try fixture.opened("Silent", of: ["quiet"])
    #expect(!fixture.grid.hasSound && !fixture.grid.isAnySoundOn && !fixture.grid.isEverySoundOn)
}

@MainActor @Test func aSoundOfATileIsNoSoundOfAnOpenGroup() throws {
    let fixture = GridFixture()
    try fixture.sound(of: "c").toggle()
    _ = try fixture.opened(of: ["a", "b"])
    #expect(fixture.grid.hasSound && !fixture.grid.isAnySoundOn)
}

@MainActor @Test func aSoundOfAViewOfAnOpenGroupIsASoundThatIsOn() throws {
    let fixture = GridFixture()
    _ = try fixture.opened(of: ["a", "b"])
    try fixture.soundInGroup(of: "a").toggle()
    #expect(fixture.grid.isAnySoundOn && !fixture.grid.isEverySoundOn)
    try fixture.soundInGroup(of: "b").toggle()
    #expect(fixture.grid.isEverySoundOn)
}

@MainActor @Test func turningEverySoundOnTurnsOnTheViewsOfAnOpenGroupAlone() throws {
    let fixture = GridFixture()
    fixture.showTiles()
    _ = try fixture.opened(of: ["a", "b"])
    fixture.grid.turnEverySound(on: true)
    #expect(fixture.soundingInGroup == ["a", "b"])
    fixture.grid.leaveGroup()
    #expect(fixture.sounding == ["a", "b"])
}

@MainActor @Test func turningEverySoundOffTurnsOffTheViewsOfAnOpenGroupAlone() throws {
    let fixture = GridFixture()
    fixture.showTiles()
    try fixture.sound(of: "c").toggle()
    _ = try fixture.opened(of: ["a", "b"])
    try fixture.soundInGroup(of: "a").toggle()
    fixture.grid.turnEverySound(on: false)
    #expect(try !fixture.soundInGroup(of: "a").isOn && fixture.sound(of: "c").isOn)
    fixture.grid.leaveGroup()
    #expect(fixture.sounding == ["c"])
}

// A sheet over the views of an open group.

@MainActor @Test func aSheetOverAnOpenGroupStopsItsViews() throws {
    let fixture = GridFixture()
    _ = try fixture.opened(of: ["a", "b"])
    fixture.grid.sheet(covers: true)
    #expect(fixture.startedInGroup.isEmpty)
}

@MainActor @Test func theViewsOfAnOpenGroupRunAgainOnceTheSheetIsClosed() throws {
    let fixture = GridFixture()
    _ = try fixture.opened(of: ["a", "b"])
    fixture.grid.sheet(covers: true)
    fixture.grid.sheet(covers: false)
    #expect(fixture.startedInGroup == ["a", "b"] && fixture.started.isEmpty)
}

// The open group of a grid made in place of another.

@MainActor @Test func aGridMadeInPlaceOfAnotherKeepsTheViewsOfTheOpenGroup() async throws {
    let fixture = GridFixture()
    let id = try fixture.opened(of: ["a", "b"])
    await fixture.sessions(2)
    let views = try #require(fixture.grid.group?.tiles)
    let fresh = fixture.grid(of: ["a", "b", "c", "d", "e"])
    // Long enough for a session to close and another to open, were a view started again.
    try? await Task.sleep(for: .milliseconds(100))
    let after = try #require(fresh.group)
    #expect(after.id == id && after.tiles.count == 2 && fixture.grid.group == nil)
    #expect(zip(after.tiles, views).allSatisfy { $0 === $1 })
    #expect(after.tiles.allSatisfy { $0.view.phase == .connecting })
    #expect(fixture.record.opened.count == 2 && fixture.record.closes == 0)
}

@MainActor @Test func anOpenGroupLosesTheViewOfACameraThatTheNextGridLacks() throws {
    let fixture = GridFixture()
    _ = try fixture.opened(of: ["a", "b"])
    let views = try #require(fixture.grid.group?.tiles)
    let fresh = fixture.grid(of: ["a", "c"])
    #expect(fresh.group?.tiles.count == 1 && fresh.group?.tiles.first === views[0])
    #expect(views.map(\.view.phase) == [.connecting, .idle])
}

@MainActor @Test func anOpenGroupWhoseCamerasTheNextGridLacksIsLeft() throws {
    let fixture = GridFixture()
    fixture.showTiles()
    _ = try fixture.opened(of: ["a", "b"])
    let views = try #require(fixture.grid.group?.tiles)
    let fresh = fixture.grid(of: ["c", "d"])
    #expect(fresh.group == nil && views.map(\.view.phase) == [.idle, .idle])
    #expect(fresh.tiles.filter { $0.view.phase != .idle }.map(\.id) == ["c", "d"])
}

@MainActor @Test func aSoundOfAViewOfAGroupKeepsPlayingInTheGridThatTakesItsPlace() throws {
    let session = CountingSession()
    let fixture = GridFixture(session: session)
    _ = try fixture.opened(of: ["a", "b"])
    let sound = try fixture.soundInGroup(of: "a")
    sound.toggle()
    let fresh = fixture.grid(of: ["a", "b", "e"])
    #expect(fresh.group?.tiles.first?.sound === sound && sound.isOn)
    #expect(sound.view.phase == .connecting && session.takes == 1 && session.gives == 0)
}

@MainActor @Test func aViewOfACameraThatComesBackToAnOpenGroupWaitsToComeOnScreen() throws {
    let fixture = GridFixture()
    _ = try fixture.opened(of: ["a", "b"])
    let without = fixture.grid(of: ["a"])
    let with = fixture.grid(of: ["a", "b"], inPlaceOf: without)
    let views = try #require(with.group?.tiles)
    #expect(views.map(\.id) == ["a", "b"])
    #expect(views.map(\.view.phase) == [.connecting, .idle])
}

@MainActor @Test func aViewOfAGroupOfACameraWhoseNameChangedIsMadeAgain() throws {
    let fixture = GridFixture()
    _ = try fixture.opened(of: ["a", "b"])
    let views = try #require(fixture.grid.group?.tiles)
    let fresh = fixture.grid(of: ["a", "b"], names: ["b": "Back"])
    let after = try #require(fresh.group?.tiles)
    #expect(after.map(\.camera.name) == ["a", "Back"] && after[0] === views[0])
    #expect(after[1] !== views[1] && views[1].view.phase == .idle)
    #expect(after.map(\.view.phase) == [.connecting, .connecting])
}
