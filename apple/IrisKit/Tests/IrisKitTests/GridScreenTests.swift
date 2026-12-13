import Testing

@testable import IrisKit

// A view that comes on screen, or leaves it, while a group or a focus lies over it. The grid
// notes it, and settles by it once the view is seen again.

@MainActor @Test func aTileThatLeavesTheScreenBehindAGroupDoesNotRunOnceTheGroupIsLeft() throws {
    let fixture = GridFixture()
    fixture.showTiles()
    _ = try fixture.opened(of: ["a", "b"])
    fixture.grid.disappeared("c")
    fixture.grid.leaveGroup()
    #expect(fixture.started == ["a", "b", "d"])
}

@MainActor @Test func aTileThatComesOnScreenBehindAGroupRunsOnceTheGroupIsLeft() throws {
    let fixture = GridFixture()
    _ = try fixture.opened(of: ["a", "b"])
    fixture.grid.appeared("c")
    fixture.grid.leaveGroup()
    #expect(fixture.started == ["c"])
}

@MainActor @Test func aTileThatLeavesTheScreenBehindAFocusDoesNotRunOnceTheFocusIsLeft() {
    let fixture = GridFixture()
    fixture.showTiles()
    fixture.grid.focus("a")
    fixture.grid.disappeared("c")
    fixture.grid.unfocus()
    #expect(fixture.started == ["a", "b", "d"])
}

@MainActor @Test func aTileThatComesOnScreenBehindAFocusRunsOnceTheFocusIsLeft() {
    let fixture = GridFixture()
    fixture.grid.focus("a")
    fixture.grid.appeared("c")
    #expect(fixture.grid.focused != nil && fixture.started.isEmpty)
    fixture.grid.unfocus()
    #expect(fixture.started == ["c"])
}

@MainActor @Test func aViewOfAGroupThatLeavesTheScreenBehindAFocusDoesNotRunAfterIt() throws {
    let fixture = GridFixture()
    let id = try fixture.opened(of: ["a", "b"])
    fixture.grid.focus("a")
    fixture.grid.disappeared("b", in: id)
    fixture.grid.unfocus()
    #expect(fixture.grid.group?.id == id && fixture.startedInGroup == ["a"])
}
