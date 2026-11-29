import Foundation
import IrisFFI
import Synchronization
import Testing

@testable import IrisKit

/// An init message, by its type byte.
private let initMessage = Data([0x01, 7])

/// A fragment message, by its type byte.
private let fragment = Data([0x02, 8])

/// The end of a session that the daemon closed.
private let closed = LiveReceived.ended(.closed, nil)

/// The end of a session with a frame past the limit.
private let oversized = LiveReceived.ended(.oversized, nil)

/// What a test reads of a run of a feed.
final class Record: Sendable {
    struct Opened: Equatable, Sendable {
        let url: String
        let token: String
    }

    private struct State {
        var opened: [Opened] = []
        var closes = 0
        var log: [String] = []
        var taken: [Data] = []
        var events: [LiveEvent] = []
        var pauses: [Duration] = []
    }

    private let state = Mutex(State())
    private let done = AsyncStream<Void>.makeStream()

    var opened: [Opened] { state.withLock { $0.opened } }
    var closes: Int { state.withLock { $0.closes } }
    var log: [String] { state.withLock { $0.log } }
    var taken: [Data] { state.withLock { $0.taken } }
    var events: [LiveEvent] { state.withLock { $0.events } }
    var pauses: [Duration] { state.withLock { $0.pauses } }

    func open(_ url: String, _ token: String) -> Int {
        state.withLock {
            $0.opened.append(Opened(url: url, token: token))
            return $0.opened.count - 1
        }
    }

    func close() { state.withLock { $0.closes += 1 } }
    func note(_ entry: String) { state.withLock { $0.log.append(entry) } }
    func take(_ message: Data) { state.withLock { $0.taken.append(message) } }
    func event(_ event: LiveEvent) { state.withLock { $0.events.append(event) } }

    /// Notes a pause, and says how many there have been.
    func pause(_ duration: Duration) -> Int {
        state.withLock {
            $0.pauses.append(duration)
            return $0.pauses.count
        }
    }

    /// Says that the test has what it waits for.
    func finish() { done.continuation.yield() }

    /// Waits until `finish()` is called.
    func finished() async {
        for await _ in done.stream {
            return
        }
    }
}

/// A session that gives a list of receipts and then the end of a closed session. With
/// `held`, it waits after its list until it is closed.
final class ScriptedSocket: LiveSocket {
    private let receipts: Mutex<[LiveReceived]>
    private let record: Record
    private let held: Bool
    private let release = AsyncStream<Void>.makeStream()

    init(_ receipts: [LiveReceived], record: Record, held: Bool) {
        self.receipts = Mutex(receipts)
        self.record = record
        self.held = held
    }

    func receive() async -> LiveReceived {
        let next = receipts.withLock { $0.isEmpty ? nil : $0.removeFirst() }
        if let next {
            return next
        }
        if held {
            record.finish()
            for await _ in release.stream {
                break
            }
        }
        return .ended(.closed, nil)
    }

    func close() {
        record.close()
        release.continuation.yield()
    }
}

/// Sockets that play one list of receipts for each session, in order.
final class ScriptedSockets: LiveConnecting {
    private let sessions: [[LiveReceived]]
    private let record: Record
    private let held: Bool

    init(_ sessions: [[LiveReceived]], record: Record, held: Bool) {
        self.sessions = sessions
        self.record = record
        self.held = held
    }

    func socket(to url: String, bearer: Bearer) -> any LiveSocket {
        let index = record.open(url, bearer.token)
        let receipts = index < sessions.count ? sessions[index] : []
        return ScriptedSocket(receipts, record: record, held: held)
    }
}

/// What a taker of these tests does with a fragment.
private enum Taking: Sendable {
    case takes, drops, refuses
}

/// A taker that records what it is given.
private struct Taker: LiveTaking {
    let record: Record
    let taking: Taking

    func reset() async {
        record.note("reset")
    }

    func take(_ message: Data) async throws(LiveRefusal) -> Bool {
        record.note("take")
        record.take(message)
        guard message.first == 0x02 else {
            return false
        }
        switch taking {
        case .takes:
            return true
        case .drops:
            return false
        case .refuses:
            throw LiveRefusal.Ended(message: "live decoder has no configuration")
        }
    }
}

/// Runs a feed of `kind` over `sessions` until it has paused `pauses` times, or stopped, and
/// gives what it did. With `held`, a session waits after its receipts, and the run ends when
/// the first one waits.
private func run(
    _ sessions: [[LiveReceived]], kind: StreamKind = .sub, taking: Taking = .takes,
    pauses: Int = 1, held: Bool = false
) async throws -> Record {
    let record = Record()
    let feed = try LiveFeed(
        origin: ApiOrigin.parse(text: "https://nvr.example:8443"), camera: "cam1", kind: kind,
        bearer: #require(Bearer("sentinel-token")),
        sockets: ScriptedSockets(sessions, record: record, held: held),
        pause: { duration in
            if record.pause(duration) == pauses {
                record.finish()
                try? await Task.sleep(for: .seconds(3600))
            }
        })
    let running = Task {
        await feed.run(into: Taker(record: record, taking: taking)) { event in
            record.event(event)
            if event == .stopped {
                record.finish()
            }
        }
    }
    await record.finished()
    running.cancel()
    await running.value
    return record
}

/// The event of a session that ended as `end` with a retry after `seconds`.
private func ended(_ end: SessionEnd, after seconds: Int, detail: String? = nil) -> LiveEvent {
    .ended(end, retryIn: .seconds(seconds), detail: detail)
}

@Test func aClosedSessionConnectsAgainAfterTwoSeconds() async throws {
    let record = try await run([[closed]])
    #expect(record.pauses == [.seconds(2)])
}

@Test func aClosedSessionIsReportedWithItsPause() async throws {
    let record = try await run([[closed]])
    #expect(record.events == [ended(.closed, after: 2)])
}

@Test func anOversizedSessionIsReportedWithItsPause() async throws {
    let record = try await run([[oversized]])
    #expect(record.events == [ended(.oversized, after: 2)])
}

@Test func thePausesAfterOversizedSessionsDouble() async throws {
    let record = try await run([[oversized], [oversized], [oversized]], pauses: 3)
    #expect(record.pauses == [.seconds(2), .seconds(4), .seconds(8)])
}

@Test func aSessionWhoseTakerTookAFragmentStartsTheBackOffAfresh() async throws {
    let sessions = [[oversized], [oversized], [.message(fragment), oversized]]
    let record = try await run(sessions, pauses: 3)
    #expect(record.pauses == [.seconds(2), .seconds(4), .seconds(2)])
}

@Test func aFragmentTheTakerDropsDoesNotEndTheBackOff() async throws {
    let sessions = [[oversized], [oversized], [.message(fragment), oversized]]
    let record = try await run(sessions, taking: .drops, pauses: 3)
    #expect(record.pauses == [.seconds(2), .seconds(4), .seconds(8)])
}

@Test func anAudioFeedAnswered404Stops() async throws {
    let record = try await run([[.ended(.refused(status: 404), nil)]], kind: .audio)
    #expect(record.events == [.stopped])
}

@Test func anAudioFeedAnswered404ConnectsNoMore() async throws {
    let record = try await run([[.ended(.refused(status: 404), nil)]], kind: .audio)
    #expect(record.opened.count == 1 && record.pauses.isEmpty)
}

@Test func aVideoFeedAnswered404KeepsTrying() async throws {
    let record = try await run([[.ended(.refused(status: 404), nil)]])
    #expect(record.events == [ended(.refused(status: 404), after: 2)])
}

@Test func eachSessionResetsTheTakerBeforeItsFirstMessage() async throws {
    let record = try await run([[.message(initMessage)], [.message(initMessage)]], pauses: 2)
    #expect(record.log == ["reset", "take", "reset", "take"])
}

@Test func theMessagesOfASessionReachTheTakerInOrder() async throws {
    let record = try await run([[.message(initMessage), .message(fragment)]])
    #expect(record.taken == [initMessage, fragment])
}

@Test func theFirstFragmentTakenInASessionIsAnnouncedOnce() async throws {
    let record = try await run([[.message(fragment), .message(fragment)]])
    #expect(record.events == [.live, ended(.closed, after: 2)])
}

@Test func aSessionWithoutAFragmentAnnouncesNothing() async throws {
    let record = try await run([[.message(initMessage)]])
    #expect(record.events == [ended(.closed, after: 2)])
}

@Test func aFragmentTheTakerDropsIsNotAnnounced() async throws {
    let record = try await run([[.message(fragment)]], taking: .drops)
    #expect(record.events == [ended(.closed, after: 2)])
}

@Test func aRefusalOfTheTakerFailsTheSessionWithItsText() async throws {
    let record = try await run([[.message(fragment)]], taking: .refuses)
    let failed = ended(.failed, after: 2, detail: "live decoder has no configuration")
    #expect(record.events == [failed])
}

@Test func aSessionTheTakerRefusedIsClosed() async throws {
    let record = try await run([[.message(fragment)]], taking: .refuses)
    #expect(record.closes == 1)
}

@Test func aSessionTheTakerRefusedGivesItNoFurtherMessage() async throws {
    let record = try await run([[.message(fragment), .message(fragment)]], taking: .refuses)
    #expect(record.taken == [fragment])
}

@Test func theTextOfAFailedSessionReachesItsReport() async throws {
    let record = try await run([[.ended(.failed, "a text message")]])
    #expect(record.events == [ended(.failed, after: 2, detail: "a text message")])
}

@Test func everySessionAsksForTheLiveUrlOfItsStream() async throws {
    let record = try await run([[closed], [closed]], pauses: 2)
    let url = "wss://nvr.example:8443/api/streams/cam1/sub/live"
    #expect(record.opened.map(\.url) == [url, url])
}

@Test func everySessionCarriesTheBearer() async throws {
    let record = try await run([[closed], [closed]], pauses: 2)
    #expect(record.opened.map(\.token) == ["sentinel-token", "sentinel-token"])
}

@Test func aFeedCancelledDuringASessionClosesItsSocket() async throws {
    let record = try await run([[.message(initMessage)]], held: true)
    #expect(record.closes == 1)
}

@Test func aFeedCancelledDuringASessionReportsNothing() async throws {
    let record = try await run([[.message(initMessage)]], held: true)
    #expect(record.events.isEmpty && record.pauses.isEmpty)
}

@Test func aFeedCancelledDuringAPauseOpensNoFurtherSession() async throws {
    let record = try await run([[closed], [closed]])
    #expect(record.opened.count == 1)
}

@Test func aFeedOfATextThatIsNoCameraIdIsRefused() throws {
    let refusal = ClientError.Answer(
        message: "camera id \"cam1/../x\" must be 1-32 characters from [a-z0-9_-]")
    #expect(throws: refusal) {
        try LiveFeed(
            origin: ApiOrigin.parse(text: "https://nvr.example"), camera: "cam1/../x", kind: .sub,
            bearer: #require(Bearer("sentinel-token")),
            sockets: ScriptedSockets([], record: Record(), held: false), pause: { _ in })
    }
}

@Test func theReportOfASecondOversizedSessionCarriesTheDoubledPause() async throws {
    let record = try await run([[oversized], [oversized]], pauses: 2)
    #expect(record.events == [ended(.oversized, after: 2), ended(.oversized, after: 4)])
}

@Test func aFeedOfTheMainStreamAsksForTheUrlOfTheMainStream() async throws {
    let record = try await run([[closed]], kind: .main)
    #expect(record.opened.map(\.url) == ["wss://nvr.example:8443/api/streams/cam1/main/live"])
}
