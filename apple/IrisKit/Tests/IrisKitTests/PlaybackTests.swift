import Foundation
import IrisFFI
import Observation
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
    /// What floats the picture of the player.
    let floats = FakeFloating()
    var floating: (any Floating)? { floats }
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

/// What keeps the events of a model in its tests: it records each keep and answers as the
/// daemon would, or with the refusal a test sets.
final class Keeps: Sendable {
    struct Asked: Equatable, Sendable {
        let id: Int64
        let until: Int64?
    }

    private struct State {
        var asked: [Asked] = []
        var refusal: Refusal?
        var held = false
    }

    private let state = Mutex(State())

    /// Each keep that was asked for, in order.
    var asked: [Asked] { state.withLock { $0.asked } }

    /// The keeps that follow are refused with `refusal`, or answered when it is nothing.
    func refuse(with refusal: Refusal?) {
        state.withLock { $0.refusal = refusal }
    }

    /// Keeps wait while `held`.
    func hold(_ held: Bool) {
        state.withLock { $0.held = held }
    }

    func keep(
        _ event: EventRecord, until: Int64?, in recording: Recording
    ) async -> Result<Recording, Refusal> {
        let refusal = state.withLock { state in
            state.asked.append(Asked(id: event.id, until: until))
            return state.refusal
        }
        while state.withLock({ $0.held }) {
            try? await Task.sleep(for: .milliseconds(2))
        }
        if let refusal {
            return .failure(refusal)
        }
        let kept = EventRecord(
            id: event.id, kind: event.kind, nvrTime: event.nvrTime, retainUntil: until)
        guard let timeline = try? recording.timeline.replacing(event: kept) else {
            return .failure(.failed("the event did not cross"))
        }
        return .success(
            Recording(
                window: recording.window, segments: recording.segments,
                events: timeline.events(), selection: recording.selection, timeline: timeline))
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
    /// What downloads the exports of the model.
    let downloader = FakeDownloader()
    /// The daemon that answers the keyframe requests of the model.
    let keyframes = KeyframeDaemon()
    /// What keeps the events of the model.
    let keeps = Keeps()

    /// The waits of the model between two readings of its player.
    let waits = Waits()

    /// Makes the model at the present `now`, an hour after the epoch unless a test says.
    init(now: Int64 = hour) throws {
        let loads = loads
        let waits = waits
        playback = Playback(
            camera: front, load: loads.load, player: player,
            export: try sampleExport(of: front, over: downloader),
            thumbnails: try sampleThumbnails(of: front, over: keyframes), keep: keeps.keep,
            now: { now },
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

@MainActor @Test func playbackIsIdleUntilItIsOpened() throws {
    #expect(try Fixture().playback.phase == .idle)
}

@MainActor @Test func playbackOpensOnTheLastHour() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    #expect(fixture.loads.asked.map { [$0.fromUs, $0.toUs] } == [[0, hour]])
}

@MainActor @Test func playbackAsksForTheMainStreamOfItsCamera() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    #expect(fixture.loads.asked.map(\.camera) == ["cam1"])
    #expect(fixture.loads.asked.map(\.kind) == [.main])
}

@MainActor @Test func playbackIsLoadingWhileItsWindowIsFetched() async throws {
    let fixture = try Fixture()
    let running = Task { await fixture.playback.open() }
    await fixture.loads.asked(1)
    #expect(fixture.playback.phase == .loading)
    fixture.loads.answer(0, with: .failure(.offline))
    await running.value
}

@MainActor @Test func aWindowThatWasRecordedIsReady() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    #expect(fixture.playback.phase == .ready)
}

@MainActor @Test func aReadyWindowOpensTheEntryInThePlayer() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    let urls = fixture.player.opened.map(\.absoluteString)
    #expect(urls == ["iris-playlist://recording/vod.m3u8"])
}

@MainActor @Test func aReadyWindowPlays() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    #expect(fixture.player.calls.suffix(2) == ["open", "play"])
}

@MainActor @Test func aWindowThatOpensSaysAtOnceThatItPlays() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    #expect(fixture.playback.isPlaying)
}

@MainActor @Test func aWindowThatOpensShowsAtOnceWhereItsPlayerIs() async throws {
    let fixture = try Fixture()
    fixture.player.positionUs = 2_500_000
    try await fixture.opened()
    #expect(fixture.playback.playheadUs == 30_500_000)
}

@MainActor @Test func anEarlierWindowThatOpensSaysAtOnceThatItPlays() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.playback.togglePlay()
    await fixture.settle(1, with: .success(try await sampleRecording())) { await $0.earlier() }
    #expect(fixture.playback.isPlaying)
}

@MainActor @Test func theLoaderHoldsTheSelectionBeforeThePlayerOpensIt() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    let entry = fixture.playback.playlists.answer(for: PlaylistURL.url(of: "vod.m3u8"))
    #expect(entry != .absent)
}

@MainActor @Test func aReadyWindowHasItsTimeline() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    #expect(fixture.playback.timeline?.playlistOffsetUs(time: 11_000_000) == 1_000_000)
}

@MainActor @Test func aReadyWindowHasWhatWasRecorded() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    #expect(fixture.playback.segments.count == 1 && fixture.playback.events.count == 2)
}

@MainActor @Test func aWindowWithNothingRecordedSaysSo() async throws {
    let fixture = try Fixture()
    await fixture.settle(with: .success(try await sampleRecording(nothing: true)))
    #expect(fixture.playback.phase == .nothingRecorded)
}

@MainActor @Test func aWindowWithNothingRecordedOpensNoPlaylist() async throws {
    let fixture = try Fixture()
    await fixture.settle(with: .success(try await sampleRecording(nothing: true)))
    #expect(fixture.player.opened.isEmpty)
}

@MainActor @Test func aWindowWithNothingRecordedKeepsItsTimeline() async throws {
    let fixture = try Fixture()
    await fixture.settle(with: .success(try await sampleRecording(nothing: true)))
    #expect(fixture.playback.timeline != nil && fixture.playback.events.count == 2)
}

@MainActor @Test func aRefusedWindowShowsItsRefusal() async throws {
    let fixture = try Fixture()
    await fixture.settle(with: .failure(.bearerRefused("no")))
    #expect(fixture.playback.phase == .refused(.bearerRefused("no")))
}

@MainActor @Test func aRefusedWindowOpensNoPlaylist() async throws {
    let fixture = try Fixture()
    await fixture.settle(with: .failure(.offline))
    #expect(fixture.player.opened.isEmpty && fixture.playback.timeline == nil)
}

@MainActor @Test func anEarlierWindowIsFetchedOneLengthBack() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    await fixture.settle(1, with: .failure(.offline)) { await $0.earlier() }
    #expect(fixture.loads.asked.last.map { [$0.fromUs, $0.toUs] } == [-hour, 0])
}

@MainActor @Test func aLaterWindowIsFetchedUpToThePresent() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    await fixture.settle(1, with: .failure(.offline)) { await $0.later() }
    #expect(fixture.loads.asked.last.map { [$0.fromUs, $0.toUs] } == [0, hour])
}

@MainActor @Test func aPickedLengthIsFetchedUpToTheSameEnd() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    await fixture.settle(1, with: .failure(.offline)) { await $0.pick(.quarterHour) }
    #expect(fixture.loads.asked.last.map { [$0.fromUs, $0.toUs] } == [hour - hour / 4, hour])
}

@MainActor @Test func aWindowAtThePresentHasNoneLater() throws {
    let fixture = try Fixture()
    #expect(!fixture.playback.canGoLater)
}

@MainActor @Test func aWindowBeforeThePresentHasOneLater() async throws {
    let fixture = try Fixture()
    await fixture.settle(with: .failure(.offline)) { await $0.earlier() }
    #expect(fixture.playback.canGoLater)
}

@MainActor @Test func aWindowThatLoadsClosesWhatPlayedBeforeIt() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    let running = Task { await fixture.playback.earlier() }
    await fixture.loads.asked(2)
    let entry = fixture.playback.playlists.answer(for: PlaylistURL.url(of: "vod.m3u8"))
    #expect(fixture.player.calls.last == "close" && entry == .absent)
    fixture.loads.answer(1, with: .failure(.offline))
    await running.value
}

@MainActor @Test func theAnswerOfAnEarlierRequestSetsNothing() async throws {
    let fixture = try Fixture()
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
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.playback.close()
    #expect(fixture.playback.phase == .idle && fixture.playback.timeline == nil)
}

@MainActor @Test func playbackThatIsLeftClosesItsPlayer() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.playback.close()
    #expect(fixture.player.calls.last == "close")
}

@MainActor @Test func playbackThatIsLeftHoldsNoSelection() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.playback.close()
    let entry = fixture.playback.playlists.answer(for: PlaylistURL.url(of: "vod.m3u8"))
    #expect(entry == .absent)
}

@MainActor @Test func aWindowThatArrivesAfterPlaybackWasLeftSetsNothing() async throws {
    let fixture = try Fixture()
    let running = Task { await fixture.playback.open() }
    await fixture.loads.asked(1)
    fixture.playback.close()
    fixture.loads.answer(0, with: .success(try await sampleRecording()))
    await running.value
    #expect(fixture.playback.phase == .idle && fixture.player.opened.isEmpty)
}

@MainActor @Test func aWindowOutsideTheRangeOfTimeIsRefusedUnasked() async throws {
    let fixture = try Fixture(now: .min)
    await fixture.playback.open()
    let refusal = Refusal.failed("the window is outside the range of time")
    #expect(fixture.playback.phase == .refused(refusal) && fixture.loads.asked.isEmpty)
}

@MainActor @Test func thePlayheadIsUnknownBeforeThePlayerHasAPlace() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.playback.tick()
    #expect(fixture.playback.playheadUs == nil)
}

@MainActor @Test func thePlayheadIsTheWallTimeOfThePlaceOfThePlayer() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.player.positionUs = 2_500_000
    fixture.playback.tick()
    #expect(fixture.playback.playheadUs == 30_500_000)
}

@MainActor @Test func aReadingTellsThatThePlayerPlays() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.playback.tick()
    #expect(fixture.playback.isPlaying)
}

@MainActor @Test func aReadingTellsThatThePlayerStopped() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.player.isPlaying = false
    fixture.playback.tick()
    #expect(!fixture.playback.isPlaying)
}

@MainActor @Test func aPlayerThatFailedShowsItsFailure() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.player.failure = "the media did not arrive"
    fixture.playback.tick()
    #expect(fixture.playback.phase == .failed("the media did not arrive"))
}

@MainActor @Test func aPlayerThatFailedIsClosed() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.player.failure = "the media did not arrive"
    fixture.playback.tick()
    let entry = fixture.playback.playlists.answer(for: PlaylistURL.url(of: "vod.m3u8"))
    #expect(fixture.player.calls.last == "close" && entry == .absent)
}

@MainActor @Test func aReadingOutsideAReadyWindowSetsNothing() throws {
    let fixture = try Fixture()
    fixture.player.positionUs = 2_500_000
    fixture.player.failure = "late"
    fixture.playback.tick()
    #expect(fixture.playback.phase == .idle && fixture.playback.playheadUs == nil)
}

@MainActor @Test func aTouchSeeksToThePlaceOfItsTimeWithHalfASecondOfTolerance() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    await fixture.playback.seek(toWall: 30_500_000)
    #expect(fixture.player.seeks == [[2_500_000, 500_000]])
}

@MainActor @Test func aTouchInAGapSeeksToTheNextRecordedInstant() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    await fixture.playback.seek(toWall: 20_000_000)
    #expect(fixture.player.seeks.map(\.first) == [2_000_000])
}

@MainActor @Test func aTouchNearAnEventSeeksToTheEvent() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    await fixture.playback.seek(toWall: 11_800_000)
    #expect(fixture.player.seeks.map(\.first) == [1_000_000])
}

@MainActor @Test func aTouchFiveSecondsFromAnEventSeeksToTheEvent() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    await fixture.playback.seek(toWall: 16_000_000)
    #expect(fixture.player.seeks.map(\.first) == [1_000_000])
}

@MainActor @Test func aTouchPastFiveSecondsFromAnEventSeeksToTheTimeTouched() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    await fixture.playback.seek(toWall: 30_500_000)
    #expect(fixture.player.seeks.map(\.first) == [2_500_000])
}

@MainActor @Test func aSeekMovesThePlayheadAtOnce() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    await fixture.playback.seek(toWall: 30_500_000)
    #expect(fixture.playback.playheadUs == 30_500_000)
}

@MainActor @Test func aTouchOutsideAReadyWindowSeeksNowhere() async throws {
    let fixture = try Fixture()
    await fixture.playback.seek(toWall: 30_500_000)
    #expect(fixture.player.seeks.isEmpty)
}

/// The sample recording as the recording of the window from `fromUs` to `toUs`, so that a
/// step, a twelfth of that window, is of the size of what the sample recorded. With `events`,
/// the recording and its timeline hold those in place of the events of the sample.
private func sampleRecording(
    fromUs: Int64, toUs: Int64, events: [EventRecord]? = nil
) async throws -> Recording {
    let sample = try await sampleRecording()
    let window = try TimeWindow(fromUs: fromUs, toUs: toUs)
    guard let events else {
        return Recording(
            window: window, segments: sample.segments, events: sample.events,
            selection: sample.selection, timeline: sample.timeline)
    }
    let timeline = try Timeline(
        window: sample.window, segments: sample.segments, selection: sample.selection,
        events: events)
    return Recording(
        window: window, segments: sample.segments, events: events,
        selection: sample.selection, timeline: timeline)
}

/// A ready window from `fromUs` to `toUs` whose player is `positionUs` into its playlist.
/// With `events`, the window holds those in place of the events of the sample.
@MainActor private func stepping(
    fromUs: Int64, toUs: Int64, at positionUs: UInt64, events: [EventRecord]? = nil
) async throws -> Fixture {
    let fixture = try Fixture()
    let recording = try await sampleRecording(fromUs: fromUs, toUs: toUs, events: events)
    await fixture.settle(with: .success(recording))
    fixture.player.positionUs = positionUs
    return fixture
}

@MainActor @Test func aStepLaterSeeksATwelfthOfTheWindowLater() async throws {
    // A twelfth of four minutes is 20 s: from 10.5 s to 30.5 s, half a second into the
    // second fragment.
    let fixture = try await stepping(fromUs: 0, toUs: 240_000_000, at: 500_000)
    await fixture.playback.step(.later)
    #expect(fixture.player.seeks == [[2_500_000, 500_000]])
}

@MainActor @Test func aStepEarlierSeeksATwelfthOfTheWindowEarlier() async throws {
    // A twelfth of four minutes before 30.5 s is 10.5 s, within reach of the motion at 11 s.
    let fixture = try await stepping(fromUs: 0, toUs: 240_000_000, at: 2_500_000)
    await fixture.playback.step(.earlier)
    #expect(fixture.player.seeks == [[1_000_000, 500_000]])
}

@MainActor @Test func aStepEarlierAtTheStartStaysAtTheStart() async throws {
    // The window starts at 30.2 s, and the player is 0.3 s after that.
    let fixture = try await stepping(fromUs: 30_200_000, toUs: 270_200_000, at: 2_500_000)
    await fixture.playback.step(.earlier)
    #expect(fixture.player.seeks == [[2_200_000, 500_000]])
}

@MainActor @Test func aStepLaterNearTheEndStaysInsideTheWindow() async throws {
    // The window ends at 30.8 s, and the player is 0.3 s before that.
    let fixture = try await stepping(fromUs: -209_200_000, toUs: 30_800_000, at: 2_500_000)
    await fixture.playback.step(.later)
    #expect(fixture.player.seeks == [[2_800_000, 500_000]])
}

@MainActor @Test func aStepMovesThePlayheadAtOnce() async throws {
    let fixture = try await stepping(fromUs: 0, toUs: 240_000_000, at: 500_000)
    await fixture.playback.step(.later)
    #expect(fixture.playback.playheadUs == 30_500_000)
}

@MainActor @Test func aStepOutsideAReadyWindowSeeksNowhere() async throws {
    let fixture = try Fixture()
    fixture.player.positionUs = 2_500_000
    await fixture.playback.step(.later)
    #expect(fixture.player.seeks.isEmpty)
}

@MainActor @Test func aStepBeforeThePlayerHasAPlaceSeeksNowhere() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    await fixture.playback.step(.later)
    #expect(fixture.player.seeks.isEmpty)
}

@MainActor @Test func aToggleOfAPlayerThatPlaysPausesIt() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.playback.togglePlay()
    #expect(fixture.player.calls.last == "pause" && !fixture.playback.isPlaying)
}

@MainActor @Test func aToggleOfAPausedPlayerPlaysIt() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.playback.togglePlay()
    fixture.playback.togglePlay()
    #expect(fixture.player.calls.last == "play" && fixture.playback.isPlaying)
}

@MainActor @Test func aToggleOutsideAReadyWindowDoesNothing() throws {
    let fixture = try Fixture()
    fixture.playback.togglePlay()
    #expect(fixture.player.calls.isEmpty)
}

@MainActor @Test func playbackThatIsLeftHasNoPlayhead() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.player.positionUs = 2_500_000
    fixture.playback.tick()
    fixture.playback.close()
    #expect(fixture.playback.playheadUs == nil && !fixture.playback.isPlaying)
}

@MainActor @Test func aFollowedPlayerIsReadEveryQuarterSecond() async throws {
    let fixture = try Fixture()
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
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.playback.pause()
    #expect(fixture.player.calls.last == "pause")
}

@MainActor @Test func aPausedPlaybackSaysThatItDoesNotPlay() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.playback.tick()
    fixture.playback.pause()
    #expect(!fixture.playback.isPlaying)
}

@MainActor @Test func aPauseOfAPausedPlayerDoesNothing() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.playback.pause()
    fixture.playback.pause()
    #expect(fixture.player.calls.filter { $0 == "pause" }.count == 1)
}

@MainActor @Test func aPauseOutsideAReadyWindowDoesNothing() throws {
    let fixture = try Fixture()
    fixture.player.isPlaying = true
    fixture.playback.pause()
    #expect(fixture.player.calls.isEmpty)
}

@MainActor @Test func aResumeAfterAPausePlaysThePlayer() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.playback.pause()
    fixture.playback.resume()
    #expect(fixture.player.calls == ["close", "open", "play", "pause", "play"])
}

@MainActor @Test func aResumedPlaybackSaysThatItPlays() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.playback.pause()
    fixture.playback.resume()
    #expect(fixture.playback.isPlaying)
}

@MainActor @Test func aResumeWithoutAPauseDoesNothing() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.playback.togglePlay()
    fixture.playback.resume()
    #expect(fixture.player.calls == ["close", "open", "play", "pause"])
}

@MainActor @Test func aPauseOfAPausedPlayerIsNotResumed() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.playback.togglePlay()
    fixture.playback.pause()
    fixture.playback.resume()
    #expect(fixture.player.calls == ["close", "open", "play", "pause"])
}

@MainActor @Test func aToggleAfterAPauseForgetsThePause() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.playback.pause()
    fixture.playback.togglePlay()
    fixture.playback.togglePlay()
    fixture.playback.resume()
    #expect(fixture.player.calls == ["close", "open", "play", "pause", "play", "pause"])
}

@MainActor @Test func aResumeIsSpentOnceItPlayed() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.playback.pause()
    fixture.playback.resume()
    // The player reached the end of the window, which nobody paused.
    fixture.player.isPlaying = false
    fixture.playback.resume()
    #expect(fixture.player.calls == ["close", "open", "play", "pause", "play"])
}

@MainActor @Test func aSecondPauseBeforeAResumeIsStillResumed() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.playback.pause()
    fixture.playback.pause()
    fixture.playback.resume()
    #expect(fixture.player.calls == ["close", "open", "play", "pause", "play"])
}

@MainActor @Test func aWindowThatOpensKeepsThePauseOfTheScene() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.playback.pause()
    await fixture.settle(1, with: .success(try await sampleRecording())) { await $0.earlier() }
    // The window that opened while the scene was away is held, and plays with the scene.
    #expect(fixture.player.calls.suffix(2) == ["close", "open"])
    fixture.playback.resume()
    #expect(fixture.player.calls.last == "play")
}

@MainActor @Test func playbackThatIsLeftIsNotResumed() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.playback.pause()
    fixture.playback.close()
    fixture.playback.resume()
    #expect(fixture.player.calls.last == "close")
}

// A window that opens while the scene is away is held: its player is opened and not played,
// until the scene is active or a person plays it.

/// A ready window that a pause of the scene held: the pause arrived while the window was
/// fetched.
@MainActor private func held() async throws -> Fixture {
    let fixture = try Fixture()
    let running = Task { await fixture.playback.open() }
    await fixture.loads.asked(1)
    fixture.playback.pause()
    fixture.loads.answer(0, with: .success(try await sampleRecording()))
    await running.value
    return fixture
}

@MainActor @Test func aPauseOfTheSceneWhileAWindowIsFetchedHoldsTheWindow() async throws {
    let fixture = try await held()
    #expect(fixture.player.calls == ["close", "open"])
    #expect(fixture.playback.phase == .ready && !fixture.playback.isPlaying)
}

@MainActor @Test func aHeldWindowPlaysOnceTheSceneResumes() async throws {
    let fixture = try await held()
    fixture.playback.resume()
    #expect(fixture.player.calls == ["close", "open", "play"] && fixture.playback.isPlaying)
}

@MainActor @Test func aResumeWhileAWindowIsFetchedLetsTheWindowPlay() async throws {
    let fixture = try Fixture()
    fixture.playback.pause()
    let running = Task { await fixture.playback.open() }
    await fixture.loads.asked(1)
    fixture.playback.resume()
    fixture.loads.answer(0, with: .success(try await sampleRecording()))
    await running.value
    #expect(fixture.player.calls == ["close", "open", "play"] && fixture.playback.isPlaying)
}

@MainActor @Test func aPauseOfTheSceneBeforeAWindowIsOpenedHoldsTheWindow() async throws {
    let fixture = try Fixture()
    fixture.playback.pause()
    try await fixture.opened()
    #expect(fixture.player.calls == ["close", "open"] && !fixture.playback.isPlaying)
}

@MainActor @Test func aHeldWindowThatAPersonPlaysIsNotPlayedAgainByAResume() async throws {
    let fixture = try await held()
    fixture.playback.togglePlay()
    fixture.playback.resume()
    #expect(fixture.player.calls == ["close", "open", "play"] && fixture.playback.isPlaying)
}

@MainActor @Test func playbackThatIsLeftForgetsAPauseOfTheSceneThatFoundNoWindow() async throws {
    let fixture = try Fixture()
    fixture.playback.pause()
    fixture.playback.close()
    try await fixture.opened()
    #expect(fixture.player.calls.suffix(2) == ["open", "play"])
}

// A pause of the scene is kept where a window was refused, failed, or recorded nothing too:
// the scene is away whatever is shown. A window that is asked for there is held, and plays
// once the scene is back.

@MainActor @Test func aWindowAskedForAfterAPauseOfTheSceneInARefusedWindowIsHeld() async throws {
    let fixture = try Fixture()
    await fixture.settle(with: .failure(.offline))
    fixture.playback.pause()
    await fixture.settle(1, with: .success(try await sampleRecording())) { await $0.earlier() }
    #expect(fixture.player.calls.suffix(2) == ["close", "open"] && !fixture.playback.isPlaying)
    fixture.playback.resume()
    #expect(fixture.player.calls.suffix(2) == ["open", "play"] && fixture.playback.isPlaying)
}

@MainActor @Test func aWindowAskedForAfterAPauseOfTheSceneInAFailedWindowIsHeld() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.player.failure = "the media did not arrive"
    fixture.playback.tick()
    fixture.player.failure = nil
    fixture.playback.pause()
    await fixture.settle(1, with: .success(try await sampleRecording())) { await $0.earlier() }
    #expect(fixture.player.calls.suffix(2) == ["close", "open"] && !fixture.playback.isPlaying)
    fixture.playback.resume()
    #expect(fixture.player.calls.suffix(2) == ["open", "play"] && fixture.playback.isPlaying)
}

@MainActor @Test func aWindowAskedForAfterAPauseOfTheSceneWithNothingRecordedIsHeld() async throws {
    let fixture = try Fixture()
    await fixture.settle(with: .success(try await sampleRecording(nothing: true)))
    fixture.playback.pause()
    await fixture.settle(1, with: .success(try await sampleRecording())) { await $0.earlier() }
    #expect(fixture.player.calls.suffix(2) == ["close", "open"] && !fixture.playback.isPlaying)
    fixture.playback.resume()
    #expect(fixture.player.calls.suffix(2) == ["open", "play"] && fixture.playback.isPlaying)
}

/// The two ends of what the marks of `playback` make, or nothing when they make no range.
@MainActor private func range(of playback: Playback) -> [Int64]? {
    guard case .range(let window) = playback.marked else {
        return nil
    }
    return [window.fromUs(), window.toUs()]
}

@MainActor @Test func playbackOpensWithNoMark() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    #expect(fixture.playback.markInUs == nil && fixture.playback.markOutUs == nil)
}

@MainActor @Test func anInMarkIsSetAtTheWallTimeOfThePlaceOfThePlayer() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.player.positionUs = 500_000
    fixture.playback.markIn()
    #expect(fixture.playback.markInUs == 10_500_000 && fixture.playback.markOutUs == nil)
}

@MainActor @Test func anOutMarkIsSetAtTheWallTimeOfThePlaceOfThePlayer() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.player.positionUs = 2_500_000
    fixture.playback.markOut()
    #expect(fixture.playback.markOutUs == 30_500_000 && fixture.playback.markInUs == nil)
}

@MainActor @Test func aMarkMovesThePlayheadToWhereItWasSet() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.player.positionUs = 500_000
    fixture.playback.markIn()
    #expect(fixture.playback.playheadUs == 10_500_000)
}

@MainActor @Test func aMarkBeforeThePlayerHasAPlaceSetsNothing() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.playback.markIn()
    fixture.playback.markOut()
    #expect(fixture.playback.markInUs == nil && fixture.playback.markOutUs == nil)
}

@MainActor @Test func aMarkOutsideAReadyWindowSetsNothing() throws {
    let fixture = try Fixture()
    fixture.player.positionUs = 500_000
    fixture.playback.markIn()
    fixture.playback.markOut()
    #expect(fixture.playback.markInUs == nil && fixture.playback.markOutUs == nil)
}

@MainActor @Test func aSecondInMarkTakesThePlaceOfTheFirst() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.player.positionUs = 500_000
    fixture.playback.markIn()
    fixture.player.positionUs = 1_500_000
    fixture.playback.markIn()
    #expect(fixture.playback.markInUs == 11_500_000)
}

@MainActor @Test func twoMarksInOrderMakeTheRangeBetweenThem() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.player.positionUs = 500_000
    fixture.playback.markIn()
    fixture.player.positionUs = 2_500_000
    fixture.playback.markOut()
    #expect(range(of: fixture.playback) == [10_500_000, 30_500_000])
}

@MainActor @Test func anInMarkAloneMakesNoRange() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.player.positionUs = 500_000
    fixture.playback.markIn()
    guard case .nothing = fixture.playback.marked else {
        Issue.record("an in mark alone made \(fixture.playback.marked)")
        return
    }
}

@MainActor @Test func marksTheOtherWayRoundMakeNoRange() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.player.positionUs = 2_500_000
    fixture.playback.markIn()
    fixture.player.positionUs = 500_000
    fixture.playback.markOut()
    guard case .nothing = fixture.playback.marked else {
        Issue.record("marks the other way round made \(fixture.playback.marked)")
        return
    }
}

@MainActor @Test func marksThatTheApiDoesNotTakeAreRefusedWithItsText() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.playback.markInUs = 0
    fixture.playback.markOutUs = 7 * 24 * hour + 1
    guard case .refused(let refusal) = fixture.playback.marked else {
        Issue.record("marks over seven days apart made \(fixture.playback.marked)")
        return
    }
    #expect(refusal == .answer("time range exceeds seven days"))
}

@MainActor @Test func aReadyWindowLoadsItsStripOfThumbnails() async throws {
    let fixture = try Fixture()
    await fixture.settle(with: .success(try await sampleRecording(whole: true)))
    await fixture.playback.thumbnails.settled()
    #expect(fixture.playback.thumbnails.shown == "iiiiiiiiiiii")
}

@MainActor @Test func theStripOfAWindowIsAskedAtTheSlotsOfThatWindow() async throws {
    let fixture = try Fixture()
    await fixture.settle(with: .success(try await sampleRecording(whole: true)))
    await fixture.playback.thumbnails.settled()
    // Twelve slots of five minutes along the hour, each at its middle.
    let middles = (0..<12).map { Int64(150 + 300 * $0) }
    #expect(fixture.keyframes.sent.map(\.second).sorted() == middles)
}

@MainActor @Test func theStripShowsNothingWhereTheWindowRecordedNothing() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    await fixture.playback.thumbnails.settled()
    #expect(fixture.playback.thumbnails.shown == "nnnnnnnnnnnn")
    #expect(fixture.keyframes.sent.isEmpty)
}

@MainActor @Test func aWindowWithNothingRecordedLeavesTheStripEmpty() async throws {
    let fixture = try Fixture()
    await fixture.settle(with: .success(try await sampleRecording(nothing: true)))
    #expect(fixture.playback.thumbnails.shown == "eeeeeeeeeeee")
}

@MainActor @Test func playbackThatIsLeftEmptiesItsStrip() async throws {
    let fixture = try Fixture()
    await fixture.settle(with: .success(try await sampleRecording(whole: true)))
    await fixture.playback.thumbnails.settled()
    fixture.playback.close()
    #expect(fixture.playback.thumbnails.shown == "eeeeeeeeeeee")
}

@MainActor @Test func aWindowThatIsFetchedShowsNoThumbnailOfTheOneBefore() async throws {
    let fixture = try Fixture()
    await fixture.settle(with: .success(try await sampleRecording(whole: true)))
    await fixture.playback.thumbnails.settled()
    let running = Task { await fixture.playback.earlier() }
    await fixture.loads.asked(2)
    #expect(fixture.playback.thumbnails.shown == "eeeeeeeeeeee")
    fixture.loads.answer(1, with: .failure(.offline))
    await running.value
}

@MainActor @Test func playbackOffersPictureInPictureOverItsPlayer() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.playback.pictureInPicture.toggle()
    #expect(fixture.player.floats.calls == ["start"] && fixture.playback.pictureInPicture.isActive)
}

@MainActor @Test func playbackThatIsLeftBringsBackItsPicture() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.playback.pictureInPicture.toggle()
    fixture.playback.close()
    #expect(fixture.player.floats.calls == ["start", "stop"])
}

/// The model asks nothing of the picture when a window opens. The system brings a floating
/// picture back itself when the player lets go of what it played
/// (`docs/research/15-apple-clients.md` §3.14).
@MainActor @Test func aWindowThatOpensAsksNothingOfThePicture() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.playback.pictureInPicture.toggle()
    await fixture.settle(1, with: .success(try await sampleRecording())) { await $0.earlier() }
    #expect(fixture.player.floats.calls == ["start"])
}

/// Thirty days in microseconds.
private let thirtyDays: Int64 = 30 * 24 * hour

/// A ready window whose player is half a second in, half a second before the motion at 11 s.
@MainActor private func nearTheMotion() async throws -> Fixture {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.player.positionUs = 500_000
    fixture.playback.tick()
    return fixture
}

@MainActor @Test func theEventAtThePlayheadIsTheNearestWithinFiveSeconds() async throws {
    let fixture = try await nearTheMotion()
    #expect(fixture.playback.eventAtPlayhead?.id == 8)
}

@MainActor @Test func thereIsNoEventAtAPlayheadFartherThanFiveSecondsFromAny() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.player.positionUs = 2_500_000
    fixture.playback.tick()
    #expect(fixture.playback.playheadUs == 30_500_000 && fixture.playback.eventAtPlayhead == nil)
}

@MainActor @Test func thereIsNoEventBeforeThePlayerHasAPlace() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    #expect(fixture.playback.eventAtPlayhead == nil)
}

/// Whether `change` tells what reads `read` of a model that it changed, as Observation
/// tells a view whose body reads it.
@MainActor private func tells(_ read: () -> Void, when change: () -> Void) -> Bool {
    let told = Mutex(false)
    withObservationTracking(read) {
        told.withLock { $0 = true }
    }
    change()
    return told.withLock { $0 }
}

@MainActor @Test func aTickWithinReachOfTheSameEventSetsNoEventAtThePlayhead() async throws {
    let fixture = try await nearTheMotion()
    let playback = fixture.playback
    // From 10.5 s to 11.5 s: half a second before the motion at 11 s, then half after it.
    let told = tells(
        { _ = playback.eventAtPlayhead },
        when: {
            fixture.player.positionUs = 1_500_000
            playback.tick()
        })
    #expect(playback.playheadUs == 11_500_000 && playback.eventAtPlayhead?.id == 8)
    #expect(!told)
}

@MainActor @Test func aReadingThatMovesThePlayheadTellsOnlyWhatReadsThePlayhead() async throws {
    let fixture = try await nearTheMotion()
    let playback = fixture.playback
    // What the screen of playback, its rows, and the ground of its bar read: all but the
    // playhead, which the clock and the overlay of the bar read.
    let screen = {
        _ = playback.phase
        _ = playback.choice
        _ = playback.canGoLater
        _ = playback.isPlaying
        _ = playback.canClearMarks
        _ = playback.marksCaption
        _ = playback.canExport
        _ = playback.timeline
        _ = playback.segments
        _ = playback.events
        _ = playback.eventAtPlayhead
        _ = playback.keepRefusal
    }
    let told = tells(
        screen,
        when: {
            fixture.player.positionUs = 1_500_000
            playback.tick()
        })
    #expect(playback.playheadUs == 11_500_000)
    #expect(!told)
}

@MainActor @Test func aReadingOfAPlayerThatStandsStillTellsNothing() async throws {
    let fixture = try await nearTheMotion()
    let playback = fixture.playback
    let read = {
        _ = playback.playheadUs
        _ = playback.isPlaying
        _ = playback.eventAtPlayhead
    }
    let told = tells(read, when: { playback.tick() })
    #expect(!told)
}

@MainActor @Test func aTickPastTheEventClearsTheEventAtThePlayhead() async throws {
    let fixture = try await nearTheMotion()
    fixture.player.positionUs = 2_500_000
    fixture.playback.tick()
    #expect(fixture.playback.playheadUs == 30_500_000 && fixture.playback.eventAtPlayhead == nil)
}

@MainActor @Test func aTickThatReachesAnEventTellsWhatReadsTheEventAtThePlayhead() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.player.positionUs = 2_500_000
    fixture.playback.tick()
    let playback = fixture.playback
    let told = tells(
        { _ = playback.eventAtPlayhead },
        when: {
            fixture.player.positionUs = 500_000
            playback.tick()
        })
    #expect(told && playback.eventAtPlayhead?.id == 8)
}

@MainActor @Test func aWindowThatOpensShowsAtOnceTheEventAtItsPlayhead() async throws {
    let fixture = try Fixture()
    fixture.player.positionUs = 500_000
    try await fixture.opened()
    #expect(fixture.playback.eventAtPlayhead?.id == 8)
}

@MainActor @Test func aWindowThatIsFetchedHasNoEventAtThePlayhead() async throws {
    let fixture = try await nearTheMotion()
    let running = Task { await fixture.playback.earlier() }
    await fixture.loads.asked(2)
    #expect(fixture.playback.eventAtPlayhead == nil)
    fixture.loads.answer(1, with: .failure(.offline))
    await running.value
}

@MainActor @Test func playbackThatIsLeftHasNoEventAtThePlayhead() async throws {
    let fixture = try await nearTheMotion()
    fixture.playback.close()
    #expect(fixture.playback.eventAtPlayhead == nil)
}

@MainActor @Test func anEventThatWasReleasedShowsAsReleasedAtThePlayhead() async throws {
    let fixture = try await nearTheMotion()
    await fixture.playback.toggleKeep()
    await fixture.playback.toggleKeep()
    let event = fixture.playback.eventAtPlayhead
    #expect(event?.id == 8 && event?.retainUntil == nil)
}

@MainActor @Test func keepingKeepsTheEventAtThePlayheadForThirtyDaysFromThePresent() async throws {
    let fixture = try await nearTheMotion()
    await fixture.playback.toggleKeep()
    #expect(fixture.keeps.asked == [Keeps.Asked(id: 8, until: hour + thirtyDays)])
}

@MainActor @Test func anEventThatWasKeptShowsAsKept() async throws {
    let fixture = try await nearTheMotion()
    await fixture.playback.toggleKeep()
    #expect(fixture.playback.events.map(\.retainUntil) == [nil, hour + thirtyDays])
    #expect(fixture.playback.eventAtPlayhead?.retainUntil == hour + thirtyDays)
}

@MainActor @Test func keepingAnEventThatIsKeptReleasesIt() async throws {
    let fixture = try await nearTheMotion()
    await fixture.playback.toggleKeep()
    await fixture.playback.toggleKeep()
    #expect(fixture.keeps.asked.map(\.until) == [hour + thirtyDays, nil])
    #expect(fixture.playback.events.map(\.retainUntil) == [nil, nil])
}

@MainActor @Test func keepingLeavesThePlayerAsItIs() async throws {
    let fixture = try await nearTheMotion()
    let before = fixture.player.calls
    await fixture.playback.toggleKeep()
    fixture.playback.tick()
    #expect(fixture.player.calls == before && fixture.playback.playheadUs == 10_500_000)
}

@MainActor @Test func aKeepThatIsRefusedShowsItsRefusal() async throws {
    let fixture = try await nearTheMotion()
    fixture.keeps.refuse(with: .offline)
    await fixture.playback.toggleKeep()
    #expect(fixture.playback.keepRefusal == .offline)
    #expect(fixture.playback.events.map(\.retainUntil) == [nil, nil])
}

@MainActor @Test func aKeepThatPassesClearsTheRefusalOfTheOneBefore() async throws {
    let fixture = try await nearTheMotion()
    fixture.keeps.refuse(with: .offline)
    await fixture.playback.toggleKeep()
    fixture.keeps.refuse(with: nil)
    await fixture.playback.toggleKeep()
    #expect(fixture.playback.keepRefusal == nil)
}

@MainActor @Test func keepingWithNoEventAtThePlayheadAsksNothing() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.player.positionUs = 2_500_000
    fixture.playback.tick()
    await fixture.playback.toggleKeep()
    #expect(fixture.keeps.asked.isEmpty)
}

@MainActor @Test func keepingOutsideAReadyWindowAsksNothing() async throws {
    let fixture = try Fixture()
    await fixture.playback.toggleKeep()
    #expect(fixture.keeps.asked.isEmpty)
}

@MainActor @Test func aKeepAnsweredAfterItsWindowWentSetsNothing() async throws {
    let fixture = try await nearTheMotion()
    fixture.keeps.hold(true)
    let keeping = Task { await fixture.playback.toggleKeep() }
    for _ in 0..<200 where fixture.keeps.asked.isEmpty {
        try? await Task.sleep(for: .milliseconds(2))
    }
    await fixture.settle(1, with: .success(try await sampleRecording())) { await $0.earlier() }
    fixture.keeps.hold(false)
    await keeping.value
    #expect(fixture.playback.events.map(\.retainUntil) == [nil, nil])
}

@MainActor @Test func aRefusalOfAKeepGoesWithItsWindow() async throws {
    let fixture = try await nearTheMotion()
    fixture.keeps.refuse(with: .offline)
    await fixture.playback.toggleKeep()
    await fixture.settle(1, with: .success(try await sampleRecording())) { await $0.earlier() }
    #expect(fixture.playback.keepRefusal == nil)
}

/// A ready window with its marks at 10.5 s and 30.5 s.
@MainActor private func marked() async throws -> Fixture {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.player.positionUs = 500_000
    fixture.playback.markIn()
    fixture.player.positionUs = 2_500_000
    fixture.playback.markOut()
    return fixture
}

@MainActor @Test func exportingStartsTheExportOfTheMarkedRange() async throws {
    let fixture = try await marked()
    fixture.playback.exportMarked()
    await fixture.playback.export.settled()
    let url = "https://nvr.example:8443/api/cameras/cam1/export.mp4?from=10500000&to=30500000"
    #expect(fixture.downloader.asked.map(\.url) == [url])
}

@MainActor @Test func exportingWithoutARangeStartsNoExport() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.player.positionUs = 500_000
    fixture.playback.markIn()
    fixture.playback.exportMarked()
    await fixture.playback.export.settled()
    #expect(fixture.downloader.asked.isEmpty && fixture.playback.export.phase == .idle)
}

@MainActor @Test func exportingARangeTheApiDoesNotTakeStartsNoExport() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.playback.markInUs = 0
    fixture.playback.markOutUs = 7 * 24 * hour + 1
    fixture.playback.exportMarked()
    await fixture.playback.export.settled()
    #expect(fixture.downloader.asked.isEmpty)
}

@MainActor @Test func playbackThatIsLeftClearsItsExport() async throws {
    let fixture = try await marked()
    fixture.playback.exportMarked()
    await fixture.playback.export.settled()
    guard case .done(let file) = fixture.playback.export.phase else {
        Issue.record("the export showed \(fixture.playback.export.phase)")
        return
    }
    fixture.playback.close()
    #expect(fixture.playback.export.phase == .idle)
    #expect(!FileManager.default.fileExists(atPath: file.path))
}

@MainActor @Test func playbackThatIsLeftStopsAnExportThatRuns() async throws {
    let fixture = try await marked()
    fixture.downloader.script.waits = true
    fixture.playback.exportMarked()
    fixture.playback.close()
    await fixture.playback.export.settled()
    #expect(fixture.downloader.cancelled == 1)
}

@MainActor @Test func aWindowThatOpensLeavesAnExportThatRuns() async throws {
    let fixture = try await marked()
    fixture.downloader.script.waits = true
    fixture.playback.exportMarked()
    await fixture.settle(1, with: .success(try await sampleRecording())) { await $0.earlier() }
    #expect(fixture.playback.export.phase == .running(bytes: 0))
    #expect(fixture.downloader.cancelled == 0)
    fixture.downloader.release()
    await fixture.playback.export.settled()
}

@MainActor @Test func aMarkedRangeCanBeExported() async throws {
    #expect(try await marked().playback.canExport)
}

@MainActor @Test func oneMarkAloneCannotBeExported() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.player.positionUs = 500_000
    fixture.playback.markIn()
    #expect(!fixture.playback.canExport)
}

@MainActor @Test func aRangeTheApiDoesNotTakeCannotBeExported() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.playback.markInUs = 0
    fixture.playback.markOutUs = 7 * 24 * hour + 1
    #expect(!fixture.playback.canExport)
}

@MainActor @Test func aWindowWithNoMarkHasNoneToClear() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    #expect(!fixture.playback.canClearMarks)
}

@MainActor @Test func anInMarkAloneCanBeCleared() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.playback.markInUs = 10_500_000
    #expect(fixture.playback.canClearMarks)
}

@MainActor @Test func anOutMarkAloneCanBeCleared() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.playback.markOutUs = 10_500_000
    #expect(fixture.playback.canClearMarks)
}

@MainActor @Test func clearedMarksLeaveNoneToClear() async throws {
    let fixture = try await marked()
    fixture.playback.clearMarks()
    #expect(!fixture.playback.canClearMarks)
}

/// The words about the marks `markIn` and `markOut` of a ready window.
@MainActor private func caption(markIn: Int64?, markOut: Int64?) async throws -> String? {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.playback.markInUs = markIn
    fixture.playback.markOutUs = markOut
    return fixture.playback.marksCaption
}

@MainActor @Test func noMarkHasNoWords() async throws {
    #expect(try await caption(markIn: nil, markOut: nil) == nil)
}

@MainActor @Test func anInMarkAloneAsksForTheOutMark() async throws {
    #expect(try await caption(markIn: 10_500_000, markOut: nil) == "Set the out mark.")
}

@MainActor @Test func anOutMarkAloneAsksForTheInMark() async throws {
    #expect(try await caption(markIn: nil, markOut: 10_500_000) == "Set the in mark.")
}

@MainActor @Test func marksTheOtherWayRoundSayWhichComesFirst() async throws {
    let words = try await caption(markIn: 30_500_000, markOut: 10_500_000)
    #expect(words == "The out mark must be after the in mark.")
}

@MainActor @Test func aMarkedRangeSaysItsLengthInWholeSeconds() async throws {
    #expect(try await caption(markIn: 10_500_000, markOut: 30_499_999) == "19 s marked")
}

@MainActor @Test func aMarkedRangeOfAMinuteOrMoreSaysItsMinutes() async throws {
    #expect(try await caption(markIn: 0, markOut: 150_000_000) == "2 min 30 s marked")
}

@MainActor @Test func aMarkedRangeOfAMinuteSaysOneMinute() async throws {
    #expect(try await caption(markIn: 0, markOut: 60_000_000) == "1 min 0 s marked")
}

@MainActor @Test func aMarkedRangeUnderAMinuteSaysSecondsAlone() async throws {
    #expect(try await caption(markIn: 0, markOut: 59_999_999) == "59 s marked")
}

@MainActor @Test func aRefusedRangeSaysTheTextOfItsRefusal() async throws {
    let words = try await caption(markIn: 0, markOut: 7 * 24 * hour + 1)
    #expect(words == "time range exceeds seven days")
}

@MainActor @Test func clearingTheMarksLeavesNone() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.player.positionUs = 500_000
    fixture.playback.markIn()
    fixture.playback.markOut()
    fixture.playback.clearMarks()
    #expect(fixture.playback.markInUs == nil && fixture.playback.markOutUs == nil)
}

@MainActor @Test func aWindowThatOpensHasNoMarkOfTheOneBefore() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.player.positionUs = 500_000
    fixture.playback.markIn()
    fixture.playback.markOut()
    await fixture.settle(1, with: .success(try await sampleRecording())) { await $0.earlier() }
    #expect(fixture.playback.markInUs == nil && fixture.playback.markOutUs == nil)
}

@MainActor @Test func playbackThatIsLeftHasNoMark() async throws {
    let fixture = try Fixture()
    try await fixture.opened()
    fixture.player.positionUs = 500_000
    fixture.playback.markIn()
    fixture.playback.close()
    #expect(fixture.playback.markInUs == nil)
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

/// Each event with the words a view shows for it.
private let eventWords: [(EventRecord, String)] = [
    (EventRecord(id: 7, kind: .named("motion"), nvrTime: 5_000_000, retainUntil: nil), "motion"),
    (
        EventRecord(id: 7, kind: .named("motion"), nvrTime: 5_000_000, retainUntil: 90_000_000),
        "motion (kept)"
    ),
    (
        EventRecord(id: 8, kind: .other(other: "NewFile"), nvrTime: 5_000_000, retainUntil: nil),
        "NewFile"
    ),
]

@Test(arguments: eventWords)
func anEventHasItsWords(event: EventRecord, words: String) {
    #expect(event.words == words)
}

@MainActor @Test func aStepEarlierAfterAGapLongerThanAStepCrossesTheGap() async throws {
    // A window of two minutes, so a step is 10 s. The sample recorded from 10 s to 12 s and
    // from 30 s on: a gap of 18 s. The player is at the first instant after the gap, 30 s.
    // A step to 20 s would play from 30 s again, so the step goes on to 10 s, which is
    // within reach of the motion at 11 s.
    let fixture = try await stepping(fromUs: 0, toUs: 120_000_000, at: 2_000_000)
    await fixture.playback.step(.earlier)
    #expect(fixture.player.seeks.map(\.first) == [1_000_000])
}

@MainActor @Test func aStepEarlierWithinReachOfAnEventInAGapCrossesTheGap() async throws {
    // A window of two minutes, so a step is 10 s. The sample recorded from 10 s to 12 s and
    // from 30 s on, and the one event of this window is at 13 s, in the gap. The player is at
    // the first instant after the gap, 30 s. A step to 20 s would play from 30 s again. A
    // step to 10 s is within reach of the event, and a seek to the event plays from 30 s
    // too. So the step goes on to the start of the window, which plays from 10 s.
    let inTheGap = [
        EventRecord(id: 9, kind: .named("motion"), nvrTime: 13_000_000, retainUntil: nil)
    ]
    let fixture = try await stepping(
        fromUs: 0, toUs: 120_000_000, at: 2_000_000, events: inTheGap)
    await fixture.playback.step(.earlier)
    #expect(fixture.player.seeks.map(\.first) == [0])
}

@MainActor @Test func aStepEarlierInsideASpanAfterAGapLandsAtTheStartOfTheSpan() async throws {
    // From 30.5 s a step to 20.5 s plays from 30 s, which is earlier, so the step ends there.
    let fixture = try await stepping(fromUs: 0, toUs: 120_000_000, at: 2_500_000)
    await fixture.playback.step(.earlier)
    #expect(fixture.player.seeks.map(\.first) == [2_000_000])
}

@MainActor @Test func aStepEarlierWithNothingRecordedBeforeStaysWhereItIs() async throws {
    // The player is at the first recorded instant, 10 s, in a window from 0 s. Each earlier
    // place plays from 10 s, and the step ends at the start of the window.
    let fixture = try await stepping(fromUs: 0, toUs: 120_000_000, at: 0)
    await fixture.playback.step(.earlier)
    #expect(fixture.player.seeks.map(\.first) == [0])
}

@MainActor @Test func aStepFromAPlayheadOutsideTheWindowStaysInside() async throws {
    // The window is from 31 s to 151 s, and the player is at 30.5 s, before its start.
    let before = try await stepping(fromUs: 31_000_000, toUs: 151_000_000, at: 2_500_000)
    await before.playback.step(.earlier)
    #expect(before.player.seeks.map(\.first) == [3_000_000])
    // The window is from -120 s to 30 s, and the player is at 30.5 s, past its end.
    let past = try await stepping(fromUs: -120_000_000, toUs: 30_000_000, at: 2_500_000)
    await past.playback.step(.later)
    #expect(past.player.seeks.map(\.first) == [2_000_000])
}

@MainActor @Test func aStepFromAFragmentAtTheStartOfTimeSeeksInsideTheWindow() async throws {
    let fixture = try Fixture()
    await fixture.settle(with: .success(try await recordingWithAFragmentAtTheStartOfTime()))
    #expect(fixture.playback.phase == .ready)
    // A player that opens stands at the start of its playlist, in the first fragment, whose
    // time is as far before the window as a time can be.
    fixture.player.positionUs = 0
    await fixture.playback.step(.later)
    #expect(fixture.player.seeks.count == 1)
}
