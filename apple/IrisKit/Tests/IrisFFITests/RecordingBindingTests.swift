import Foundation
import IrisFFI
import Testing

// The exports of a recorded window, called through the Swift that UniFFI generates. The
// texts are those the tests of the crate assert in Rust.

/// The origin of these tests.
private func exampleOrigin() throws -> ApiOrigin {
    try ApiOrigin.parse(text: "https://nvr.example:8443")
}

/// The first minute of time.
private func minute() throws -> TimeWindow {
    try TimeWindow(fromUs: 0, toUs: 60_000_000)
}

/// The URL that the request of the segments of the main stream of `cam1` names.
private let segmentsUrl =
    "https://nvr.example:8443/api/streams/cam1/main/segments?from=0&to=60000000"

/// The head of an answer of `status` that came from `finalUrl`, with a JSON content type.
private func head(_ status: UInt16, from finalUrl: String) -> AnswerHead {
    AnswerHead(status: status, contentType: "application/json", finalUrl: finalUrl)
}

@Test func aWindowKeepsItsTwoInstants() throws {
    let window = try TimeWindow(fromUs: 1_000, toUs: 61_000)
    #expect(window.fromUs() == 1_000 && window.toUs() == 61_000)
}

@Test func aWindowThatEndsWhereItStartsIsRefused() {
    #expect(throws: ClientError.Answer(message: "invalid time range")) {
        try TimeWindow(fromUs: 5, toUs: 5)
    }
}

@Test func aWindowPastSevenDaysIsRefused() {
    #expect(throws: ClientError.Answer(message: "time range exceeds seven days")) {
        try TimeWindow(fromUs: 0, toUs: 7 * 86_400 * 1_000_000 + 1)
    }
}

@Test func theSegmentsAreAskedOfTheStreamForTheWindow() throws {
    let request = try exampleOrigin().segments(camera: "cam1", kind: .main, window: minute())
    #expect(request.url() == segmentsUrl && request.method() == "GET")
}

@Test func aTextThatIsNoCameraIdGivesNoRequestOfSegments() throws {
    let refusal = ClientError.Answer(
        message: "camera id \"Front Door\" must be 1-32 characters from [a-z0-9_-]")
    #expect(throws: refusal) {
        try exampleOrigin().segments(camera: "Front Door", kind: .main, window: minute())
    }
}

@Test func aSpanOfTheAnswerIsGivenWithItsTimes() throws {
    let body = Data(#"[{"wall_start_us":10000000,"wall_end_us":12000000,"sealed":true}]"#.utf8)
    let spans = try exampleOrigin().checkSegments(
        head: head(200, from: segmentsUrl), body: body, window: minute())
    #expect(spans == [Segment(start: 10_000_000, end: 12_000_000, sealed: true)])
}

@Test func aRefusedAnswerToTheSegmentsKeepsItsStatus() throws {
    let body = Data(#"{"error":"the bearer is not valid"}"#.utf8)
    let refusal = ClientError.Refused(
        status: 401,
        message: "listing the segments failed with 401 Unauthorized: the bearer is not valid")
    #expect(throws: refusal) {
        try exampleOrigin().checkSegments(
            head: head(401, from: segmentsUrl), body: body, window: minute())
    }
}

@Test func segmentsFromAnotherOriginAreRefused() throws {
    let other = "https://other.example/api/streams/cam1/main/segments"
    let refusal = ClientError.Answer(
        message: "the answer to listing the segments came from another origin")
    #expect(throws: refusal) {
        try exampleOrigin().checkSegments(
            head: head(200, from: other), body: Data("[]".utf8), window: minute())
    }
}

/// The URL that the request of the first page of the events of `cam1` names.
private let eventsUrl =
    "https://nvr.example:8443/api/events?camera=cam1&from=0&to=60000000&limit=2000"

/// A motion at 5 s, and an event of the maker at 6 s that is retained.
private let page = Data(
    """
    [{"id":7,"kind":"motion","nvr_time":5000000,"retain_until_us":null},
     {"id":8,"kind":{"other":"NewFile"},"nvr_time":6000000,"retain_until_us":90000000}]
    """.utf8)

@Test func theFirstPageIsAskedOfTheCameraForTheWindow() throws {
    let pages = try exampleOrigin().eventPages(camera: "cam1", window: minute())
    let request = try #require(pages.request())
    #expect(request.url() == eventsUrl)
}

@Test func aTextThatIsNoCameraIdGivesNoPages() throws {
    let refusal = ClientError.Answer(
        message: "camera id \"Front Door\" must be 1-32 characters from [a-z0-9_-]")
    #expect(throws: refusal) {
        try exampleOrigin().eventPages(camera: "Front Door", window: minute())
    }
}

@Test func anEventOfTheAnswerIsGivenAsTheDaemonListedIt() throws {
    let pages = try exampleOrigin().eventPages(camera: "cam1", window: minute())
    let request = try #require(pages.request())
    try pages.answer(head: head(200, from: request.url()), body: page)
    let motion = EventRecord(
        id: 7, kind: .named("motion"), nvrTime: 5_000_000, retainUntil: nil)
    #expect(pages.events().first == motion)
}

@Test func aRetainedEventIsGivenWithTheTimeItIsKeptUntil() throws {
    let pages = try exampleOrigin().eventPages(camera: "cam1", window: minute())
    let request = try #require(pages.request())
    try pages.answer(head: head(200, from: request.url()), body: page)
    let kept = try #require(pages.events().last)
    #expect(kept.kind == .other(other: "NewFile") && kept.nvrTime == 6_000_000)
    #expect(kept.retainUntil == 90_000_000)
}

@Test func thePageAfterAPageIsAskedAfterItsLastEvent() throws {
    let pages = try exampleOrigin().eventPages(camera: "cam1", window: minute())
    let request = try #require(pages.request())
    try pages.answer(head: head(200, from: request.url()), body: page)
    let next = try #require(pages.request())
    #expect(next.url().hasSuffix("&limit=2000&after_us=6000000&after_id=8"))
}

@Test func anEmptyPageEndsThePages() throws {
    let pages = try exampleOrigin().eventPages(camera: "cam1", window: minute())
    let request = try #require(pages.request())
    try pages.answer(head: head(200, from: request.url()), body: page)
    let next = try #require(pages.request())
    try pages.answer(head: head(200, from: next.url()), body: Data("[]".utf8))
    #expect(pages.request() == nil && pages.reachedLimit() == false)
}

@Test func aRefusedStatusKeepsItsNumber() throws {
    let pages = try exampleOrigin().eventPages(camera: "cam1", window: minute())
    let request = try #require(pages.request())
    let refusal = ClientError.Refused(
        status: 401,
        message: "listing the events failed with 401 Unauthorized: the bearer is not valid")
    #expect(throws: refusal) {
        try pages.answer(
            head: head(401, from: request.url()),
            body: Data(#"{"error":"the bearer is not valid"}"#.utf8))
    }
}

@Test func aPageLongerThanThePageLimitIsRefused() throws {
    let pages = try exampleOrigin().eventPages(camera: "cam1", window: minute())
    let request = try #require(pages.request())
    let one = #"{"id":7,"kind":"motion","nvr_time":5000000,"retain_until_us":null}"#
    let tooMany = Data(
        ("[" + Array(repeating: one, count: 2_001).joined(separator: ",") + "]").utf8)
    #expect(throws: ClientError.Answer(message: "too many events in response")) {
        try pages.answer(head: head(200, from: request.url()), body: tooMany)
    }
}

@Test func theLabelOfANamedKindIsItsName() {
    #expect(eventLabel(kind: .named("motion")) == "motion")
}

@Test func theLabelOfACodeOfTheMakerIsTheCode() {
    #expect(eventLabel(kind: .other(other: "NewFile")) == "NewFile")
}

/// The URL that the request of the playlist of the stream `kind` of `cam1` names.
private func playlistUrl(_ kind: String) -> String {
    "https://nvr.example:8443/api/streams/cam1/\(kind)/hls/vod.m3u8?from=0&to=60000000"
}

/// The head of an answer of `status` to the request of a playlist of the main stream.
private func playlistHead(_ status: UInt16, type: String = "application/vnd.apple.mpegurl")
    -> AnswerHead
{
    AnswerHead(status: status, contentType: type, finalUrl: playlistUrl("main"))
}

/// Two seconds recorded from 10 s and one second from 30 s, with the media under `path`.
private func recorded(_ path: String) -> Data {
    Data(
        """
        #EXTM3U
        #IRIS-FRAGMENT:WALL-US=10000000,DURATION-TICKS=180000
        #EXTINF:2.00000,
        \(path)/1/file.mp4
        #IRIS-FRAGMENT:WALL-US=30000000,DURATION-TICKS=90000
        #EXTINF:1.00000,
        \(path)/2/file.mp4
        #EXT-X-ENDLIST

        """.utf8)
}

/// The checked playlist of `recorded(path)`.
private func playlist(_ path: String) throws -> VodPlaylist {
    try exampleOrigin().checkVodPlaylist(
        head: playlistHead(200), body: recorded(path), window: minute())
}

/// The body named `name` of `selection`, as text.
private func text(of name: String, in selection: PlaybackSelection) -> String? {
    selection.body(name: name).map { String(decoding: $0, as: UTF8.self) }
}

@Test func thePlaylistIsAskedOfTheStreamForTheWindow() throws {
    let request = try exampleOrigin().vodPlaylist(camera: "cam1", kind: .main, window: minute())
    #expect(request.url() == playlistUrl("main"))
}

@Test func thePlaylistOfTheSoundIsAskedAtItsPath() throws {
    let request = try exampleOrigin().vodPlaylist(camera: "cam1", kind: .audio, window: minute())
    #expect(request.url() == playlistUrl("audio"))
}

@Test func aSelectionWithoutSoundHoldsTheEntryAlone() throws {
    let selection = PlaybackSelection(video: try playlist("/api/segments"), audio: nil)
    #expect(selection.names() == ["vod.m3u8"] && selection.entry() == "vod.m3u8")
}

@Test func theEntryWithoutSoundListsTheMediaOnTheOrigin() throws {
    let selection = PlaybackSelection(video: try playlist("/api/segments"), audio: nil)
    let entry = try #require(text(of: "vod.m3u8", in: selection))
    #expect(entry.contains("\nhttps://nvr.example:8443/api/segments/2/file.mp4\n"))
}

@Test func aSelectionWithoutSoundPlaysNone() throws {
    let selection = PlaybackSelection(video: try playlist("/api/segments"), audio: nil)
    #expect(!selection.hasAudio() && selection.body(name: "video.m3u8") == nil)
}

@Test func aSelectionWithSoundHoldsThreePlaylists() throws {
    let selection = PlaybackSelection(
        video: try playlist("/api/segments"), audio: try playlist("/api/sound"))
    #expect(selection.names() == ["vod.m3u8", "video.m3u8", "audio.m3u8"])
}

@Test func theEntryWithSoundNamesBothMediaPlaylists() throws {
    let selection = PlaybackSelection(
        video: try playlist("/api/segments"), audio: try playlist("/api/sound"))
    let entry = try #require(text(of: "vod.m3u8", in: selection))
    #expect(selection.hasAudio() && entry.contains("video.m3u8") && entry.contains("audio.m3u8"))
}

@Test func theAudioPlaylistOfASelectionListsTheSound() throws {
    let selection = PlaybackSelection(
        video: try playlist("/api/segments"), audio: try playlist("/api/sound"))
    let listed = try #require(text(of: "audio.m3u8", in: selection))
    #expect(listed.contains("https://nvr.example:8443/api/sound/1/file.mp4"))
}

@Test func aPlaylistWithoutFragmentTimingIsRefused() throws {
    let refusal = ClientError.Answer(message: "VOD playlist has no fragment timing metadata")
    #expect(throws: refusal) {
        try exampleOrigin().checkVodPlaylist(
            head: playlistHead(200), body: Data("#EXTM3U\n#EXT-X-ENDLIST\n".utf8),
            window: minute())
    }
}

@Test func anAnswerThatNothingWasRecordedKeepsItsStatus() throws {
    do {
        _ = try exampleOrigin().checkVodPlaylist(
            head: playlistHead(404, type: "application/json"),
            body: Data(#"{"error":"not found"}"#.utf8), window: minute())
        Issue.record("the check passed an answer of 404")
    } catch ClientError.Refused(let status, _) {
        #expect(status == 404)
    }
}

/// A motion with the id `id` at `seconds`.
private func motion(_ id: Int64, at seconds: Int64) -> EventRecord {
    EventRecord(id: id, kind: .named("motion"), nvrTime: seconds * 1_000_000, retainUntil: nil)
}

/// The timeline of the first minute: two seconds recorded from 10 s and one from 30 s, with a
/// motion at 5 s and at 31 s.
private func timeline() throws -> Timeline {
    let selection = PlaybackSelection(video: try playlist("/api/segments"), audio: nil)
    let spans = [
        Segment(start: 10_000_000, end: 12_000_000, sealed: true),
        Segment(start: 30_000_000, end: 31_000_000, sealed: true),
    ]
    return try Timeline(
        window: minute(), segments: spans, selection: selection,
        events: [motion(7, at: 5), motion(8, at: 31)])
}

@Test func aTimeInsideAFragmentMapsToItsPlaceInThePlaylist() throws {
    #expect(try timeline().playlistOffsetUs(time: 30_500_000) == 2_500_000)
}

@Test func aTimeInAGapMapsToTheStartOfTheNextFragment() throws {
    #expect(try timeline().playlistOffsetUs(time: 20_000_000) == 2_000_000)
}

@Test func aPositionOfThePlaylistMapsBackToItsTime() throws {
    #expect(try timeline().wallTime(offsetUs: 2_500_000) == 30_500_000)
}

@Test func aTimelineWithNothingRecordedMapsAPositionToTheEndOfTheWindow() throws {
    let empty = try Timeline(window: minute(), segments: [], selection: nil, events: [])
    #expect(empty.wallTime(offsetUs: 0) == 60_000_000 && empty.playlistOffsetUs(time: 5) == 0)
}

@Test func theMiddleOfTheBarIsTheMiddleOfTheWindow() throws {
    #expect(try timeline().timeAtX(x: 300, width: 600) == 30_000_000)
}

@Test func theMiddleOfTheWindowLiesAtTheMiddleOfTheBar() throws {
    #expect(abs(try timeline().timeToX(time: 30_000_000, width: 600) - 300) < 1e-9)
}

@Test func eachSpanHasItsExtentOnTheBar() throws {
    let extents = try timeline().spanExtents(width: 600)
    let ends = extents.map { [$0.startX.rounded(), $0.endX.rounded()] }
    #expect(ends == [[100, 120], [300, 310]])
}

@Test func aMarkedRangeHasItsExtentOnTheBar() throws {
    let extent = try timeline().extent(from: 15_000_000, to: 45_000_000, width: 600)
    #expect([extent.startX.rounded(), extent.endX.rounded()] == [150, 450])
}

@Test func aMarkedRangeThatPassesTheWindowEndsAtItsEdges() throws {
    let extent = try timeline().extent(from: -5_000_000, to: 90_000_000, width: 600)
    #expect([extent.startX.rounded(), extent.endX.rounded()] == [0, 600])
}

@Test func twoMarksInOrderGiveTheWindowBetweenThem() throws {
    let range = try exportWindow(markIn: 5, markOut: 9)
    #expect(range.map { [$0.fromUs(), $0.toUs()] } == [5, 9])
}

@Test func oneMarkAloneGivesNoRange() throws {
    #expect(try exportWindow(markIn: 5, markOut: nil) == nil)
    #expect(try exportWindow(markIn: nil, markOut: 9) == nil)
}

@Test func marksTheOtherWayRoundGiveNoRange() throws {
    #expect(try exportWindow(markIn: 9, markOut: 5) == nil)
}

@Test func marksFurtherApartThanSevenDaysAreRefusedWithTheTextToShow() {
    let week: Int64 = 7 * 86_400 * 1_000_000
    #expect(throws: ClientError.Answer(message: "time range exceeds seven days")) {
        try exportWindow(markIn: 0, markOut: week + 1)
    }
}

@Test func eachEventHasItsPlaceOnTheBar() throws {
    #expect(try timeline().eventXs(width: 600).map { $0.rounded() } == [50, 310])
}

@Test func theEventNearestATimeIsFoundWithinTheReach() throws {
    let found = try timeline().nearestEvent(time: 5_400_000, withinUs: 1_000_000)
    #expect(found == motion(7, at: 5))
}

@Test func anEventPastTheReachIsNotFound() throws {
    #expect(try timeline().nearestEvent(time: 6_000_001, withinUs: 1_000_000) == nil)
}

@Test func aWindowOfAMinuteHasNoTick() throws {
    #expect(try timeline().tickXs(width: 600).isEmpty)
}

@Test func aWindowOfTwentyMinutesHasATickEveryFive() throws {
    let window = try TimeWindow(fromUs: 1_000_000, toUs: 1_201_000_000)
    let timeline = try Timeline(window: window, segments: [], selection: nil, events: [])
    #expect(timeline.tickXs(width: 1200).map { $0.rounded() } == [299, 599, 899, 1199])
}

@Test func anEventWhoseIdIsNoneIsRefusedByTheTimeline() throws {
    #expect(throws: ClientError.Answer(message: "invalid event id")) {
        try Timeline(
            window: minute(), segments: [], selection: nil, events: [motion(0, at: 5)])
    }
}
