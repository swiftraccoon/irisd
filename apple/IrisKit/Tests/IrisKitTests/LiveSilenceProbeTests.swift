import Foundation
import IrisFFI
import Synchronization
import Testing

@testable import IrisKit

/// Measures what a `URLSessionWebSocketTask` does with a session that stays open and silent,
/// and with messages and pings that arrive between receives. It prints one `silence-probe`
/// line per case and is off unless `IRIS_PROBE` is `1`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["IRIS_PROBE"] == "1"))
struct LiveSilenceProbeTests {
    /// A receive, the instant it settled, and what it gave.
    private struct Outcome: Sendable {
        let at: ContinuousClock.Instant
        let message: Data?
        let error: NSError?
    }

    /// The winner of a race between a receive and a sleep.
    private enum RaceResult: Sendable {
        case received(Outcome)
        case slept
    }

    /// Makes a session and a WebSocket task to `url` with the timeouts given.
    private func task(
        to url: String, requestTimeout: TimeInterval? = nil,
        sessionTimeout: TimeInterval? = nil
    ) -> (URLSessionWebSocketTask, URLSession) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        if let sessionTimeout {
            configuration.timeoutIntervalForRequest = sessionTimeout
        }
        let session = URLSession(configuration: configuration)
        var request = URLRequest(url: URL(string: url)!)
        if let requestTimeout {
            request.timeoutInterval = requestTimeout
        }
        let task = session.webSocketTask(with: request)
        task.resume()
        return (task, session)
    }

    /// The outcome of `task.receive()` within `limit`, or nothing when the limit comes first.
    private func receive(
        _ task: URLSessionWebSocketTask, within limit: Duration
    ) async -> Outcome? {
        let settled = Mutex(false)
        return await withTaskGroup(of: Outcome?.self) { group in
            group.addTask {
                await withCheckedContinuation { continuation in
                    let job = Task {
                        let outcome: Outcome
                        do {
                            let message = try await task.receive()
                            outcome = Outcome(
                                at: ContinuousClock.now, message: data(of: message), error: nil)
                        } catch {
                            outcome = Outcome(
                                at: ContinuousClock.now, message: nil, error: error as NSError)
                        }
                        let first = settled.withLock { held in
                            defer { held = true }
                            return !held
                        }
                        if first { continuation.resume(returning: outcome) }
                    }
                    let timer = Task {
                        try? await Task.sleep(for: limit)
                        let first = settled.withLock { held in
                            defer { held = true }
                            return !held
                        }
                        if first { continuation.resume(returning: nil) }
                    }
                    _ = (job, timer)
                }
            }
            let result = await group.next()
            group.cancelAll()
            return result ?? nil
        }
    }

    /// Receives messages until the session ends or `limit` passes.
    private func messagesReceived(
        _ task: URLSessionWebSocketTask, within limit: Duration
    ) async -> (messages: Int, last: ContinuousClock.Instant?, outcome: Outcome?) {
        let deadline = ContinuousClock.now + limit
        var messages = 0
        var last: ContinuousClock.Instant?
        var outcome: Outcome?
        while ContinuousClock.now < deadline {
            guard let got = await receive(task, within: deadline - ContinuousClock.now) else {
                break
            }
            if got.message != nil {
                messages += 1
                last = got.at
            } else {
                outcome = got
                break
            }
        }
        return (messages, last, outcome)
    }

    /// The bytes of a message.
    private func data(of message: URLSessionWebSocketTask.Message) -> Data {
        switch message {
        case .data(let data):
            return data
        case .string(let text):
            return Data(text.utf8)
        @unknown default:
            return Data()
        }
    }

    /// `duration` in seconds with two decimals.
    private func seconds(_ duration: Duration) -> String {
        let parts = duration.components
        let value =
            Double(parts.seconds)
            + Double(parts.attoseconds) / 1_000_000_000_000_000_000
        return String(format: "%.2f", value)
    }

    /// The HTTP status of the handshake answer, or `none`.
    private func status(of task: URLSessionWebSocketTask) -> String {
        guard let response = task.response as? HTTPURLResponse else { return "none" }
        return "\(response.statusCode)"
    }

    /// The HTTP status of the handshake answer, when there is one.
    private func statusCode(of task: URLSessionWebSocketTask) -> Int? {
        (task.response as? HTTPURLResponse)?.statusCode
    }

    /// The case of `end` and whether it carries a text.
    private func endingText(_ end: LiveReceived) -> (kind: String, text: Bool) {
        switch end {
        case .message:
            return ("message", false)
        case .ended(let kind, let text):
            switch kind {
            case .closed:
                return ("closed", text != nil)
            case .oversized:
                return ("oversized", text != nil)
            case .failed:
                return ("failed", text != nil)
            case .refused(let status):
                return ("refused(\(status))", text != nil)
            }
        }
    }

    /// One `silence-probe` line.
    private func probeLine(
        name: String, seconds: String, outcome: Outcome?, task: URLSessionWebSocketTask,
        extra: String = ""
    ) -> String {
        let error = outcome?.error
        let domain = error?.domain ?? "none"
        let code = error.map { "\($0.code)" } ?? "none"
        let end = error.map {
            ending(of: $0, closeCode: task.closeCode.rawValue, status: statusCode(of: task))
        }
        let (kind, text) = end.map(endingText) ?? ("none", false)
        return "silence-probe: case=\(name) seconds=\(seconds) domain=\(domain) "
            + "code=\(code) closeCode=\(task.closeCode.rawValue) "
            + "status=\(status(of: task)) ending=\(kind) text=\(text ? "yes" : "no")\(extra)"
    }

    /// Steps that send `count` one-byte messages, each followed by a wait of `apart`.
    private func messages(_ count: Int, apart: Duration) -> [LiveStep] {
        var steps: [LiveStep] = []
        for _ in 0..<count {
            steps.append(.binary(1))
            steps.append(.wait(apart))
        }
        return steps
    }

    /// A silent session with the default request timeout.
    @Test func silentWithTheDefaultTimeout() async throws {
        let fixture = try await LiveFixture([])
        defer { fixture.stop() }
        let (task, session) = task(to: fixture.url)
        defer {
            task.cancel(with: .goingAway, reason: nil)
            session.invalidateAndCancel()
        }
        let begun = ContinuousClock.now
        let outcome = await receive(task, within: .seconds(130))
        let time = outcome.map { seconds($0.at - begun) } ?? "none"
        print(
            probeLine(
                name: "silentWithTheDefaultTimeout", seconds: time, outcome: outcome, task: task))
        #expect(status(of: task) == "101")
    }

    /// A silent session with a request timeout of three seconds.
    @Test func silentWithARequestTimeoutOfThreeSeconds() async throws {
        let fixture = try await LiveFixture([])
        defer { fixture.stop() }
        let (task, session) = task(to: fixture.url, requestTimeout: 3)
        defer {
            task.cancel(with: .goingAway, reason: nil)
            session.invalidateAndCancel()
        }
        let begun = ContinuousClock.now
        let outcome = await receive(task, within: .seconds(20))
        let time = outcome.map { seconds($0.at - begun) } ?? "none"
        print(
            probeLine(
                name: "silentWithARequestTimeoutOfThreeSeconds", seconds: time, outcome: outcome,
                task: task))
        #expect(status(of: task) == "101")
    }

    /// A silent session with a session timeout of three seconds.
    @Test func silentWithASessionTimeoutOfThreeSeconds() async throws {
        let fixture = try await LiveFixture([])
        defer { fixture.stop() }
        let (task, session) = task(to: fixture.url, sessionTimeout: 3)
        defer {
            task.cancel(with: .goingAway, reason: nil)
            session.invalidateAndCancel()
        }
        let begun = ContinuousClock.now
        let outcome = await receive(task, within: .seconds(20))
        let time = outcome.map { seconds($0.at - begun) } ?? "none"
        print(
            probeLine(
                name: "silentWithASessionTimeoutOfThreeSeconds", seconds: time, outcome: outcome,
                task: task))
        #expect(status(of: task) == "101")
    }

    /// Messages one second apart with a request timeout of three seconds.
    @Test func messagesEachSecondWithARequestTimeoutOfThreeSeconds() async throws {
        let fixture = try await LiveFixture(messages(8, apart: .seconds(1)))
        defer { fixture.stop() }
        let (task, session) = task(to: fixture.url, requestTimeout: 3)
        defer {
            task.cancel(with: .goingAway, reason: nil)
            session.invalidateAndCancel()
        }
        let begun = ContinuousClock.now
        let got = await messagesReceived(task, within: .seconds(30))
        let time = got.outcome.map { seconds($0.at - begun) } ?? "none"
        let afterLast =
            got.outcome.flatMap { outcome in
                got.last.map { seconds(outcome.at - $0) }
            } ?? "none"
        print(
            probeLine(
                name: "messagesEachSecondWithARequestTimeoutOfThreeSeconds", seconds: time,
                outcome: got.outcome, task: task,
                extra: " messages=\(got.messages) seconds_after_last=\(afterLast)"))
        #expect(status(of: task) == "101")
        #expect(got.messages >= 1)
    }

    /// Messages two seconds apart with a request timeout of three seconds.
    @Test func messagesTwoSecondsApartWithARequestTimeoutOfThreeSeconds() async throws {
        let fixture = try await LiveFixture(messages(5, apart: .seconds(2)))
        defer { fixture.stop() }
        let (task, session) = task(to: fixture.url, requestTimeout: 3)
        defer {
            task.cancel(with: .goingAway, reason: nil)
            session.invalidateAndCancel()
        }
        let begun = ContinuousClock.now
        let got = await messagesReceived(task, within: .seconds(20))
        let time = got.outcome.map { seconds($0.at - begun) } ?? "none"
        print(
            probeLine(
                name: "messagesTwoSecondsApartWithARequestTimeoutOfThreeSeconds", seconds: time,
                outcome: got.outcome, task: task, extra: " messages=\(got.messages)"))
        #expect(status(of: task) == "101")
        #expect(got.messages >= 1)
    }

    /// Messages four seconds apart with a request timeout of three seconds.
    @Test func messagesFourSecondsApartWithARequestTimeoutOfThreeSeconds() async throws {
        let fixture = try await LiveFixture(messages(3, apart: .seconds(4)))
        defer { fixture.stop() }
        let (task, session) = task(to: fixture.url, requestTimeout: 3)
        defer {
            task.cancel(with: .goingAway, reason: nil)
            session.invalidateAndCancel()
        }
        let begun = ContinuousClock.now
        let got = await messagesReceived(task, within: .seconds(15))
        let time = got.outcome.map { seconds($0.at - begun) } ?? "none"
        print(
            probeLine(
                name: "messagesFourSecondsApartWithARequestTimeoutOfThreeSeconds", seconds: time,
                outcome: got.outcome, task: task, extra: " messages=\(got.messages)"))
        #expect(status(of: task) == "101")
        #expect(got.messages >= 1)
    }

    /// An unanswered handshake with a request timeout of three seconds.
    @Test func anUnansweredHandshakeWithARequestTimeoutOfThreeSeconds() async throws {
        let server = try await FixtureServer(.silence)
        defer { server.stop() }
        let url = "ws://127.0.0.1:\(server.port)/api/streams/cam1/sub/live"
        let (task, session) = task(to: url, requestTimeout: 3)
        defer {
            task.cancel(with: .goingAway, reason: nil)
            session.invalidateAndCancel()
        }
        let begun = ContinuousClock.now
        let outcome = await receive(task, within: .seconds(20))
        let time = outcome.map { seconds($0.at - begun) } ?? "none"
        print(
            probeLine(
                name: "anUnansweredHandshakeWithARequestTimeoutOfThreeSeconds", seconds: time,
                outcome: outcome, task: task))
        #expect(status(of: task) == "none")
    }

    /// Pings one second apart with a request timeout of three seconds.
    @Test func pingsEachSecondWithARequestTimeoutOfThreeSeconds() async throws {
        let fixture = try await LiveFixture([])
        defer { fixture.stop() }
        let (task, session) = task(to: fixture.url, requestTimeout: 3)
        defer {
            task.cancel(with: .goingAway, reason: nil)
            session.invalidateAndCancel()
        }
        let pongs = Mutex(0)
        let pinging = Task {
            for _ in 0..<20 {
                task.sendPing { error in
                    if error == nil { pongs.withLock { $0 += 1 } }
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
        let begun = ContinuousClock.now
        let outcome = await receive(task, within: .seconds(20))
        pinging.cancel()
        try? await Task.sleep(for: .milliseconds(500))
        let pongCount = pongs.withLock { $0 }
        let time = outcome.map { seconds($0.at - begun) } ?? "none"
        print(
            probeLine(
                name: "pingsEachSecondWithARequestTimeoutOfThreeSeconds", seconds: time,
                outcome: outcome, task: task, extra: " pongs=\(pongCount)"))
        #expect(status(of: task) == "101")
        #expect(pongCount >= 1)
    }

    /// A silent session with the defaults, cancelled after a race of three seconds.
    @Test func silentWithARaceOfThreeSeconds() async throws {
        let fixture = try await LiveFixture([])
        defer { fixture.stop() }
        let (task, session) = task(to: fixture.url)
        defer {
            task.cancel(with: .goingAway, reason: nil)
            session.invalidateAndCancel()
        }
        let begun = ContinuousClock.now
        let race: (outcome: Outcome?, cancelledAt: ContinuousClock.Instant?) =
            await withTaskGroup(of: RaceResult.self) { group in
                group.addTask {
                    do {
                        let message = try await task.receive()
                        return .received(
                            Outcome(at: ContinuousClock.now, message: data(of: message), error: nil)
                        )
                    } catch {
                        return .received(
                            Outcome(at: ContinuousClock.now, message: nil, error: error as NSError))
                    }
                }
                group.addTask {
                    try? await Task.sleep(for: .seconds(3))
                    return .slept
                }
                let first = await group.next()!
                switch first {
                case .received(let outcome):
                    group.cancelAll()
                    return (outcome: outcome, cancelledAt: Optional<ContinuousClock.Instant>.none)
                case .slept:
                    let cancelledAt = ContinuousClock.now
                    task.cancel(with: .goingAway, reason: nil)
                    let second = await group.next()
                    group.cancelAll()
                    let outcome: Outcome?
                    if case .received(let got) = second {
                        outcome = got
                    } else {
                        outcome = nil
                    }
                    return (outcome: outcome, cancelledAt: cancelledAt)
                }
            }
        let time = race.outcome.map { seconds($0.at - begun) } ?? "none"
        let afterCancel =
            race.cancelledAt.flatMap { cancelledAt in
                race.outcome.map { seconds($0.at - cancelledAt) }
            } ?? "none"
        print(
            probeLine(
                name: "silentWithARaceOfThreeSeconds", seconds: time, outcome: race.outcome,
                task: task,
                extra: " seconds_after_cancel=\(afterCancel)"))
        #expect(status(of: task) == "101")
    }
}
