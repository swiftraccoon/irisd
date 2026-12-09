import Foundation
import IrisFFI
import Observation

/// The search for cameras on the network of the daemon: a WS-Discovery probe that the daemon
/// sends, and the devices that answer it (`docs/research/15-apple-clients.md` §3.15).
@MainActor @Observable
public final class Discovery {
    /// What a search shows.
    public enum Phase: Equatable, Sendable {
        /// No search was made.
        case idle
        /// The daemon probes its network.
        case searching
        /// The devices that answered, in the order of the daemon.
        case found([DiscoveredDevice])
        /// The search was refused.
        case refused(Refusal)
    }

    /// How long the daemon waits for answers to its probe, as in the Linux viewer.
    static let waitMs: UInt32 = 3_000

    /// What the search shows.
    public private(set) var phase = Phase.idle

    private let origin: ApiOrigin
    private let bearer: Bearer
    private let fetcher: any Fetching

    /// The number of the last search. The answer of a search that another followed sets
    /// nothing.
    private var attempt = 0

    /// Makes the search of the daemon at `origin`.
    init(origin: ApiOrigin, bearer: Bearer, fetcher: any Fetching) {
        self.origin = origin
        self.bearer = bearer
        self.fetcher = fetcher
    }

    /// Asks the daemon to probe its network for three seconds, and shows the devices that
    /// answer. A search that another followed sets nothing.
    public func search() async {
        attempt += 1
        let mine = attempt
        phase = .searching
        let found: Phase
        do {
            let received = try await fetcher.send(
                origin.discover(waitMs: Self.waitMs), bearer: bearer)
            found = .found(try origin.checkDiscover(head: received.head, body: received.body))
        } catch {
            found = .refused(Refusal(error, origin: origin.url()))
        }
        if mine == attempt {
            phase = found
        }
    }
}
