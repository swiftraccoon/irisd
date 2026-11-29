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

/// A fetcher that answers each request by the path of its URL, and records each request.
private final class ScriptedDaemon: Fetching {
    struct Sent: Equatable, Sendable {
        let path: String
        let query: String
        let token: String
    }

    private let replies: [String: Answered]
    private let sent = Mutex<[Sent]>([])

    /// Each request, in order.
    var requests: [Sent] { sent.withLock { $0 } }
    /// The path of each request, in order.
    var paths: [String] { requests.map(\.path) }

    /// Makes a daemon that answers the request of each path of `replies`, and 404 for any
    /// other.
    init(_ replies: [String: Answered]) {
        self.replies = replies
    }

    func send(_ request: HttpRequest, bearer: Bearer) async throws -> Received {
        let url = try #require(URLComponents(string: request.url()))
        sent.withLock {
            $0.append(Sent(path: url.path, query: url.query ?? "", token: bearer.token))
        }
        let reply = replies[url.path] ?? .answer(404, "application/json", #"{"error":"none"}"#)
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
func sampleRecording(nothing: Bool = false) async throws -> Recording {
    let replies = nothing ? recorded(with: segmentsPath, .answer(200, json, "[]")) : recorded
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

/// What `daemon` gives for the first minute of the stream `kind` of `camera`.
private func load(
    _ daemon: ScriptedDaemon, camera: Camera = front, kind: StreamKind = .main
) async throws -> Result<Recording, Refusal> {
    let loader = RecordingLoader(
        origin: try ApiOrigin.parse(text: "https://nvr.example:8443"),
        bearer: try #require(Bearer("sentinel-token")), fetcher: daemon)
    let window = try TimeWindow(fromUs: 0, toUs: 60_000_000)
    return await loader.load(camera: camera, kind: kind, window: window)
}

/// Why `result` is no recording, or nothing when it is one.
private func refusal(of result: Result<Recording, Refusal>) -> Refusal? {
    if case .failure(let refusal) = result { refusal } else { nil }
}

/// `recorded` with the reply of `path` replaced by `reply`.
private func recorded(with path: String, _ reply: Answered) -> [String: Answered] {
    recorded.merging([path: reply]) { _, replaced in replaced }
}

@Test func aWindowIsAskedForItsSegmentsItsEventsThenItsPlaylists() async throws {
    let daemon = ScriptedDaemon(recorded)
    _ = try await load(daemon)
    #expect(daemon.paths == [segmentsPath, eventsPath, videoPath, audioPath])
}

@Test func eachRequestOfAWindowCarriesTheBearer() async throws {
    let daemon = ScriptedDaemon(recorded)
    _ = try await load(daemon)
    #expect(daemon.requests.map(\.token) == Array(repeating: "sentinel-token", count: 4))
}

@Test func theEventsAreAskedForTheWindowUpToTwoThousand() async throws {
    let daemon = ScriptedDaemon(recorded)
    _ = try await load(daemon)
    let events = daemon.requests.dropFirst().first
    #expect(events?.query == "camera=cam1&from=0&to=60000000&limit=2000")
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
    #expect(daemon.paths == [segmentsPath, eventsPath])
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

@Test func aRefusalOfTheSegmentsEndsTheLoad() async throws {
    let refused = Answered.answer(401, json, #"{"error":"the bearer is not valid"}"#)
    let daemon = ScriptedDaemon(recorded(with: segmentsPath, refused))
    _ = try await load(daemon)
    #expect(daemon.paths == [segmentsPath])
}

@Test func aRefusalOfTheEventsIsTheRefusalOfTheWindow() async throws {
    let daemon = ScriptedDaemon(recorded(with: eventsPath, .answer(500, json, "{}")))
    guard case .failure(.refused) = try await load(daemon) else {
        Issue.record("the load passed a refusal of the events")
        return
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
