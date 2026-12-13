import Foundation
import IrisFFI
import QuartzCore
import Testing

@testable import IrisKit

/// A grid over scripted sessions that wait, with what the tests of its layout and of its
/// groups read. The camera `quiet` has no sound, and every other has.
///
/// Two sets of cameras make a tile and a view of a group differ. The daemon refuses the sound
/// of the tile of each camera of `refused`, as it does for a stream with no feed. The view
/// that a group has of each camera of `silent` has no sound, and neither has the focused
/// view of each camera of `mute`.
@MainActor
final class GridFixture {
    /// What the grid handed out, which its closures write.
    @MainActor
    private final class Log {
        var saved: [CameraLayout] = []
        var members: [LiveTile] = []
    }

    /// What the sessions of the views did. A view that starts opens one.
    let record = Record()
    /// The grid.
    let grid: LiveGrid
    private let log = Log()
    /// How many views a grid of the fixture runs at once.
    private let cap: Int
    /// What makes a tile of a grid of the fixture, and a focused view.
    private let make: (Camera, StreamKind) -> LiveTile?
    /// What makes a view of a group of a grid of the fixture.
    private let member: (Camera, StreamKind) -> LiveTile?
    /// What makes the playback of a camera of a grid of the fixture.
    private let recordings: (Camera) -> Playback?

    /// Each layout that the grid kept, in order.
    var saved: [CameraLayout] { log.saved }
    /// Each view that the grid had made for a group, in order.
    var members: [LiveTile] { log.members }

    /// Makes a grid of the cameras `ids`, arranged by `layout`, with `cap` views at once.
    /// The sounds of its views play over `session`.
    init(
        _ ids: [String] = ["a", "b", "c", "d"], layout: CameraLayout = CameraLayout(),
        cap: Int = 16, session: any AudioSession = CountingSession(),
        refused: Set<String> = [], silent: Set<String> = [], mute: Set<String> = [],
        recordings: @escaping (Camera) -> Playback? = { _ in nil }
    ) {
        let make: (Camera, StreamKind) -> LiveTile? = { [record] camera, kind in
            var sound = Sound.held
            if kind == .sub, refused.contains(camera.id) {
                sound = .refused
            } else if kind == .main, mute.contains(camera.id) {
                sound = .none
            }
            return Self.tile(
                camera, kind, floats: kind == .main, sound: sound, record: record,
                session: session)
        }
        let member: (Camera, StreamKind) -> LiveTile? = { [record, log] camera, kind in
            let tile = Self.tile(
                camera, kind, floats: false,
                sound: silent.contains(camera.id) ? .none : .held, record: record,
                session: session)
            if let tile {
                log.members.append(tile)
            }
            return tile
        }
        self.cap = cap
        self.make = make
        self.member = member
        self.recordings = recordings
        grid = LiveGrid(
            cameras: Self.cameras(ids), cap: cap, layout: layout, make: make,
            recordings: recordings, member: member, save: { [log] in log.saved.append($0) })
    }

    /// The cameras `ids`. Each has its id as its name, unless `names` holds another for it.
    private static func cameras(_ ids: [String], names: [String: String] = [:]) -> [Camera] {
        ids.map {
            Camera(id: $0, name: names[$0] ?? $0, provisioned: false, hasAudio: $0 != "quiet")
        }
    }

    /// Makes the grid of the cameras `ids` in place of `before`, or of the grid of the
    /// fixture when none is given, as a camera list that differs makes one. It has the
    /// layout of the grid of the fixture, and its views are made as those of that grid are.
    /// A camera has its id as its name, unless `names` holds another for it.
    func grid(
        of ids: [String], names: [String: String] = [:], inPlaceOf before: LiveGrid? = nil
    ) -> LiveGrid {
        LiveGrid(
            cameras: Self.cameras(ids, names: names), cap: cap, layout: grid.layout,
            inPlaceOf: before ?? grid, make: make, recordings: recordings, member: member,
            save: { [log] in log.saved.append($0) })
    }

    /// What a view of a camera that has sound gets for it.
    private enum Sound {
        /// A sound over a session that waits.
        case held
        /// A sound whose session the daemon refuses with 404, as a stream with no feed.
        case refused
        /// No sound.
        case none
    }

    /// A view of the stream `kind` of `camera`. Its session waits, so that a started view
    /// stays started, unless the daemon has `refused` it. A refused view counts its sessions
    /// by itself, since the first one of a record is the one that is refused.
    private static func view(
        _ camera: Camera, _ kind: StreamKind, refused: Bool = false, record: Record
    ) -> LiveView? {
        let sockets =
            refused
            ? ScriptedSockets(
                [[.ended(.refused(status: 404), nil)]], record: Record(), held: false)
            : ScriptedSockets([], record: record, held: true)
        guard
            let origin = try? ApiOrigin.parse(text: "https://nvr.example:8443"),
            let bearer = Bearer("sentinel-token"),
            let feed = try? LiveFeed(
                origin: origin, camera: camera.id, kind: kind, bearer: bearer,
                sockets: sockets, pause: { _ in })
        else {
            return nil
        }
        return LiveView(feed: feed, taker: LivePicture(sink: FakeSink()))
    }

    /// A tile of the stream `kind` of `camera`, with the sound `sound` when the camera has
    /// one, and with Picture in Picture when it `floats`.
    private static func tile(
        _ camera: Camera, _ kind: StreamKind, floats: Bool, sound: Sound, record: Record,
        session: any AudioSession
    ) -> LiveTile? {
        guard let picture = view(camera, kind, record: record) else {
            return nil
        }
        let sound =
            camera.hasAudio && sound != .none
            ? view(camera, .audio, refused: sound == .refused, record: record) : nil
        return LiveTile(
            camera: camera, kind: kind, view: picture, layer: CALayer(),
            sound: sound.map { SoundSwitch(view: $0, session: session) },
            pictureInPicture: PictureInPicture(floating: floats ? FakeFloating() : nil))
    }

    /// The layout that was stored with `order` and no group.
    static func layout(order: [String]) throws -> CameraLayout {
        let stored = try JSONSerialization.data(
            withJSONObject: ["version": 2, "order": order, "groups": [Any]()])
        return CameraLayout(stored: stored)
    }

    /// Adds a group named `name` that holds the cameras `ids`, and gives its identity.
    func group(_ name: String = "Outside", of ids: [String]) throws -> UUID {
        let id = try grid.addGroup(named: name)
        for camera in ids {
            grid.put(camera, in: id)
        }
        return id
    }

    /// Adds a group of the cameras `ids`, opens it, and brings each of its views on screen.
    /// It gives the identity of the group.
    func opened(_ name: String = "Outside", of ids: [String]) throws -> UUID {
        let id = try group(name, of: ids)
        grid.openGroup(id)
        for tile in grid.group?.tiles ?? [] {
            grid.appeared(tile.id, in: id)
        }
        return id
    }

    /// Brings every tile of the grid on screen.
    func showTiles() {
        for tile in grid.tiles {
            grid.appeared(tile.id)
        }
    }

    /// The ids of the tiles of the grid whose views are started.
    var started: [String] {
        grid.tiles.filter { $0.view.phase != .idle }.map(\.id)
    }

    /// The ids of the views of the open group that are started.
    var startedInGroup: [String] {
        (grid.group?.tiles ?? []).filter { $0.view.phase != .idle }.map(\.id)
    }

    /// The ids of the tiles of the grid whose sounds play: their audio feeds run.
    var sounding: [String] {
        grid.tiles.filter { $0.sound.map { $0.view.phase != .idle } ?? false }.map(\.id)
    }

    /// The ids of the views of the open group whose sounds play.
    var soundingInGroup: [String] {
        (grid.group?.tiles ?? [])
            .filter { $0.sound.map { $0.view.phase != .idle } ?? false }.map(\.id)
    }

    /// The sound of the tile of the camera `id`.
    func sound(of id: String) throws -> SoundSwitch {
        try #require(grid.tiles.first { $0.id == id }?.sound)
    }

    /// The sound of the view of the camera `id` in the open group.
    func soundInGroup(of id: String) throws -> SoundSwitch {
        try #require(grid.group?.tiles.first { $0.id == id }?.sound)
    }

    /// Turns on the sound of the tile of the camera `id`, which the daemon refuses, and gives
    /// its switch once it has no feed. It waits for that two seconds at most. The tile is on
    /// screen before the call, since the feed of a sound runs with its tile.
    @discardableResult
    func noFeed(of id: String) async throws -> SoundSwitch {
        let sound = try sound(of: id)
        sound.toggle()
        for _ in 0..<200 where !sound.hasNoFeed {
            try? await Task.sleep(for: .milliseconds(10))
        }
        try #require(sound.hasNoFeed)
        return sound
    }

    /// Waits until the views opened `count` sessions, for two seconds at most.
    func sessions(_ count: Int) async {
        for _ in 0..<200 where record.opened.count < count {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Waits until `count` sessions of the views were closed, for two seconds at most.
    func closes(_ count: Int) async {
        for _ in 0..<200 where record.closes < count {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}
