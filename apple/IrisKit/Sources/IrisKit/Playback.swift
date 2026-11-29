import Foundation
import IrisFFI
import Observation
import QuartzCore

/// What plays a recording: the player of the platform, behind a protocol, so that the tests
/// of the model run without one.
@MainActor
protocol RecordedPlayer: AnyObject {
    /// The layer that the picture is drawn in, which a view hosts.
    var layer: CALayer { get }
    /// Opens the playlist at `entry`, whose requests `loader` answers.
    func open(_ entry: URL, loader: PlaylistLoader)
    /// Stops and lets go of what was opened.
    func close()
    /// Plays.
    func play()
    /// Pauses.
    func pause()
    /// Where the player is, in microseconds from the start of the playlist, or nothing
    /// before it has a place.
    var positionUs: UInt64? { get }
    /// Whether the player plays.
    var isPlaying: Bool { get }
    /// Why the player failed, or nothing while it has not.
    var failure: String? { get }
    /// Seeks to `offsetUs` microseconds from the start of the playlist, or to a place within
    /// `toleranceUs` of it either way, and returns once the player is there.
    func seek(toUs offsetUs: UInt64, toleranceUs: UInt64) async
}

/// The playback of the recordings of one camera: the window a person picked, the recording
/// of that window, and the player that plays it (`docs/research/15-apple-clients.md` §6).
///
/// A window is fetched whole before any of it is shown, and the timeline and the player take
/// the one recording. A window that is asked for while another is fetched takes its place:
/// the answer of the earlier request sets nothing.
@MainActor @Observable
public final class Playback {
    /// What playback shows.
    public enum Phase: Equatable, Sendable {
        /// Playback is not open.
        case idle
        /// The window is being fetched.
        case loading
        /// The recording of the window is in the player.
        case ready
        /// Nothing was recorded in the window.
        case nothingRecorded
        /// The daemon or the transport refused the window.
        case refused(Refusal)
        /// The player failed, for the reason given.
        case failed(String)
    }

    /// How far from an event a touch still seeks to it, as in the Linux viewer.
    static let eventReachUs: UInt64 = 5_000_000
    /// How far from the place asked a seek may land.
    static let seekToleranceUs: UInt64 = 500_000
    /// How often the player is read.
    static let readingPeriod = Duration.milliseconds(250)

    /// What fetches the recording of a window.
    typealias Load =
        @Sendable (Camera, StreamKind, TimeWindow) async -> Result<Recording, Refusal>

    /// What playback shows.
    public private(set) var phase = Phase.idle
    /// The window a person picked.
    public private(set) var choice: WindowChoice
    /// The camera.
    public let camera: Camera
    /// The wall time that the player shows, in microseconds since the Unix epoch, or nothing
    /// before the player has a place.
    public private(set) var playheadUs: Int64?
    /// Whether the player plays, as of its last reading.
    public private(set) var isPlaying = false

    /// The loader that answers the playlist requests of the player. It holds the selection
    /// of the recording that is in the player, and none otherwise.
    let playlists = PlaylistLoader()

    private let load: Load
    private let player: any RecordedPlayer
    private let now: @MainActor () -> Int64
    private let wait: @Sendable (Duration) async -> Void
    private var recording: Recording?

    /// The number of the last request. The answer of a request that another followed sets
    /// nothing.
    private var attempt = 0

    /// Makes the playback of `camera`, which opens on the last hour before `now`, in
    /// microseconds since the Unix epoch. `wait` waits between two readings of the player.
    init(
        camera: Camera, load: @escaping Load, player: any RecordedPlayer,
        now: @escaping @MainActor () -> Int64,
        wait: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        self.camera = camera
        self.load = load
        self.player = player
        self.now = now
        self.wait = wait
        choice = WindowChoice(endingAt: now())
    }

    /// The layer that the picture of the recording is drawn in, which a view hosts.
    public var layer: CALayer { player.layer }
    /// The timeline of the window, once it is fetched.
    public var timeline: Timeline? { recording?.timeline }
    /// What the stream recorded in the window.
    public var segments: [Segment] { recording?.segments ?? [] }
    /// The events of the camera in the window.
    public var events: [EventRecord] { recording?.events ?? [] }
    /// Whether a later window holds a time before the present.
    public var canGoLater: Bool { choice.canGoLater(nowUs: now()) }

    /// Lets go of the recording that is shown: the player closes, and the loader holds no
    /// selection.
    private func release() {
        player.close()
        playlists.hold(nil)
        recording = nil
        playheadUs = nil
        isPlaying = false
    }

    /// Fetches the window of the choice and plays its main stream, with its sound when the
    /// camera records sound. What played before is closed first.
    public func open() async {
        attempt += 1
        let mine = attempt
        release()
        guard let window = try? choice.window() else {
            phase = .refused(.failed("the window is outside the range of time"))
            return
        }
        phase = .loading
        let loaded = await load(camera, .main, window)
        guard mine == attempt else {
            return
        }
        switch loaded {
        case .failure(let refusal):
            phase = .refused(refusal)
        case .success(let recording):
            self.recording = recording
            guard let selection = recording.selection,
                let entry = PlaylistURL.url(of: selection.entry())
            else {
                phase = .nothingRecorded
                return
            }
            playlists.hold(selection)
            player.open(entry, loader: playlists)
            player.play()
            phase = .ready
        }
    }

    /// Steps the window one length earlier and plays it.
    public func earlier() async {
        choice.earlier()
        await open()
    }

    /// Steps the window one length later, never past the present, and plays it.
    public func later() async {
        choice.later(nowUs: now())
        await open()
    }

    /// Makes the window `length` long, up to the end it has, and plays it.
    public func pick(_ length: WindowChoice.Length) async {
        choice.pick(length)
        await open()
    }

    /// Reads the player: where it is, as the wall time the timeline maps its place to, and
    /// whether it plays. A player that failed is closed, and playback shows its failure.
    /// Outside a ready window a reading sets nothing.
    public func tick() {
        guard phase == .ready else {
            return
        }
        if let failure = player.failure {
            release()
            phase = .failed(failure)
            return
        }
        isPlaying = player.isPlaying
        playheadUs = player.positionUs.flatMap { timeline?.wallTime(offsetUs: $0) }
    }

    /// Reads the player every quarter second, as the Linux viewer does, until the task is
    /// cancelled. A view runs it while it shows playback.
    public func follow() async {
        while !Task.isCancelled {
            tick()
            await wait(Self.readingPeriod)
        }
    }

    /// Pauses a player that plays, and plays one that is paused.
    public func togglePlay() {
        guard phase == .ready else {
            return
        }
        if player.isPlaying {
            player.pause()
        } else {
            player.play()
        }
        isPlaying = player.isPlaying
    }

    /// Pauses a player that plays, as the app leaves the screen.
    public func pause() {
        guard phase == .ready, player.isPlaying else {
            return
        }
        player.pause()
        isPlaying = false
    }

    /// Seeks to the wall time `wallUs`, in microseconds since the Unix epoch, as a touch on
    /// the timeline asks. A time within five seconds of an event seeks to the event. A time
    /// in a gap seeks to the next recorded instant, where the timeline maps it. The player
    /// may land within half a second of the place: a seek to the very frame took up to two
    /// seconds (`docs/research/15-apple-clients.md` §3.10). The playhead then shows where
    /// the player is.
    public func seek(toWall wallUs: Int64) async {
        guard phase == .ready, let timeline else {
            return
        }
        let event = timeline.nearestEvent(time: wallUs, withinUs: Self.eventReachUs)
        let offset = timeline.playlistOffsetUs(time: event?.nvrTime ?? wallUs)
        await player.seek(toUs: offset, toleranceUs: Self.seekToleranceUs)
        tick()
    }

    /// Leaves playback: the player closes, the loader holds no selection, and a window that
    /// arrives after this sets nothing.
    public func close() {
        attempt += 1
        release()
        phase = .idle
    }
}

extension Playback.Phase {
    /// The words a view puts over the picture of playback, or nothing while the picture
    /// speaks for itself: a recording in the player, and playback that is not open.
    public var caption: String? {
        switch self {
        case .idle, .ready:
            nil
        case .loading:
            "Loading"
        case .nothingRecorded:
            "Nothing was recorded in this window."
        case .refused(let refusal):
            refusal.message
        case .failed(let reason):
            "The recording did not play: \(reason)"
        }
    }
}
