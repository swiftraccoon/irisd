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
    /// What floats the picture over the other windows, where the platform has it.
    var floating: (any Floating)? { get }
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
    /// What keeps an event until a time, or releases it, and gives the recording after.
    typealias Keep =
        @Sendable (EventRecord, Int64?, Recording) async -> Result<Recording, Refusal>
    /// How long an event is kept, as in the Linux viewer: thirty days.
    static let keepUs: Int64 = 30 * 86_400 * 1_000_000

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
    /// Where the range to export starts, in microseconds since the Unix epoch, once a person
    /// marked it.
    public internal(set) var markInUs: Int64?
    /// Where the range to export ends, once a person marked it.
    public internal(set) var markOutUs: Int64?

    /// The loader that answers the playlist requests of the player. It holds the selection
    /// of the recording that is in the player, and none otherwise.
    let playlists = PlaylistLoader()

    /// The export of a range of the recordings of the camera.
    public let export: Export
    /// The strip of thumbnails over the timeline of the window.
    public let thumbnails: Thumbnails
    /// Picture in Picture of the player, where the platform has it.
    public let pictureInPicture: PictureInPicture

    /// Why the last keep of an event was refused, or nothing.
    public private(set) var keepRefusal: Refusal?

    private let keep: Keep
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
        camera: Camera, load: @escaping Load, player: any RecordedPlayer, export: Export,
        thumbnails: Thumbnails, keep: @escaping Keep, now: @escaping @MainActor () -> Int64,
        wait: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        self.camera = camera
        self.load = load
        self.player = player
        self.export = export
        self.thumbnails = thumbnails
        self.keep = keep
        pictureInPicture = PictureInPicture(floating: player.floating)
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
        clearMarks()
        thumbnails.clear()
        keepRefusal = nil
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
            thumbnails.load(window: window, segments: recording.segments)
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

    /// The wall time of the place of the player, read afresh. There is none outside a ready
    /// window, nor before the player has a place.
    private func placeToMark() -> Int64? {
        tick()
        return playheadUs
    }

    /// Marks the start of the range to export at the place of the player. Outside a ready
    /// window, and before the player has a place, it sets nothing.
    public func markIn() {
        if let place = placeToMark() {
            markInUs = place
        }
    }

    /// Marks the end of the range to export at the place of the player, as `markIn()` marks
    /// its start.
    public func markOut() {
        if let place = placeToMark() {
            markOutUs = place
        }
    }

    /// Removes both marks, so no range is marked.
    public func clearMarks() {
        markInUs = nil
        markOutUs = nil
    }

    /// What the two marks make, by the rule of `iris-client`: a range once both are set and
    /// the out mark is after the in mark. The marks belong to the recording that is shown,
    /// so a window that opens has none.
    public var marked: Marked {
        do {
            guard let range = try exportWindow(markIn: markInUs, markOut: markOutUs) else {
                return .nothing
            }
            return .range(range)
        } catch {
            return .refused(Refusal(error, origin: ""))
        }
    }

    /// The event at the playhead: the nearest within five seconds, as a touch on the
    /// timeline finds one.
    public var eventAtPlayhead: EventRecord? {
        playheadUs.flatMap { timeline?.nearestEvent(time: $0, withinUs: Self.eventReachUs) }
    }

    /// Keeps the event at the playhead from retention for thirty days from the present, or
    /// releases it when it is kept. The events of the window then hold it as the daemon
    /// lists it, and the player goes on as it was. A refusal is shown and changes nothing.
    /// An answer that arrives after the window went sets nothing.
    public func toggleKeep() async {
        guard let event = eventAtPlayhead, let recording else {
            return
        }
        let mine = attempt
        let until = event.retainUntil == nil ? now() + Self.keepUs : nil
        let answered = await keep(event, until, recording)
        guard mine == attempt else {
            return
        }
        switch answered {
        case .success(let kept):
            self.recording = kept
            keepRefusal = nil
        case .failure(let refusal):
            keepRefusal = refusal
        }
    }

    /// Starts the export of the range between the marks. Marks that make no range start
    /// none. An export goes on when another window opens, and ends when playback is left.
    public func exportMarked() {
        if case .range(let range) = marked {
            export.start(range)
        }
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
    /// arrives after this sets nothing. An export that runs is stopped, and the file of one
    /// that is done is removed.
    public func close() {
        attempt += 1
        release()
        export.clear()
        pictureInPicture.stop()
        phase = .idle
    }
}

extension Playback {
    /// What the two marks of an export make.
    public enum Marked: Sendable {
        /// No range: a mark is missing, or the out mark is not after the in mark.
        case nothing
        /// The range between the marks, which the API takes.
        case range(TimeWindow)
        /// A range that the API does not take.
        case refused(Refusal)
    }
}

extension Playback {
    /// The words a view shows about the marks: which mark is missing, why two marks make no
    /// range, the length of the range they make, or the text of its refusal. There are none
    /// while no mark is set.
    public var marksCaption: String? {
        switch (marked, markInUs, markOutUs) {
        case (.range(let range), _, _):
            let seconds = (range.toUs() - range.fromUs()) / 1_000_000
            let length = seconds < 60 ? "\(seconds) s" : "\(seconds / 60) min \(seconds % 60) s"
            return "\(length) marked"
        case (.refused(let refusal), _, _):
            return refusal.message
        case (.nothing, nil, nil):
            return nil
        case (.nothing, _, nil):
            return "Set the out mark."
        case (.nothing, nil, _):
            return "Set the in mark."
        case (.nothing, _, _):
            return "The out mark must be after the in mark."
        }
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

extension EventRecord {
    /// The words a view shows for the event: the label of its kind as `iris-client` gives
    /// it, and that the event is kept when it is.
    public var words: String {
        let label = eventLabel(kind: kind)
        return retainUntil == nil ? label : "\(label) (kept)"
    }
}
