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
