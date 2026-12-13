import Testing

@testable import IrisKit

// The scene of the grid from whether the app is seen, which is what a Mac tells its grid.
// What the grid does in each scene is in the tests of the grid, of its sounds, and of its
// groups.

@Test func anAppThatIsSeenHasAnActiveScene() {
    #expect(LiveGrid.Scene(seen: true) == .active)
}

@Test func anAppThatIsNotSeenHasASceneInTheBackground() {
    #expect(LiveGrid.Scene(seen: false) == .background)
}
