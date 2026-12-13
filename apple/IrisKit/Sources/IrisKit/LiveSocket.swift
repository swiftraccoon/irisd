import Foundation
import IrisFFI
import Synchronization

/// One message of a session of a live feed, or how the session ended.
enum LiveReceived: Sendable, Equatable {
    /// A binary message, as the daemon sent it: a type byte and a payload.
    case message(Data)
    /// The end of the session, as `iris-client` names it, with a text for a session that
    /// failed. The text holds no address and no bearer.
    case ended(SessionEnd, String?)
}

/// One session of a live feed. Its first `receive()` connects it.
protocol LiveSocket: Sendable {
    /// The next message, or the end of the session. A session in which nothing arrives for
    /// the limit of silence ends as failed. Once a session has ended, or has been closed,
    /// every call gives its end again.
    func receive() async -> LiveReceived
    /// Closes the session. A `receive()` that waits gives `.ended(.closed, nil)`, or the message
    /// that had arrived; every call after gives `.ended(.closed, nil)`.
    func close()
}

/// What opens a session of a live feed. A feed talks to the daemon through this protocol, so
/// its tests run without a network.
protocol LiveConnecting: Sendable {
    /// A session to `url`, the live URL of a stream, with `bearer` in its handshake.
    func socket(to url: String, bearer: Bearer) -> any LiveSocket
}

/// How a session ended, from what its task reports: the error that `receive()` threw, the
/// close code of the task, and the status of an HTTP answer to the handshake when there is
/// one. `docs/research/15-apple-clients.md` §3.8 records each signal.
///
/// - A message longer than the limit of the task (`EMSGSIZE`), and a close of 1009, end the
///   session as oversized.
/// - A handshake answered with a status in place of an upgrade ends it as refused with that
///   status.
/// - Another close, and a connection that is no longer there (`ENOTCONN`), end it as closed.
/// - Any other error fails it, with the description of the error. The description names no
///   URL.
func ending(of error: any Error, closeCode: Int, status: Int?) -> LiveReceived {
    let error = error as NSError
    let posix = error.domain == NSPOSIXErrorDomain ? error.code : nil
    let tooBig = URLSessionWebSocketTask.CloseCode.messageTooBig.rawValue
    if posix == Int(EMSGSIZE) || closeCode == tooBig {
        return .ended(.oversized, nil)
    }
    let badResponse = error.domain == NSURLErrorDomain && error.code == NSURLErrorBadServerResponse
    if badResponse, let status, let refused = UInt16(exactly: status) {
        return .ended(.refused(status: refused), nil)
    }
    if closeCode != 0 || posix == Int(ENOTCONN) {
        return .ended(.closed, nil)
    }
    return .ended(.failed, error.localizedDescription)
}

/// The text of a session that heard nothing for `silence`: whole seconds give seconds, and
/// anything else whole milliseconds.
func silenceText(_ silence: Duration) -> String {
    let parts = silence.components
    if parts.attoseconds == 0 {
        let seconds = parts.seconds
        return "nothing arrived for \(seconds) second\(seconds == 1 ? "" : "s")"
    }
    let milliseconds = parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000
    return "nothing arrived for \(milliseconds) millisecond\(milliseconds == 1 ? "" : "s")"
}

/// A session that ended before it began.
private struct Ended: LiveSocket {
    let end: LiveReceived

    func receive() async -> LiveReceived { end }
    func close() {}
}

/// A session over one `URLSessionWebSocketTask`, which one reader receives from, one message
/// after another.
///
/// One watchdog times the silence of the session, from its first `receive()` to its end. It
/// sleeps until the wait that is open has lasted the limit, and ends the session as failed
/// when that wait is still open then. A wait is that of one `receive()`, so the time a reader
/// spends on a message counts for nothing. The wait of a task that is cancelled is not timed:
/// what cancels the task of a feed closes its session.
private final class TaskSocket: LiveSocket {
    private struct State {
        var resumed = false
        var closed = false
        var end: LiveReceived?
        /// When the wait that is open began, or nothing while no wait is timed.
        var waitingSince: ContinuousClock.Instant?
        /// The watchdog of the session, from its first `receive()` to its end.
        var watchdog: Task<Void, Never>?
    }

    /// What the watchdog does once it wakes.
    private enum Watch {
        /// It sleeps again, until the instant given.
        case sleep(until: ContinuousClock.Instant)
        /// The wait that is open lasted the limit: the session has ended as silent.
        case silent
        /// The session has ended or was closed, and there is nothing to watch.
        case done
    }

    private let task: URLSessionWebSocketTask
    private let silence: Duration
    private let state = Mutex(State())

    init(_ task: URLSessionWebSocketTask, silence: Duration) {
        self.task = task
        self.silence = silence
    }

    deinit {
        state.withLock { $0.watchdog }?.cancel()
    }

    func receive() async -> LiveReceived {
        let began = ContinuousClock.now
        let (end, resume) = state.withLock { state in
            let resume = !state.resumed
            state.resumed = true
            if state.end == nil {
                state.waitingSince = began
            }
            return (state.end, resume)
        }
        if let end {
            return end
        }
        if resume {
            task.resume()
            watch(from: began)
        }
        let got = await withTaskCancellationHandler {
            await next()
        } onCancel: {
            state.withLock { $0.waitingSince = nil }
        }
        // The watchdog may have ended the session while the message arrived: its end stands.
        let ended = state.withLock { state in
            state.waitingSince = nil
            return state.end
        }
        if let ended {
            return ended
        }
        guard case .ended = got else {
            return got
        }
        return finish(got)
    }

    /// The next message of the task, or how the task ended.
    private func next() async -> LiveReceived {
        do {
            switch try await task.receive() {
            case .data(let data):
                return .message(data)
            case .string:
                return .ended(.failed, "a text message")
            @unknown default:
                return .ended(.failed, "a message of an unknown kind")
            }
        } catch {
            let status = (task.response as? HTTPURLResponse)?.statusCode
            return ending(of: error, closeCode: task.closeCode.rawValue, status: status)
        }
    }

    /// Starts the watchdog of a session whose first wait began at `began`.
    private func watch(from began: ContinuousClock.Instant) {
        let silence = silence
        let watchdog = Task { [weak self] in
            var wake = began + silence
            while true {
                do {
                    try await ContinuousClock().sleep(until: wake)
                } catch {
                    return
                }
                guard let self else {
                    return
                }
                switch self.watched(at: .now) {
                case .sleep(let until):
                    wake = until
                case .silent:
                    // The end is kept, and the task is cancelled here, which ends the
                    // receive that waits: what that receive gives does not replace the end.
                    self.task.cancel(with: .goingAway, reason: nil)
                    return
                case .done:
                    return
                }
            }
        }
        let ended = state.withLock { state in
            state.watchdog = watchdog
            return state.end != nil
        }
        if ended {
            watchdog.cancel()
        }
    }

    /// What the watchdog does at `now`. A wait that has lasted the limit ends the session
    /// as failed, in the one step that finds the wait open. So a message that arrives
    /// beside that step opens no wait for the end to cut. With no wait open, no wait can
    /// last the limit before the limit has passed from `now`.
    private func watched(at now: ContinuousClock.Instant) -> Watch {
        state.withLock { state in
            // A session that was closed ends as closed, whatever it heard.
            if state.end != nil || state.closed {
                return .done
            }
            guard let since = state.waitingSince else {
                return .sleep(until: now + silence)
            }
            let limit = since + silence
            guard limit <= now else {
                return .sleep(until: limit)
            }
            state.end = .ended(.failed, silenceText(silence))
            state.waitingSince = nil
            state.watchdog = nil
            return .silent
        }
    }

    func close() {
        state.withLock { $0.closed = true }
        task.cancel(with: .goingAway, reason: nil)
    }

    /// Keeps the end of the session, which is `.closed` once the view has closed it, stops
    /// the watchdog, and closes the task.
    private func finish(_ end: LiveReceived) -> LiveReceived {
        let (kept, watchdog) = state.withLock { state in
            let kept = state.end ?? (state.closed ? .ended(.closed, nil) : end)
            state.end = kept
            state.waitingSince = nil
            defer { state.watchdog = nil }
            return (kept, state.watchdog)
        }
        watchdog?.cancel()
        task.cancel(with: .goingAway, reason: nil)
        return kept
    }
}

/// The sessions of the viewer over `URLSessionWebSocketTask`. It applies the three parts of
/// the policy of `iris-client` that are of a live session
/// (`docs/research/15-apple-clients.md` §5):
///
/// - A task admits a message of at most `liveMessageBytes()`, and a session ends as
///   oversized on a longer one and on a close of 1009.
/// - The bearer rides in `Authorization` on the handshake, and nowhere else.
/// - A session ends as failed when nothing arrives for `liveSilence()`: the answer to the
///   handshake, the first message, and each wait for the next message. It does not lean on
///   the request timeout of the URL loading system, which ends an unanswered handshake and
///   not a silent session (`docs/research/15-apple-clients.md` §3.21).
///
/// Its session has the configuration of every session of the viewer, so it keeps no cookie,
/// and it follows no redirect, as the session of `Transport` does.
final class LiveSockets: LiveConnecting {
    private let session: URLSession

    /// The longest a session waits for anything to arrive.
    let silence: Duration

    /// Makes the sockets of one viewer, whose session no other code shares.
    init(silence: Duration = .seconds(liveSilence())) {
        self.silence = silence
        session = URLSession(
            configuration: sessionConfiguration(), delegate: NoRedirects(), delegateQueue: nil)
    }

    func socket(to url: String, bearer: Bearer) -> any LiveSocket {
        guard let parsed = URL(string: url) else {
            return Ended(end: .ended(.failed, "the live URL does not parse"))
        }
        var request = URLRequest(url: parsed)
        request.authorize(with: bearer)
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = Int(clamping: liveMessageBytes())
        return TaskSocket(task, silence: silence)
    }
}
