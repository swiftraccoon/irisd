import Foundation
import IrisFFI
import Observation

/// The model of one live view: one stream of one camera on screen. It runs the feed of the
/// stream while the view is started, and says what the view shows.
///
/// A view is started when it comes on screen and stopped when it leaves, so that only what is
/// seen holds a session and a decoder (`docs/research/15-apple-clients.md` §4).
@MainActor @Observable
public final class LiveView {
    /// What the view shows.
    public enum Phase: Equatable, Sendable {
        /// The view is not started: no session is open.
        case idle
        /// A session is being opened, or one closed and the feed connects again.
        case connecting
        /// The picture is live: a frame of this session was taken.
        case live
        /// A frame of the stream exceeded the limit of a message. The feed connects again
        /// after the pause, which doubles while this lasts.
        case oversized(retryIn: Duration)
        /// The daemon answered the feed with a status in place of an upgrade, and the feed
        /// keeps trying. A bearer that the daemon does not take shows as 401.
        case refused(status: UInt16)
        /// The session failed, for the reason given, and the feed connects again.
        case failed(String)
        /// The stream has no live feed: the sound of a camera that records none.
        case noFeed
    }

    /// What the view shows.
    public private(set) var phase: Phase = .idle

    /// What the owner of the view does when the daemon answers that the stream has no feed.
    @ObservationIgnored var onNoFeed: (@MainActor () -> Void)?

    private let feed: LiveFeed
    private let taker: any LiveTaking
    private var running: Task<Void, Never>?

    /// The reset that the last stop started, which waits for the resets of the stops before
    /// it. The run that follows waits for it, so that no reset of a stop lands on what a
    /// session of that run gave.
    private var resetting: Task<Void, Never>?

    /// The number of the run of the feed. An event of a run that was stopped changes nothing.
    private var run = 0

    /// Makes the view of `feed`, whose messages go to `taker`.
    init(feed: LiveFeed, taker: any LiveTaking) {
        self.feed = feed
        self.taker = taker
    }

    /// Starts the feed, once the reset of the stop before it has landed. A view that is
    /// started stays as it is.
    public func start() {
        guard running == nil else {
            return
        }
        run += 1
        let mine = run
        phase = .connecting
        running = Task { [feed, taker, resetting, weak self] in
            await resetting?.value
            await feed.run(into: taker) { [weak self] event in
                await self?.note(event, of: mine)
            }
        }
    }

    /// Stops the feed, which closes its session, and resets what took its messages. The
    /// reset runs in a task that the view holds: a start that follows waits for it.
    public func stop() {
        guard let running else {
            return
        }
        running.cancel()
        self.running = nil
        run += 1
        phase = .idle
        resetting = Task { [taker, resetting] in
            await resetting?.value
            await taker.reset()
        }
    }

    /// Takes an event of the run `run` of the feed, and shows what it means.
    func note(_ event: LiveEvent, of run: Int) {
        guard run == self.run else {
            return
        }
        switch event {
        case .live:
            phase = .live
        case .ended(.oversized, let retryIn, _):
            phase = .oversized(retryIn: retryIn)
        case .ended(.refused(let status), _, _):
            phase = .refused(status: status)
        case .ended(.failed, _, let detail):
            phase = .failed(detail ?? "the live feed failed")
        case .ended(.closed, _, _):
            phase = .connecting
        case .stopped:
            // The feed has ended, so a later start runs it again.
            running = nil
            phase = .noFeed
            onNoFeed?()
        }
    }
}

extension LiveView.Phase {
    /// The words a view puts over its picture, or nothing while the picture speaks for
    /// itself: a view that is live, and one that is not started.
    public var caption: String? {
        switch self {
        case .idle, .live:
            nil
        case .connecting:
            "Connecting"
        case .oversized(let retryIn):
            "A frame was too large to send. Trying again in \(max(1, retryIn.components.seconds)) s."
        case .refused(let status):
            "The daemon refused the feed (\(status)). Trying again."
        case .failed(let reason):
            "The feed failed: \(reason). Trying again."
        case .noFeed:
            "No live feed"
        }
    }
}
