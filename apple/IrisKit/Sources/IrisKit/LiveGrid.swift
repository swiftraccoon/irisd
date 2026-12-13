import Foundation
import IrisFFI
import Observation

/// Which live views of the app run. A grid has a tile for each camera, on its sub stream, in
/// the order of the owner. One group of cameras can be open, and one camera can be focused,
/// on its main stream. Only what is seen holds a session and a decoder
/// (`docs/research/15-apple-clients.md` §4):
///
/// - A tile runs while it is on screen, up to `cap` tiles in the order of the owner.
/// - While a group is open, its views run in place of the tiles, under the same rule and the
///   same cap, and the tiles stop until the group is left. The views stand, and the cap
///   counts, in the order of the group, which is no order of the grid. Each view plays the
///   stream that the layout gives the group. The views are made as the group opens, and
///   they stop for good as it is left.
/// - A focused camera runs alone: the tiles of the grid and the views of an open group stop
///   until the focus is left. Its sound, when it is on, runs with it, and is turned off as
///   the focus is left. Leaving the focus shows what it was made over: the open group, or
///   the grid.
/// - The sound of a tile plays while it is on and its tile runs. Any number of tiles sound
///   at once. Whatever stops a tile stops its sound and leaves it on, so the sound plays
///   again when the tile runs again. A closed grid turns every sound off.
/// - The sound of a camera is one state, which follows the camera. A tile, a view of a
///   group, and a focused view of one camera each have a separate switch, and the grid
///   carries the state from one to the next.
/// - A view of a group starts with the sound of the tile of its camera, as the group opens
///   and as an open group gains the view. A view that is made in place of another view of
///   its camera starts with the sound of that view. That is so as the group passes to the
///   other stream, and as another group that shows the camera opens in its place. Its sound
///   then follows the rules of the sound of a tile. As the group loses the view, or is
///   left, the tile of its camera takes the state of its sound, and the switch of the view
///   is turned off.
/// - The sound of all, while a group is open, is that of its views. A tile of a camera that
///   the group does not show keeps its state, and plays with it once the group is left.
///   The sound of all counts the sounds that can play, so not one whose stream has no feed.
/// - The sound of a focus starts as the sound of the view it was made over: that of the open
///   group, or the tile. As the focus is left, the tile of its camera and the view of that
///   camera in the open group take the state that its sound had.
/// - A switch whose stream has no feed stays off, so a state that is on does not reach it.
/// - A grid that is made in place of another shows what that one showed: `showing` reads
///   it, and `show(again:)` takes it. The tile of each camera whose sound was on has its
///   sound on, and the group that was open is open. The focus is not kept.
/// - A grid that is made in place of one that stands takes over the views of that one. It
///   takes the tile of each camera that both hold, and the views of the open group, each
///   with its session and its sound as they are. It takes what was on screen, the scene,
///   and the sheet too. The views of a camera that it lacks stop with the grid before it,
///   which is closed. The focus and the recordings are not kept.
/// - Nothing runs while the scene of the app is in the background, except a focused view
///   whose picture floats, which is still seen.
/// - No tile and no view of the open group runs while a sheet covers them. A view under a
///   sheet does not leave the screen, so the view that opens the sheet tells the grid
///   (`sheet(covers:)`). The sound of a view that stops so stays on, and plays again with
///   its view.
/// - While the recordings of a camera are open, no live view runs. Their playback is paused
///   as the scene goes to the background, unless its picture floats, and as a picture that
///   floats comes back while the scene is there. It is closed with the grid.
/// - Playback that the scene paused while it played plays again once the scene is active.
///   The scene plays nothing that a person played or paused since its pause, and nothing
///   that was paused before it.
/// - A window of recordings that opens while the scene is in the background is held: its
///   player is opened and not played. That is so for recordings that are opened there, and
///   for a window that was being fetched as the scene left. It plays once the scene is
///   active, unless a person played it before.
/// - A grid that was closed runs nothing again.
///
/// The grid holds the layout of the owner, and a view changes it through the grid. Each
/// change is kept for the origin and shown at once. A tile that stays on screen through a
/// change keeps its session, and so does a view of the open group.
@MainActor @Observable
public final class LiveGrid {
    /// The most tiles that decode at once. An iPhone and a Mac each drew sixteen streams of
    /// 1920×1080 with none dropped (`docs/research/15-apple-clients.md` §3.9), and the Linux
    /// viewer decodes sixteen tiles at most.
    public static let cap = 16

    /// A group of the layout as a view lists it.
    public struct ListedGroup: Identifiable, Equatable, Sendable {
        /// The identity of the group in the layout.
        public let id: UUID
        /// The name of the group.
        public let name: String
        /// How many cameras of the grid the group shows.
        public let count: Int
    }

    /// The group that is open: what the grid shows in place of its tiles.
    public struct OpenGroup {
        /// The identity of the group in the layout.
        public let id: UUID
        /// The name of the group.
        public let name: String
        /// The stream that each view plays: the main stream of a few cameras, and the sub
        /// stream of more (`CameraLayout.mostMainStreams`).
        public let stream: StreamKind
        /// The views of the cameras that the group shows, in the order of the group. None
        /// offers Picture in Picture.
        public let tiles: [LiveTile]
    }

    /// The tiles of the grid, one for each camera, in the order of the owner.
    public private(set) var tiles: [LiveTile]

    /// How the owner arranged the cameras: the order of the tiles, and the groups.
    public private(set) var layout: CameraLayout

    /// The group that is open, while one is.
    public private(set) var group: OpenGroup?

    /// The view of the focused camera, on its main stream, while one is focused.
    public private(set) var focused: LiveTile?

    /// The playback of the recordings of a camera, while it is open.
    public private(set) var playback: Playback?

    private let cap: Int
    private let save: (CameraLayout) -> Void
    private let make: (Camera, StreamKind) -> LiveTile?
    private let member: (Camera, StreamKind) -> LiveTile?
    private let recordings: (Camera) -> Playback?
    private var onScreen: Set<String> = []
    /// The ids of the views of the open group that are on screen.
    private var groupOnScreen: Set<String> = []
    private var active = true
    /// Whether a sheet covers the tiles of the grid and the views of the open group.
    private var covered = false
    private var closed = false

    /// Makes the grid of `cameras` with `cap` tiles at once, arranged by `layout`. `make`
    /// makes a tile of the grid, on the sub stream, and a focused view, on the main stream.
    /// A camera that `make` gives no tile for is left out. `member` makes a view of an open
    /// group, on either stream. `save` keeps each layout that a change makes.
    ///
    /// A grid that is made in place of `before` takes over the views of that grid, which
    /// it closes (`handOver(to:)`). The tile of a camera that both grids hold is not made
    /// again, so it keeps its session, and it runs on while it is on screen. A camera
    /// counts as held by both when `cameras` lists it as the grid before held it, with
    /// its name and what else the daemon says of it. The open group stays open, with the
    /// views of the cameras that it still shows. `layout` is the layout of `before`, and
    /// the views that `make` and `member` make play the feeds that those of `before` play.
    init(
        cameras: [Camera], cap: Int, layout: CameraLayout = CameraLayout(),
        inPlaceOf before: LiveGrid? = nil,
        make: @escaping (Camera, StreamKind) -> LiveTile?,
        recordings: @escaping (Camera) -> Playback? = { _ in nil },
        member: @escaping (Camera, StreamKind) -> LiveTile? = { _, _ in nil },
        save: @escaping (CameraLayout) -> Void = { _ in }
    ) {
        self.cap = cap
        self.layout = layout
        self.save = save
        self.make = make
        self.member = member
        self.recordings = recordings
        let handed = before?.handOver(to: cameras)
        // Each tile that is handed over is of a camera of `cameras`, as that list holds it.
        let kept = handed?.tiles ?? []
        tiles = layout.ordered(cameras).compactMap { camera in
            kept.first { $0.id == camera.id } ?? make(camera, .sub)
        }
        // No tile that is made runs yet, so a sound that is turned on waits for its tile.
        for tile in tiles where !kept.contains(where: { $0 === tile }) {
            tile.sound?.suspend()
        }
        guard let handed else {
            return
        }
        active = handed.active
        covered = handed.covered
        // A camera that left is on screen no longer, so its tile waits when it comes back.
        onScreen = handed.onScreen.intersection(tiles.map(\.id))
        group = handed.group
        groupOnScreen = handed.groupOnScreen
        if let group {
            show(opened(group.id, from: group))
        }
        groupOnScreen.formIntersection(group?.tiles.map(\.id) ?? [])
        apply()
    }

    /// What a grid hands to the grid that is made in its place.
    private struct Handed {
        /// The tiles of the cameras that the grid in its place holds too.
        var tiles: [LiveTile] = []
        /// The group that was open, with every view it had.
        var group: OpenGroup?
        /// The ids of the tiles that were on screen.
        var onScreen: Set<String> = []
        /// The ids of the views of the open group that were on screen.
        var groupOnScreen: Set<String> = []
        /// Whether the scene was not in the background.
        var active = true
        /// Whether a sheet covered the views.
        var covered = false
    }

    /// Closes the grid for one that is made in its place with `cameras`, and gives what that
    /// grid takes over. The tile of each camera of `cameras` is handed over as it is, and
    /// so is the open group with its views: none of them is stopped, and this grid holds
    /// them no longer. The focus is left first, so the tile of the focused camera and its
    /// view in the group carry the sound of the focus. Every other tile stops, and the
    /// recordings close, as the grid closes. A closed grid hands nothing over.
    private func handOver(to cameras: [Camera]) -> Handed {
        guard !closed else {
            return Handed()
        }
        leave()
        let handed = Handed(
            tiles: tiles.filter { cameras.contains($0.camera) }, group: group,
            onScreen: onScreen, groupOnScreen: groupOnScreen, active: active, covered: covered)
        tiles.removeAll { tile in handed.tiles.contains { $0 === tile } }
        group = nil
        groupOnScreen = []
        close()
        return handed
    }

    /// The cameras of the grid, in the order of the owner: the rows that
    /// `moveCameras(fromOffsets:toOffset:)` moves.
    public var cameras: [Camera] {
        tiles.map(\.camera)
    }

    /// Every group of the layout, in the order of the owner, with the count of the cameras
    /// of the grid that it shows.
    public var groups: [ListedGroup] {
        layout.groups.map { group in
            let count = layout.cameras(of: group.id, among: cameras).count
            return ListedGroup(id: group.id, name: group.name, count: count)
        }
    }

    /// The groups that a view offers to open: those that show a camera of the grid.
    public var openable: [ListedGroup] {
        groups.filter { $0.count > 0 }
    }

    /// The cameras that the group `group` shows, in the order of the group: the rows that
    /// `moveCameras(in:fromOffsets:toOffset:)` moves. A camera of the group that the grid
    /// does not hold is left out, and a group that the layout lacks has none.
    public func cameras(in group: UUID) -> [Camera] {
        layout.cameras(of: group, among: cameras)
    }

    /// Moves cameras as a list of SwiftUI reports a move of its rows, where the rows are
    /// `cameras`. The tiles stand in the order of the rows after the move.
    public func moveCameras(fromOffsets source: IndexSet, toOffset destination: Int) {
        layout.move(fromOffsets: source, toOffset: destination, among: cameras)
        changed()
    }

    /// Moves the cameras of the group `group` as a list of SwiftUI reports a move of its
    /// rows, where the rows are `cameras(in:)`. The order of the tiles of the grid stays. A
    /// group that is open shows its views in the order of the rows at once, and makes none
    /// again: a view that stays keeps its session and its sound.
    public func moveCameras(
        in group: UUID, fromOffsets source: IndexSet, toOffset destination: Int
    ) {
        layout.move(in: group, fromOffsets: source, toOffset: destination, among: cameras)
        changed()
    }

    /// Adds a group named `name`, after the other groups and with no camera, and gives its
    /// identity.
    ///
    /// - Throws: `CameraLayout.NameRefusal` for a name that the layout refuses. Nothing is
    ///   changed then.
    @discardableResult
    public func addGroup(named name: String) throws(CameraLayout.NameRefusal) -> UUID {
        let id = try layout.addGroup(named: name)
        changed()
        return id
    }

    /// Names the group `id` as `name`.
    ///
    /// - Throws: `CameraLayout.NameRefusal` for a name that the layout refuses. Nothing is
    ///   changed then.
    public func renameGroup(_ id: UUID, to name: String) throws(CameraLayout.NameRefusal) {
        try layout.renameGroup(id, to: name)
        changed()
    }

    /// Removes the group `id`. A group that is removed while it is open is left.
    public func removeGroup(_ id: UUID) {
        layout.removeGroup(id)
        changed()
    }

    /// Moves groups as a list of SwiftUI reports a move of its rows, where the rows are
    /// `groups`.
    public func moveGroups(fromOffsets source: IndexSet, toOffset destination: Int) {
        layout.moveGroups(fromOffsets: source, toOffset: destination)
        changed()
    }

    /// Puts the camera `camera` in the group `group`, after the cameras of the group. An
    /// open group shows it at once, with the sound of its tile.
    public func put(_ camera: String, in group: UUID) {
        layout.put(camera, in: group)
        changed()
    }

    /// Takes the camera `camera` out of the group `group`. An open group stops its view,
    /// whose sound the tile of the camera keeps, and a group that is open and shows no
    /// camera after it is left.
    public func take(_ camera: String, from group: UUID) {
        layout.take(camera, from: group)
        changed()
    }

    /// Keeps the layout that a change made, and shows it. The tiles stand in the order of
    /// the owner, the open group shows the cameras that it holds in its own order, and the
    /// views that run are settled again. No tile is made again, so one that runs on keeps
    /// its session.
    private func changed() {
        save(layout)
        let held = Dictionary(tiles.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        tiles = layout.ordered(cameras).compactMap { held[$0.id] }
        if let group {
            show(opened(group.id, from: group))
        }
        apply()
    }

    /// The open form of the group `id`: a view for each camera that it shows, in the order of
    /// the group, on the stream that the layout gives it. A view of `before` stays for a
    /// camera that the group still shows on the same stream, and so keeps its session. A
    /// view of a camera that the grid holds under another name is made again. It gives
    /// nothing for a group that the layout lacks, and for one that shows no camera.
    private func opened(_ id: UUID, from before: OpenGroup? = nil) -> OpenGroup? {
        guard let named = layout.group(id) else {
            return nil
        }
        let stream = layout.stream(of: id, among: cameras)
        let kept = before?.stream == stream ? before?.tiles ?? [] : []
        let views = layout.cameras(of: id, among: cameras).compactMap { camera in
            kept.first { $0.camera == camera } ?? member(camera, stream)
        }
        guard !views.isEmpty else {
            return nil
        }
        return OpenGroup(id: id, name: named.name, stream: stream, tiles: views)
    }

    /// Shows `next` in place of the open group, and carries the sound of each camera.
    ///
    /// Each view that `next` does not keep stops. The tile of its camera takes the state of
    /// its sound, and its switch is turned off. Each view that `next` brings then takes the
    /// sound of the view of its camera that stopped, when there is one with a sound, and of
    /// the tile of its camera otherwise. So a view that is made again, for another stream or
    /// for another group, sounds as the one before it did, also over a tile whose stream has
    /// no feed. The caller then settles which views run, so a view that `next` brings does
    /// not run, and its sound waits, until it is on screen.
    private func show(_ next: OpenGroup?) {
        let before = group?.tiles ?? []
        // Whether the sound of each camera whose view stops was on, by the id of the camera.
        var lost: [String: Bool] = [:]
        for view in before where next?.tiles.contains(where: { $0 === view }) != true {
            view.view.stop()
            if let sound = view.sound {
                lost[view.id] = sound.isOn
                turn(tile(of: view.id)?.sound, on: sound.isOn)
            }
            view.sound?.turnOff()
        }
        for view in next?.tiles ?? [] where !before.contains(where: { $0 === view }) {
            // No view that the group gains runs yet, so a sound that is on waits for its view.
            view.sound?.suspend()
            turn(view.sound, on: lost[view.id] ?? (tile(of: view.id)?.sound?.isOn == true))
        }
        if next?.id != group?.id {
            groupOnScreen = []
        }
        group = next
    }

    /// What a grid shows that a grid made in its place shows again.
    public struct Showing: Equatable, Sendable {
        /// The group that is open, or nothing.
        public var group: UUID?
        /// The ids of the cameras whose sound is on.
        public var sounding: Set<String>
    }

    /// What the grid shows: the group that is open, and each camera whose sound is on.
    ///
    /// The sound of a camera is on when the switch that a person sees or would see is on.
    /// That is the switch of the focused view while the camera is focused, else that of its
    /// view in the open group, else that of its tile.
    ///
    /// A closed grid shows nothing, since `close()` leaves the group and turns every sound
    /// off. So a caller reads what a grid shows before it closes the grid.
    public var showing: Showing {
        let sounding = tiles.map(\.id).filter { sound(of: $0)?.isOn == true }
        return Showing(group: group?.id, sounding: Set(sounding))
    }

    /// The switch that holds the state of the sound of the camera `id`. That is the switch
    /// of the focused view while the camera is focused, else that of its view in the open
    /// group, else that of its tile. A view that has no sound holds no state, so the view
    /// under it does. A switch under the one that holds the state can lag behind it, since
    /// it takes the state only as the view over it is left.
    private func sound(of id: String) -> SoundSwitch? {
        let focus = focused?.id == id ? focused?.sound : nil
        return focus ?? group?.tiles.first { $0.id == id }?.sound ?? tile(of: id)?.sound
    }

    /// Shows again what `showing` says, as far as this grid can. A grid takes here what the
    /// grid before it showed.
    ///
    /// The sound of the tile of each camera of `showing.sounding` is turned on. A camera
    /// that the grid does not hold is left out, and so is one whose tile has no sound. A
    /// sound whose stream has no feed stays off. The group `showing.group` then opens as
    /// `openGroup(_:)` opens it, so its views start with the sounds of their tiles. A group
    /// that the layout lacks is not opened, nor is one that shows no camera. No camera is
    /// focused: the grid shows its tiles or the group. A closed grid shows nothing again.
    func show(again showing: Showing) {
        guard !closed else {
            return
        }
        for tile in tiles where showing.sounding.contains(tile.id) {
            turn(tile.sound, on: true)
        }
        if let group = showing.group {
            openGroup(group)
        }
    }

    /// The tile of the camera `id`.
    private func tile(of id: String) -> LiveTile? {
        tiles.first { $0.id == id }
    }

    /// Opens the group `id`: the grid shows the cameras of the group alone, in the order of
    /// the group, each on the stream that the layout gives the group. Each view starts with
    /// the sound of the tile of its camera. The tiles of the grid stop while the group is
    /// open. A group that is open in its place is left, and a view of a camera that it showed
    /// starts with the sound of its view there. A group that the layout lacks is not opened,
    /// nor is one that shows no camera, nor any by a closed grid.
    public func openGroup(_ id: UUID) {
        guard !closed, let next = opened(id, from: group?.id == id ? group : nil) else {
            return
        }
        show(next)
        apply()
    }

    /// Leaves the open group: its views stop, and the tiles on screen run again. The tile of
    /// each camera of the group takes the sound of its view, whose switch is turned off.
    public func leaveGroup() {
        show(nil)
        apply()
    }

    /// The views whose sounds a view offers together: those of the open group, or the tiles.
    private var heard: [LiveTile] {
        group?.tiles ?? tiles
    }

    /// The sounds that the sound of all counts: those of the views that are shown, less each
    /// whose stream has no feed, which cannot play.
    private var audible: [SoundSwitch] {
        heard.compactMap(\.sound).filter { !$0.hasNoFeed }
    }

    /// Whether a view that is shown has a sound that can play, so that a view offers the
    /// sound of all: a view of the open group, or a tile of the grid. A sound whose stream
    /// has no feed does not count.
    public var hasSound: Bool {
        !audible.isEmpty
    }

    /// Whether the sound of a view that is shown is on.
    public var isAnySoundOn: Bool {
        heard.contains { $0.sound?.isOn == true }
    }

    /// Whether every sound that can play, of the views that are shown, is on. A sound whose
    /// stream has no feed does not count, and views with no sound that can play have none on.
    public var isEverySoundOn: Bool {
        let audible = audible
        return !audible.isEmpty && audible.allSatisfy(\.isOn)
    }

    /// Turns the sound of every view that is shown and has one on, or off: the views of the
    /// open group, or the tiles of the grid. A sound that is turned on plays while its view
    /// runs, as one turned on by itself does. A sound whose stream has no feed stays off. A
    /// closed grid turns none on.
    public func turnEverySound(on: Bool) {
        if on, closed {
            return
        }
        for tile in heard {
            turn(tile.sound, on: on)
        }
    }

    /// Turns every sound off while any is on, and every sound on while none is, as
    /// `turnEverySound(on:)` does: what one tap on the button of the sound of all does. So
    /// one tap silences the views that are shown, however many of them sound.
    public func toggleEverySound() {
        turnEverySound(on: !isAnySoundOn)
    }

    /// Turns `sound` on, or off, when it is not so. A sound whose stream has no feed stays
    /// off, so no caller counts on a sound that it turned on.
    private func turn(_ sound: SoundSwitch?, on: Bool) {
        if sound?.isOn == !on {
            sound?.toggle()
        }
    }

    /// Opens the recordings of the camera `id`: the playback of that camera, which a view
    /// then opens on a window. Every live view stops while recordings are open. A camera
    /// that the grid does not hold has none, and neither has a closed grid. Recordings that
    /// are opened while the scene is in the background are held from the start: the
    /// playback is told of the pause before a view opens its window.
    public func openRecordings(of id: String) {
        guard !closed, let tile = tiles.first(where: { $0.id == id }) else {
            return
        }
        playback?.pictureInPicture.onChange = nil
        playback?.close()
        playback = recordings(tile.camera)
        playback?.pictureInPicture.onChange = { [weak self] in self?.pauseUnseenPlayback() }
        pauseUnseenPlayback()
        apply()
    }

    /// Leaves the recordings: their playback closes, and the live views that were shown
    /// run again.
    public func leaveRecordings() {
        playback?.pictureInPicture.onChange = nil
        playback?.close()
        playback = nil
        apply()
    }

    /// Whether the tiles of the grid, or the views of the open group, are seen: the scene
    /// is not in the background, and no sheet, no focus, and no recordings lie over them.
    private var isSeen: Bool {
        active && !covered && !closed && focused == nil && playback == nil
    }

    /// The ids of the views of `views` that the cap lets run: the first `cap` of them
    /// that are in `onScreen`, in their order.
    private func underTheCap(_ views: [LiveTile], on onScreen: Set<String>) -> Set<String> {
        Set(views.map(\.id).filter(onScreen.contains).prefix(cap))
    }

    /// The ids of the tiles that run: those on screen, in the order of the owner, up to the
    /// cap, while the tiles are seen and no group is open.
    private var running: Set<String> {
        guard isSeen, group == nil else {
            return []
        }
        return underTheCap(tiles, on: onScreen)
    }

    /// The ids of the views of the open group that run: those on screen, in the order of
    /// the group, up to the cap, while the group is seen.
    private var runningInGroup: Set<String> {
        guard isSeen, let group else {
            return []
        }
        return underTheCap(group.tiles, on: groupOnScreen)
    }

    /// Starts `tile` and lets its sound play when it `runs`, and stops both when not.
    private func run(_ tile: LiveTile, runs: Bool) {
        if runs {
            tile.view.start()
            tile.sound?.resume()
        } else {
            tile.view.stop()
            tile.sound?.suspend()
        }
    }

    /// Starts each view that runs and stops each that does not. The sound of a view plays,
    /// when it is on, while its view runs.
    private func apply() {
        let running = running
        for tile in tiles {
            run(tile, runs: running.contains(tile.id))
        }
        let runningInGroup = runningInGroup
        for tile in group?.tiles ?? [] {
            run(tile, runs: runningInGroup.contains(tile.id))
        }
        // A focused view whose picture floats is still seen, though the scene is not.
        let floats = focused?.pictureInPicture.isActive ?? false
        if playback == nil, active || floats {
            focused?.view.start()
            focused?.sound?.resume()
        } else {
            focused?.view.stop()
            focused?.sound?.suspend()
            if playback != nil {
                focused?.pictureInPicture.stop()
            }
        }
    }

    /// Pauses playback that nobody sees: the scene is in the background and its picture does
    /// not float. Playback that played until then plays again once the scene is active
    /// (`moved(to:)`). Playback that has no window yet keeps the pause, and holds the window
    /// that arrives (`Playback.pause()`).
    private func pauseUnseenPlayback() {
        if !active, playback?.pictureInPicture.isActive != true {
            playback?.pause()
        }
    }

    /// Leaves the focus: its view stops. The tile of its camera, and the view of that
    /// camera in the open group, take the state of its sound, which is then turned off.
    private func leave() {
        focused?.view.stop()
        if let focused, let sound = focused.sound {
            for tile in tiles + (group?.tiles ?? []) where tile.id == focused.id {
                turn(tile.sound, on: sound.isOn)
            }
        }
        focused?.sound?.turnOff()
        focused?.pictureInPicture.onChange = nil
        focused?.pictureInPicture.close()
        focused = nil
    }

    /// A view of the camera `id` came on screen: its tile in the grid, or its view in the
    /// open group `group`. A view of a group that is not open changes nothing.
    public func appeared(_ id: String, in group: UUID? = nil) {
        if let group {
            guard group == self.group?.id else {
                return
            }
            groupOnScreen.insert(id)
        } else {
            onScreen.insert(id)
        }
        apply()
    }

    /// A view of the camera `id` left the screen: its tile in the grid, or its view in the
    /// open group `group`. A view of a group that is not open changes nothing.
    public func disappeared(_ id: String, in group: UUID? = nil) {
        if let group {
            guard group == self.group?.id else {
                return
            }
            groupOnScreen.remove(id)
        } else {
            onScreen.remove(id)
        }
        apply()
    }

    /// Whether a view of the camera `id` is on screen and past the cap, so that it shows
    /// the name of its camera and no picture. The view is its tile in the grid, or its view
    /// in the open group `group`.
    public func isOverTheCap(_ id: String, in group: UUID? = nil) -> Bool {
        if let group {
            guard group == self.group?.id, let tiles = self.group?.tiles else {
                return false
            }
            return isOverTheCap(id, among: tiles, on: groupOnScreen)
        }
        return isOverTheCap(id, among: tiles, on: onScreen)
    }

    /// Whether `id` is in `onScreen` and not among the first `cap` of `tiles` that are.
    private func isOverTheCap(
        _ id: String, among tiles: [LiveTile], on onScreen: Set<String>
    ) -> Bool {
        onScreen.contains(id) && !underTheCap(tiles, on: onScreen).contains(id)
    }

    /// Focuses the camera `id` on its main stream, and stops the tiles of the grid and the
    /// views of an open group. A camera that the grid does not hold is not focused. The
    /// sound of the focus starts on when the sound of the view it is made over is on: the
    /// view of the camera in the open group, or its tile. So a camera that is heard is
    /// heard on through its focus.
    public func focus(_ id: String) {
        guard !closed, let tile = tile(of: id) else {
            return
        }
        leave()
        focused = make(tile.camera, .main)
        // The grid applies its rule again when the picture floats or comes back.
        focused?.pictureInPicture.onChange = { [weak self] in self?.apply() }
        focused?.pictureInPicture.open()
        apply()
        // The rule is applied first, so a sound that may not play yet is turned on suspended.
        let shown = group?.tiles.first { $0.id == id } ?? tile
        if shown.sound?.isOn == true {
            turn(focused?.sound, on: true)
        }
    }

    /// Leaves the focus: its view stops, and what it was made over runs again. That is the
    /// views of the open group, or the tiles of the grid, that are on screen.
    public func unfocus() {
        leave()
        apply()
    }

    /// Closes the grid: every view stops, the focus and the open group are left, every
    /// sound is turned off, and nothing runs again. The connection closes its grid when it
    /// leaves the camera list, and reads `showing` before it does.
    public func close() {
        closed = true
        playback?.pictureInPicture.onChange = nil
        playback?.close()
        playback = nil
        unfocus()
        show(nil)
        for tile in tiles {
            tile.sound?.turnOff()
        }
    }

    /// A sheet came over the tiles of the grid and the views of the open group, or left
    /// them. They stop while it `covers` them, as they do while the scene is in the
    /// background, and those on screen run again once it is gone.
    ///
    /// The view that opens a sheet tells the grid where the sheet hides what is under it,
    /// as on an iPhone. A view under a sheet does not leave the screen, so nothing else
    /// says that it is not seen. No sheet that the grid is told of lies over a focused view
    /// or over the recordings, which run on.
    public func sheet(covers: Bool) {
        covered = covers
        apply()
    }

    /// Where the scene of the app stands, as the system reports it. An iPhone reports the
    /// phase of the scene. A Mac reports whether the app is seen (`init(seen:)`), since the
    /// phase of a scene there does not say so.
    public enum Scene: Sendable {
        /// The scene is in front and takes input. On a Mac, the app is seen.
        case active
        /// The scene is in front and takes no input, as under the app switcher. A Mac
        /// reports no such scene.
        case inactive
        /// The scene is not on screen. On a Mac, the app is not seen.
        case background

        /// The scene of an app that is `seen` or not: active when it is, and in the
        /// background when it is not. A Mac gets the fact from the occlusion state of the
        /// application, which holds `visible` while any part of any window of the app is on
        /// screen. So a window that is minimised, hidden, wholly covered, or on another
        /// Space is not seen.
        public init(seen: Bool) {
            self = seen ? .active : .background
        }
    }

    /// The scene of the app moved to `scene`. Nothing runs from the background until the
    /// scene is active again. A scene that is inactive changes nothing: it is passed on the
    /// way to the background and on the way back, and under the app switcher.
    ///
    /// Playback that the background paused plays again once the scene is active. The
    /// playback keeps that pause (`Playback.pause()`), since it alone is told when a person
    /// plays or pauses. So the scene plays nothing that a person played or paused since,
    /// and no playback that it found paused. A window that opened while the scene was away
    /// was held, and plays once the scene is active.
    public func moved(to scene: Scene) {
        switch scene {
        case .active:
            active = true
            playback?.resume()
        case .background:
            active = false
            // Playback whose picture floats is still seen, and plays on.
            pauseUnseenPlayback()
        case .inactive:
            return
        }
        apply()
    }
}
