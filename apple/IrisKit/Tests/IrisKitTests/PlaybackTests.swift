import Foundation
import IrisFFI
import QuartzCore
import Synchronization
import Testing

@testable import IrisKit

/// Microseconds in an hour.
private let hour: Int64 = 3_600_000_000

/// A player that records what it is told.
@MainActor
final class FakePlayer: RecordedPlayer {
    let layer = CALayer()
    /// What the player was told, in order.
    var calls: [String] = []
    /// The URL of each playlist that was opened.
    var opened: [URL] = []

    func open(_ entry: URL, loader: PlaylistLoader) {
        opened.append(entry)
        calls.append("open")
    }

    /// Where the player says it is.
    var positionUs: UInt64?
    /// Whether the player plays.
    var isPlaying = false
    /// Why the player says it failed.
    var failure: String?
    /// The offset and the tolerance of each seek.
    var seeks: [[UInt64]] = []

    func close() {
        calls.append("close")
        isPlaying = false
    }

    func play() {
        calls.append("play")
        isPlaying = true
    }

    func pause() {
        calls.append("pause")
        isPlaying = false
    }

    func seek(toUs offsetUs: UInt64, toleranceUs: UInt64) async {
        seeks.append([offsetUs, toleranceUs])
        positionUs = offsetUs
    }
}

/// The loads of a model: each answered when the test says, with what the test says.
private final class Loads: Sendable {
    struct Asked: Equatable, Sendable {
        let camera: String
        let kind: StreamKind
        let fromUs: Int64
        let toUs: Int64
    }

    private struct State {
        var asked: [Asked] = []
        var waiting: [CheckedContinuation<Result<Recording, Refusal>, Never>] = []
    }

    private let state = Mutex(State())

    /// Each load that was asked for, in order.
    var asked: [Asked] { state.withLock { $0.asked } }

    /// The load of a model: it waits until the test answers it.
    func load(
        camera: Camera, kind: StreamKind, window: TimeWindow
    ) async -> Result<Recording, Refusal> {
        await withCheckedContinuation { continuation in
            state.withLock { state in
                state.asked.append(
                    Asked(
                        camera: camera.id, kind: kind, fromUs: window.fromUs(),
                        toUs: window.toUs()))
                state.waiting.append(continuation)
            }
        }
    }

    /// Answers the load numbered `index` with `result`, when it was asked for.
    func answer(_ index: Int, with result: Result<Recording, Refusal>) {
        let waiting = state.withLock { state in
            state.waiting.indices.contains(index) ? state.waiting[index] : nil
        }
        waiting?.resume(returning: result)
    }

    /// Waits until `count` loads were asked for, for a second at most.
    func asked(_ count: Int) async {
        for _ in 0..<200 where asked.count < count {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// The length of each wait of a model between two readings of its player.
private final class Waits: Sendable {
    private let lengths = Mutex<[Duration]>([])

    /// Each wait, in order.
    var all: [Duration] { lengths.withLock { $0 } }

    func note(_ length: Duration) {
        lengths.withLock { $0.append(length) }
    }
}

/// A camera with sound.
private let front = Camera(id: "cam1", name: "Front", provisioned: false, hasAudio: true)

/// A model over a fake player and loads that the test answers, an hour after the epoch.
@MainActor
private struct Fixture {
    let loads = Loads()
    let player = FakePlayer()
    let playback: Playback

    /// The waits of the model between two readings of its player.
    let waits = Waits()

    /// Makes the model at the present `now`, an hour after the epoch unless a test says.
    init(now: Int64 = hour) {
        let loads = loads
        let waits = waits
        playback = Playback(
            camera: front, load: loads.load, player: player, now: { now },
            wait: { length in
                waits.note(length)
                try? await Task.sleep(for: .milliseconds(1))
            })
    }

    /// Runs `action` of the model, answers the load numbered `index` it asks for with
    /// `result`, and waits for the action to end.
    func settle(
        _ index: Int = 0, with result: Result<Recording, Refusal>,
        after action: @escaping @MainActor (Playback) async -> Void = { await $0.open() }
    ) async {
        let playback = playback
        let running = Task { await action(playback) }
        await loads.asked(index + 1)
        loads.answer(index, with: result)
        await running.value
    }

    /// Opens playback on a recording that plays.
    func opened() async throws {
        await settle(with: .success(try await sampleRecording()))
    }
}

@MainActor @Test func playbackIsIdleUntilItIsOpened() {
    #expect(Fixture().playback.phase == .idle)
}

@MainActor @Test func playbackOpensOnTheLastHour() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    #expect(fixture.loads.asked.map { [$0.fromUs, $0.toUs] } == [[0, hour]])
}

@MainActor @Test func playbackAsksForTheMainStreamOfItsCamera() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    #expect(fixture.loads.asked.map(\.camera) == ["cam1"])
    #expect(fixture.loads.asked.map(\.kind) == [.main])
}

@MainActor @Test func playbackIsLoadingWhileItsWindowIsFetched() async {
    let fixture = Fixture()
    let running = Task { await fixture.playback.open() }
    await fixture.loads.asked(1)
    #expect(fixture.playback.phase == .loading)
    fixture.loads.answer(0, with: .failure(.offline))
    await running.value
}

@MainActor @Test func aWindowThatWasRecordedIsReady() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    #expect(fixture.playback.phase == .ready)
}

@MainActor @Test func aReadyWindowOpensTheEntryInThePlayer() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    let urls = fixture.player.opened.map(\.absoluteString)
    #expect(urls == ["iris-playlist://recording/vod.m3u8"])
}

@MainActor @Test func aReadyWindowPlays() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    #expect(fixture.player.calls.suffix(2) == ["open", "play"])
}

@MainActor @Test func theLoaderHoldsTheSelectionBeforeThePlayerOpensIt() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    let entry = fixture.playback.playlists.answer(for: PlaylistURL.url(of: "vod.m3u8"))
    #expect(entry != .absent)
}

@MainActor @Test func aReadyWindowHasItsTimeline() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    #expect(fixture.playback.timeline?.playlistOffsetUs(time: 11_000_000) == 1_000_000)
}

@MainActor @Test func aReadyWindowHasWhatWasRecorded() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    #expect(fixture.playback.segments.count == 1 && fixture.playback.events.count == 2)
}

@MainActor @Test func aWindowWithNothingRecordedSaysSo() async throws {
    let fixture = Fixture()
    await fixture.settle(with: .success(try await sampleRecording(nothing: true)))
    #expect(fixture.playback.phase == .nothingRecorded)
}

@MainActor @Test func aWindowWithNothingRecordedOpensNoPlaylist() async throws {
    let fixture = Fixture()
    await fixture.settle(with: .success(try await sampleRecording(nothing: true)))
    #expect(fixture.player.opened.isEmpty)
}

@MainActor @Test func aWindowWithNothingRecordedKeepsItsTimeline() async throws {
    let fixture = Fixture()
    await fixture.settle(with: .success(try await sampleRecording(nothing: true)))
    #expect(fixture.playback.timeline != nil && fixture.playback.events.count == 2)
}

@MainActor @Test func aRefusedWindowShowsItsRefusal() async {
    let fixture = Fixture()
    await fixture.settle(with: .failure(.bearerRefused("no")))
    #expect(fixture.playback.phase == .refused(.bearerRefused("no")))
}

@MainActor @Test func aRefusedWindowOpensNoPlaylist() async {
    let fixture = Fixture()
    await fixture.settle(with: .failure(.offline))
    #expect(fixture.player.opened.isEmpty && fixture.playback.timeline == nil)
}

@MainActor @Test func anEarlierWindowIsFetchedOneLengthBack() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    await fixture.settle(1, with: .failure(.offline)) { await $0.earlier() }
    #expect(fixture.loads.asked.last.map { [$0.fromUs, $0.toUs] } == [-hour, 0])
}

@MainActor @Test func aLaterWindowNeverEndsPastThePresent() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    await fixture.settle(1, with: .failure(.offline)) { await $0.later() }
    #expect(fixture.loads.asked.last.map { [$0.fromUs, $0.toUs] } == [0, hour])
}

@MainActor @Test func aPickedLengthIsFetchedUpToTheSameEnd() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    await fixture.settle(1, with: .failure(.offline)) { await $0.pick(.quarterHour) }
    #expect(fixture.loads.asked.last.map { [$0.fromUs, $0.toUs] } == [hour - hour / 4, hour])
}

@MainActor @Test func aWindowAtThePresentHasNoneLater() {
    #expect(!Fixture().playback.canGoLater)
}

@MainActor @Test func aWindowBeforeThePresentHasOneLater() async throws {
    let fixture = Fixture()
    await fixture.settle(with: .failure(.offline)) { await $0.earlier() }
    #expect(fixture.playback.canGoLater)
}

@MainActor @Test func aWindowThatLoadsClosesWhatPlayedBeforeIt() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    let running = Task { await fixture.playback.earlier() }
    await fixture.loads.asked(2)
    let entry = fixture.playback.playlists.answer(for: PlaylistURL.url(of: "vod.m3u8"))
    #expect(fixture.player.calls.last == "close" && entry == .absent)
    fixture.loads.answer(1, with: .failure(.offline))
    await running.value
}

@MainActor @Test func theAnswerOfAnEarlierRequestSetsNothing() async throws {
    let fixture = Fixture()
    let first = Task { await fixture.playback.open() }
    await fixture.loads.asked(1)
    let second = Task { await fixture.playback.earlier() }
    await fixture.loads.asked(2)
    fixture.loads.answer(1, with: .failure(.offline))
    await second.value
    fixture.loads.answer(0, with: .success(try await sampleRecording()))
    await first.value
    #expect(fixture.playback.phase == .refused(.offline) && fixture.player.opened.isEmpty)
}

@MainActor @Test func playbackThatIsLeftIsIdle() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    fixture.playback.close()
    #expect(fixture.playback.phase == .idle && fixture.playback.timeline == nil)
}

@MainActor @Test func playbackThatIsLeftClosesItsPlayer() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    fixture.playback.close()
    #expect(fixture.player.calls.last == "close")
}

@MainActor @Test func playbackThatIsLeftHoldsNoSelection() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    fixture.playback.close()
    let entry = fixture.playback.playlists.answer(for: PlaylistURL.url(of: "vod.m3u8"))
    #expect(entry == .absent)
}

@MainActor @Test func aWindowThatArrivesAfterPlaybackWasLeftSetsNothing() async throws {
    let fixture = Fixture()
    let running = Task { await fixture.playback.open() }
    await fixture.loads.asked(1)
    fixture.playback.close()
    fixture.loads.answer(0, with: .success(try await sampleRecording()))
    await running.value
    #expect(fixture.playback.phase == .idle && fixture.player.opened.isEmpty)
}

@MainActor @Test func aWindowOutsideTheRangeOfTimeIsRefusedUnasked() async {
    let fixture = Fixture(now: .min)
    await fixture.playback.open()
    let refusal = Refusal.failed("the window is outside the range of time")
    #expect(fixture.playback.phase == .refused(refusal) && fixture.loads.asked.isEmpty)
}

@MainActor @Test func thePlayheadIsUnknownBeforeThePlayerHasAPlace() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    fixture.playback.tick()
    #expect(fixture.playback.playheadUs == nil)
}

@MainActor @Test func thePlayheadIsTheWallTimeOfThePlaceOfThePlayer() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    fixture.player.positionUs = 2_500_000
    fixture.playback.tick()
    #expect(fixture.playback.playheadUs == 30_500_000)
}

@MainActor @Test func aReadingTellsThatThePlayerPlays() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    fixture.playback.tick()
    #expect(fixture.playback.isPlaying)
}

@MainActor @Test func aReadingTellsThatThePlayerStopped() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    fixture.player.isPlaying = false
    fixture.playback.tick()
    #expect(!fixture.playback.isPlaying)
}

@MainActor @Test func aPlayerThatFailedShowsItsFailure() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    fixture.player.failure = "the media did not arrive"
    fixture.playback.tick()
    #expect(fixture.playback.phase == .failed("the media did not arrive"))
}

@MainActor @Test func aPlayerThatFailedIsClosed() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    fixture.player.failure = "the media did not arrive"
    fixture.playback.tick()
    let entry = fixture.playback.playlists.answer(for: PlaylistURL.url(of: "vod.m3u8"))
    #expect(fixture.player.calls.last == "close" && entry == .absent)
}

@MainActor @Test func aReadingOutsideAReadyWindowSetsNothing() {
    let fixture = Fixture()
    fixture.player.positionUs = 2_500_000
    fixture.player.failure = "late"
    fixture.playback.tick()
    #expect(fixture.playback.phase == .idle && fixture.playback.playheadUs == nil)
}

@MainActor @Test func aTouchSeeksToThePlaceOfItsTimeWithHalfASecondOfTolerance() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    await fixture.playback.seek(toWall: 30_500_000)
    #expect(fixture.player.seeks == [[2_500_000, 500_000]])
}

@MainActor @Test func aTouchInAGapSeeksToTheNextRecordedInstant() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    await fixture.playback.seek(toWall: 20_000_000)
    #expect(fixture.player.seeks.map(\.first) == [2_000_000])
}

@MainActor @Test func aTouchNearAnEventSeeksToTheEvent() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    await fixture.playback.seek(toWall: 11_800_000)
    #expect(fixture.player.seeks.map(\.first) == [1_000_000])
}

@MainActor @Test func aTouchFiveSecondsFromAnEventSeeksToTheEvent() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    await fixture.playback.seek(toWall: 16_000_000)
    #expect(fixture.player.seeks.map(\.first) == [1_000_000])
}

@MainActor @Test func aTouchPastFiveSecondsFromAnEventSeeksToTheTimeTouched() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    await fixture.playback.seek(toWall: 30_500_000)
    #expect(fixture.player.seeks.map(\.first) == [2_500_000])
}

@MainActor @Test func aSeekMovesThePlayheadAtOnce() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    await fixture.playback.seek(toWall: 30_500_000)
    #expect(fixture.playback.playheadUs == 30_500_000)
}

@MainActor @Test func aTouchOutsideAReadyWindowSeeksNowhere() async {
    let fixture = Fixture()
    await fixture.playback.seek(toWall: 30_500_000)
    #expect(fixture.player.seeks.isEmpty)
}

@MainActor @Test func aToggleOfAPlayerThatPlaysPausesIt() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    fixture.playback.togglePlay()
    #expect(fixture.player.calls.last == "pause" && !fixture.playback.isPlaying)
}

@MainActor @Test func aToggleOfAPausedPlayerPlaysIt() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    fixture.playback.togglePlay()
    fixture.playback.togglePlay()
    #expect(fixture.player.calls.last == "play" && fixture.playback.isPlaying)
}

@MainActor @Test func aToggleOutsideAReadyWindowDoesNothing() {
    let fixture = Fixture()
    fixture.playback.togglePlay()
    #expect(fixture.player.calls.isEmpty)
}

@MainActor @Test func playbackThatIsLeftHasNoPlayhead() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    fixture.player.positionUs = 2_500_000
    fixture.playback.tick()
    fixture.playback.close()
    #expect(fixture.playback.playheadUs == nil && !fixture.playback.isPlaying)
}

@MainActor @Test func aFollowedPlayerIsReadEveryQuarterSecond() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    fixture.player.positionUs = 2_500_000
    let following = Task { await fixture.playback.follow() }
    for _ in 0..<400 where fixture.waits.all.count < 3 {
        try? await Task.sleep(for: .milliseconds(5))
    }
    following.cancel()
    await following.value
    let quarter = Duration.milliseconds(250)
    #expect(fixture.waits.all.prefix(3) == [quarter, quarter, quarter])
    #expect(fixture.playback.playheadUs == 30_500_000)
}

@MainActor @Test func aPauseOfAPlayerThatPlaysPausesIt() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    fixture.playback.pause()
    #expect(fixture.player.calls.last == "pause")
}

@MainActor @Test func aPausedPlaybackSaysThatItDoesNotPlay() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    fixture.playback.tick()
    fixture.playback.pause()
    #expect(!fixture.playback.isPlaying)
}

@MainActor @Test func aPauseOfAPausedPlayerDoesNothing() async throws {
    let fixture = Fixture()
    try await fixture.opened()
    fixture.playback.pause()
    fixture.playback.pause()
    #expect(fixture.player.calls.filter { $0 == "pause" }.count == 1)
}

@MainActor @Test func aPauseOutsideAReadyWindowDoesNothing() {
    let fixture = Fixture()
    fixture.player.isPlaying = true
    fixture.playback.pause()
    #expect(fixture.player.calls.isEmpty)
}

/// Each phase of playback with the words a view puts over its picture.
private let captions: [(Playback.Phase, String?)] = [
    (.idle, nil),
    (.ready, nil),
    (.loading, "Loading"),
    (.nothingRecorded, "Nothing was recorded in this window."),
    (.refused(.offline), Refusal.offline.message),
    (.refused(.bearerRefused("no")), Refusal.bearerRefused("no").message),
    (.failed("the media did not arrive"), "The recording did not play: the media did not arrive"),
]

@Test(arguments: captions)
func aPhaseOfPlaybackHasItsCaption(phase: Playback.Phase, caption: String?) {
    #expect(phase.caption == caption)
}
