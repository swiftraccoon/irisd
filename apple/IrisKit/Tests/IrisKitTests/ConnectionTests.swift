import AVFoundation
import CoreMedia
import Foundation
import IrisFFI
import LiveBytes
import Synchronization
import Testing

@testable import IrisKit

/// What a fake fetcher answers a request with.
private enum Answer: Sendable {
    /// A list of one camera, from the URL of the request.
    case cameras
    /// A refused status with the message of a daemon.
    case refused(UInt16)
    /// An error of the session.
    case failure(URLError.Code)
    /// A status with a body of JSON.
    case answer(UInt16, String)
}

/// A fetcher that records the URL and the token of each request and answers from a queue.
private final class FakeFetcher: Fetching {
    /// One request the fetcher was given.
    struct Sent: Equatable, Sendable {
        let url: String
        let token: String
        var method = "GET"
    }

    private struct State {
        var answers: [Answer]
        var sent: [Sent] = []
    }

    private let state: Mutex<State>

    /// Each request, in order.
    var sent: [Sent] { state.withLock { $0.sent } }

    /// Makes a fetcher that gives `answers` in order, and a camera list after the last.
    init(_ answers: [Answer]) {
        state = Mutex(State(answers: answers))
    }

    func send(_ request: HttpRequest, bearer: Bearer) async throws -> Received {
        let answer = state.withLock { state in
            state.sent.append(
                Sent(url: request.url(), token: bearer.token, method: request.method()))
            return state.answers.isEmpty ? .cameras : state.answers.removeFirst()
        }
        let json = "application/json"
        switch answer {
        case .cameras:
            let body = #"[{"id":"cam1","name":"Front","provisioned":false,"has_audio":true}]"#
            let head = AnswerHead(status: 200, contentType: json, finalUrl: request.url())
            return Received(head: head, body: Data(body.utf8))
        case .refused(let status):
            let head = AnswerHead(status: status, contentType: json, finalUrl: request.url())
            return Received(head: head, body: Data(#"{"error":"no"}"#.utf8))
        case .failure(let code):
            throw URLError(code)
        case .answer(let status, let body):
            let head = AnswerHead(status: status, contentType: json, finalUrl: request.url())
            return Received(head: head, body: Data(body.utf8))
        }
    }
}

/// A store that keeps bearers in memory by the URL of their origin, and can refuse.
private final class MemoryStore: BearerStore {
    private struct State {
        var bearers: [String: Bearer] = [:]
        var refusal: OSStatus?
    }

    private let state = Mutex(State())

    /// The bearer kept for the origin of each URL.
    var bearers: [String: Bearer] { state.withLock { $0.bearers } }

    /// Makes every call fail with `status`.
    func refuse(with status: OSStatus) {
        state.withLock { $0.refusal = status }
    }

    private func change<T: Sendable>(
        _ body: (inout [String: Bearer]) -> T
    ) throws(KeychainError) -> T {
        let result: Result<T, KeychainError> = state.withLock { state in
            if let status = state.refusal {
                return .failure(KeychainError(status: status))
            }
            return .success(body(&state.bearers))
        }
        return try result.get()
    }

    func bearer(for origin: ApiOrigin) throws(KeychainError) -> Bearer? {
        let url = origin.url()
        return try change { $0[url] }
    }

    func save(_ bearer: Bearer, for origin: ApiOrigin) throws(KeychainError) {
        let url = origin.url()
        try change { $0[url] = bearer }
    }

    func forget(for origin: ApiOrigin) throws(KeychainError) {
        let url = origin.url()
        try change { $0[url] = nil }
    }
}

/// A probe that says when it is entered and answers when a test lets it.
private final class HeldProbe: LocalNetworkProbing {
    private let entered = AsyncStream<Void>.makeStream()
    private let released = AsyncStream<ProbeResult>.makeStream()

    /// Waits until the probe has been asked.
    func waitUntilEntered() async {
        for await _ in entered.stream {
            return
        }
    }

    /// Lets the probe answer `result`.
    func release(_ result: ProbeResult) {
        released.continuation.yield(result)
    }

    func probe(host: String, port: UInt16, within deadline: Duration) async -> ProbeResult {
        entered.continuation.yield()
        for await result in released.stream {
            return result
        }
        return .unreachable
    }
}

/// A fetcher that says when it is asked and fails as a test tells it to.
private final class HeldFetcher: Fetching {
    private let entered = AsyncStream<Void>.makeStream()
    private let released = AsyncStream<URLError.Code>.makeStream()

    /// Waits until the fetcher has been asked.
    func waitUntilEntered() async {
        for await _ in entered.stream {
            return
        }
    }

    /// Lets the request fail with `code`.
    func fail(with code: URLError.Code) {
        released.continuation.yield(code)
    }

    func send(_ request: HttpRequest, bearer: Bearer) async throws -> Received {
        entered.continuation.yield()
        for await code in released.stream {
            throw URLError(code)
        }
        throw URLError(.cancelled)
    }
}

/// A fetcher that holds each request until a test answers it, by the request's order.
private final class HeldAnswerFetcher: Fetching {
    private struct State {
        var sent: [FakeFetcher.Sent] = []
        var answers: [AsyncStream<Received>.Continuation] = []
        var fallback: Received?
    }

    private let state = Mutex(State())
    private let entered = AsyncStream<Void>.makeStream()

    /// Each request, in order.
    var sent: [FakeFetcher.Sent] { state.withLock { $0.sent } }

    /// Waits until the fetcher has been asked once more.
    func waitUntilEntered() async {
        for await _ in entered.stream {
            return
        }
    }

    /// Answers the request at `index` with `received`.
    func answer(at index: Int, with received: Received) {
        state.withLock { $0.answers[index] }.yield(received)
    }

    /// Answers every request asked after this call with `received`.
    func answerLaterRequests(with received: Received) {
        state.withLock { $0.fallback = received }
    }

    func send(_ request: HttpRequest, bearer: Bearer) async throws -> Received {
        let (stream, continuation) = AsyncStream<Received>.makeStream()
        state.withLock { state in
            state.sent.append(
                FakeFetcher.Sent(
                    url: request.url(), token: bearer.token, method: request.method()))
            state.answers.append(continuation)
            if let fallback = state.fallback {
                continuation.yield(fallback)
            }
        }
        entered.continuation.yield()
        for await received in stream {
            return received
        }
        throw URLError(.cancelled)
    }
}

/// The URL of the origin most tests connect to.
private let example = "https://nvr.example:8443/"

/// The camera that the fake fetcher lists.
private let front = Camera(id: "cam1", name: "Front", provisioned: false, hasAudio: true)

/// A connection over fakes, with what its tests read.
@MainActor
private struct Fixture {
    let fetcher: FakeFetcher
    let store = MemoryStore()
    let probe: ScriptedProbe
    let defaults: UserDefaults
    let connection: Connection
    /// What the sessions of the tiles of the connection did.
    let record = Record()
    /// The audio that the sounds of the tiles of the connection take.
    let session = CountingSession()
    private let suite = "irisd-test-\(UUID())"
    /// What downloads the exports of the playbacks of the connection.
    let downloader = FakeDownloader()
    /// Where the exports of the connection keep their files.
    let exports = FileManager.default.temporaryDirectory
        .appendingPathComponent("iris-connection-tests-\(UUID().uuidString)")

    /// Makes a connection whose fetcher gives `answers` and whose probe reports `events`.
    /// The sessions of its tiles give `live`, and then wait.
    init(
        _ answers: [Answer] = [], probe events: [ProbeEvent] = [], live: [[LiveReceived]] = []
    ) throws {
        fetcher = FakeFetcher(answers)
        probe = ScriptedProbe(events)
        defaults = try #require(UserDefaults(suiteName: suite))
        connection = Connection(
            fetcher: fetcher, store: store, probe: probe, defaults: defaults,
            sockets: ScriptedSockets(live, record: record, held: true), session: session,
            downloader: downloader, exports: exports)
    }

    /// Removes what the fixture wrote to its defaults.
    func clear() {
        defaults.removePersistentDomain(forName: suite)
    }

    /// Connects to `origin` with `bearer` typed in the field.
    func connect(to origin: String = example, bearer: String = "sentinel-token") async {
        connection.originText = origin
        await connection.connect(bearerText: bearer)
    }

    /// Keeps `token` for the origin of `url`, as an earlier run would have.
    func keep(_ token: String, for url: String) throws {
        let bearer = try #require(Bearer(token))
        try store.save(bearer, for: ApiOrigin.parse(text: url))
    }
}

@MainActor @Test func aConnectionStartsSignedOut() throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    #expect(fixture.connection.phase == .signedOut)
}

@MainActor @Test func aConnectionListsTheCameras() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect()
    #expect(fixture.connection.phase == .cameras([front]))
}

@MainActor @Test func aConnectionAsksForTheCameraListWithTheBearer() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect()
    let sent = FakeFetcher.Sent(url: example + "api/cameras", token: "sentinel-token")
    #expect(fixture.fetcher.sent == [sent])
}

@MainActor @Test func aPastedOriginIsTrimmed() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect(to: "  https://nvr.example:8443\n")
    #expect(fixture.connection.phase == .cameras([front]))
}

@MainActor @Test func aConnectionSavesTheBearerForItsOrigin() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect()
    #expect(fixture.store.bearers == [example: Bearer("sentinel-token")])
}

@MainActor @Test func aConnectionRemembersItsOrigin() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect()
    #expect(fixture.defaults.string(forKey: "irisd.origin") == example)
}

@MainActor @Test func aTypedBearerIsSavedBeforeTheDaemonAnswers() async throws {
    let fixture = try Fixture([.refused(401)])
    defer { fixture.clear() }
    await fixture.connect(bearer: "typed-sentinel")
    #expect(fixture.store.bearers == [example: Bearer("typed-sentinel")])
    #expect(fixture.defaults.string(forKey: "irisd.origin") == example)
}

@MainActor @Test func aRefusedBearerThatWasTypedReplacesTheSavedOne() async throws {
    let fixture = try Fixture([.refused(401)])
    defer { fixture.clear() }
    try fixture.keep("old-sentinel", for: example)
    await fixture.connect(bearer: "typed-sentinel")
    #expect(fixture.store.bearers == [example: Bearer("typed-sentinel")])
}

@MainActor @Test func anOriginIsRememberedWhenTheDaemonDoesNotAnswer() async throws {
    let fixture = try Fixture([.failure(.timedOut)])
    defer { fixture.clear() }
    await fixture.connect(bearer: "typed-sentinel")
    #expect(fixture.defaults.string(forKey: "irisd.origin") == example)
    #expect(fixture.store.bearers == [example: Bearer("typed-sentinel")])
}

@MainActor @Test func aRememberedOriginFillsTheField() throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    fixture.defaults.set(example, forKey: "irisd.origin")
    let later = Connection(
        fetcher: fixture.fetcher, store: fixture.store, probe: fixture.probe,
        defaults: fixture.defaults)
    #expect(later.originText == example)
}

@MainActor @Test func aRefusedOriginIsShownWithItsText() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect(to: "http://nvr.example:8443")
    let text =
        "refusing plain HTTP to nvr.example: the bearer token and video would cross the "
        + "network unencrypted"
    #expect(fixture.connection.phase == .refused(.origin(text)))
}

@MainActor @Test func aRefusedOriginSendsNothing() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect(to: "http://nvr.example:8443")
    #expect(fixture.fetcher.sent == [])
}

@MainActor @Test func aRefusedOriginSavesNoBearer() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect(to: "http://nvr.example:8443")
    #expect(fixture.store.bearers == [:])
}

@MainActor @Test func aRefusedOriginIsNotRemembered() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect(to: "http://nvr.example:8443")
    #expect(fixture.defaults.string(forKey: "irisd.origin") == nil)
}

@MainActor @Test func aTextThatIsNoBearerIsRefused() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect(bearer: "two words")
    #expect(fixture.connection.phase == .refused(.bearerEmpty))
}

@MainActor @Test func aTextThatIsNoBearerSendsNothing() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect(bearer: "two words")
    #expect(fixture.fetcher.sent == [])
}

@MainActor @Test func anEmptyBearerFieldUsesTheBearerSavedForThisOrigin() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    try fixture.keep("saved-sentinel", for: example)
    await fixture.connect(bearer: "")
    #expect(fixture.fetcher.sent.map(\.token) == ["saved-sentinel"])
}

@MainActor @Test func anEmptyBearerFieldWithNothingSavedIsRefused() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect(bearer: " ")
    #expect(fixture.connection.phase == .refused(.bearerEmpty))
}

@MainActor @Test func anEmptyBearerFieldNeverUsesTheBearerOfAnotherOrigin() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    try fixture.keep("saved-sentinel", for: "https://other.example:8443")
    await fixture.connect(bearer: "")
    #expect(fixture.fetcher.sent == [])
}

@MainActor @Test func aKeychainRefusalIsShownWithItsStatus() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    fixture.store.refuse(with: -34018)
    await fixture.connect()
    #expect(fixture.connection.phase == .refused(.keychain(status: -34018)))
}

@MainActor @Test func aKeychainRefusalSendsNothing() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    fixture.store.refuse(with: -34018)
    await fixture.connect()
    #expect(fixture.fetcher.sent == [])
}

@MainActor @Test func aPendingAlertThatIsAllowedListsTheCameras() async throws {
    let fixture = try Fixture(
        [.failure(.notConnectedToInternet)], probe: [.waitingOnLocalNetwork, .ready])
    defer { fixture.clear() }
    await fixture.connect()
    #expect(fixture.connection.phase == .cameras([front]))
}

@MainActor @Test func aRequestRunsOnceMoreAfterTheProbeReaches() async throws {
    let fixture = try Fixture([.failure(.notConnectedToInternet)], probe: [.ready])
    defer { fixture.clear() }
    await fixture.connect()
    #expect(fixture.fetcher.sent.count == 2)
}

@MainActor @Test func theProbeIsAskedForTheHostOfTheOriginAtItsPort() async throws {
    let fixture = try Fixture([.failure(.notConnectedToInternet)], probe: [.ready])
    defer { fixture.clear() }
    await fixture.connect()
    let asked = ScriptedProbe.Asked(host: "nvr.example", port: 8443, deadline: .seconds(30))
    #expect(fixture.probe.asked == [asked])
}

@MainActor @Test func theProbeUsesTheDefaultPortOfHttps() async throws {
    let fixture = try Fixture([.failure(.notConnectedToInternet)], probe: [.ready])
    defer { fixture.clear() }
    await fixture.connect(to: "https://nvr.example")
    #expect(fixture.probe.asked.map(\.port) == [443])
}

@MainActor @Test func theProbeUsesTheDefaultPortOfHttp() async throws {
    let fixture = try Fixture([.failure(.notConnectedToInternet)], probe: [.ready])
    defer { fixture.clear() }
    await fixture.connect(to: "http://127.0.0.1")
    #expect(fixture.probe.asked.map(\.port) == [80])
}

@MainActor @Test func aFailureAfterTheProbeReachesIsMapped() async throws {
    let offline = Answer.failure(.notConnectedToInternet)
    let fixture = try Fixture([offline, offline], probe: [.ready])
    defer { fixture.clear() }
    await fixture.connect()
    #expect(fixture.connection.phase == .refused(.offline))
}

@MainActor @Test func aFailureAfterTheProbeReachesIsNotProbedAgain() async throws {
    let offline = Answer.failure(.notConnectedToInternet)
    let fixture = try Fixture([offline, offline], probe: [.ready])
    defer { fixture.clear() }
    await fixture.connect()
    #expect(fixture.fetcher.sent.count == 2)
}

@MainActor @Test func aDenialThroughTheDeadlineIsToldApart() async throws {
    let fixture = try Fixture(
        [.failure(.notConnectedToInternet)], probe: [.waitingOnLocalNetwork, .deadline])
    defer { fixture.clear() }
    await fixture.connect()
    #expect(fixture.connection.phase == .refused(.localNetworkDenied))
}

@MainActor @Test func aDenialSendsNoSecondRequest() async throws {
    let fixture = try Fixture(
        [.failure(.notConnectedToInternet)], probe: [.waitingOnLocalNetwork, .deadline])
    defer { fixture.clear() }
    await fixture.connect()
    #expect(fixture.fetcher.sent.count == 1)
}

@MainActor @Test func anOfflineDeviceIsOffline() async throws {
    let fixture = try Fixture(
        [.failure(.notConnectedToInternet)], probe: [.waitingOnOther, .deadline])
    defer { fixture.clear() }
    await fixture.connect()
    #expect(fixture.connection.phase == .refused(.offline))
}

@MainActor @Test func aFailureThatIsNotOfflineIsNotProbed() async throws {
    let fixture = try Fixture([.failure(.timedOut)], probe: [.ready])
    defer { fixture.clear() }
    await fixture.connect()
    #expect(fixture.probe.asked == [])
}

@MainActor @Test func aDaemonThatDoesNotAnswerIsShownWithItsOrigin() async throws {
    let fixture = try Fixture([.failure(.timedOut)])
    defer { fixture.clear() }
    await fixture.connect()
    #expect(fixture.connection.phase == .refused(.notAnswering(origin: example)))
}

@MainActor @Test func theWaitIsShownWhileTheProbeWaits() async throws {
    let fetcher = FakeFetcher([.failure(.notConnectedToInternet)])
    let probe = HeldProbe()
    let suite = "irisd-test-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let connection = Connection(
        fetcher: fetcher, store: MemoryStore(), probe: probe, defaults: defaults)
    connection.originText = example
    let connecting = Task { await connection.connect(bearerText: "sentinel-token") }
    await probe.waitUntilEntered()
    let shown = connection.phase
    probe.release(.unreachable)
    await connecting.value
    #expect(shown == .waitingForLocalNetwork)
}

@MainActor @Test func aRefusedBearerAsksForItAgain() async throws {
    let fixture = try Fixture([.refused(401)])
    defer { fixture.clear() }
    await fixture.connect()
    let text = "listing the cameras failed with 401 Unauthorized: no"
    #expect(fixture.connection.phase == .refused(.bearerRefused(text)))
}

@MainActor @Test func aPlainHttpOriginIsMarkedUnencrypted() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect(to: "http://127.0.0.1:8443")
    #expect(fixture.connection.isUnencrypted)
}

@MainActor @Test func anHttpsOriginIsNotMarkedUnencrypted() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect()
    #expect(!fixture.connection.isUnencrypted)
}

@MainActor @Test func resumingUsesTheSavedOriginWithItsBearer() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    try fixture.keep("saved-sentinel", for: example)
    fixture.defaults.set(example, forKey: "irisd.origin")
    await fixture.connection.resume()
    let sent = FakeFetcher.Sent(url: example + "api/cameras", token: "saved-sentinel")
    #expect(fixture.fetcher.sent == [sent])
}

@MainActor @Test func resumingListsTheCameras() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    try fixture.keep("saved-sentinel", for: example)
    fixture.defaults.set(example, forKey: "irisd.origin")
    await fixture.connection.resume()
    #expect(fixture.connection.phase == .cameras([front]))
}

@MainActor @Test func resumingWithoutASavedOriginDoesNothing() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    try fixture.keep("saved-sentinel", for: example)
    await fixture.connection.resume()
    #expect(fixture.fetcher.sent == [])
}

@MainActor @Test func resumingWithoutASavedBearerDoesNothing() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    fixture.defaults.set(example, forKey: "irisd.origin")
    await fixture.connection.resume()
    #expect(fixture.fetcher.sent == [])
}

@MainActor @Test func aKeychainThatRefusesAReadAtLaunchIsShown() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    fixture.defaults.set(example, forKey: "irisd.origin")
    fixture.store.refuse(with: -34018)
    await fixture.connection.resume()
    #expect(fixture.connection.phase == .refused(.keychain(status: -34018)))
    #expect(fixture.fetcher.sent == [])
}

@MainActor @Test func signingOutForgetsTheBearer() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect()
    fixture.connection.signOut()
    #expect(fixture.store.bearers == [:])
}

@MainActor @Test func signingOutReturnsToSignedOut() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect()
    fixture.connection.signOut()
    #expect(fixture.connection.phase == .signedOut)
}

@MainActor @Test func aKeychainRefusalOnSigningOutIsShown() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect()
    fixture.store.refuse(with: -25308)
    fixture.connection.signOut()
    #expect(fixture.connection.phase == .refused(.keychain(status: -25308)))
}

@MainActor @Test func anAttemptThatASignOutFollowsSetsNoPhase() async throws {
    let fetcher = FakeFetcher([.failure(.notConnectedToInternet)])
    let probe = HeldProbe()
    let suite = "irisd-test-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let connection = Connection(
        fetcher: fetcher, store: MemoryStore(), probe: probe, defaults: defaults)
    connection.originText = example
    let connecting = Task { await connection.connect(bearerText: "sentinel-token") }
    await probe.waitUntilEntered()
    connection.signOut()
    probe.release(.unreachable)
    await connecting.value
    #expect(connection.phase == .signedOut)
}

@MainActor @Test func anAttemptThatASignOutFollowsSendsNoSecondRequest() async throws {
    let fetcher = FakeFetcher([.failure(.notConnectedToInternet)])
    let probe = HeldProbe()
    let suite = "irisd-test-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let connection = Connection(
        fetcher: fetcher, store: MemoryStore(), probe: probe, defaults: defaults)
    connection.originText = example
    let connecting = Task { await connection.connect(bearerText: "sentinel-token") }
    await probe.waitUntilEntered()
    connection.signOut()
    probe.release(.reached)
    await connecting.value
    #expect(fetcher.sent.count == 1)
}

@MainActor @Test func anAttemptThatASignOutFollowsBeforeItsAnswerShowsNoWait() async throws {
    let fetcher = HeldFetcher()
    let suite = "irisd-test-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let connection = Connection(
        fetcher: fetcher, store: MemoryStore(), probe: ScriptedProbe(), defaults: defaults)
    connection.originText = example
    let connecting = Task { await connection.connect(bearerText: "sentinel-token") }
    await fetcher.waitUntilEntered()
    connection.signOut()
    fetcher.fail(with: .notConnectedToInternet)
    await connecting.value
    #expect(connection.phase == .signedOut)
}

/// A directory that holds a handoff of `origin` and `bearer`. A test removes it.
private func handoff(origin: String = example, bearer: String = "handed-token") throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("iris-connection-\(UUID())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let text = #"{"origin":"\#(origin)","bearer":"\#(bearer)"}"#
    try Data(text.utf8).write(to: directory.appendingPathComponent("handoff.json"))
    return directory
}

/// A directory that holds no handoff. A test removes it.
private func noHandoff() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("iris-connection-\(UUID())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

@MainActor @Test func aLaunchWithAHandoffListsTheCameras() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    let directory = try handoff()
    defer { try? FileManager.default.removeItem(at: directory) }
    await fixture.connection.start(handoffIn: directory)
    #expect(fixture.connection.phase == .cameras([front]))
}

@MainActor @Test func aHandoffIsSentWithItsBearerToItsOrigin() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    let directory = try handoff()
    defer { try? FileManager.default.removeItem(at: directory) }
    await fixture.connection.start(handoffIn: directory)
    let sent = FakeFetcher.Sent(url: example + "api/cameras", token: "handed-token")
    #expect(fixture.fetcher.sent == [sent])
}

@MainActor @Test func aHandoffSavesItsBearerForItsOrigin() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    let directory = try handoff()
    defer { try? FileManager.default.removeItem(at: directory) }
    await fixture.connection.start(handoffIn: directory)
    #expect(fixture.store.bearers == [example: Bearer("handed-token")])
}

@MainActor @Test func aHandoffFillsTheOriginField() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    let directory = try handoff(origin: "https://nvr.example:8443")
    defer { try? FileManager.default.removeItem(at: directory) }
    await fixture.connection.start(handoffIn: directory)
    #expect(fixture.connection.originText == "https://nvr.example:8443")
}

@MainActor @Test func aHandoffWinsOverTheRememberedOrigin() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    let other = "https://other.example/"
    fixture.defaults.set(other, forKey: "irisd.origin")
    try fixture.keep("kept-token", for: other)
    let directory = try handoff()
    defer { try? FileManager.default.removeItem(at: directory) }
    await fixture.connection.start(handoffIn: directory)
    #expect(fixture.fetcher.sent.map(\.token) == ["handed-token"])
}

@MainActor @Test func aHandoffWithARefusedOriginShowsTheRefusal() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    let directory = try handoff(origin: "http://nvr.example:8443")
    defer { try? FileManager.default.removeItem(at: directory) }
    await fixture.connection.start(handoffIn: directory)
    let text =
        "refusing plain HTTP to nvr.example: the bearer token and video would cross the "
        + "network unencrypted"
    #expect(fixture.connection.phase == .refused(.origin(text)))
}

@MainActor @Test func aHandoffWithARefusedOriginSavesNoBearer() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    let directory = try handoff(origin: "http://nvr.example:8443")
    defer { try? FileManager.default.removeItem(at: directory) }
    await fixture.connection.start(handoffIn: directory)
    #expect(fixture.store.bearers.isEmpty)
}

@MainActor @Test func aLaunchWithoutAHandoffResumes() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    fixture.defaults.set(example, forKey: "irisd.origin")
    try fixture.keep("kept-token", for: example)
    let directory = try noHandoff()
    defer { try? FileManager.default.removeItem(at: directory) }
    await fixture.connection.start(handoffIn: directory)
    #expect(fixture.fetcher.sent.map(\.token) == ["kept-token"])
}

@MainActor @Test func aLaunchWithNowhereToLookResumes() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    fixture.defaults.set(example, forKey: "irisd.origin")
    try fixture.keep("kept-token", for: example)
    await fixture.connection.start(handoffIn: nil)
    #expect(fixture.connection.phase == .cameras([front]))
}

@MainActor @Test func anAppThatComesToTheFrontTakesAHandoff() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    let directory = try handoff()
    defer { try? FileManager.default.removeItem(at: directory) }
    await fixture.connection.adopt(handoffIn: directory)
    #expect(fixture.store.bearers == [example: Bearer("handed-token")])
}

@MainActor @Test func anAppThatComesToTheFrontWithoutAHandoffSendsNothing() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    fixture.defaults.set(example, forKey: "irisd.origin")
    try fixture.keep("kept-token", for: example)
    let directory = try noHandoff()
    defer { try? FileManager.default.removeItem(at: directory) }
    await fixture.connection.adopt(handoffIn: directory)
    #expect(fixture.fetcher.sent.isEmpty)
}

@MainActor @Test func anAppThatComesToTheFrontWithoutAHandoffKeepsItsPhase() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect()
    let directory = try noHandoff()
    defer { try? FileManager.default.removeItem(at: directory) }
    await fixture.connection.adopt(handoffIn: directory)
    #expect(fixture.connection.phase == .cameras([front]))
}

@MainActor @Test func aHandoffReplacesTheConnectionThatIsShown() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect()
    let other = "https://other.example/"
    let directory = try handoff(origin: other)
    defer { try? FileManager.default.removeItem(at: directory) }
    await fixture.connection.adopt(handoffIn: directory)
    #expect(fixture.connection.origin?.url() == other)
}

/// Starts `tile` and gives the session it opened, once it has opened one.
@MainActor private func session(of tile: LiveTile, in fixture: Fixture) async -> Record.Opened? {
    tile.view.start()
    for _ in 0..<200 where fixture.record.opened.isEmpty {
        try? await Task.sleep(for: .milliseconds(10))
    }
    tile.view.stop()
    return fixture.record.opened.first
}

@MainActor @Test func aConnectionThatIsSignedOutMakesNoTile() throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    #expect(fixture.connection.tile(for: front, kind: .sub) == nil)
}

@MainActor @Test func aConnectionThatListedItsCamerasMakesATileOfOne() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect()
    #expect(fixture.connection.tile(for: front, kind: .sub)?.camera == front)
}

@MainActor @Test func aTileKnowsTheStreamItPlays() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect()
    #expect(fixture.connection.tile(for: front, kind: .main)?.kind == .main)
}

@MainActor @Test func aTileOpensTheLiveFeedOfItsStreamAtTheOrigin() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect()
    let tile = try #require(fixture.connection.tile(for: front, kind: .sub))
    let opened = await session(of: tile, in: fixture)
    #expect(opened?.url == "wss://nvr.example:8443/api/streams/cam1/sub/live")
}

@MainActor @Test func aTileOfTheMainStreamOpensTheFeedOfTheMainStream() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect()
    let tile = try #require(fixture.connection.tile(for: front, kind: .main))
    let opened = await session(of: tile, in: fixture)
    #expect(opened?.url == "wss://nvr.example:8443/api/streams/cam1/main/live")
}

@MainActor @Test func aTileOpensItsFeedWithTheBearerOfTheConnection() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect()
    let tile = try #require(fixture.connection.tile(for: front, kind: .sub))
    let opened = await session(of: tile, in: fixture)
    #expect(opened?.token == "sentinel-token")
}

@MainActor @Test func aConnectionThatSignedOutMakesNoTile() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect()
    fixture.connection.signOut()
    #expect(fixture.connection.tile(for: front, kind: .sub) == nil)
}

@MainActor @Test func aRefusedConnectionMakesNoTile() async throws {
    let fixture = try Fixture([.refused(401)])
    defer { fixture.clear() }
    await fixture.connect()
    #expect(fixture.connection.tile(for: front, kind: .sub) == nil)
}

@MainActor @Test func aTileOfACameraWhoseIdIsNoneIsNotMade() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect()
    let other = Camera(id: "no/such", name: "Other", provisioned: false, hasAudio: false)
    #expect(fixture.connection.tile(for: other, kind: .sub) == nil)
}

@MainActor @Test func aConnectionThatSignedOutHoldsNoOrigin() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect()
    fixture.connection.signOut()
    #expect(fixture.connection.origin == nil)
}

/// The grid of a connected `fixture` with its one tile on screen, which is then started.
@MainActor private func shownGrid(of fixture: Fixture) async throws -> LiveGrid {
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    grid.appeared("cam1")
    return grid
}

@MainActor @Test func aConnectionThatIsSignedOutHasNoGrid() throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    #expect(fixture.connection.grid == nil)
}

@MainActor @Test func aConnectionThatListedItsCamerasHasAGridOfThem() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect()
    #expect(fixture.connection.grid?.tiles.map(\.camera) == [front])
}

@MainActor @Test func theGridOfAConnectionRunsATileThatIsOnScreen() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    let grid = try await shownGrid(of: fixture)
    #expect(grid.tiles.map(\.view.phase) == [.connecting])
    fixture.connection.signOut()
}

@MainActor @Test func aGridMadeWhileTheSceneIsInTheBackgroundRunsNoTile() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    fixture.connection.moved(to: .background)
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    grid.appeared("cam1")
    #expect(grid.tiles.map(\.view.phase) == [.idle])
}

@MainActor @Test func aGridMadeInTheBackgroundRunsItsTilesOnceTheSceneIsActive() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    fixture.connection.moved(to: .background)
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    grid.appeared("cam1")
    fixture.connection.moved(to: .active)
    #expect(grid.tiles.map(\.view.phase) == [.connecting])
}

@MainActor @Test func aConnectionTellsItsGridOfTheScene() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    grid.appeared("cam1")
    #expect(grid.tiles.map(\.view.phase) == [.connecting])
    fixture.connection.moved(to: .background)
    #expect(grid.tiles.map(\.view.phase) == [.idle])
}

@MainActor @Test func anInactiveSceneLeavesAGridMadeLaterActive() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    fixture.connection.moved(to: .inactive)
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    grid.appeared("cam1")
    #expect(grid.tiles.map(\.view.phase) == [.connecting])
}

@MainActor @Test func aGridMadeWhileTheSceneComesBackThroughInactiveRunsNoTile() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    fixture.connection.moved(to: .background)
    fixture.connection.moved(to: .inactive)
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    grid.appeared("cam1")
    #expect(grid.tiles.map(\.view.phase) == [.idle])
}

@MainActor @Test func aGridMadeAfterTheSceneCameBackRunsItsTiles() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    fixture.connection.moved(to: .background)
    fixture.connection.moved(to: .active)
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    grid.appeared("cam1")
    #expect(grid.tiles.map(\.view.phase) == [.connecting])
}

@MainActor @Test func aRefusedConnectionHasNoGrid() async throws {
    let fixture = try Fixture([.refused(401)])
    defer { fixture.clear() }
    await fixture.connect()
    #expect(fixture.connection.grid == nil)
}

@MainActor @Test func aConnectionThatSignedOutHasNoGrid() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect()
    fixture.connection.signOut()
    #expect(fixture.connection.grid == nil)
}

@MainActor @Test func aConnectionThatSignedOutStopsTheTilesOfItsGrid() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    let grid = try await shownGrid(of: fixture)
    fixture.connection.signOut()
    #expect(grid.tiles.map(\.view.phase) == [.idle])
}

@MainActor @Test func aConnectionThatSignedOutStopsItsFocusedView() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    let grid = try await shownGrid(of: fixture)
    grid.focus("cam1")
    let focused = try #require(grid.focused)
    fixture.connection.signOut()
    #expect(focused.view.phase == .idle)
}

@MainActor @Test func aConnectionThatWasThenRefusedStopsTheTilesOfItsGrid() async throws {
    let fixture = try Fixture([.cameras, .refused(401)])
    defer { fixture.clear() }
    let grid = try await shownGrid(of: fixture)
    await fixture.connection.resume()
    #expect(grid.tiles.map(\.view.phase) == [.idle] && fixture.connection.grid == nil)
}

@MainActor @Test func aConnectionThatListsItsCamerasAgainMakesItsGridAfresh() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    let grid = try await shownGrid(of: fixture)
    await fixture.connection.resume()
    let fresh = try #require(fixture.connection.grid)
    #expect(fresh !== grid && grid.tiles.map(\.view.phase) == [.idle])
}

@MainActor @Test func aGridThatItsConnectionClosedStartsNoTile() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    let grid = try await shownGrid(of: fixture)
    fixture.connection.signOut()
    grid.disappeared("cam1")
    grid.appeared("cam1")
    grid.moved(to: .active)
    grid.focus("cam1")
    #expect(grid.tiles.map(\.view.phase) == [.idle] && grid.focused == nil)
}

/// A camera whose sound the daemon does not record.
private let silent = Camera(id: "cam2", name: "Yard", provisioned: false, hasAudio: false)

/// Turns on the sound of the main tile of `front` and gives the session it opened.
@MainActor private func soundSession(in fixture: Fixture) async throws -> Record.Opened? {
    await fixture.connect()
    let tile = try #require(fixture.connection.tile(for: front, kind: .main))
    let sound = try #require(tile.sound)
    sound.toggle()
    for _ in 0..<200 where fixture.record.opened.isEmpty {
        try? await Task.sleep(for: .milliseconds(10))
    }
    sound.toggle()
    return fixture.record.opened.first
}

@MainActor @Test func theMainTileOfACameraWithSoundHasASound() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect()
    #expect(fixture.connection.tile(for: front, kind: .main)?.sound != nil)
}

@MainActor @Test func theSubTileOfACameraWithSoundHasNoSound() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect()
    let tile = try #require(fixture.connection.tile(for: front, kind: .sub))
    #expect(tile.sound == nil)
}

@MainActor @Test func theMainTileOfACameraWithoutSoundHasNoSound() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect()
    let tile = try #require(fixture.connection.tile(for: silent, kind: .main))
    #expect(tile.sound == nil)
}

@MainActor @Test func theSoundOfATileOpensTheAudioFeedOfItsCamera() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    let opened = try await soundSession(in: fixture)
    #expect(opened?.url == "wss://nvr.example:8443/api/streams/cam1/audio/live")
}

@MainActor @Test func theSoundOfATileOpensItsFeedWithTheBearerOfTheConnection() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    let opened = try await soundSession(in: fixture)
    #expect(opened?.token == "sentinel-token")
}

@MainActor @Test func theSoundOfATileTakesTheAudioOfTheConnection() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    _ = try await soundSession(in: fixture)
    #expect(fixture.session.takes == 1)
}

/// The rate of the timebase that times the picture of `tile`.
@MainActor private func rate(of tile: LiveTile) throws -> Double {
    let layer = try #require(tile.layer as? AVSampleBufferDisplayLayer)
    return layer.sampleBufferRenderer.timebase.rate
}

@MainActor @Test func theClockOfAPictureIsStoppedBeforeItsFirstFrame() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect()
    let tile = try #require(fixture.connection.tile(for: front, kind: .main))
    #expect(try rate(of: tile) == 0)
}

@MainActor @Test func theSoundOfATileRunsTheClockOfItsPicture() async throws {
    let sound: [LiveReceived] = [.message(LiveBytes.aacInit), .message(LiveBytes.syncFragment)]
    let fixture = try Fixture(live: [sound])
    defer { fixture.clear() }
    await fixture.connect()
    let tile = try #require(fixture.connection.tile(for: front, kind: .main))
    tile.sound?.toggle()
    for _ in 0..<200 where try rate(of: tile) == 0 {
        try? await Task.sleep(for: .milliseconds(10))
    }
    #expect(try rate(of: tile) == 1)
    tile.sound?.toggle()
}

/// The playback of the recordings of `front` in a connected `fixture`, once it asked for
/// its window.
@MainActor private func openedRecordings(of fixture: Fixture) async throws -> Playback {
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    grid.openRecordings(of: "cam1")
    let playback = try #require(grid.playback)
    await playback.open()
    return playback
}

@MainActor @Test func theGridOfAConnectionOpensTheRecordingsOfACamera() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    #expect(try await openedRecordings(of: fixture).camera == front)
}

@MainActor @Test func theRecordingsOfAConnectionAreAskedOfItsOrigin() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    _ = try await openedRecordings(of: fixture)
    let asked = try #require(fixture.fetcher.sent.last?.url)
    #expect(asked.hasPrefix("https://nvr.example:8443/api/streams/cam1/main/segments?from="))
}

@MainActor @Test func theRecordingsOfAConnectionAreAskedWithItsBearer() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    _ = try await openedRecordings(of: fixture)
    #expect(fixture.fetcher.sent.last?.token == "sentinel-token")
}

@MainActor @Test func theRecordingsOfAConnectionOpenOnTheHourBeforeThePresent() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    let before = Int64(Date().timeIntervalSince1970 * 1_000_000)
    let playback = try await openedRecordings(of: fixture)
    let after = Int64(Date().timeIntervalSince1970 * 1_000_000)
    #expect((before...after).contains(playback.choice.endUs) && playback.choice.length == .hour)
}

@MainActor @Test func aConnectionThatSignedOutClosesItsRecordings() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    let playback = try await openedRecordings(of: fixture)
    #expect(playback.phase != .idle)
    fixture.connection.signOut()
    #expect(playback.phase == .idle)
}

/// A playback of the fixture whose marks are a second apart, with its export run to its end.
@MainActor private func exported(of fixture: Fixture) async throws -> Playback {
    let playback = try await openedRecordings(of: fixture)
    playback.markInUs = 10_000_000
    playback.markOutUs = 11_000_000
    playback.exportMarked()
    await playback.export.settled()
    return playback
}

@MainActor @Test func theExportOfAConnectionIsAskedAtItsOriginWithItsBearer() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    _ = try await exported(of: fixture)
    let url = "https://nvr.example:8443/api/cameras/cam1/export.mp4?from=10000000&to=11000000"
    #expect(fixture.downloader.asked.map(\.url) == [url])
    #expect(fixture.downloader.asked.map(\.token) == ["sentinel-token"])
}

@MainActor @Test func theExportOfAConnectionIsKeptInItsDirectory() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    let playback = try await exported(of: fixture)
    guard case .done(let file) = playback.export.phase else {
        Issue.record("the export showed \(playback.export.phase)")
        return
    }
    #expect(file.path.hasPrefix(fixture.exports.path + "/"))
}

@MainActor @Test func aConnectionThatSignedOutKeepsNoExport() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    let playback = try await exported(of: fixture)
    fixture.connection.signOut()
    #expect(playback.export.phase == .idle)
    #expect(!FileManager.default.fileExists(atPath: fixture.exports.path))
}

@MainActor @Test func theStripOfAConnectionAsksItsKeyframesAtItsOriginWithItsBearer() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    let playback = try await openedRecordings(of: fixture)
    let before = fixture.fetcher.sent.count
    playback.thumbnails.load(
        window: try TimeWindow(fromUs: 0, toUs: 120_000_000),
        segments: [Segment(start: 110_000_000, end: 120_000_000, sealed: true)])
    await playback.thumbnails.settled()
    let asked = fixture.fetcher.sent.dropFirst(before)
    let url = "https://nvr.example:8443/api/streams/cam1/main/keyframe?t=115000000"
    #expect(asked.map(\.url) == [url])
    #expect(asked.map(\.token) == ["sentinel-token"])
}

@MainActor @Test func aConnectionThatIsSignedOutMakesNoPlayback() throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    #expect(fixture.connection.playback(of: front) == nil)
}

@MainActor @Test func aRefusedConnectionMakesNoPlayback() async throws {
    let fixture = try Fixture([.refused(401)])
    defer { fixture.clear() }
    await fixture.connect()
    #expect(fixture.connection.playback(of: front) == nil)
}

@MainActor @Test func aTileOfTheGridOfAConnectionOffersNoPictureInPicture() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect()
    let tile = try #require(fixture.connection.tile(for: front, kind: .sub))
    #expect(!tile.pictureInPicture.isOffered)
}

#if os(macOS)
    @MainActor @Test func aFocusedTileOfAConnectionOffersPictureInPictureOnAMac() async throws {
        let fixture = try Fixture()
        defer { fixture.clear() }
        await fixture.connect()
        let tile = try #require(fixture.connection.tile(for: front, kind: .main))
        #expect(tile.pictureInPicture.isOffered)
    }

    @MainActor @Test func thePlaybackOfAConnectionOffersPictureInPictureOnAMac() async throws {
        let fixture = try Fixture()
        defer { fixture.clear() }
        await fixture.connect()
        let playback = try #require(fixture.connection.playback(of: front))
        #expect(playback.pictureInPicture.isOffered)
    }
#endif

@MainActor @Test func theSearchOfAConnectionAsksAtItsOriginWithItsBearer() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect()
    let discovery = try #require(fixture.connection.discovery())
    await discovery.search()
    let asked = try #require(fixture.fetcher.sent.last)
    #expect(asked.url == "https://nvr.example:8443/api/onvif/devices?wait_ms=3000")
    #expect(asked.token == "sentinel-token")
}

@MainActor @Test func aConnectionThatIsSignedOutMakesNoSearch() throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    #expect(fixture.connection.discovery() == nil)
}

/// A camera that the API added, as the fixture's daemon answers its addition.
private let garage = #"{"id":"cam8","name":"Garage","provisioned":true}"#

/// The request that lists the cameras of the fixture's daemon.
private let listing = FakeFetcher.Sent(url: example + "api/cameras", token: "sentinel-token")

@MainActor @Test func aSignedOutConnectionHasNoFormToAddACamera() throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    #expect(fixture.connection.addCamera() == nil)
}

@MainActor @Test func aConnectionWithCamerasHasAFormToAddOne() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    await fixture.connect()
    let found = DiscoveredDevice(
        endpoint: "urn:uuid:1", host: "192.0.2.5", port: 8443, https: true, name: "Garage",
        hardware: nil, location: nil)
    #expect(fixture.connection.addCamera()?.device == nil)
    #expect(fixture.connection.addCamera(picking: found)?.device == found)
}

@MainActor @Test func aCameraAddedThroughTheFormIsListedAgain() async throws {
    let fixture = try Fixture([.cameras, .answer(201, garage)])
    defer { fixture.clear() }
    await fixture.connect()
    let before = try #require(fixture.connection.grid)
    let form = try #require(fixture.connection.addCamera())
    form.id = "cam8"
    form.name = "Garage"
    form.rtspUrl = "rtsp://192.0.2.9/live"
    form.username = "viewer"
    form.password = "a-sentinel-password"
    await form.add()
    let adding = FakeFetcher.Sent(
        url: example + "api/cameras", token: "sentinel-token", method: "POST")
    #expect(fixture.fetcher.sent == [listing, adding, listing])
    #expect(fixture.connection.phase == .cameras([front]))
    #expect(fixture.connection.grid !== before)
}

@MainActor @Test func aRemovedCameraIsFollowedByTheListOfTheDaemon() async throws {
    let fixture = try Fixture([.cameras, .answer(204, "")])
    defer { fixture.clear() }
    await fixture.connect()
    let refusal = await fixture.connection.remove(front)
    let removing = FakeFetcher.Sent(
        url: example + "api/cameras/cam1", token: "sentinel-token", method: "DELETE")
    #expect(refusal == nil && fixture.fetcher.sent == [listing, removing, listing])
    #expect(fixture.connection.phase == .cameras([front]))
}

@MainActor @Test func aListFollowedByTheListAfterARemovalSetsNothing() async throws {
    let fetcher = HeldAnswerFetcher()
    let suite = "irisd-test-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let connection = Connection(
        fetcher: fetcher, store: MemoryStore(), probe: ScriptedProbe(), defaults: defaults)
    let list = #"[{"id":"cam1","name":"Front","provisioned":false,"has_audio":true}]"#
    func answer(_ body: String) -> Received {
        Received(
            head: AnswerHead(
                status: 200, contentType: "application/json",
                finalUrl: example + "api/cameras"),
            body: Data(body.utf8))
    }
    connection.originText = example
    let connecting = Task { await connection.connect(bearerText: "sentinel-token") }
    await fetcher.waitUntilEntered()
    fetcher.answer(at: 0, with: answer(list))
    await connecting.value
    #expect(connection.phase == .cameras([front]))

    let removing = Task { await connection.remove(front) }
    await fetcher.waitUntilEntered()
    fetcher.answer(
        at: 1,
        with: Received(
            head: AnswerHead(
                status: 204, contentType: nil, finalUrl: example + "api/cameras/cam1"),
            body: nil))
    await fetcher.waitUntilEntered()
    let resuming = Task { await connection.resume() }
    await fetcher.waitUntilEntered()
    fetcher.answer(at: 3, with: answer(list))
    await resuming.value
    #expect(connection.phase == .cameras([front]))
    fetcher.answer(at: 2, with: answer("[]"))
    _ = await removing.value
    #expect(connection.phase == .cameras([front]))
}

@MainActor @Test func aSignOutThatTheKeychainRefusesStaysShownAfterARemoval() async throws {
    let fetcher = HeldAnswerFetcher()
    let suite = "irisd-test-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = MemoryStore()
    let connection = Connection(
        fetcher: fetcher, store: store, probe: ScriptedProbe(), defaults: defaults)
    let list = #"[{"id":"cam1","name":"Front","provisioned":false,"has_audio":true}]"#
    func answer(_ body: String) -> Received {
        Received(
            head: AnswerHead(
                status: 200, contentType: "application/json",
                finalUrl: example + "api/cameras"),
            body: Data(body.utf8))
    }
    connection.originText = example
    let connecting = Task { await connection.connect(bearerText: "sentinel-token") }
    await fetcher.waitUntilEntered()
    fetcher.answer(at: 0, with: answer(list))
    await connecting.value
    #expect(connection.phase == .cameras([front]))

    let removing = Task { await connection.remove(front) }
    await fetcher.waitUntilEntered()
    store.refuse(with: -25308)
    connection.signOut()
    fetcher.answerLaterRequests(with: answer(list))
    fetcher.answer(
        at: 1,
        with: Received(
            head: AnswerHead(
                status: 204, contentType: nil, finalUrl: example + "api/cameras/cam1"),
            body: nil))
    _ = await removing.value
    #expect(connection.phase == .refused(.keychain(status: -25308)))
    #expect(fetcher.sent.count == 2)
}

@MainActor @Test func aRemovalThatASignOutFollowedListsNothing() async throws {
    let fetcher = HeldAnswerFetcher()
    let suite = "irisd-test-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let connection = Connection(
        fetcher: fetcher, store: MemoryStore(), probe: ScriptedProbe(), defaults: defaults)
    let list = #"[{"id":"cam1","name":"Front","provisioned":false,"has_audio":true}]"#
    func answer(_ body: String) -> Received {
        Received(
            head: AnswerHead(
                status: 200, contentType: "application/json",
                finalUrl: example + "api/cameras"),
            body: Data(body.utf8))
    }
    connection.originText = example
    let connecting = Task { await connection.connect(bearerText: "sentinel-token") }
    await fetcher.waitUntilEntered()
    fetcher.answer(at: 0, with: answer(list))
    await connecting.value
    #expect(connection.phase == .cameras([front]))

    let removing = Task { await connection.remove(front) }
    await fetcher.waitUntilEntered()
    connection.signOut()
    fetcher.answer(
        at: 1,
        with: Received(
            head: AnswerHead(
                status: 204, contentType: nil, finalUrl: example + "api/cameras/cam1"),
            body: nil))
    _ = await removing.value
    #expect(connection.phase == .signedOut)
    #expect(fetcher.sent.count == 2)
}

@MainActor @Test func theViewsOfARemovedCameraCloseWithTheGridBefore() async throws {
    let fixture = try Fixture([.cameras, .answer(204, "")])
    defer { fixture.clear() }
    let grid = try await shownGrid(of: fixture)
    grid.focus("cam1")
    _ = await fixture.connection.remove(front)
    let fresh = try #require(fixture.connection.grid)
    #expect(fresh !== grid && grid.tiles.map(\.view.phase) == [.idle])
    #expect(grid.focused == nil && fresh.focused == nil)
}

@MainActor @Test func aRemovalThatTheDaemonRefusesLeavesTheListAsItIs() async throws {
    let fixture = try Fixture([.cameras, .refused(403)])
    defer { fixture.clear() }
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    let refusal = await fixture.connection.remove(front)
    guard case .refused(let text) = refusal else {
        Issue.record("the refusal is \(String(describing: refusal))")
        return
    }
    #expect(text.contains("403") && fixture.fetcher.sent.count == 2)
    #expect(fixture.connection.grid === grid)
}

@MainActor @Test func aRemovalThatIsNotAnsweredLeavesTheListAsItIs() async throws {
    let fixture = try Fixture([.cameras, .failure(.timedOut)])
    defer { fixture.clear() }
    await fixture.connect()
    // The refusal names the origin that was asked, whatever the field holds since.
    fixture.connection.originText = "https://other.example"
    let refusal = await fixture.connection.remove(front)
    #expect(refusal == .notAnswering(origin: example) && fixture.fetcher.sent.count == 2)
    #expect(fixture.connection.phase == .cameras([front]))
}

@MainActor @Test func aSignedOutConnectionRemovesNothing() async throws {
    let fixture = try Fixture()
    defer { fixture.clear() }
    let refusal = await fixture.connection.remove(front)
    #expect(refusal == nil && fixture.fetcher.sent.isEmpty)
}

/// The first messages of a session of a picture: its init segment and a sync frame.
private let firstFrame: [LiveReceived] = [
    .message(LiveBytes.decodableHevcInit), .message(LiveBytes.syncFragment),
]

/// Starts `tile`, waits for its first frame, and says whether its picture then runs on a
/// clock, as a picture that is held does. A picture shown on arrival runs on none.
@MainActor private func runsOnAClock(_ tile: LiveTile) async throws -> Bool {
    tile.view.start()
    defer { tile.view.stop() }
    for _ in 0..<300 where tile.view.phase != .live {
        try await Task.sleep(for: .milliseconds(10))
    }
    try #require(tile.view.phase == .live)
    let layer = try #require(tile.layer as? AVSampleBufferDisplayLayer)
    return layer.sampleBufferRenderer.timebase.rate == 1
}

@MainActor @Test func theFocusedViewOfACameraWithoutSoundHoldsItsPicture() async throws {
    let fixture = try Fixture(live: [firstFrame])
    defer { fixture.clear() }
    await fixture.connect()
    let tile = try #require(fixture.connection.tile(for: silent, kind: .main))
    #expect(try await runsOnAClock(tile))
}

@MainActor @Test func theFocusedViewOfACameraWithSoundHoldsItsPictureBeforeTheSound() async throws {
    let fixture = try Fixture(live: [firstFrame])
    defer { fixture.clear() }
    await fixture.connect()
    let tile = try #require(fixture.connection.tile(for: front, kind: .main))
    #expect(try await runsOnAClock(tile))
}

@MainActor @Test func aTileOfTheGridShowsItsPictureOnArrival() async throws {
    let fixture = try Fixture(live: [firstFrame])
    defer { fixture.clear() }
    await fixture.connect()
    let tile = try #require(fixture.connection.tile(for: silent, kind: .sub))
    #expect(try await !runsOnAClock(tile))
}
