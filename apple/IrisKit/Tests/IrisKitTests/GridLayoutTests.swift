import Foundation
import IrisFFI
import Testing

@testable import IrisKit

/// The ids of the tiles of the grid of `fixture`, in their order.
@MainActor private func ids(_ fixture: GridFixture) -> [String] {
    fixture.grid.tiles.map(\.id)
}

// The order of the owner.

@MainActor @Test func theTilesOfAGridStandInTheOrderOfTheOwner() throws {
    let fixture = GridFixture(layout: try GridFixture.layout(order: ["c", "a"]))
    #expect(ids(fixture) == ["c", "a", "b", "d"])
}

@MainActor @Test func aGridListsItsCamerasInTheOrderOfTheOwner() throws {
    let fixture = GridFixture(layout: try GridFixture.layout(order: ["d", "z", "b"]))
    #expect(fixture.grid.cameras.map(\.id) == ["d", "b", "a", "c"])
}

@MainActor @Test func aCameraThatIsListedTwiceHasOneTile() {
    #expect(ids(GridFixture(["a", "b", "a"])) == ["a", "b"])
}

@MainActor @Test func aGridHoldsTheLayoutItWasMadeWith() throws {
    let layout = try GridFixture.layout(order: ["c", "a"])
    #expect(GridFixture(layout: layout).grid.layout == layout)
}

@MainActor @Test func theCapCountsTheTilesInTheOrderOfTheOwner() throws {
    let fixture = GridFixture(layout: try GridFixture.layout(order: ["d", "c"]), cap: 2)
    fixture.showTiles()
    #expect(fixture.started == ["d", "c"])
}

@MainActor @Test func aTilePastTheCapInTheOrderOfTheOwnerIsOverIt() throws {
    let fixture = GridFixture(layout: try GridFixture.layout(order: ["d", "c"]), cap: 2)
    fixture.showTiles()
    #expect(fixture.grid.isOverTheCap("a") && !fixture.grid.isOverTheCap("d"))
}

// A change of the order.

@MainActor @Test func movingACameraReordersTheTiles() {
    let fixture = GridFixture()
    fixture.grid.moveCameras(fromOffsets: [3], toOffset: 0)
    #expect(ids(fixture) == ["d", "a", "b", "c"])
}

@MainActor @Test func movingACameraMovesTheRowsOfTheOrderOfTheOwner() throws {
    let fixture = GridFixture(layout: try GridFixture.layout(order: ["c", "a"]))
    fixture.grid.moveCameras(fromOffsets: [0], toOffset: 4)
    #expect(ids(fixture) == ["a", "b", "d", "c"])
}

@MainActor @Test func aMoveOfACameraIsKept() {
    let fixture = GridFixture()
    fixture.grid.moveCameras(fromOffsets: [3], toOffset: 0)
    #expect(fixture.saved == [fixture.grid.layout])
    #expect(fixture.saved.last?.order == ["d", "a", "b", "c"])
}

@MainActor @Test func movingACameraKeepsEachTileThatWasMade() {
    let fixture = GridFixture()
    let before = fixture.grid.tiles
    fixture.grid.moveCameras(fromOffsets: [3], toOffset: 0)
    let after = fixture.grid.tiles
    #expect(after.count == 4 && after.allSatisfy { tile in before.contains { $0 === tile } })
}

@MainActor @Test func aTileThatStaysOnScreenThroughAMoveKeepsItsSession() async {
    let fixture = GridFixture()
    fixture.showTiles()
    await fixture.sessions(4)
    fixture.grid.moveCameras(fromOffsets: [3], toOffset: 0)
    // Long enough for a session to close and another to open, were a tile started again.
    try? await Task.sleep(for: .milliseconds(100))
    #expect(fixture.started == ["d", "a", "b", "c"])
    #expect(fixture.record.opened.count == 4 && fixture.record.closes == 0)
}

@MainActor @Test func aCameraMovedPastTheCapStopsForTheOneThatTakesItsPlace() {
    let fixture = GridFixture(cap: 2)
    fixture.showTiles()
    #expect(fixture.started == ["a", "b"])
    fixture.grid.moveCameras(fromOffsets: [0], toOffset: 4)
    #expect(fixture.started == ["b", "c"] && fixture.grid.isOverTheCap("a"))
}

// The groups.

@MainActor @Test func aGridOfAnOwnerWhoMadeNoGroupListsNone() {
    let fixture = GridFixture()
    #expect(fixture.grid.groups.isEmpty && fixture.grid.openable.isEmpty)
}

@MainActor @Test func aGroupThatIsAddedIsKeptWithItsName() throws {
    let fixture = GridFixture()
    let id = try fixture.grid.addGroup(named: " Outside ")
    #expect(fixture.grid.layout.group(id)?.name == "Outside")
    #expect(fixture.saved == [fixture.grid.layout])
}

@MainActor @Test func aGroupNameThatIsRefusedReachesTheCaller() throws {
    let fixture = GridFixture()
    try fixture.grid.addGroup(named: "Outside")
    #expect(throws: CameraLayout.NameRefusal.empty) {
        try fixture.grid.addGroup(named: "  ")
    }
    #expect(throws: CameraLayout.NameRefusal.taken) {
        try fixture.grid.addGroup(named: "outside")
    }
}

@MainActor @Test func aGroupNameThatIsRefusedKeepsNothing() {
    let fixture = GridFixture()
    #expect(throws: CameraLayout.NameRefusal.empty) {
        try fixture.grid.addGroup(named: "")
    }
    #expect(fixture.saved.isEmpty && fixture.grid.layout == CameraLayout())
}

@MainActor @Test func aGroupThatIsRenamedIsKeptUnderItsName() throws {
    let fixture = GridFixture()
    let id = try fixture.grid.addGroup(named: "Outside")
    try fixture.grid.renameGroup(id, to: "Garden")
    #expect(fixture.grid.groups.map(\.name) == ["Garden"])
    #expect(fixture.saved.count == 2 && fixture.saved.last == fixture.grid.layout)
}

@MainActor @Test func aRenameThatIsRefusedReachesTheCallerWithNothingKept() throws {
    let fixture = GridFixture()
    try fixture.grid.addGroup(named: "Outside")
    let id = try fixture.grid.addGroup(named: "Night")
    #expect(throws: CameraLayout.NameRefusal.taken) {
        try fixture.grid.renameGroup(id, to: "OUTSIDE")
    }
    #expect(fixture.saved.count == 2 && fixture.grid.groups.map(\.name) == ["Outside", "Night"])
}

@MainActor @Test func aGroupThatIsRemovedIsKeptAsRemoved() throws {
    let fixture = GridFixture()
    let id = try fixture.grid.addGroup(named: "Outside")
    fixture.grid.removeGroup(id)
    #expect(fixture.grid.groups.isEmpty)
    #expect(fixture.saved.count == 2 && fixture.saved.last?.groups.isEmpty == true)
}

@MainActor @Test func aMoveOfAGroupIsKept() throws {
    let fixture = GridFixture()
    try fixture.grid.addGroup(named: "Outside")
    try fixture.grid.addGroup(named: "Night")
    fixture.grid.moveGroups(fromOffsets: [1], toOffset: 0)
    #expect(fixture.grid.groups.map(\.name) == ["Night", "Outside"])
    #expect(fixture.saved.count == 3 && fixture.saved.last == fixture.grid.layout)
}

@MainActor @Test func aCameraPutInAGroupIsKeptThere() throws {
    let fixture = GridFixture()
    let id = try fixture.grid.addGroup(named: "Outside")
    fixture.grid.put("b", in: id)
    #expect(fixture.grid.layout.isMember("b", of: id))
    #expect(fixture.saved.count == 2 && fixture.saved.last?.isMember("b", of: id) == true)
}

@MainActor @Test func aCameraTakenOutOfAGroupIsKeptOutOfIt() throws {
    let fixture = GridFixture()
    let id = try fixture.group(of: ["a", "b"])
    fixture.grid.take("b", from: id)
    #expect(!fixture.grid.layout.isMember("b", of: id))
    #expect(fixture.saved.count == 4 && fixture.saved.last?.isMember("b", of: id) == false)
}

@MainActor @Test func aMoveInAGroupIsKept() throws {
    let fixture = GridFixture()
    let id = try fixture.group(of: ["a", "b", "c"])
    fixture.grid.moveCameras(in: id, fromOffsets: [2], toOffset: 0)
    #expect(fixture.grid.layout.group(id)?.cameras == ["c", "a", "b"])
    #expect(fixture.saved.last == fixture.grid.layout)
}

@MainActor @Test func aMoveInAGroupMovesTheRowsThatTheGridListsForIt() throws {
    let fixture = GridFixture()
    let id = try fixture.group(of: ["a", "z", "b", "c"])
    // The rows are a, b, c: the last goes first.
    fixture.grid.moveCameras(in: id, fromOffsets: [2], toOffset: 0)
    #expect(fixture.grid.cameras(in: id).map(\.id) == ["c", "a", "b"])
    #expect(fixture.grid.layout.group(id)?.cameras == ["c", "z", "a", "b"])
}

@MainActor @Test func aGridListsTheCamerasOfAGroupInTheOrderOfTheGroup() throws {
    let fixture = GridFixture(layout: try GridFixture.layout(order: ["c", "a"]))
    let id = try fixture.group(of: ["d", "a", "c"])
    #expect(fixture.grid.cameras(in: id).map(\.id) == ["d", "a", "c"])
}

@MainActor @Test func aGridListsNoCameraOfAGroupThatTheDaemonDoesNotList() throws {
    let fixture = GridFixture()
    let id = try fixture.group(of: ["b", "z", "a"])
    #expect(fixture.grid.cameras(in: id) == [fixture.grid.cameras[1], fixture.grid.cameras[0]])
}

@MainActor @Test func aGridListsNoCameraOfAGroupThatTheLayoutLacks() {
    #expect(GridFixture().grid.cameras(in: UUID()).isEmpty)
}

@MainActor @Test func aCameraPutInAGroupIsListedAfterTheOthersOfTheGroup() throws {
    let fixture = GridFixture()
    let id = try fixture.group(of: ["c", "d"])
    fixture.grid.put("a", in: id)
    #expect(fixture.grid.cameras(in: id).map(\.id) == ["c", "d", "a"])
}

@MainActor @Test func aGridListsEachGroupWithTheCountOfTheCamerasItShows() throws {
    let fixture = GridFixture()
    let outside = try fixture.group("Outside", of: ["a", "c", "z"])
    let night = try fixture.group("Night", of: [])
    #expect(
        fixture.grid.groups == [
            LiveGrid.ListedGroup(id: outside, name: "Outside", count: 2),
            LiveGrid.ListedGroup(id: night, name: "Night", count: 0),
        ])
}

@MainActor @Test func aGroupThatShowsNoCameraIsNotOfferedToOpen() throws {
    let fixture = GridFixture()
    let outside = try fixture.group("Outside", of: ["a"])
    _ = try fixture.group("Night", of: ["z"])
    _ = try fixture.group("Empty", of: [])
    #expect(fixture.grid.openable.map(\.id) == [outside])
}
