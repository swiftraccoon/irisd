import Foundation
import IrisFFI
import Synchronization
import Testing

@testable import IrisKit

/// What a scripted daemon answers a request with.
private enum Answered: Sendable {
    /// A status with a content type and a body.
    case answer(UInt16, String, String)
    /// An error of the session.
    case failure(URLError.Code)
}

/// A fetcher that answers each request by the whole URL text when a reply is scripted for it,
/// by the path otherwise, and by no event for a page of the events after a cursor. It records
/// each request.
private final class ScriptedDaemon: Fetching {
    struct Sent: Equatable, Sendable {
        let path: String
        let query: String
        let token: String
        var body: Data?
    }

    private let replies: [String: Answered]
    private let sent = Mutex<[Sent]>([])
    /// The paths whose requests wait for their answers.
    private let held = Mutex<Set<String>>([])

    /// Each request, in order.
    var requests: [Sent] { sent.withLock { $0 } }
    /// The path of each request, in order.
    var paths: [String] { requests.map(\.path) }

    /// Makes a daemon that answers the request of each path of `replies`, and 404 for any
    /// other.
    init(_ replies: [String: Answered]) {
        self.replies = replies
    }

    /// The requests of `path` wait for their answers until `release()`.
    func hold(_ path: String) {
        held.withLock { _ = $0.insert(path) }
    }

    /// Answers the requests that wait, and holds none after.
    func release() {
        held.withLock { $0 = [] }
    }

    /// Waits until a request of `path` was sent, for a second at most.
    func asked(_ path: String) async {
        for _ in 0..<200 where !paths.contains(path) {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// The reply to the request of `path` with `query`.
    private func reply(path: String, query: String) -> Answered {
        let text = query.isEmpty ? path : path + "?" + query
        if let reply = replies[text] {
            return reply
        }
        if path == eventsPath && query.contains("after_us=") {
            return .answer(200, json, "[]")
        }
        return replies[path] ?? .answer(404, "application/json", #"{"error":"none"}"#)
    }

    func send(_ request: HttpRequest, bearer: Bearer) async throws -> Received {
        let url = try #require(URLComponents(string: request.url()))
        let query = url.query ?? ""
        sent.withLock {
            $0.append(
                Sent(
                    path: url.path, query: query, token: bearer.token,
                    body: request.body()))
        }
        while held.withLock({ $0.contains(url.path) }) {
            try? await Task.sleep(for: .milliseconds(2))
        }
        let reply = reply(path: url.path, query: query)
        switch reply {
        case .answer(let status, let type, let body):
            let head = AnswerHead(status: status, contentType: type, finalUrl: request.url())
            return Received(head: head, body: Data(body.utf8))
        case .failure(let code):
            throw URLError(code)
        }
    }
}

private let json = "application/json"
private let m3u8 = "application/vnd.apple.mpegurl"
private let segmentsPath = "/api/streams/cam1/main/segments"
private let eventsPath = "/api/events"
private let videoPath = "/api/streams/cam1/main/hls/vod.m3u8"
private let audioPath = "/api/streams/cam1/audio/hls/vod.m3u8"

/// One span, from 10 s to 12 s.
private let spans = #"[{"wall_start_us":10000000,"wall_end_us":12000000,"sealed":true}]"#
/// A motion at 5 s and another at 11 s.
private let motions = """
    [{"id":7,"kind":"motion","nvr_time":5000000,"retain_until_us":null},
     {"id":8,"kind":"motion","nvr_time":11000000,"retain_until_us":null}]
    """

/// The query of the page after the motions at 5 s and 11 s.
private let afterMotions =
    "camera=cam1&from=0&to=60000000&limit=2000&after_us=11000000&after_id=8"

/// Two seconds recorded from 10 s and one second from 30 s, with the media under `path`.
private func playlist(_ path: String) -> String {
    """
    #EXTM3U
    #IRIS-FRAGMENT:WALL-US=10000000,DURATION-TICKS=180000
    #EXTINF:2.00000,
    \(path)/1/file.mp4
    #IRIS-FRAGMENT:WALL-US=30000000,DURATION-TICKS=90000
    #EXTINF:1.00000,
    \(path)/2/file.mp4
    #EXT-X-ENDLIST

    """
}

/// A recording of the first hour of time for the tests of playback. It holds two seconds
/// recorded from 10 s and one from 30 s, with its sound, and a motion at 5 s and at 11 s.
/// With `nothing`, it is a recording of an hour in which nothing was recorded.
/// With `whole`, the daemon says that the stream recorded the whole hour.
func sampleRecording(nothing: Bool = false, whole: Bool = false) async throws -> Recording {
    let hour = #"[{"wall_start_us":0,"wall_end_us":3600000000,"sealed":true}]"#
    let spans = nothing ? "[]" : hour
    let replies =
        nothing || whole ? recorded(with: segmentsPath, .answer(200, json, spans)) : recorded
    let loader = RecordingLoader(
        origin: try ApiOrigin.parse(text: "https://nvr.example:8443"),
        bearer: try #require(Bearer("sentinel-token")), fetcher: ScriptedDaemon(replies))
    let window = try TimeWindow(fromUs: 0, toUs: 3_600_000_000)
    return try await loader.load(camera: front, kind: .main, window: window).get()
}

/// What a daemon answers for a window that recorded a picture and its sound.
private let recorded: [String: Answered] = [
    segmentsPath: .answer(200, json, spans),
    eventsPath: .answer(200, json, motions),
    videoPath: .answer(200, m3u8, playlist("/api/segments")),
    audioPath: .answer(200, m3u8, playlist("/api/sound")),
]

/// A camera whose sound the daemon records, and one whose sound it does not.
private let front = Camera(id: "cam1", name: "Front", provisioned: false, hasAudio: true)
private let silent = Camera(id: "cam1", name: "Yard", provisioned: false, hasAudio: false)

/// The loader over `daemon`, with the origin and bearer of the tests.
private func loader(_ daemon: ScriptedDaemon) throws -> RecordingLoader {
    RecordingLoader(
        origin: try ApiOrigin.parse(text: "https://nvr.example:8443"),
        bearer: try #require(Bearer("sentinel-token")), fetcher: daemon)
}

/// What `daemon` gives for the first minute of the stream `kind` of `camera`.
private func load(
    _ daemon: ScriptedDaemon, camera: Camera = front, kind: StreamKind = .main
) async throws -> Result<Recording, Refusal> {
    let window = try TimeWindow(fromUs: 0, toUs: 60_000_000)
    return try await loader(daemon).load(camera: camera, kind: kind, window: window)
}

/// Why `result` is no recording, or nothing when it is one.
private func refusal(of result: Result<Recording, Refusal>) -> Refusal? {
    if case .failure(let refusal) = result { refusal } else { nil }
}

/// `recorded` with the reply of `path` replaced by `reply`.
private func recorded(with path: String, _ reply: Answered) -> [String: Answered] {
    recorded.merging([path: reply]) { _, replaced in replaced }
}

/// The events are asked for beside the rest, so the order of the requests is read apart
/// from them, and the events apart from the rest.
@Test func aWindowIsAskedForItsSegmentsThenItsPlaylists() async throws {
    let daemon = ScriptedDaemon(recorded)
    _ = try await load(daemon)
    #expect(daemon.paths.filter { $0 != eventsPath } == [segmentsPath, videoPath, audioPath])
}

@Test func aWindowIsAskedForItsEventsUntilAPageHoldsNone() async throws {
    let daemon = ScriptedDaemon(recorded)
    _ = try await load(daemon)
    #expect(daemon.paths.filter { $0 == eventsPath }.count == 2)
}

@Test func eachRequestOfAWindowCarriesTheBearer() async throws {
    let daemon = ScriptedDaemon(recorded)
    _ = try await load(daemon)
    #expect(daemon.requests.map(\.token) == Array(repeating: "sentinel-token", count: 5))
}

@Test func theEventsAreAskedPageAfterPage() async throws {
    let daemon = ScriptedDaemon(recorded)
    _ = try await load(daemon)
    let queries = daemon.requests.filter { $0.path == eventsPath }.map(\.query)
    #expect(
        queries == [
            "camera=cam1&from=0&to=60000000&limit=2000",
            "camera=cam1&from=0&to=60000000&limit=2000&after_us=11000000&after_id=8",
        ])
}

@Test func theEventsOfAWindowAreJoinedFromItsPages() async throws {
    let later = #"[{"id":9,"kind":"motion","nvr_time":20000000,"retain_until_us":null}]"#
    let replies = recorded(with: eventsPath + "?" + afterMotions, .answer(200, json, later))
    let daemon = ScriptedDaemon(replies)
    let recording = try await load(daemon).get()
    #expect(recording.events.map(\.id) == [7, 8, 9])
    #expect(daemon.requests.filter { $0.path == eventsPath }.count == 3)
}

@Test func aRefusalOfALaterPageIsTheRefusalOfTheWindow() async throws {
    let replies = recorded(with: eventsPath + "?" + afterMotions, .answer(500, json, "{}"))
    let daemon = ScriptedDaemon(replies)
    guard case .failure(.refused) = try await load(daemon) else {
        Issue.record("the load passed a refusal of a later page")
        return
    }
    // No page is asked for after the one that was refused.
    #expect(daemon.paths.filter { $0 == eventsPath }.count == 2)
}

@Test func aPageThatRepeatsIsTheRefusalOfTheWindow() async throws {
    let replies = recorded(with: eventsPath + "?" + afterMotions, .answer(200, json, motions))
    let daemon = ScriptedDaemon(replies)
    let result = try await load(daemon)
    #expect(refusal(of: result) == .answer("events are out of order in response"))
}

@Test func thePlaylistIsAskedForWhileTheEventsAreFetched() async throws {
    let daemon = ScriptedDaemon(recorded)
    daemon.hold(eventsPath)
    let loading = Task { try await load(daemon) }
    await daemon.asked(videoPath)
    #expect(daemon.paths.contains(videoPath))
    daemon.release()
    _ = try await loading.value
}

@Test func aRefusalOfTheSegmentsComesBeforeARefusalOfTheEventsThatArrivedFirst() async throws {
    let refused = Answered.answer(401, json, #"{"error":"the bearer is not valid"}"#)
    var replies = recorded(with: segmentsPath, refused)
    replies[eventsPath] = .answer(500, json, "{}")
    let daemon = ScriptedDaemon(replies)
    daemon.hold(segmentsPath)
    let loading = Task { try await load(daemon) }
    await daemon.asked(eventsPath)
    daemon.release()
    let message = "listing the segments failed with 401 Unauthorized: the bearer is not valid"
    #expect(refusal(of: try await loading.value) == .bearerRefused(message))
}

@Test func aRefusalOfTheEventsComesBeforeARefusalOfThePlaylistThatArrivedFirst() async throws {
    var replies = recorded(with: eventsPath, .answer(500, json, "{}"))
    replies[videoPath] = .answer(404, json, #"{"error":"none"}"#)
    let daemon = ScriptedDaemon(replies)
    daemon.hold(eventsPath)
    let loading = Task { try await load(daemon) }
    await daemon.asked(videoPath)
    daemon.release()
    let message = "listing the events failed with 500 Internal Server Error"
    #expect(refusal(of: try await loading.value) == .refused(message))
}

@Test func aRecordingHoldsWhatTheStreamRecorded() async throws {
    let recording = try await load(ScriptedDaemon(recorded)).get()
    #expect(recording.segments == [Segment(start: 10_000_000, end: 12_000_000, sealed: true)])
}

@Test func aRecordingHoldsTheEventsOfItsWindow() async throws {
    let recording = try await load(ScriptedDaemon(recorded)).get()
    #expect(recording.events.map(\.nvrTime) == [5_000_000, 11_000_000])
}

@Test func aMainStreamOfACameraWithSoundPlaysWithItsSound() async throws {
    let recording = try await load(ScriptedDaemon(recorded)).get()
    #expect(recording.selection?.hasAudio() == true)
}

@Test func theTimelineOfARecordingMapsThroughItsPlaylist() async throws {
    let recording = try await load(ScriptedDaemon(recorded)).get()
    #expect(recording.timeline.playlistOffsetUs(time: 11_000_000) == 1_000_000)
}

@Test func theTimelineOfARecordingMarksItsEvents() async throws {
    let recording = try await load(ScriptedDaemon(recorded)).get()
    #expect(recording.timeline.eventXs(width: 600).map { $0.rounded() } == [50, 110])
}

@Test func aSubStreamIsAskedForNoSound() async throws {
    let replies: [String: Answered] = [
        "/api/streams/cam1/sub/segments": .answer(200, json, spans),
        eventsPath: .answer(200, json, motions),
        "/api/streams/cam1/sub/hls/vod.m3u8": .answer(200, m3u8, playlist("/api/segments")),
    ]
    let daemon = ScriptedDaemon(replies)
    let recording = try await load(daemon, kind: .sub).get()
    #expect(!daemon.paths.contains(audioPath) && recording.selection?.hasAudio() == false)
}

@Test func aCameraWithoutSoundIsAskedForNone() async throws {
    let daemon = ScriptedDaemon(recorded)
    let recording = try await load(daemon, camera: silent).get()
    #expect(!daemon.paths.contains(audioPath) && recording.selection?.hasAudio() == false)
}

@Test func aWindowWithoutRecordedSoundPlaysItsPictureAlone() async throws {
    let daemon = ScriptedDaemon(recorded.filter { $0.key != audioPath })
    let recording = try await load(daemon).get()
    #expect(recording.selection?.hasAudio() == false)
}

@Test func aSoundThatDoesNotArrivePlaysThePictureAlone() async throws {
    let daemon = ScriptedDaemon(recorded(with: audioPath, .failure(.timedOut)))
    let recording = try await load(daemon).get()
    #expect(recording.selection?.hasAudio() == false)
}

@Test func aWindowWithNothingRecordedHasNoSelection() async throws {
    let daemon = ScriptedDaemon(recorded(with: segmentsPath, .answer(200, json, "[]")))
    let recording = try await load(daemon).get()
    #expect(recording.selection == nil)
}

@Test func aWindowWithNothingRecordedIsAskedForNoPlaylist() async throws {
    let daemon = ScriptedDaemon(recorded(with: segmentsPath, .answer(200, json, "[]")))
    _ = try await load(daemon)
    #expect(daemon.paths.sorted() == [segmentsPath, eventsPath, eventsPath].sorted())
}

@Test func aWindowWithNothingRecordedStillMarksItsEvents() async throws {
    let daemon = ScriptedDaemon(recorded(with: segmentsPath, .answer(200, json, "[]")))
    let recording = try await load(daemon).get()
    #expect(recording.events.count == 2 && recording.timeline.eventXs(width: 600).count == 2)
}

@Test func aBearerTheDaemonRefusesIsTheRefusalOfTheWindow() async throws {
    let refused = Answered.answer(401, json, #"{"error":"the bearer is not valid"}"#)
    let daemon = ScriptedDaemon(recorded(with: segmentsPath, refused))
    let message = "listing the segments failed with 401 Unauthorized: the bearer is not valid"
    #expect(refusal(of: try await load(daemon)) == .bearerRefused(message))
}

@Test func aRefusalOfTheSegmentsAsksForNoPlaylist() async throws {
    let refused = Answered.answer(401, json, #"{"error":"the bearer is not valid"}"#)
    let daemon = ScriptedDaemon(recorded(with: segmentsPath, refused))
    _ = try await load(daemon)
    #expect(daemon.paths.filter { $0 != eventsPath } == [segmentsPath])
}

@Test func aRefusalOfTheEventsIsTheRefusalOfTheWindow() async throws {
    let daemon = ScriptedDaemon(recorded(with: eventsPath, .answer(500, json, "{}")))
    guard case .failure(.refused) = try await load(daemon) else {
        Issue.record("the load passed a refusal of the events")
        return
    }
}

/// The loader of the first minute gives the events of `cam1` page after page: the motions at
/// 5 s and 11 s, from two requests for the events path and nothing else.
@Test func theLoaderGivesTheEventsOfAWindowPageAfterPage() async throws {
    let daemon = ScriptedDaemon(recorded)
    let window = try TimeWindow(fromUs: 0, toUs: 60_000_000)
    let events = try await loader(daemon).events(of: "cam1", in: window)
    #expect(events.map(\.id) == [7, 8])
    #expect(daemon.paths == [eventsPath, eventsPath])
}

/// A page of the events of a window answered with 500 throws the refusal of the page.
@Test func aRefusedPageThrowsFromTheEventsOfAWindow() async throws {
    let daemon = ScriptedDaemon(recorded(with: eventsPath, .answer(500, json, "{}")))
    let window = try TimeWindow(fromUs: 0, toUs: 60_000_000)
    await #expect(
        throws: ClientError.Refused(
            status: 500, message: "listing the events failed with 500 Internal Server Error")
    ) {
        _ = try await loader(daemon).events(of: "cam1", in: window)
    }
}

@Test func aRefusalOfThePlaylistIsTheRefusalOfTheWindow() async throws {
    let daemon = ScriptedDaemon(recorded(with: videoPath, .answer(500, json, "{}")))
    guard case .failure(.refused) = try await load(daemon) else {
        Issue.record("the load passed a refusal of the playlist")
        return
    }
}

@Test func aDaemonThatDoesNotAnswerIsTheRefusalOfTheWindow() async throws {
    let daemon = ScriptedDaemon(recorded(with: segmentsPath, .failure(.timedOut)))
    let silent = Refusal.notAnswering(origin: "https://nvr.example:8443/")
    #expect(refusal(of: try await load(daemon)) == silent)
}

/// The path that the motion at 11 s is kept or released at.
private let retainPath = "/api/events/8/retain"

/// The motion at 11 s as the daemon lists it, kept until `until`.
private func motion(keptUntil until: String) -> String {
    #"{"id":8,"kind":"motion","nvr_time":11000000,"retain_until_us":\#(until)}"#
}

/// The recording of the first minute, and what a loader over `daemon` gives when the motion
/// at 11 s is kept until `until`.
private func kept(
    _ daemon: ScriptedDaemon, until: Int64? = 90_000_000
) async throws -> (before: Recording, after: Result<Recording, Refusal>) {
    let loader = RecordingLoader(
        origin: try ApiOrigin.parse(text: "https://nvr.example:8443"),
        bearer: try #require(Bearer("sentinel-token")), fetcher: daemon)
    let window = try TimeWindow(fromUs: 0, toUs: 60_000_000)
    let before = try await loader.load(camera: front, kind: .main, window: window).get()
    let event = try #require(before.events.last)
    return (before, await loader.keep(event, until: until, in: before))
}

@Test func keepingAnEventGivesTheRecordingWithTheEventAsTheDaemonAnswersIt() async throws {
    let answer = Answered.answer(200, json, motion(keptUntil: "90000000"))
    let after = try await kept(ScriptedDaemon(recorded(with: retainPath, answer))).after.get()
    #expect(after.events.map(\.retainUntil) == [nil, 90_000_000])
    #expect(after.timeline.events() == after.events)
}

@Test func keepingAnEventAsksAtThePathOfTheEventWithTheBearer() async throws {
    let answer = Answered.answer(200, json, motion(keptUntil: "90000000"))
    let daemon = ScriptedDaemon(recorded(with: retainPath, answer))
    _ = try await kept(daemon)
    #expect(daemon.requests.last?.path == retainPath)
    #expect(daemon.requests.last?.token == "sentinel-token")
}

@Test func keepingAnEventSendsTheTimeItIsKeptUntil() async throws {
    let answer = Answered.answer(200, json, motion(keptUntil: "90000000"))
    let daemon = ScriptedDaemon(recorded(with: retainPath, answer))
    _ = try await kept(daemon)
    #expect(daemon.requests.last?.body == Data(#"{"until":"90000000"}"#.utf8))
}

@Test func releasingAnEventSendsNoTime() async throws {
    let answer = Answered.answer(200, json, motion(keptUntil: "null"))
    let daemon = ScriptedDaemon(recorded(with: retainPath, answer))
    let after = try await kept(daemon, until: nil).after.get()
    #expect(daemon.requests.last?.body == Data(#"{"until":null}"#.utf8))
    #expect(after.events.map(\.retainUntil) == [nil, nil])
}

@Test func keepingAnEventLeavesTheRestOfTheRecording() async throws {
    let answer = Answered.answer(200, json, motion(keptUntil: "90000000"))
    let (before, result) = try await kept(ScriptedDaemon(recorded(with: retainPath, answer)))
    let after = try result.get()
    #expect(after.segments == before.segments && after.selection === before.selection)
    #expect(after.window.fromUs() == 0 && after.window.toUs() == 60_000_000)
    #expect(after.timeline.playlistOffsetUs(time: 11_000_000) == 1_000_000)
}

@Test func keepingAnEventLeavesTheRecordingItWasAskedOf() async throws {
    let answer = Answered.answer(200, json, motion(keptUntil: "90000000"))
    let before = try await kept(ScriptedDaemon(recorded(with: retainPath, answer))).before
    #expect(before.events.map(\.retainUntil) == [nil, nil])
}

@Test func aKeepThatTheDaemonRefusesIsARefusal() async throws {
    let refused = Answered.answer(404, json, #"{"error":"not found"}"#)
    let after = try await kept(ScriptedDaemon(recorded(with: retainPath, refused))).after
    let text = "retaining the event failed with 404 Not Found: not found"
    #expect(refusal(of: after) == .refused(text))
}

@Test func aKeepAnsweredWithAnotherEventIsARefusal() async throws {
    let other = #"{"id":7,"kind":"motion","nvr_time":5000000,"retain_until_us":90000000}"#
    let daemon = ScriptedDaemon(recorded(with: retainPath, .answer(200, json, other)))
    let after = try await kept(daemon).after
    #expect(refusal(of: after) == .answer("retain response changed the event id"))
}

@Test func aKeepThatIsNotAnsweredIsARefusal() async throws {
    let daemon = ScriptedDaemon(recorded(with: retainPath, .failure(.timedOut)))
    let after = try await kept(daemon).after
    #expect(refusal(of: after) == .notAnswering(origin: "https://nvr.example:8443/"))
}

/// The sample recording as a daemon would answer it whose playlists time their first
/// fragment at the start of the range of time. The check of the playlist takes it, since a
/// later fragment is inside the window.
func recordingWithAFragmentAtTheStartOfTime() async throws -> Recording {
    func early(_ path: String) -> String {
        playlist(path).replacingOccurrences(
            of: "WALL-US=10000000", with: "WALL-US=-9223372036854775808")
    }
    var replies = recorded
    replies[videoPath] = .answer(200, m3u8, early("/api/segments"))
    replies[audioPath] = .answer(200, m3u8, early("/api/sound"))
    let loader = RecordingLoader(
        origin: try ApiOrigin.parse(text: "https://nvr.example:8443"),
        bearer: try #require(Bearer("sentinel-token")), fetcher: ScriptedDaemon(replies))
    let window = try TimeWindow(fromUs: 0, toUs: 3_600_000_000)
    return try await loader.load(camera: front, kind: .main, window: window).get()
}
