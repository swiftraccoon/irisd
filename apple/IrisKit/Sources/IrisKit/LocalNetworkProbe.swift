import Foundation
import Network
import Synchronization

/// What a probe of the way to the daemon found.
public enum ProbeResult: Equatable, Sendable {
    /// A connection to the daemon opened.
    case reached
    /// The system does not let the app reach the local network.
    case localNetworkDenied
    /// No connection opened, for another reason.
    case unreachable
}

/// What tells whether the daemon can be reached, after a request failed as not connected. The
/// system gives that error for a denial of the local network as for any offline failure
/// (`docs/research/15-apple-clients.md` §3.4), and the probe tells the two apart.
public protocol LocalNetworkProbing: Sendable {
    /// Probes `host` and `port`, and answers within `deadline`.
    func probe(host: String, port: UInt16, within deadline: Duration) async -> ProbeResult
}

/// What the connection of a probe reports, as the decision takes it.
enum ProbeEvent: Equatable, Sendable {
    /// The connection opened.
    case ready
    /// The connection failed and will not be tried again.
    case failed
    /// The connection waits, and its path is denied the local network.
    case waitingOnLocalNetwork
    /// The connection waits or its path changed, with no denial of the local network.
    case waitingOnOther
    /// The time of the probe is up.
    case deadline
}

/// The decision of a probe from the events of its connection.
///
/// A connection that opens is reached, and one that fails is unreachable, at once. A connection
/// that waits is kept waiting, because the system tries it again when a network becomes usable.
/// A person who allows access to the local network makes it so. When the time is up, the last
/// wait decides: a denial of the local network, or unreachable.
struct ProbeDecision: Sendable {
    /// Whether the last wait was on a denial of the local network.
    private var denied = false

    /// Takes `event`, and gives the answer of the probe, or nothing while it keeps waiting.
    mutating func take(_ event: ProbeEvent) -> ProbeResult? {
        switch event {
        case .ready:
            return .reached
        case .failed:
            return .unreachable
        case .waitingOnLocalNetwork:
            denied = true
            return nil
        case .waitingOnOther:
            denied = false
            return nil
        case .deadline:
            return denied ? .localNetworkDenied : .unreachable
        }
    }
}

/// A decision that events reach from the callbacks of a connection and from a timer, with the
/// caller that waits for its answer. An answer reached before the caller waits is kept for it.
final class Deciding: Sendable {
    private struct State {
        var decision = ProbeDecision()
        var result: ProbeResult?
        var waiter: CheckedContinuation<ProbeResult, Never>?
    }

    private let state = Mutex(State())

    /// Keeps the caller that waits for the answer, or answers it at once when the decision
    /// was reached before it waited.
    func begin(_ waiter: CheckedContinuation<ProbeResult, Never>) {
        let decided: ProbeResult? = state.withLock { state in
            if state.result == nil {
                state.waiter = waiter
            }
            return state.result
        }
        if let decided {
            waiter.resume(returning: decided)
        }
    }

    /// Hands `event` to the decision. Its first answer is kept, and given to the caller
    /// that waits or to the one that waits later. An event after the answer changes nothing.
    func take(_ event: ProbeEvent) {
        let resume: (() -> Void)? = state.withLock { state in
            guard state.result == nil, let result = state.decision.take(event) else {
                return nil
            }
            state.result = result
            guard let waiter = state.waiter else {
                return nil
            }
            state.waiter = nil
            return { waiter.resume(returning: result) }
        }
        resume?()
    }
}

/// The probe over a TCP connection of the Network framework. It opens a connection to the host
/// and port of the origin and hands what the connection reports to a `ProbeDecision`:
///
/// - A connection that is ready, or that failed.
/// - Each wait of the connection, and each change of its path. It is a wait on the local
///   network when the path is unsatisfied because access to the local network is denied. It is
///   another wait otherwise.
/// - The end of the time it was given.
///
/// It answers with the first answer of the decision and cancels the connection.
public struct LocalNetworkProbe: LocalNetworkProbing {
    /// Makes a probe.
    public init() {}

    /// The event that a wait on `path` is.
    private static func wait(on path: NWPath?) -> ProbeEvent {
        path?.unsatisfiedReason == .localNetworkDenied ? .waitingOnLocalNetwork : .waitingOnOther
    }

    public func probe(host: String, port: UInt16, within deadline: Duration) async -> ProbeResult {
        let connection = NWConnection(
            host: NWEndpoint.Host(host), port: NWEndpoint.Port(integerLiteral: port), using: .tcp)
        let deciding = Deciding()
        connection.stateUpdateHandler = { [weak connection] state in
            switch state {
            case .ready:
                deciding.take(.ready)
            case .failed:
                deciding.take(.failed)
            case .waiting:
                deciding.take(Self.wait(on: connection?.currentPath))
            default:
                break
            }
        }
        connection.pathUpdateHandler = { path in
            deciding.take(Self.wait(on: path))
        }
        let timer = Task {
            if (try? await Task.sleep(for: deadline)) != nil {
                deciding.take(.deadline)
            }
        }
        let result = await withCheckedContinuation { waiter in
            deciding.begin(waiter)
            connection.start(queue: DispatchQueue(label: "local network probe"))
        }
        timer.cancel()
        connection.cancel()
        return result
    }
}
