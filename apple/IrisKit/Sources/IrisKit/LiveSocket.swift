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
    /// The next message, or the end of the session. Once a session has ended, every call
    /// gives its end again.
    func receive() async -> LiveReceived
    /// Closes the session. A `receive()` that waits gives `.ended(.closed, nil)`.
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

/// A session that ended before it began.
private struct Ended: LiveSocket {
    let end: LiveReceived

    func receive() async -> LiveReceived { end }
    func close() {}
}

/// A session over one `URLSessionWebSocketTask`.
private final class TaskSocket: LiveSocket {
    private struct State {
        var resumed = false
        var closed = false
        var end: LiveReceived?
    }

    private let task: URLSessionWebSocketTask
    private let state = Mutex(State())

    init(_ task: URLSessionWebSocketTask) {
        self.task = task
    }

    func receive() async -> LiveReceived {
        let (end, resume) = state.withLock { state in
            let resume = !state.resumed
            state.resumed = true
            return (state.end, resume)
        }
        if let end {
            return end
        }
        if resume {
            task.resume()
        }
        do {
            switch try await task.receive() {
            case .data(let data):
                return .message(data)
            case .string:
                return finish(.ended(.failed, "a text message"))
            @unknown default:
                return finish(.ended(.failed, "a message of an unknown kind"))
            }
        } catch {
            let status = (task.response as? HTTPURLResponse)?.statusCode
            return finish(ending(of: error, closeCode: task.closeCode.rawValue, status: status))
        }
    }

    func close() {
        state.withLock { $0.closed = true }
        task.cancel(with: .goingAway, reason: nil)
    }

    /// Keeps the end of the session, which is `.closed` once the view has closed it, and
    /// closes the task.
    private func finish(_ end: LiveReceived) -> LiveReceived {
        let kept = state.withLock { state in
            let kept = state.end ?? (state.closed ? .ended(.closed, nil) : end)
            state.end = kept
            return kept
        }
        task.cancel(with: .goingAway, reason: nil)
        return kept
    }
}

/// The sessions of the viewer over `URLSessionWebSocketTask`. It applies the two parts of
/// the policy of `iris-client` that are of a live session
/// (`docs/research/15-apple-clients.md` §5):
///
/// - A task admits a message of at most `liveMessageBytes()`, and a session ends as
///   oversized on a longer one and on a close of 1009.
/// - The bearer rides in `Authorization` on the handshake, and nowhere else.
///
/// Its session follows no redirect and keeps no cookie, as the session of `Transport` does.
final class LiveSockets: LiveConnecting {
    private let session: URLSession

    /// Makes the sockets of one viewer, whose session no other code shares.
    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.waitsForConnectivity = false
        session = URLSession(
            configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }

    func socket(to url: String, bearer: Bearer) -> any LiveSocket {
        guard let parsed = URL(string: url) else {
            return Ended(end: .ended(.failed, "the live URL does not parse"))
        }
        var request = URLRequest(url: parsed)
        request.setValue("Bearer \(bearer.token)", forHTTPHeaderField: "Authorization")
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = Int(clamping: liveMessageBytes())
        return TaskSocket(task)
    }
}
