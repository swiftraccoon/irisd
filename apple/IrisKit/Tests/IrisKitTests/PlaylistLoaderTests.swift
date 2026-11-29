import Foundation
import IrisFFI
import Testing

@testable import IrisKit

/// The checked playlist of two seconds recorded from 10 s, with the media under `path`.
private func playlist(_ path: String) throws -> VodPlaylist {
    let origin = try ApiOrigin.parse(text: "https://nvr.example:8443")
    let window = try TimeWindow(fromUs: 0, toUs: 60_000_000)
    let request = try origin.vodPlaylist(camera: "cam1", kind: .main, window: window)
    let body = """
        #EXTM3U
        #IRIS-FRAGMENT:WALL-US=10000000,DURATION-TICKS=180000
        #EXTINF:2.00000,
        \(path)/1/file.mp4
        #EXT-X-ENDLIST

        """
    let head = AnswerHead(
        status: 200, contentType: "application/vnd.apple.mpegurl", finalUrl: request.url())
    return try origin.checkVodPlaylist(head: head, body: Data(body.utf8), window: window)
}

/// A selection of a picture with its sound.
private func selection() throws -> PlaybackSelection {
    PlaybackSelection(video: try playlist("/api/segments"), audio: try playlist("/api/sound"))
}

/// The text of the body of `answer`, or nothing for an answer without one.
private func text(of answer: PlaylistAnswer) -> String? {
    if case .body(let data, _) = answer { String(decoding: data, as: UTF8.self) } else { nil }
}

/// What a player is answered for the text `url` from a selection with sound.
private func answer(to url: String) throws -> PlaylistAnswer {
    playlistAnswer(for: URL(string: url), in: try selection())
}

@Test func theUrlOfAPlaylistIsUnderTheSchemeOfTheApp() {
    let url = PlaylistURL.url(of: "vod.m3u8")
    #expect(url?.absoluteString == "iris-playlist://recording/vod.m3u8")
}

@Test func aNameWithASlashHasNoUrl() {
    #expect(PlaylistURL.url(of: "a/b.m3u8") == nil)
}

@Test func theNameOfAUrlOfTheLoaderIsItsOnePathComponent() throws {
    let url = try #require(URL(string: "iris-playlist://recording/video.m3u8"))
    #expect(PlaylistURL.name(of: url) == "video.m3u8")
}

@Test(arguments: [
    "https://recording/vod.m3u8",
    "iris-playlist://another/vod.m3u8",
    "iris-playlist://recording/deeper/vod.m3u8",
    "iris-playlist://recording/vod.m3u8?x=1",
    "iris-playlist://recording/vod.m3u8#part",
    "iris-playlist://recording/",
    "iris-playlist://recording",
    "iris-playlist://user@recording/vod.m3u8",
    "iris-playlist://recording:80/vod.m3u8",
])
func aUrlThatIsNoneOfTheLoaderHasNoName(text: String) throws {
    #expect(PlaylistURL.name(of: try #require(URL(string: text))) == nil)
}

@Test func theEntryIsAnsweredWithItsBody() throws {
    let entry = try text(of: answer(to: "iris-playlist://recording/vod.m3u8"))
    #expect(entry?.contains("video.m3u8") == true && entry?.contains("audio.m3u8") == true)
}

@Test func aPlaylistIsAnsweredUnderTheTypeOfAPlaylist() throws {
    guard case .body(_, let type) = try answer(to: "iris-playlist://recording/vod.m3u8") else {
        Issue.record("the entry has no body")
        return
    }
    #expect(type == "public.m3u-playlist")
}

@Test func theVideoPlaylistIsAnsweredWithThePicture() throws {
    let video = try text(of: answer(to: "iris-playlist://recording/video.m3u8"))
    #expect(video?.contains("https://nvr.example:8443/api/segments/1/file.mp4") == true)
}

@Test func theAudioPlaylistIsAnsweredWithTheSound() throws {
    let audio = try text(of: answer(to: "iris-playlist://recording/audio.m3u8"))
    #expect(audio?.contains("https://nvr.example:8443/api/sound/1/file.mp4") == true)
}

@Test func aNameTheSelectionDoesNotHoldIsAbsent() throws {
    #expect(try answer(to: "iris-playlist://recording/other.m3u8") == .absent)
}

@Test func aUrlOfAnotherSchemeIsAbsent() throws {
    #expect(try answer(to: "https://recording/vod.m3u8") == .absent)
}

@Test func aRequestWithoutAUrlIsAbsent() throws {
    #expect(playlistAnswer(for: nil, in: try selection()) == .absent)
}

@Test func aPlaylistIsAbsentWithoutASelection() {
    let url = URL(string: "iris-playlist://recording/vod.m3u8")
    #expect(playlistAnswer(for: url, in: nil) == .absent)
}

@Test func aLoaderAnswersFromTheSelectionItHolds() throws {
    let loader = PlaylistLoader()
    loader.hold(try selection())
    #expect(text(of: loader.answer(for: PlaylistURL.url(of: "vod.m3u8"))) != nil)
}

@Test func aLoaderThatHoldsNothingAnswersNothing() {
    #expect(PlaylistLoader().answer(for: PlaylistURL.url(of: "vod.m3u8")) == .absent)
}

@Test func aSelectionReplacesTheOneBeforeIt() throws {
    let loader = PlaylistLoader()
    loader.hold(try selection())
    loader.hold(PlaybackSelection(video: try playlist("/api/segments"), audio: nil))
    #expect(loader.answer(for: PlaylistURL.url(of: "audio.m3u8")) == .absent)
}

@Test func aLoaderThatDroppedItsSelectionAnswersNothing() throws {
    let loader = PlaylistLoader()
    loader.hold(try selection())
    loader.hold(nil)
    #expect(loader.answer(for: PlaylistURL.url(of: "vod.m3u8")) == .absent)
}
