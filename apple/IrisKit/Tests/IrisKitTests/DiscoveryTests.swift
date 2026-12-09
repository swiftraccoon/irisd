import Foundation
import IrisFFI
import Synchronization
import Testing

@testable import IrisKit

/// A daemon that answers a discovery probe, which a test scripts.
final class ProbingDaemon: Fetching, Sendable {
    /// What a probe is answered with.
    enum Reply: Sendable {
        /// A status with a body of JSON.
        case answer(UInt16, String)
        /// An error of the session.
        case failure(URLError.Code)
    }

    struct Sent: Equatable, Sendable {
        let url: String
        let token: String
    }

    private struct State {
        var replies: [Reply]
        var sent: [Sent] = []
        var held = false
    }

    private let state: Mutex<State>

    /// Each request, in order.
    var sent: [Sent] { state.withLock { $0.sent } }

    /// Makes a daemon that gives `replies` in order, and the last of them after.
    init(_ replies: [Reply]) {
        state = Mutex(State(replies: replies))
    }

    /// Probes wait while `held`.
    func hold(_ held: Bool) {
        state.withLock { $0.held = held }
    }

    func send(_ request: HttpRequest, bearer: Bearer) async throws -> Received {
        let reply = state.withLock { state in
            state.sent.append(Sent(url: request.url(), token: bearer.token))
            return state.replies.count > 1 ? state.replies.removeFirst() : state.replies.first
        }
        while state.withLock({ $0.held }) {
            try? await Task.sleep(for: .milliseconds(2))
        }
        switch reply {
        case .answer(let status, let body):
            let head = AnswerHead(
                status: status, contentType: "application/json", finalUrl: request.url())
            return Received(head: head, body: Data(body.utf8))
        case .failure(let code):
            throw URLError(code)
        case nil:
            throw URLError(.badServerResponse)
        }
    }
}

/// A device at `host`, named `name`, as the daemon lists it.
private func device(_ host: String, _ name: String) -> String {
    """
    {"endpoint":"urn:uuid:\(host)","host":"\(host)","port":80,"https":false,
     "name":"\(name)","hardware":null,"location":null}
    """
}

/// Two devices as the daemon lists them.
private let two = "[\(device("192.0.2.10", "Front")),\(device("192.0.2.11", "Yard"))]"

/// A search over a daemon that gives `replies`.
@MainActor private func search(
    _ replies: [ProbingDaemon.Reply]
) throws -> (Discovery, ProbingDaemon) {
    let daemon = ProbingDaemon(replies)
    let discovery = Discovery(
        origin: try ApiOrigin.parse(text: "https://nvr.example:8443"),
        bearer: try #require(Bearer("sentinel-token")), fetcher: daemon)
    return (discovery, daemon)
}

/// The hosts of the devices that `discovery` found, or nothing when it shows none.
@MainActor private func hosts(_ discovery: Discovery) -> [String]? {
    guard case .found(let devices) = discovery.phase else {
        return nil
    }
    return devices.map(\.host)
}

@MainActor @Test func aSearchIsIdleUntilItIsMade() throws {
    #expect(try search([]).0.phase == .idle)
}

@MainActor @Test func aSearchShowsTheDevicesThatAnsweredInTheOrderOfTheDaemon() async throws {
    let (discovery, _) = try search([.answer(200, two)])
    await discovery.search()
    #expect(hosts(discovery) == ["192.0.2.10", "192.0.2.11"])
}

@MainActor @Test func aSearchAsksForAProbeOfThreeSecondsWithTheBearer() async throws {
    let (discovery, daemon) = try search([.answer(200, two)])
    await discovery.search()
    let asked = ProbingDaemon.Sent(
        url: "https://nvr.example:8443/api/onvif/devices?wait_ms=3000", token: "sentinel-token")
    #expect(daemon.sent == [asked])
}

@MainActor @Test func aSearchThatFindsNothingShowsNoDevice() async throws {
    let (discovery, _) = try search([.answer(200, "[]")])
    await discovery.search()
    #expect(discovery.phase == .found([]))
}

@MainActor @Test func aSearchIsSearchingWhileTheDaemonProbes() async throws {
    let (discovery, daemon) = try search([.answer(200, two)])
    daemon.hold(true)
    let running = Task { await discovery.search() }
    for _ in 0..<200 where daemon.sent.isEmpty {
        try? await Task.sleep(for: .milliseconds(2))
    }
    #expect(discovery.phase == .searching)
    daemon.hold(false)
    await running.value
}

@MainActor @Test func aSearchThatTheDaemonRefusesShowsItsRefusal() async throws {
    let (discovery, _) = try search([.answer(403, #"{"error":"provisioning is disabled"}"#)])
    await discovery.search()
    let text = "discovering cameras failed with 403 Forbidden: provisioning is disabled"
    #expect(discovery.phase == .refused(.refused(text)))
}

@MainActor @Test func aSearchThatIsNotAnsweredShowsThat() async throws {
    let (discovery, _) = try search([.failure(.timedOut)])
    await discovery.search()
    #expect(discovery.phase == .refused(.notAnswering(origin: "https://nvr.example:8443/")))
}

@MainActor @Test func aSearchAfterARefusalShowsWhatItFinds() async throws {
    let (discovery, _) = try search([.failure(.timedOut), .answer(200, two)])
    await discovery.search()
    await discovery.search()
    #expect(hosts(discovery) == ["192.0.2.10", "192.0.2.11"])
}

@MainActor @Test func aSearchThatAnotherFollowedSetsNothing() async throws {
    let (discovery, daemon) = try search([.answer(200, two), .answer(200, "[]")])
    daemon.hold(true)
    let first = Task { await discovery.search() }
    for _ in 0..<200 where daemon.sent.isEmpty {
        try? await Task.sleep(for: .milliseconds(2))
    }
    let second = Task { await discovery.search() }
    for _ in 0..<200 where daemon.sent.count < 2 {
        try? await Task.sleep(for: .milliseconds(2))
    }
    daemon.hold(false)
    await first.value
    await second.value
    #expect(discovery.phase == .found([]))
}
