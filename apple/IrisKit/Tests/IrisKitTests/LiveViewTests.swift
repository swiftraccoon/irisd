import Foundation
import IrisFFI
import Synchronization
import Testing

@testable import IrisKit

/// A fragment message, by its type byte.
private let fragment = Data([0x02, 8])

/// A taker that takes every fragment and counts its resets.
private final class Counting: LiveTaking {
    private let resets = Mutex(0)

    /// How often the taker was reset.
    var count: Int { resets.withLock { $0 } }

    func reset() async {
        resets.withLock { $0 += 1 }
    }

    func take(_ message: Data) async throws(LiveRefusal) -> Bool {
        message.first == 0x02
    }
}

/// A view over scripted sessions, with what its tests read.
@MainActor
private struct Fixture {
    let record: Record
    let taker = Counting()
    let view: LiveView

    /// Makes a view of a feed of `kind` whose sessions give `sessions`. A session waits after
    /// its receipts when `held`, and the feed waits for ever between two sessions.
    init(_ sessions: [[LiveReceived]], kind: StreamKind = .sub, held: Bool = false) throws {
        let record = Record()
        self.record = record
        let feed = try LiveFeed(
            origin: ApiOrigin.parse(text: "https://nvr.example:8443"), camera: "cam1", kind: kind,
            bearer: #require(Bearer("sentinel-token")),
            sockets: ScriptedSockets(sessions, record: record, held: held),
            pause: { duration in
                _ = record.pause(duration)
                try? await Task.sleep(for: .seconds(3600))
            })
        view = LiveView(feed: feed, taker: taker)
    }

    /// Waits until `condition` holds, for two seconds at most, and says whether it does.
    func until(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<200 where !condition() {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    /// Starts the view and waits until it shows `phase`.
    func shows(_ phase: LiveView.Phase) async -> Bool {
        view.start()
        return await until { view.phase == phase }
    }
}

/// The end of a session as `end`.
private func ended(_ end: SessionEnd, _ detail: String? = nil) -> [[LiveReceived]] {
    [[.ended(end, detail)]]
}

@MainActor @Test func aViewIsIdleUntilItIsStarted() throws {
    #expect(try Fixture([]).view.phase == .idle)
}

@MainActor @Test func aStartedViewIsConnecting() throws {
    let fixture = try Fixture([[]], held: true)
    fixture.view.start()
    #expect(fixture.view.phase == .connecting)
    fixture.view.stop()
}

@MainActor @Test func aViewWhoseFeedTookAFragmentIsLive() async throws {
    let fixture = try Fixture([[.message(fragment)]], held: true)
    #expect(await fixture.shows(.live))
    fixture.view.stop()
}

@MainActor @Test func aSessionThatEndedOversizedShowsItsPause() async throws {
    let fixture = try Fixture(ended(.oversized))
    #expect(await fixture.shows(.oversized(retryIn: .seconds(2))))
    fixture.view.stop()
}

@MainActor @Test func aSessionTheDaemonRefusedShowsItsStatus() async throws {
    let fixture = try Fixture(ended(.refused(status: 401)))
    #expect(await fixture.shows(.refused(status: 401)))
    fixture.view.stop()
}

@MainActor @Test func aSessionThatFailedShowsItsText() async throws {
    let fixture = try Fixture(ended(.failed, "a text message"))
    #expect(await fixture.shows(.failed("a text message")))
    fixture.view.stop()
}

@MainActor @Test func aSessionThatFailedWithoutATextSaysThatTheFeedFailed() async throws {
    let fixture = try Fixture(ended(.failed))
    #expect(await fixture.shows(.failed("the live feed failed")))
    fixture.view.stop()
}

@MainActor @Test func aLiveViewWhoseSessionClosedIsConnectingAgain() async throws {
    let fixture = try Fixture([[.message(fragment), .ended(.closed, nil)]])
    fixture.view.start()
    #expect(await fixture.until { fixture.record.pauses.count == 1 })
    #expect(fixture.view.phase == .connecting)
    fixture.view.stop()
}

@MainActor @Test func anAudioFeedTheDaemonDoesNotHaveShowsNoFeed() async throws {
    let fixture = try Fixture(ended(.refused(status: 404)), kind: .audio)
    #expect(await fixture.shows(.noFeed))
}

@MainActor @Test func aStoppedViewIsIdle() async throws {
    let fixture = try Fixture([[.message(fragment)]], held: true)
    _ = await fixture.shows(.live)
    fixture.view.stop()
    #expect(fixture.view.phase == .idle)
}

@MainActor @Test func aStoppedViewClosesItsSession() async throws {
    let fixture = try Fixture([[.message(fragment)]], held: true)
    _ = await fixture.shows(.live)
    fixture.view.stop()
    #expect(await fixture.until { fixture.record.closes == 1 })
}

@MainActor @Test func aStoppedViewResetsItsTaker() async throws {
    let fixture = try Fixture([[.message(fragment)]], held: true)
    _ = await fixture.shows(.live)
    fixture.view.stop()
    #expect(await fixture.until { fixture.taker.count == 2 })
}

@MainActor @Test func anEventOfARunThatWasStoppedChangesNothing() async throws {
    let fixture = try Fixture([[.message(fragment)]], held: true)
    _ = await fixture.shows(.live)
    fixture.view.stop()
    fixture.view.note(.live, of: 1)
    #expect(fixture.view.phase == .idle)
}

@MainActor @Test func aViewStartedTwiceOpensOneSession() async throws {
    let fixture = try Fixture([[.message(fragment)]], held: true)
    fixture.view.start()
    _ = await fixture.shows(.live)
    #expect(fixture.record.opened.count == 1)
    fixture.view.stop()
}

@MainActor @Test func aViewStartedAgainOpensAFreshSession() async throws {
    let fixture = try Fixture([[.message(fragment)], [.message(fragment)]], held: true)
    _ = await fixture.shows(.live)
    fixture.view.stop()
    _ = await fixture.shows(.live)
    #expect(fixture.record.opened.count == 2)
    fixture.view.stop()
}

@MainActor @Test func aViewWhoseStreamHadNoFeedCanBeStartedAgain() async throws {
    let fixture = try Fixture(ended(.refused(status: 404)), kind: .audio)
    _ = await fixture.shows(.noFeed)
    fixture.view.start()
    #expect(await fixture.until { fixture.record.opened.count == 2 })
    fixture.view.stop()
}

/// A taker that takes every fragment and keeps the order of its resets and its messages.
private final class Ordered: LiveTaking {
    private struct State {
        var entries: [String] = []
        var resets = 0
        var holds = false
    }

    private let state = Mutex(State())
    private let held: Int
    private let gate = AsyncStream<Void>.makeStream()

    /// Each reset and each message, in the order they landed.
    var entries: [String] { state.withLock { $0.entries } }
    /// Whether a reset waits to be released.
    var holds: Bool { state.withLock { $0.holds } }

    /// Makes a taker whose reset numbered `held`, counted from one, lands once it is
    /// released.
    init(holding held: Int) {
        self.held = held
    }

    /// Lets the reset that waits land.
    func release() {
        gate.continuation.yield()
    }

    func reset() async {
        let waits = state.withLock { state in
            state.resets += 1
            if state.resets == held {
                state.holds = true
            }
            return state.resets == held
        }
        if waits {
            for await _ in gate.stream {
                break
            }
        }
        state.withLock { state in
            state.holds = false
            state.entries.append("reset")
        }
    }

    func take(_ message: Data) async throws(LiveRefusal) -> Bool {
        state.withLock { $0.entries.append("take") }
        return message.first == 0x02
    }
}

/// A stopped view resets its taker in a task, and the run that follows resets it again as
/// its session opens. The run waits for the reset of the stop, so that reset cannot land on
/// what the session of the run gave.
@MainActor @Test func aViewStartedAgainWaitsForTheResetOfItsStop() async throws {
    let record = Record()
    // The first reset is that of the first session, and the second that of the stop.
    let taker = Ordered(holding: 2)
    let feed = try LiveFeed(
        origin: ApiOrigin.parse(text: "https://nvr.example:8443"), camera: "cam1", kind: .sub,
        bearer: #require(Bearer("sentinel-token")),
        sockets: ScriptedSockets(
            [[.message(fragment)], [.message(fragment)]], record: record, held: true),
        pause: { _ in try? await Task.sleep(for: .seconds(3600)) })
    let view = LiveView(feed: feed, taker: taker)
    view.start()
    for _ in 0..<200 where view.phase != .live {
        try? await Task.sleep(for: .milliseconds(10))
    }
    view.stop()
    view.start()
    for _ in 0..<200 where !taker.holds {
        try? await Task.sleep(for: .milliseconds(10))
    }
    // A run that did not wait would open its session and take its fragment in this time.
    try await Task.sleep(for: .milliseconds(100))
    #expect(record.opened.count == 1)
    #expect(taker.entries == ["reset", "take"])
    taker.release()
    for _ in 0..<200 where taker.entries.count < 5 {
        try? await Task.sleep(for: .milliseconds(10))
    }
    #expect(taker.entries == ["reset", "take", "reset", "reset", "take"])
    #expect(record.opened.count == 2)
    view.stop()
}

/// Each phase with the caption a view puts over its picture.
private let captions: [(LiveView.Phase, String?)] = [
    (.idle, nil),
    (.live, nil),
    (.connecting, "Connecting"),
    (.oversized(retryIn: .seconds(4)), "A frame was too large to send. Trying again in 4 s."),
    (.refused(status: 401), "The daemon refused the feed (401). Trying again."),
    (.failed("a text message"), "The feed failed: a text message. Trying again."),
    (.noFeed, "No live feed"),
]

@Test(arguments: captions)
func aPhaseHasItsCaption(phase: LiveView.Phase, caption: String?) {
    #expect(phase.caption == caption)
}

@Test func aPauseOfLessThanASecondIsCaptionedAsOneSecond() {
    let phase = LiveView.Phase.oversized(retryIn: .milliseconds(400))
    #expect(phase.caption == "A frame was too large to send. Trying again in 1 s.")
}
