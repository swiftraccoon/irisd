import Foundation
import IrisFFI

/// Where a feed puts the messages of its sessions: the input of a view. It is the Swift twin
/// of the `LiveSink` of `iris-client`.
protocol LiveTaking: Sendable {
    /// A session opened: what the session before queued is dropped.
    func reset() async
    /// Takes one message, in the order received. It says whether the message was a fragment
    /// that it took. The feed reads no further until this returns.
    ///
    /// - Throws: a `LiveRefusal` when the session must end.
    func take(_ message: Data) async throws(LiveRefusal) -> Bool
}

/// What a feed tells its view.
enum LiveEvent: Sendable, Equatable {
    /// The first fragment of a session was taken.
    case live
    /// The session ended as shown, with the text of a failure. The feed connects again after
    /// `retryIn`.
    case ended(SessionEnd, retryIn: Duration, detail: String?)
    /// The stream has no live feed: an audio feed that the daemon answers with 404. The feed
    /// has ended.
    case stopped
}

/// The live feed of one stream of one camera: sessions to the daemon, one after another,
/// until its task is cancelled. It is `Feed::run` of `iris-transport` in Swift. After each
/// session it tells the `Reconnect` of `iris-client` how the session ended and does what the
/// policy answers. So it connects again 2 s after a session, backs off while frames exceed
/// the limit of a message, and stops on an audio feed that the daemon does not have.
///
/// The Linux viewer logs how a session ended. Here the event carries it, so a view can say
/// that the daemon refused the feed.
struct LiveFeed: Sendable {
    private let url: String
    private let kind: StreamKind
    private let bearer: Bearer
    private let sockets: any LiveConnecting
    private let pause: @Sendable (Duration) async -> Void

    /// The pause of a feed that runs in the app: a sleep that a cancelled task cuts short.
    static let sleep: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }

    /// Makes the feed of the stream `kind` of `camera` at `origin`. `sockets` opens its
    /// sessions with `bearer`, and `pause` waits between two of them.
    ///
    /// - Throws: `ClientError.Answer` when `camera` is no camera id.
    init(
        origin: ApiOrigin, camera: String, kind: StreamKind, bearer: Bearer,
        sockets: any LiveConnecting, pause: @escaping @Sendable (Duration) async -> Void
    ) throws {
        url = try origin.liveUrl(camera: camera, kind: kind)
        self.kind = kind
        self.bearer = bearer
        self.sockets = sockets
        self.pause = pause
    }

    /// Runs sessions until the task is cancelled or the stream has no feed. Each message goes
    /// to `taker`, and `events` learns of the first fragment taken in a session and of how
    /// each session ended. Cancelling the task closes the session that is open, and the feed
    /// then reports nothing more.
    func run(
        into taker: any LiveTaking, events: @escaping @Sendable (LiveEvent) async -> Void
    ) async {
        let reconnect = Reconnect(kind: kind)
        while !Task.isCancelled {
            let socket = sockets.socket(to: url, bearer: bearer)
            let session = await session(on: socket, into: taker, events: events)
            if Task.isCancelled {
                return
            }
            // A session that delivered video ends the back-off before its ending is weighed.
            if session.delivered {
                reconnect.delivered()
            }
            switch reconnect.after(end: session.end) {
            case .stop:
                await events(.stopped)
                return
            case .retry(let seconds):
                let retryIn = Duration.seconds(seconds)
                await events(.ended(session.end, retryIn: retryIn, detail: session.detail))
                await pause(retryIn)
            }
        }
    }

    /// How one session went.
    private struct Session {
        let end: SessionEnd
        let detail: String?
        let delivered: Bool
    }

    /// Runs one session on `socket`: resets `taker`, hands it each message, and closes the
    /// session when `taker` refuses one or the task is cancelled.
    private func session(
        on socket: any LiveSocket, into taker: any LiveTaking,
        events: @Sendable (LiveEvent) async -> Void
    ) async -> Session {
        await taker.reset()
        var delivered = false
        while true {
            let received = await withTaskCancellationHandler {
                await socket.receive()
            } onCancel: {
                socket.close()
            }
            switch received {
            case .ended(let end, let detail):
                return Session(end: end, detail: detail, delivered: delivered)
            case .message(let message):
                do throws(LiveRefusal) {
                    if try await taker.take(message), !delivered {
                        delivered = true
                        await events(.live)
                    }
                } catch {
                    socket.close()
                    return Session(end: .failed, detail: error.message, delivered: delivered)
                }
            }
        }
    }
}

extension LiveRefusal {
    /// The text of the refusal.
    fileprivate var message: String {
        switch self {
        case .Dropped(let message), .Ended(let message):
            message
        }
    }
}
