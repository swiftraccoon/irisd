import Synchronization

@testable import IrisKit

/// A probe that runs the real decision over a script of events, for the tests of the
/// connection. It records what it was asked to probe.
final class ScriptedProbe: LocalNetworkProbing {
    /// One call of the probe.
    struct Asked: Equatable, Sendable {
        let host: String
        let port: UInt16
        let deadline: Duration
    }

    private let events: [ProbeEvent]
    private let calls = Mutex<[Asked]>([])

    /// Each call, in order.
    var asked: [Asked] { calls.withLock { $0 } }

    /// Makes a probe whose connection reports `events` in order.
    init(_ events: [ProbeEvent] = []) {
        self.events = events
    }

    func probe(host: String, port: UInt16, within deadline: Duration) async -> ProbeResult {
        calls.withLock { $0.append(Asked(host: host, port: port, deadline: deadline)) }
        var decision = ProbeDecision()
        for event in events {
            if let result = decision.take(event) {
                return result
            }
        }
        return .unreachable
    }
}
