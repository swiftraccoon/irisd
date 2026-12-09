import Foundation
import IrisFFI
import QuartzCore
import Testing

@testable import IrisKit

/// A camera of these tests.
private func camera(_ id: String) -> Camera {
    Camera(id: id, name: id, provisioned: false, hasAudio: false)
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

/// A tile of `camera`. A tile of the main stream has a sound.
@MainActor private func tile(_ camera: Camera, _ kind: StreamKind) -> LiveTile? {
    guard let picture = view(camera, kind) else {
        return nil
    }
    let sound = kind == .main ? view(camera, .audio) : nil
    return LiveTile(
        camera: camera, kind: kind, view: picture, layer: CALayer(),
        sound: sound.map { SoundSwitch(view: $0, session: CountingSession()) },
        pictureInPicture: PictureInPicture(floating: kind == .main ? FakeFloating() : nil))
}

/// A grid whose camera `b` is focused with its picture floating, and the tile of the focus.
@MainActor private func floating() throws -> (LiveGrid, LiveTile) {
    let grid = shown()
    grid.focus("b")
    let tile = try #require(grid.focused)
    tile.pictureInPicture.toggle()
    #expect(tile.pictureInPicture.isActive)
    return (grid, tile)
}

@MainActor @Test func leavingTheFocusBringsBackItsPicture() throws {
    let (grid, tile) = try floating()
    grid.unfocus()
    #expect(!tile.pictureInPicture.isActive)
}

@MainActor @Test func openingTheRecordingsBringsBackThePictureOfTheFocus() throws {
    let (grid, _) = recording()
    grid.focus("b")
    let tile = try #require(grid.focused)
    tile.pictureInPicture.toggle()
    grid.openRecordings(of: "b")
    #expect(grid.playback != nil && !tile.pictureInPicture.isActive)
}

@MainActor @Test func aClosedGridBringsBackThePictureOfTheFocus() throws {
    let (grid, tile) = try floating()
    grid.close()
    #expect(!tile.pictureInPicture.isActive)
}

@MainActor @Test func aFocusedViewKeepsTheAudioForItsPictureWhileItIsFocused() throws {
    let grid = shown()
    grid.focus("b")
    let tile = try #require(grid.focused)
    #expect(tile.pictureInPicture.isOpen)
    grid.unfocus()
    #expect(!tile.pictureInPicture.isOpen)
}

@MainActor @Test func aFocusedViewThatDoesNotFloatStopsInTheBackground() throws {
    let grid = shown()
    grid.focus("b")
    let tile = try #require(grid.focused)
    grid.moved(to: .background)
    #expect(tile.view.phase == .idle)
}

@MainActor @Test func aFocusedViewWhosePictureFloatsRunsInTheBackground() throws {
    let (grid, tile) = try floating()
    grid.moved(to: .background)
    #expect(tile.view.phase == .connecting && tile.pictureInPicture.isActive)
}

@MainActor @Test func aPictureThatComesBackInTheBackgroundStopsItsView() throws {
    let (grid, tile) = try floating()
    grid.moved(to: .background)
    tile.pictureInPicture.toggle()
    #expect(!tile.pictureInPicture.isActive && tile.view.phase == .idle)
}

@MainActor @Test func aPictureThatFloatsOnceTheSceneIsInTheBackgroundStartsItsView() throws {
    let grid = shown()
    grid.focus("b")
    let tile = try #require(grid.focused)
    grid.moved(to: .background)
    tile.pictureInPicture.toggle()
    #expect(tile.pictureInPicture.isActive && tile.view.phase == .connecting)
}

@MainActor @Test func theTilesOfTheGridStayStoppedWhileAPictureFloatsInTheBackground() throws {
    let (grid, _) = try floating()
    grid.moved(to: .background)
    #expect(started(grid).isEmpty)
}

@MainActor @Test func aViewThatLeftTheFocusNoLongerMovesTheGrid() throws {
    let (grid, tile) = try floating()
    grid.unfocus()
    grid.moved(to: .background)
    tile.pictureInPicture.toggle()
    #expect(started(grid).isEmpty && tile.view.phase == .idle)
}

@MainActor @Test func aTileOfTheGridOffersNoPictureInPicture() {
    #expect(shown().tiles.allSatisfy { !$0.pictureInPicture.isOffered })
}

/// A grid whose camera `b` is focused, with its sound turned on, and that sound.
@MainActor private func sounding() throws -> (LiveGrid, SoundSwitch) {
    let grid = shown()
    grid.focus("b")
    let sound = try #require(grid.focused?.sound)
    sound.toggle()
    return (grid, sound)
}

/// A grid of the cameras `a`, `b`, and `c`, with `cap` tiles at once.
@MainActor private func grid(cap: Int = 16) -> LiveGrid {
    LiveGrid(cameras: ["a", "b", "c"].map(camera), cap: cap, make: tile)
}

/// The ids of the tiles of `grid` whose views are started.
@MainActor private func started(_ grid: LiveGrid) -> [String] {
    grid.tiles.filter { $0.view.phase != .idle }.map(\.id)
}

/// A grid whose three tiles are on screen.
@MainActor private func shown(cap: Int = 16) -> LiveGrid {
    let grid = grid(cap: cap)
    for id in ["a", "b", "c"] {
        grid.appeared(id)
    }
    return grid
}

@MainActor @Test func aGridHasATileForEachCameraInTheOrderOfTheList() {
    #expect(grid().tiles.map(\.id) == ["a", "b", "c"])
}

@MainActor @Test func theTilesOfAGridPlayTheSubStream() {
    #expect(grid().tiles.map(\.kind) == [.sub, .sub, .sub])
}

@MainActor @Test func aCameraWithoutATileIsLeftOutOfTheGrid() {
    let grid = LiveGrid(cameras: ["a", "b"].map(camera), cap: 16) { camera, kind in
        camera.id == "a" ? nil : tile(camera, kind)
    }
    #expect(grid.tiles.map(\.id) == ["b"])
}

@MainActor @Test func aTileThatIsNotOnScreenIsNotStarted() {
    #expect(started(grid()).isEmpty)
}

@MainActor @Test func aTileThatComesOnScreenIsStarted() {
    let grid = grid()
    grid.appeared("b")
    #expect(started(grid) == ["b"])
}

@MainActor @Test func aTileThatLeavesTheScreenIsStopped() {
    let grid = shown()
    grid.disappeared("b")
    #expect(started(grid) == ["a", "c"])
}

@MainActor @Test func theTilesOnScreenPastTheCapAreNotStarted() {
    #expect(started(shown(cap: 2)) == ["a", "b"])
}

@MainActor @Test func aTileOnScreenPastTheCapIsOverIt() {
    #expect(shown(cap: 2).isOverTheCap("c"))
}

@MainActor @Test func aTileOnScreenUnderTheCapIsNotOverIt() {
    #expect(!shown(cap: 2).isOverTheCap("b"))
}

@MainActor @Test func aTileThatIsNotOnScreenIsNotOverTheCap() {
    let grid = grid(cap: 1)
    grid.appeared("a")
    #expect(!grid.isOverTheCap("c"))
}

@MainActor @Test func aTilePastTheCapStartsWhenOneBeforeItLeaves() {
    let grid = shown(cap: 2)
    grid.disappeared("a")
    #expect(started(grid) == ["b", "c"])
}

@MainActor @Test func theAppRunsSixteenTilesAtOnce() {
    #expect(LiveGrid.cap == 16)
}

@MainActor @Test func aFocusedCameraPlaysItsMainStream() {
    let grid = shown()
    grid.focus("b")
    #expect(grid.focused?.id == "b" && grid.focused?.kind == .main)
}

@MainActor @Test func theViewOfAFocusedCameraIsStarted() {
    let grid = shown()
    grid.focus("b")
    #expect(grid.focused?.view.phase == .connecting)
}

@MainActor @Test func aFocusStopsTheTilesOfTheGrid() {
    let grid = shown()
    grid.focus("b")
    #expect(started(grid).isEmpty)
}

@MainActor @Test func aCameraThatIsNotListedIsNotFocused() {
    let grid = shown()
    grid.focus("z")
    #expect(grid.focused == nil && started(grid) == ["a", "b", "c"])
}

@MainActor @Test func leavingAFocusStopsItsView() {
    let grid = shown()
    grid.focus("b")
    let focused = grid.focused
    grid.unfocus()
    #expect(grid.focused == nil && focused?.view.phase == .idle)
}

@MainActor @Test func leavingAFocusStartsTheTilesOnScreenAgain() {
    let grid = shown()
    grid.focus("b")
    grid.unfocus()
    #expect(started(grid) == ["a", "b", "c"])
}

@MainActor @Test func anAppThatIsNotInFrontRunsNoTile() {
    let grid = shown()
    grid.moved(to: .background)
    #expect(started(grid).isEmpty)
}

@MainActor @Test func anAppThatIsNotInFrontStopsItsFocusedView() {
    let grid = shown()
    grid.focus("b")
    grid.moved(to: .background)
    #expect(grid.focused?.view.phase == .idle)
}

@MainActor @Test func anAppThatReturnsToTheFrontRunsItsTilesAgain() {
    let grid = shown()
    grid.moved(to: .background)
    grid.moved(to: .active)
    #expect(started(grid) == ["a", "b", "c"])
}

@MainActor @Test func anAppThatReturnsToTheFrontRunsItsFocusedViewAgain() {
    let grid = shown()
    grid.focus("b")
    grid.moved(to: .background)
    grid.moved(to: .active)
    #expect(grid.focused?.view.phase == .connecting && started(grid).isEmpty)
}

@MainActor @Test func aTileThatComesOnScreenBehindAFocusWaitsForTheGrid() {
    let grid = grid()
    grid.focus("b")
    grid.appeared("a")
    #expect(started(grid).isEmpty)
}

@MainActor @Test func focusingAnotherCameraStopsTheViewOfTheFirst() {
    let grid = shown()
    grid.focus("a")
    let first = grid.focused
    grid.focus("b")
    #expect(first?.view.phase == .idle && grid.focused?.id == "b")
}

@MainActor @Test func theTilesUnderTheCapAreTheFirstOfTheListThatAreOnScreen() {
    let grid = grid(cap: 2)
    for id in ["c", "b", "a"] {
        grid.appeared(id)
    }
    #expect(started(grid) == ["a", "b"])
}

@MainActor @Test func aClosedGridStopsItsTiles() {
    let grid = shown()
    grid.close()
    #expect(started(grid).isEmpty)
}

@MainActor @Test func aClosedGridStopsItsFocusedView() {
    let grid = shown()
    grid.focus("b")
    let focused = grid.focused
    grid.close()
    #expect(grid.focused == nil && focused?.view.phase == .idle)
}

@MainActor @Test func aClosedGridStartsNoTileThatComesOnScreen() {
    let grid = grid()
    grid.close()
    grid.appeared("a")
    #expect(started(grid).isEmpty)
}

@MainActor @Test func aClosedGridFocusesNoCamera() {
    let grid = shown()
    grid.close()
    grid.focus("b")
    #expect(grid.focused == nil)
}

@MainActor @Test func anAppThatIsInactiveKeepsItsTilesRunning() {
    let grid = shown()
    grid.moved(to: .inactive)
    #expect(started(grid) == ["a", "b", "c"])
}

@MainActor @Test func anAppThatIsInactiveAfterTheBackgroundStartsNoTile() {
    let grid = shown()
    grid.moved(to: .background)
    grid.moved(to: .inactive)
    #expect(started(grid).isEmpty)
}

@MainActor @Test func theSoundOfAFocusedCameraIsOffAtFirst() {
    let grid = shown()
    grid.focus("b")
    #expect(grid.focused?.sound?.isOn == false)
}

@MainActor @Test func aSoundThatIsTurnedOnInAFocusPlays() throws {
    let (_, sound) = try sounding()
    #expect(sound.view.phase == .connecting)
}

@MainActor @Test func leavingAFocusTurnsItsSoundOff() throws {
    let (grid, sound) = try sounding()
    grid.unfocus()
    #expect(!sound.isOn && sound.view.phase == .idle)
}

@MainActor @Test func focusingAnotherCameraTurnsTheSoundOfTheFirstOff() throws {
    let (grid, sound) = try sounding()
    grid.focus("a")
    #expect(!sound.isOn && sound.view.phase == .idle)
}

@MainActor @Test func theBackgroundStopsTheSoundOfAFocus() throws {
    let (grid, sound) = try sounding()
    grid.moved(to: .background)
    #expect(sound.view.phase == .idle)
}

@MainActor @Test func theBackgroundLeavesTheSoundOfAFocusOn() throws {
    let (grid, sound) = try sounding()
    grid.moved(to: .background)
    #expect(sound.isOn)
}

@MainActor @Test func theSoundOfAFocusPlaysAgainOnceTheAppIsActive() throws {
    let (grid, sound) = try sounding()
    grid.moved(to: .background)
    grid.moved(to: .active)
    #expect(sound.view.phase == .connecting)
}

@MainActor @Test func aClosedGridTurnsTheSoundOfItsFocusOff() throws {
    let (grid, sound) = try sounding()
    grid.close()
    #expect(!sound.isOn && sound.view.phase == .idle)
}

/// The players of the playbacks that a grid of these tests made, by the id of their camera.
@MainActor
private final class Players {
    var made: [String: FakePlayer] = [:]

    /// A playback of `camera` whose window is refused as offline, over a player it keeps.
    func playback(of camera: Camera) -> Playback? {
        guard let export = try? sampleExport(of: camera),
            let thumbnails = try? sampleThumbnails(of: camera)
        else {
            return nil
        }
        let player = FakePlayer()
        made[camera.id] = player
        return Playback(
            camera: camera, load: { _, _, _ in .failure(.offline) }, player: player,
            export: export, thumbnails: thumbnails,
            keep: { _, _, recording in .success(recording) }, now: { 3_600_000_000 })
    }
}

/// A grid of the cameras `a`, `b`, and `c`, all on screen, that makes playbacks, with their
/// players.
@MainActor private func recording() -> (LiveGrid, Players) {
    let players = Players()
    let grid = LiveGrid(
        cameras: ["a", "b", "c"].map(camera), cap: 16, make: tile, recordings: players.playback)
    for id in ["a", "b", "c"] {
        grid.appeared(id)
    }
    return (grid, players)
}

@MainActor @Test func aGridShowsNoRecordingsAtFirst() {
    #expect(recording().0.playback == nil)
}

@MainActor @Test func theRecordingsOfACameraOpenItsPlayback() {
    let (grid, _) = recording()
    grid.openRecordings(of: "b")
    #expect(grid.playback?.camera.id == "b")
}

@MainActor @Test func theRecordingsOfACameraThatIsNotListedAreNotOpened() {
    let (grid, _) = recording()
    grid.openRecordings(of: "z")
    #expect(grid.playback == nil)
}

@MainActor @Test func recordingsStopTheTilesOfTheGrid() {
    let (grid, _) = recording()
    grid.openRecordings(of: "b")
    #expect(started(grid).isEmpty)
}

@MainActor @Test func recordingsStopTheFocusedView() {
    let (grid, _) = recording()
    grid.focus("b")
    grid.openRecordings(of: "b")
    #expect(grid.focused?.view.phase == .idle)
}

@MainActor @Test func recordingsSuspendTheSoundOfTheFocus() throws {
    let (grid, _) = recording()
    grid.focus("b")
    let sound = try #require(grid.focused?.sound)
    sound.toggle()
    grid.openRecordings(of: "b")
    #expect(sound.view.phase == .idle && sound.isOn)
}

@MainActor @Test func leavingTheRecordingsClosesTheirPlayback() async {
    let (grid, players) = recording()
    grid.openRecordings(of: "b")
    await grid.playback?.open()
    let playback = grid.playback
    grid.leaveRecordings()
    #expect(grid.playback == nil && playback?.phase == .idle)
    #expect(players.made["b"]?.calls.last == "close")
}

@MainActor @Test func leavingTheRecordingsStartsTheFocusAgain() {
    let (grid, _) = recording()
    grid.focus("b")
    grid.openRecordings(of: "b")
    grid.leaveRecordings()
    #expect(grid.focused?.view.phase == .connecting)
}

@MainActor @Test func leavingTheRecordingsStartsTheTilesOnScreenAgain() {
    let (grid, _) = recording()
    grid.openRecordings(of: "b")
    grid.leaveRecordings()
    #expect(started(grid) == ["a", "b", "c"])
}

@MainActor @Test func recordingsOfAnotherCameraCloseThoseOfTheFirst() async {
    let (grid, players) = recording()
    grid.openRecordings(of: "a")
    grid.openRecordings(of: "b")
    #expect(grid.playback?.camera.id == "b" && players.made["a"]?.calls.last == "close")
}

@MainActor @Test func aClosedGridClosesItsRecordings() {
    let (grid, players) = recording()
    grid.openRecordings(of: "b")
    grid.close()
    #expect(grid.playback == nil && players.made["b"]?.calls.last == "close")
}

@MainActor @Test func aClosedGridOpensNoRecordings() {
    let (grid, _) = recording()
    grid.close()
    grid.openRecordings(of: "b")
    #expect(grid.playback == nil)
}

@MainActor @Test func aTileThatComesOnScreenBehindRecordingsWaits() {
    let grid = LiveGrid(
        cameras: ["a", "b"].map(camera), cap: 16, make: tile, recordings: Players().playback)
    grid.openRecordings(of: "b")
    grid.appeared("a")
    #expect(started(grid).isEmpty)
}

@MainActor @Test func theActiveSceneLeavesTheFocusStoppedBehindRecordings() {
    let (grid, _) = recording()
    grid.focus("b")
    grid.openRecordings(of: "b")
    grid.moved(to: .background)
    grid.moved(to: .active)
    #expect(grid.focused?.view.phase == .idle)
}

/// A grid whose camera `b` plays its recordings, with the players it made.
@MainActor private func playing() async throws -> (LiveGrid, Players) {
    let players = Players()
    let recorded = try await sampleRecording()
    let grid = LiveGrid(cameras: ["b"].map(camera), cap: 16, make: tile) { camera in
        guard let export = try? sampleExport(of: camera),
            let thumbnails = try? sampleThumbnails(of: camera)
        else {
            return nil
        }
        let player = FakePlayer()
        players.made[camera.id] = player
        return Playback(
            camera: camera, load: { _, _, _ in .success(recorded) }, player: player,
            export: export, thumbnails: thumbnails,
            keep: { _, _, recording in .success(recording) }, now: { 3_600_000_000 })
    }
    grid.openRecordings(of: "b")
    await grid.playback?.open()
    #expect(grid.playback?.phase == .ready)
    return (grid, players)
}

@MainActor @Test func theBackgroundPausesTheRecordings() async throws {
    let (grid, players) = try await playing()
    grid.moved(to: .background)
    #expect(players.made["b"]?.calls.last == "pause")
}

@MainActor @Test func playbackWhosePictureFloatsPlaysOnInTheBackground() async throws {
    let (grid, players) = try await playing()
    grid.playback?.pictureInPicture.toggle()
    grid.moved(to: .background)
    #expect(grid.playback?.pictureInPicture.isActive == true)
    #expect(players.made["b"]?.calls.last == "play")
}

@MainActor @Test func playbackWhosePictureComesBackInTheBackgroundIsPaused() async throws {
    let (grid, players) = try await playing()
    grid.playback?.pictureInPicture.toggle()
    grid.moved(to: .background)
    grid.playback?.pictureInPicture.toggle()
    #expect(grid.playback?.pictureInPicture.isActive != true)
    #expect(players.made["b"]?.calls.last == "pause")
}

@MainActor @Test func playbackWhosePictureComesBackWhileTheSceneIsActivePlaysOn() async throws {
    let (grid, players) = try await playing()
    grid.playback?.pictureInPicture.toggle()
    grid.playback?.pictureInPicture.toggle()
    #expect(grid.playback?.pictureInPicture.isActive != true)
    #expect(players.made["b"]?.calls.last == "play")
}

@MainActor @Test func playbackThatWasLeftIsNotPausedByItsPicture() async throws {
    let (grid, _) = try await playing()
    let playback = try #require(grid.playback)
    grid.leaveRecordings()
    #expect(playback.pictureInPicture.onChange == nil)
}
