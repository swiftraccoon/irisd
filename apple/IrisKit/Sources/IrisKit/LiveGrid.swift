import IrisFFI
import Observation

/// Which live views of the app run. A grid has a tile for each camera, on its sub stream, and
/// one camera can be focused, on its main stream. Only what is seen holds a session and a
/// decoder (`docs/research/15-apple-clients.md` §4):
///
/// - A tile runs while it is on screen, up to `cap` tiles in the order of the camera list.
/// - A focused camera runs alone: the tiles of the grid stop until the focus is left. Its
///   sound, when it is on, runs with it, and is turned off as the focus is left.
/// - Nothing runs while the scene of the app is in the background, except a focused view
///   whose picture floats, which is still seen.
/// - While the recordings of a camera are open, no live view runs. Their playback is paused
///   as the scene goes to the background, unless its picture floats, and as a picture that
///   floats comes back while the scene is there. It is closed with the grid.
/// - A grid that was closed runs nothing again.
@MainActor @Observable
public final class LiveGrid {
    /// The most tiles that decode at once. An iPhone and a Mac each drew sixteen streams of
    /// 1920×1080 with none dropped (`docs/research/15-apple-clients.md` §3.9), and the Linux
    /// viewer decodes sixteen tiles at most.
    public static let cap = 16

    /// The tiles of the grid, one for each camera, in the order of the camera list.
    public let tiles: [LiveTile]

    /// The view of the focused camera, on its main stream, while one is focused.
    public private(set) var focused: LiveTile?

    /// The playback of the recordings of a camera, while it is open.
    public private(set) var playback: Playback?

    private let cap: Int
    private let make: (Camera, StreamKind) -> LiveTile?
    private let recordings: (Camera) -> Playback?
    private var onScreen: Set<String> = []
    private var active = true
    private var closed = false

    /// Makes the grid of `cameras` with `cap` tiles at once, whose tiles `make` makes. A
    /// camera that `make` gives no tile for is left out.
    init(
        cameras: [Camera], cap: Int, make: @escaping (Camera, StreamKind) -> LiveTile?,
        recordings: @escaping (Camera) -> Playback? = { _ in nil }
    ) {
        self.cap = cap
        self.make = make
        self.recordings = recordings
        tiles = cameras.compactMap { make($0, .sub) }
    }

    /// Opens the recordings of the camera `id`: the playback of that camera, which a view
    /// then opens on a window. Every live view stops while recordings are open. A camera
    /// that the grid does not hold has none, and neither has a closed grid.
    public func openRecordings(of id: String) {
        guard !closed, let tile = tiles.first(where: { $0.id == id }) else {
            return
        }
        playback?.pictureInPicture.onChange = nil
        playback?.close()
        playback = recordings(tile.camera)
        playback?.pictureInPicture.onChange = { [weak self] in self?.pauseUnseenPlayback() }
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

    /// The ids of the tiles that run: those on screen, in the order of the list, up to the
    /// cap, while the scene is not in the background and no camera is focused.
    private var running: Set<String> {
        guard active, !closed, focused == nil, playback == nil else {
            return []
        }
        return Set(tiles.map(\.id).filter(onScreen.contains).prefix(cap))
    }

    /// Starts each view that runs and stops each that does not.
    private func apply() {
        let running = running
        for tile in tiles {
            if running.contains(tile.id) {
                tile.view.start()
            } else {
                tile.view.stop()
            }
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
    /// not float.
    private func pauseUnseenPlayback() {
        if !active, playback?.pictureInPicture.isActive != true {
            playback?.pause()
        }
    }

    /// Leaves the focus: its view stops and its sound is turned off.
    private func leave() {
        focused?.view.stop()
        focused?.sound?.turnOff()
        focused?.pictureInPicture.onChange = nil
        focused?.pictureInPicture.close()
        focused = nil
    }

    /// The tile of the camera `id` came on screen.
    public func appeared(_ id: String) {
        onScreen.insert(id)
        apply()
    }

    /// The tile of the camera `id` left the screen.
    public func disappeared(_ id: String) {
        onScreen.remove(id)
        apply()
    }

    /// Whether the tile of the camera `id` is on screen and past the cap, so that it shows
    /// the name of its camera and no picture.
    public func isOverTheCap(_ id: String) -> Bool {
        onScreen.contains(id)
            && !tiles.map(\.id).filter(onScreen.contains).prefix(cap).contains(id)
    }

    /// Focuses the camera `id` on its main stream, and stops the tiles of the grid. A camera
    /// that the grid does not hold is not focused.
    public func focus(_ id: String) {
        guard !closed, let tile = tiles.first(where: { $0.id == id }) else {
            return
        }
        leave()
        focused = make(tile.camera, .main)
        // The grid applies its rule again when the picture floats or comes back.
        focused?.pictureInPicture.onChange = { [weak self] in self?.apply() }
        focused?.pictureInPicture.open()
        apply()
    }

    /// Leaves the focus: its view stops, and the tiles on screen run again.
    public func unfocus() {
        leave()
        apply()
    }

    /// Closes the grid: every view stops, the focus is left, and nothing runs again. The
    /// connection closes its grid when it leaves the camera list.
    public func close() {
        closed = true
        playback?.pictureInPicture.onChange = nil
        playback?.close()
        playback = nil
        unfocus()
    }

    /// Where the scene of the app stands, as the system reports it.
    public enum Scene: Sendable {
        /// The scene is in front and takes input.
        case active
        /// The scene is in front and takes no input, as under the app switcher.
        case inactive
        /// The scene is not on screen.
        case background
    }

    /// The scene of the app moved to `scene`. Nothing runs from the background until the
    /// scene is active again. A scene that is inactive changes nothing: it is passed on the
    /// way to the background and on the way back, and under the app switcher.
    public func moved(to scene: Scene) {
        switch scene {
        case .active:
            active = true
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
