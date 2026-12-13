import Foundation
import IrisFFI
import QuartzCore
import Synchronization
import Testing

@testable import IrisKit

/// A camera of these tests. The camera `quiet` has no sound, and every other has.
private func camera(_ id: String) -> Camera {
    Camera(id: id, name: id, provisioned: false, hasAudio: id != "quiet")
}

/// A view of the stream `kind` of `camera` over a session that waits, so that a started view
/// stays started.
@MainActor private func view(_ camera: Camera, _ kind: StreamKind) -> LiveView? {
    guard
        let origin = try? ApiOrigin.parse(text: "https://nvr.example:8443"),
        let bearer = Bearer("sentinel-token"),
        let feed = try? LiveFeed(
            origin: origin, camera: camera.id, kind: kind, bearer: bearer,
            sockets: ScriptedSockets([], record: Record(), held: true), pause: { _ in })
    else {
        return nil
    }
    return LiveView(feed: feed, taker: LivePicture(sink: FakeSink()))
}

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

/// A grid of the cameras `a`, `b`, `c`, and `quiet`, with `cap` tiles at once. Each view of
/// a camera with sound has a sound, over `session`.
@MainActor private func grid(
    cap: Int = 16, session: any AudioSession = CountingSession(),
    recordings: @escaping (Camera) -> Playback? = { _ in nil }
) -> LiveGrid {
    LiveGrid(
        cameras: ["a", "b", "c", "quiet"].map(camera), cap: cap,
        make: { camera, kind in
            guard let picture = view(camera, kind) else {
                return nil
            }
            let sound = camera.hasAudio ? view(camera, .audio) : nil
            return LiveTile(
                camera: camera, kind: kind, view: picture, layer: CALayer(),
                sound: sound.map { SoundSwitch(view: $0, session: session) },
                pictureInPicture: PictureInPicture(
                    floating: kind == .main ? FakeFloating() : nil))
        }, recordings: recordings)
}

/// A grid whose four tiles are on screen.
@MainActor private func shown(
    cap: Int = 16, session: any AudioSession = CountingSession(),
    recordings: @escaping (Camera) -> Playback? = { _ in nil }
) -> LiveGrid {
    let grid = grid(cap: cap, session: session, recordings: recordings)
    for tile in grid.tiles {
        grid.appeared(tile.id)
    }
    return grid
}

/// The sound of the tile of the camera `id` of `grid`.
@MainActor private func sound(of id: String, in grid: LiveGrid) throws -> SoundSwitch {
    try #require(grid.tiles.first { $0.id == id }?.sound)
}

/// The ids of the tiles of `grid` whose sounds play: their audio feeds run.
@MainActor private func sounding(_ grid: LiveGrid) -> [String] {
    grid.tiles.filter { $0.sound.map { $0.view.phase != .idle } ?? false }.map(\.id)
}

/// The ids of the tiles of `grid` whose sounds are on.
@MainActor private func switchedOn(_ grid: LiveGrid) -> [String] {
    grid.tiles.filter { $0.sound?.isOn == true }.map(\.id)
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

@MainActor @Test func theSoundOfEveryTileIsOffAtFirst() {
    let grid = shown()
    #expect(switchedOn(grid).isEmpty && sounding(grid).isEmpty)
}

@MainActor @Test func aTileWhoseSoundIsOffRunsNoAudioFeed() throws {
    let session = CountingSession()
    let grid = shown(session: session)
    #expect(grid.tiles.allSatisfy { $0.view.phase == .connecting })
    #expect(try sound(of: "b", in: grid).view.phase == .idle && session.takes == 0)
}

@MainActor @Test func aSoundTurnedOnInATileThatRunsPlays() throws {
    let grid = shown()
    try sound(of: "b", in: grid).toggle()
    #expect(sounding(grid) == ["b"])
}

@MainActor @Test func theSoundsOfSeveralTilesPlayAtOnce() throws {
    let grid = shown()
    try sound(of: "a", in: grid).toggle()
    try sound(of: "c", in: grid).toggle()
    #expect(sounding(grid) == ["a", "c"])
}

@MainActor @Test func aSoundTurnedOffInATileStopsItsFeed() throws {
    let grid = shown()
    try sound(of: "b", in: grid).toggle()
    try sound(of: "b", in: grid).toggle()
    #expect(sounding(grid).isEmpty)
}

@MainActor @Test func aSoundTurnedOnInATileThatIsNotOnScreenWaits() throws {
    let grid = grid()
    try sound(of: "b", in: grid).toggle()
    #expect(switchedOn(grid) == ["b"] && sounding(grid).isEmpty)
}

@MainActor @Test func aSoundThatIsOnPlaysOnceItsTileComesOnScreen() throws {
    let grid = grid()
    try sound(of: "b", in: grid).toggle()
    grid.appeared("b")
    #expect(sounding(grid) == ["b"])
}

@MainActor @Test func aTileThatLeavesTheScreenStopsItsSound() throws {
    let grid = shown()
    try sound(of: "b", in: grid).toggle()
    grid.disappeared("b")
    #expect(sounding(grid).isEmpty)
}

@MainActor @Test func aTileThatLeavesTheScreenLeavesItsSoundOn() throws {
    let grid = shown()
    try sound(of: "b", in: grid).toggle()
    grid.disappeared("b")
    #expect(switchedOn(grid) == ["b"])
}

@MainActor @Test func aTileThatComesBackOnScreenPlaysItsSoundAgain() throws {
    let grid = shown()
    try sound(of: "b", in: grid).toggle()
    grid.disappeared("b")
    grid.appeared("b")
    #expect(sounding(grid) == ["b"])
}

@MainActor @Test func aTilePastTheCapPlaysNoSound() throws {
    let grid = shown(cap: 2)
    try sound(of: "c", in: grid).toggle()
    #expect(switchedOn(grid) == ["c"] && sounding(grid).isEmpty)
}

@MainActor @Test func aTilePastTheCapPlaysItsSoundOnceOneBeforeItLeaves() throws {
    let grid = shown(cap: 2)
    try sound(of: "c", in: grid).toggle()
    grid.disappeared("a")
    #expect(sounding(grid) == ["c"])
}

@MainActor @Test func aFocusStopsTheSoundsOfTheTiles() throws {
    let grid = shown()
    try sound(of: "a", in: grid).toggle()
    try sound(of: "b", in: grid).toggle()
    grid.focus("c")
    #expect(switchedOn(grid) == ["a", "b"] && sounding(grid).isEmpty)
}

@MainActor @Test func leavingAFocusPlaysTheSoundsOfTheTilesAgain() throws {
    let grid = shown()
    try sound(of: "a", in: grid).toggle()
    try sound(of: "b", in: grid).toggle()
    grid.focus("c")
    grid.unfocus()
    #expect(sounding(grid) == ["a", "b"])
}

@MainActor @Test func aSoundTurnedOnBehindAFocusWaitsForTheGrid() throws {
    let grid = shown()
    grid.focus("c")
    try sound(of: "a", in: grid).toggle()
    #expect(switchedOn(grid) == ["a"] && sounding(grid).isEmpty)
}

@MainActor @Test func recordingsStopTheSoundsOfTheTiles() throws {
    let grid = shown(recordings: playback)
    try sound(of: "a", in: grid).toggle()
    grid.openRecordings(of: "b")
    #expect(grid.playback != nil && switchedOn(grid) == ["a"] && sounding(grid).isEmpty)
}

@MainActor @Test func leavingTheRecordingsPlaysTheSoundsOfTheTilesAgain() throws {
    let grid = shown(recordings: playback)
    try sound(of: "a", in: grid).toggle()
    grid.openRecordings(of: "b")
    grid.leaveRecordings()
    #expect(sounding(grid) == ["a"])
}

@MainActor @Test func theBackgroundStopsTheSoundsOfTheTiles() throws {
    let grid = shown()
    try sound(of: "a", in: grid).toggle()
    grid.moved(to: .background)
    #expect(switchedOn(grid) == ["a"] && sounding(grid).isEmpty)
}

@MainActor @Test func theSoundsOfTheTilesPlayAgainOnceTheSceneIsActive() throws {
    let grid = shown()
    try sound(of: "a", in: grid).toggle()
    grid.moved(to: .background)
    grid.moved(to: .active)
    #expect(sounding(grid) == ["a"])
}

@MainActor @Test func aSceneThatIsInactiveLeavesTheSoundsOfTheTilesPlaying() throws {
    let grid = shown()
    try sound(of: "a", in: grid).toggle()
    grid.moved(to: .inactive)
    #expect(sounding(grid) == ["a"])
}

@MainActor @Test func aClosedGridTurnsTheSoundOfEveryTileOff() throws {
    let grid = shown()
    try sound(of: "a", in: grid).toggle()
    try sound(of: "c", in: grid).toggle()
    grid.close()
    #expect(switchedOn(grid).isEmpty && sounding(grid).isEmpty)
}

@MainActor @Test func aClosedGridTurnsOffASoundThatWaitedBehindAFocus() throws {
    let grid = shown()
    try sound(of: "a", in: grid).toggle()
    grid.focus("c")
    grid.close()
    #expect(switchedOn(grid).isEmpty && sounding(grid).isEmpty)
}

@MainActor @Test func aSoundTurnedOnInAClosedGridDoesNotPlay() throws {
    let grid = shown()
    grid.close()
    try sound(of: "a", in: grid).toggle()
    grid.appeared("a")
    #expect(sounding(grid).isEmpty)
}

@MainActor @Test func aSoundOfATileThatPlaysTakesTheAudioOfTheDevice() throws {
    let session = CountingSession()
    let grid = shown(session: session)
    try sound(of: "a", in: grid).toggle()
    #expect(session.takes == 1 && session.gives == 0)
}

@MainActor @Test func aSoundOfATileThatIsStoppedGivesTheAudioBack() throws {
    let session = CountingSession()
    let grid = shown(session: session)
    try sound(of: "a", in: grid).toggle()
    grid.disappeared("a")
    #expect(session.takes == 1 && session.gives == 1)
}

@MainActor @Test func twoTilesThatSoundKeepTheAudioWhenOneStops() throws {
    let session = HoldingSession()
    let grid = shown(session: session)
    try sound(of: "a", in: grid).toggle()
    try sound(of: "b", in: grid).toggle()
    try sound(of: "a", in: grid).toggle()
    #expect(session.wanted == .playing)
}

@MainActor @Test func theAudioIsGivenBackOnceTheLastTileStopsItsSound() throws {
    let session = HoldingSession()
    let grid = shown(session: session)
    try sound(of: "a", in: grid).toggle()
    try sound(of: "b", in: grid).toggle()
    try sound(of: "a", in: grid).toggle()
    try sound(of: "b", in: grid).toggle()
    #expect(session.wanted == .inactive)
}

@MainActor @Test func theTilesBehindAFocusHoldNoAudioOfTheDevice() throws {
    let session = HoldingSession()
    let grid = shown(session: session)
    try sound(of: "a", in: grid).toggle()
    try sound(of: "b", in: grid).toggle()
    grid.focus("c")
    #expect(session.wanted == .inactive)
}

@MainActor @Test func aFocusThatSilencesItsSoundBehindSoundingTilesGivesTheAudioBack() throws {
    let session = HoldingSession()
    let grid = shown(session: session)
    try sound(of: "a", in: grid).toggle()
    try sound(of: "b", in: grid).toggle()
    grid.focus("a")
    #expect(session.wanted == .playing)
    grid.focused?.sound?.toggle()
    #expect(session.wanted == .inactive)
}

@MainActor @Test func theFocusOfACameraWhoseTileSoundsStartsWithItsSoundOn() throws {
    let grid = shown()
    try sound(of: "b", in: grid).toggle()
    grid.focus("b")
    #expect(grid.focused?.sound?.isOn == true)
}

@MainActor @Test func theFocusOfACameraWhoseTileSoundsPlaysItsSound() throws {
    let grid = shown()
    try sound(of: "b", in: grid).toggle()
    grid.focus("b")
    #expect(grid.focused?.sound?.view.phase == .connecting)
}

@MainActor @Test func theFocusOfACameraWhoseTileIsSilentStartsWithItsSoundOff() throws {
    let grid = shown()
    try sound(of: "a", in: grid).toggle()
    grid.focus("b")
    #expect(grid.focused?.sound?.isOn == false)
}

@MainActor @Test func aFocusMadeInTheBackgroundTakesNoAudioForItsSound() throws {
    let session = CountingSession()
    let grid = shown(session: session)
    try sound(of: "b", in: grid).toggle()
    grid.moved(to: .background)
    grid.focus("b")
    let focus = try #require(grid.focused?.sound)
    #expect(focus.isOn && focus.view.phase == .idle && session.takes == 1)
}

@MainActor @Test func aFocusMadeInTheBackgroundPlaysItsSoundOnceTheSceneIsActive() throws {
    let grid = shown()
    try sound(of: "b", in: grid).toggle()
    grid.moved(to: .background)
    grid.focus("b")
    grid.moved(to: .active)
    #expect(grid.focused?.sound?.view.phase == .connecting)
}

@MainActor @Test func aSoundTurnedOffInTheFocusIsOffInItsTileOnceTheFocusIsLeft() throws {
    let grid = shown()
    try sound(of: "a", in: grid).toggle()
    try sound(of: "b", in: grid).toggle()
    grid.focus("b")
    grid.focused?.sound?.toggle()
    grid.unfocus()
    #expect(switchedOn(grid) == ["a"] && sounding(grid) == ["a"])
}

@MainActor @Test func aSoundTurnedOnInTheFocusIsOnInItsTileOnceTheFocusIsLeft() throws {
    let grid = shown()
    grid.focus("b")
    grid.focused?.sound?.toggle()
    grid.unfocus()
    #expect(switchedOn(grid) == ["b"] && sounding(grid) == ["b"])
}

@MainActor @Test func aSoundTurnedOnInTheFocusWaitsInItsTileWhileTheFocusLasts() throws {
    let grid = shown()
    grid.focus("b")
    grid.focused?.sound?.toggle()
    #expect(switchedOn(grid).isEmpty && sounding(grid).isEmpty)
}

@MainActor @Test func aFocusThatIsLeftForAnotherGivesItsSoundToItsTile() throws {
    let grid = shown()
    grid.focus("b")
    grid.focused?.sound?.toggle()
    grid.focus("c")
    #expect(switchedOn(grid) == ["b"] && grid.focused?.sound?.isOn == false)
}

@MainActor @Test func aFocusWhoseSoundWasNotTouchedLeavesItsTileAsItWas() throws {
    let grid = shown()
    try sound(of: "b", in: grid).toggle()
    grid.focus("b")
    grid.unfocus()
    grid.focus("a")
    grid.unfocus()
    #expect(switchedOn(grid) == ["b"] && sounding(grid) == ["b"])
}

@MainActor @Test func aFocusOfACameraWithoutSoundChangesNoSound() throws {
    let grid = shown()
    try sound(of: "a", in: grid).toggle()
    grid.focus("quiet")
    grid.unfocus()
    #expect(switchedOn(grid) == ["a"] && sounding(grid) == ["a"])
}

@MainActor @Test func theAudioIsGivenBackOnceAFocusThatSilencedItsCameraIsLeft() throws {
    let session = HoldingSession()
    let grid = shown(session: session)
    try sound(of: "b", in: grid).toggle()
    grid.focus("b")
    grid.focused?.sound?.toggle()
    grid.unfocus()
    #expect(session.wanted == .inactive)
}

@MainActor @Test func leavingAFocusThatSoundsWithItsTileTurnsTheSoundOfTheFocusOff() throws {
    let grid = shown()
    try sound(of: "b", in: grid).toggle()
    grid.focus("b")
    let focus = try #require(grid.focused?.sound)
    grid.unfocus()
    #expect(!focus.isOn && focus.view.phase == .idle)
}

@MainActor @Test func aGridWithACameraThatHasSoundHasSound() {
    #expect(grid().hasSound)
}

@MainActor @Test func aGridOfCamerasWithoutSoundHasNone() {
    let grid = LiveGrid(cameras: [camera("quiet")], cap: 16) { camera, kind in
        view(camera, kind).map {
            LiveTile(camera: camera, kind: kind, view: $0, layer: CALayer())
        }
    }
    #expect(!grid.hasSound && !grid.isAnySoundOn && !grid.isEverySoundOn)
}

@MainActor @Test func noSoundOfAGridIsOnAtFirst() {
    let grid = grid()
    #expect(!grid.isAnySoundOn && !grid.isEverySoundOn)
}

@MainActor @Test func oneSoundThatIsOnIsNotEverySound() throws {
    let grid = grid()
    try sound(of: "b", in: grid).toggle()
    #expect(grid.isAnySoundOn && !grid.isEverySoundOn)
}

@MainActor @Test func everySoundIsOnOnceEachTileWithSoundHasItOn() throws {
    let grid = grid()
    for id in ["a", "b", "c"] {
        try sound(of: id, in: grid).toggle()
    }
    #expect(grid.isAnySoundOn && grid.isEverySoundOn)
}

@MainActor @Test func turningEverySoundOnTurnsOnEachTileThatHasOne() {
    let grid = shown()
    grid.turnEverySound(on: true)
    #expect(switchedOn(grid) == ["a", "b", "c"] && grid.isEverySoundOn)
}

@MainActor @Test func turningEverySoundOnPlaysTheSoundsOfTheTilesThatRun() {
    let grid = grid()
    grid.appeared("a")
    grid.appeared("c")
    grid.turnEverySound(on: true)
    #expect(sounding(grid) == ["a", "c"])
}

@MainActor @Test func turningEverySoundOnLeavesOnASoundThatWasOn() throws {
    let grid = shown()
    try sound(of: "b", in: grid).toggle()
    grid.turnEverySound(on: true)
    #expect(sounding(grid) == ["a", "b", "c"])
}

@MainActor @Test func turningEverySoundOffTurnsOffEachThatWasOn() throws {
    let grid = shown()
    try sound(of: "a", in: grid).toggle()
    try sound(of: "c", in: grid).toggle()
    grid.turnEverySound(on: false)
    #expect(switchedOn(grid).isEmpty && sounding(grid).isEmpty && !grid.isAnySoundOn)
}

@MainActor @Test func turningEverySoundOffGivesTheAudioBack() {
    let session = HoldingSession()
    let grid = shown(session: session)
    grid.turnEverySound(on: true)
    #expect(session.wanted == .playing)
    grid.turnEverySound(on: false)
    #expect(session.wanted == .inactive)
}

@MainActor @Test func everySoundOfAClosedGridStaysOff() {
    let grid = shown()
    grid.close()
    grid.turnEverySound(on: true)
    #expect(switchedOn(grid).isEmpty && sounding(grid).isEmpty)
}

// A sound whose stream has no feed.

@MainActor @Test func aGridWhoseOnlySoundHasNoFeedOffersNoSoundOfAll() async throws {
    let fixture = GridFixture(["a", "quiet"], refused: ["a"])
    fixture.showTiles()
    try await fixture.noFeed(of: "a")
    #expect(!fixture.grid.hasSound)
    fixture.grid.turnEverySound(on: true)
    #expect(!fixture.grid.isAnySoundOn && !fixture.grid.isEverySoundOn)
}

@MainActor @Test func everySoundIsOnOnceEachSoundThatHasAFeedIsOn() async throws {
    let fixture = GridFixture(["a", "b"], refused: ["a"])
    fixture.showTiles()
    try await fixture.noFeed(of: "a")
    #expect(fixture.grid.hasSound && !fixture.grid.isEverySoundOn)
    fixture.grid.turnEverySound(on: true)
    #expect(try fixture.sound(of: "b").isOn && fixture.grid.isEverySoundOn)
}

@MainActor @Test func aViewOfAGroupThatIsMadeAgainKeepsASoundThatItsTileCannotTake() async throws {
    let fixture = GridFixture(["a", "b", "c", "d", "e"], refused: ["a"])
    fixture.showTiles()
    try await fixture.noFeed(of: "a")
    let id = try fixture.opened(of: ["a", "b", "c", "d"])
    try fixture.soundInGroup(of: "a").toggle()
    #expect(fixture.soundingInGroup == ["a"])
    fixture.grid.put("e", in: id)
    #expect(fixture.grid.group?.stream == .sub && fixture.members.count == 9)
    #expect(try fixture.soundInGroup(of: "a").isOn && fixture.soundingInGroup == ["a"])
}

// The sound of a view of a group under the cap.

@MainActor @Test func aViewOfAGroupPastTheCapPlaysNoSound() throws {
    let fixture = GridFixture(cap: 2)
    _ = try fixture.opened(of: ["a", "b", "c"])
    try fixture.soundInGroup(of: "c").toggle()
    #expect(try fixture.soundInGroup(of: "c").isOn && fixture.soundingInGroup.isEmpty)
}

// What a grid shows, and what a grid made in its place shows again.

@MainActor @Test func theSoundsThatAGridShowsAreThoseOfItsTilesWhileNoGroupIsOpen() throws {
    let fixture = GridFixture()
    try fixture.sound(of: "a").toggle()
    try fixture.sound(of: "c").toggle()
    #expect(fixture.grid.showing == LiveGrid.Showing(group: nil, sounding: ["a", "c"]))
}

@MainActor @Test func aSoundTurnedOffInAViewOfAGroupIsNotAmongTheSoundsThatAGridShows() throws {
    let fixture = GridFixture()
    try fixture.sound(of: "a").toggle()
    try fixture.sound(of: "c").toggle()
    let id = try fixture.opened(of: ["a", "b"])
    try fixture.soundInGroup(of: "a").toggle()
    try fixture.soundInGroup(of: "b").toggle()
    // The tile of a camera keeps what it had while a view of the group lies over it.
    #expect(try fixture.sound(of: "a").isOn && !fixture.sound(of: "b").isOn)
    #expect(fixture.grid.showing == LiveGrid.Showing(group: id, sounding: ["b", "c"]))
}

@MainActor @Test func aSoundTurnedOnInAFocusIsAmongTheSoundsThatAGridShows() throws {
    let fixture = GridFixture()
    fixture.showTiles()
    fixture.grid.focus("b")
    fixture.grid.focused?.sound?.toggle()
    #expect(try !fixture.sound(of: "b").isOn)
    #expect(fixture.grid.showing == LiveGrid.Showing(group: nil, sounding: ["b"]))
}

@MainActor @Test func aSoundTurnedOffInAFocusOverAGroupIsNotAmongTheSoundsThatAGridShows() throws {
    let fixture = GridFixture()
    try fixture.sound(of: "a").toggle()
    try fixture.sound(of: "b").toggle()
    let id = try fixture.opened(of: ["a", "b"])
    fixture.grid.focus("a")
    fixture.grid.focused?.sound?.toggle()
    #expect(try fixture.soundInGroup(of: "a").isOn && fixture.sound(of: "a").isOn)
    #expect(fixture.grid.showing == LiveGrid.Showing(group: id, sounding: ["b"]))
}

@MainActor @Test func aCameraWhoseViewInAGroupHasNoSoundShowsTheSoundOfItsTile() throws {
    let fixture = GridFixture(silent: ["a"])
    try fixture.sound(of: "a").toggle()
    let id = try fixture.opened(of: ["a", "b"])
    #expect(fixture.grid.showing == LiveGrid.Showing(group: id, sounding: ["a"]))
}

@MainActor @Test func aCameraWhoseFocusedViewHasNoSoundShowsTheSoundOfItsTile() throws {
    let fixture = GridFixture(mute: ["a"])
    try fixture.sound(of: "a").toggle()
    fixture.grid.focus("a")
    #expect(fixture.grid.focused?.sound == nil)
    #expect(fixture.grid.showing == LiveGrid.Showing(group: nil, sounding: ["a"]))
}

@MainActor @Test func aClosedGridShowsNothing() throws {
    let fixture = GridFixture()
    try fixture.sound(of: "a").toggle()
    _ = try fixture.opened(of: ["a", "b"])
    fixture.grid.close()
    #expect(fixture.grid.showing == LiveGrid.Showing(group: nil, sounding: []))
}

@MainActor @Test func aGridThatShowsAgainTurnsOnOnlyTheSoundsThatCanPlay() async throws {
    let fixture = GridFixture(["a", "b", "c", "quiet"], refused: ["a"])
    fixture.showTiles()
    try await fixture.noFeed(of: "a")
    fixture.grid.show(
        again: LiveGrid.Showing(group: nil, sounding: ["a", "b", "quiet", "gone"]))
    #expect(try !fixture.sound(of: "a").isOn && fixture.sound(of: "b").isOn)
    #expect(fixture.grid.tiles.filter { $0.sound?.isOn == true }.map(\.id) == ["b"])
    #expect(fixture.grid.showing == LiveGrid.Showing(group: nil, sounding: ["b"]))
}

@MainActor @Test func aSoundThatAGridShowsAgainPlaysOnceItsTileComesOnScreen() throws {
    let fixture = GridFixture()
    fixture.grid.show(again: LiveGrid.Showing(group: nil, sounding: ["b"]))
    #expect(fixture.sounding.isEmpty)
    fixture.showTiles()
    #expect(fixture.sounding == ["b"])
}

@MainActor @Test func aGroupThatAGridShowsAgainGivesItsViewsTheSoundsOfTheirTiles() throws {
    let fixture = GridFixture()
    let id = try fixture.group(of: ["a", "b"])
    let showing = LiveGrid.Showing(group: id, sounding: ["a", "c"])
    fixture.grid.show(again: showing)
    #expect(fixture.grid.group?.id == id && fixture.grid.focused == nil)
    #expect(try fixture.soundInGroup(of: "a").isOn && !fixture.soundInGroup(of: "b").isOn)
    #expect(fixture.grid.showing == showing)
}

@MainActor @Test func aClosedGridShowsNothingAgain() throws {
    let fixture = GridFixture()
    let id = try fixture.group(of: ["a", "b"])
    fixture.grid.close()
    fixture.grid.show(again: LiveGrid.Showing(group: id, sounding: ["a", "b"]))
    #expect(fixture.grid.tiles.allSatisfy { $0.sound?.isOn == false })
    #expect(fixture.grid.group == nil && fixture.members.isEmpty)
}

// A sheet over the tiles of the grid.

@MainActor @Test func aSheetOverTheGridStopsTheSoundsOfItsTiles() throws {
    let session = HoldingSession()
    let grid = shown(session: session)
    try sound(of: "a", in: grid).toggle()
    grid.sheet(covers: true)
    #expect(switchedOn(grid) == ["a"] && sounding(grid).isEmpty)
    #expect(session.wanted == .inactive)
}

@MainActor @Test func theSoundsOfTheTilesPlayAgainOnceTheSheetIsClosed() throws {
    let grid = shown()
    try sound(of: "a", in: grid).toggle()
    grid.sheet(covers: true)
    grid.sheet(covers: false)
    #expect(sounding(grid) == ["a"])
}

// One tap on the button of the sound of all.

@MainActor @Test func aToggleOfTheSoundOfAllTurnsEverySoundOnWhileNoneIsOn() {
    let grid = shown()
    grid.toggleEverySound()
    #expect(switchedOn(grid) == ["a", "b", "c"])
}

@MainActor @Test func aToggleOfTheSoundOfAllTurnsEverySoundOffWhileOneIsOn() throws {
    let grid = shown()
    try sound(of: "b", in: grid).toggle()
    grid.toggleEverySound()
    #expect(switchedOn(grid).isEmpty)
}

// The sounds of a grid made in place of another.

@MainActor @Test func aSoundThatPlaysInATileKeepsPlayingInTheGridThatTakesItsPlace() async throws {
    let session = CountingSession()
    let fixture = GridFixture(session: session)
    fixture.showTiles()
    try fixture.sound(of: "b").toggle()
    await fixture.sessions(5)
    let fresh = fixture.grid(of: ["a", "b", "c", "d", "e"])
    // Long enough for a session to close and another to open, were the sound started again.
    try? await Task.sleep(for: .milliseconds(100))
    #expect(switchedOn(fresh) == ["b"] && sounding(fresh) == ["b"])
    #expect(session.takes == 1 && session.gives == 0)
    #expect(fixture.record.opened.count == 5 && fixture.record.closes == 0)
}

@MainActor @Test func theSoundOfACameraThatTheNextGridLacksIsTurnedOff() throws {
    let session = CountingSession()
    let fixture = GridFixture(session: session)
    fixture.showTiles()
    let sound = try fixture.sound(of: "b")
    sound.toggle()
    _ = fixture.grid(of: ["a"])
    #expect(!sound.isOn && sound.view.phase == .idle && session.gives == 1)
}

@MainActor @Test func theTileOfAFocusedCameraTakesTheSoundOfItsFocusIntoTheNextGrid() throws {
    let fixture = GridFixture()
    fixture.showTiles()
    fixture.grid.focus("b")
    let focus = try #require(fixture.grid.focused?.sound)
    focus.toggle()
    let fresh = fixture.grid(of: ["a", "b"])
    #expect(!focus.isOn && switchedOn(fresh) == ["b"] && sounding(fresh) == ["b"])
}
