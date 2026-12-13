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
            let body = #"[{"id":"cam1","name":"Front","provisioned":true,"has_audio":true}]"#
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

/// The camera that the fake fetcher lists. The API added it, so it may be removed.
private let front = Camera(id: "cam1", name: "Front", provisioned: true, hasAudio: true)

/// A connection over fakes, with what its tests read. The directory of its exports goes with
/// it.
@MainActor
private final class Fixture {
    let fetcher: FakeFetcher
    let store = MemoryStore()
    let probe: ScriptedProbe
    /// What remembers the origin of the connection, in memory.
    let defaults = MemoryValues()
    let connection: Connection
    /// What the sessions of the tiles of the connection did.
    let record = Record()
    /// The audio that the sounds of the tiles of the connection take.
    let session = CountingSession()
    /// What downloads the exports of the playbacks of the connection.
    let downloader = FakeDownloader()
    /// Where the exports of the connection keep their files.
    let exports = FileManager.default.temporaryDirectory
        .appendingPathComponent("iris-connection-tests-\(UUID().uuidString)")
    /// What keeps the layouts of the grids of the connection.
    let layouts = MemoryLayoutStore()

    /// Makes a connection whose fetcher gives `answers` and whose probe reports `events`.
    /// The sessions of its tiles give `live`, and then wait.
    init(
        _ answers: [Answer] = [], probe events: [ProbeEvent] = [], live: [[LiveReceived]] = []
    ) {
        fetcher = FakeFetcher(answers)
        probe = ScriptedProbe(events)
        connection = Connection(
            fetcher: fetcher, store: store, probe: probe, defaults: defaults,
            sockets: ScriptedSockets(live, record: record, held: true), session: session,
            downloader: downloader, exports: exports, layouts: layouts)
    }

    deinit {
        try? FileManager.default.removeItem(at: exports)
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

@MainActor @Test func aConnectionStartsSignedOut() {
    let fixture = Fixture()
    #expect(fixture.connection.phase == .signedOut)
}

@MainActor @Test func aConnectionListsTheCameras() async {
    let fixture = Fixture()
    await fixture.connect()
    #expect(fixture.connection.phase == .cameras([front]))
}

@MainActor @Test func aConnectionAsksForTheCameraListWithTheBearer() async {
    let fixture = Fixture()
    await fixture.connect()
    let sent = FakeFetcher.Sent(url: example + "api/cameras", token: "sentinel-token")
    #expect(fixture.fetcher.sent == [sent])
}

@MainActor @Test func aPastedOriginIsTrimmed() async {
    let fixture = Fixture()
    await fixture.connect(to: "  https://nvr.example:8443\n")
    #expect(fixture.connection.phase == .cameras([front]))
}

@MainActor @Test func aConnectionSavesTheBearerForItsOrigin() async {
    let fixture = Fixture()
    await fixture.connect()
    #expect(fixture.store.bearers == [example: Bearer("sentinel-token")])
}

@MainActor @Test func aConnectionRemembersItsOrigin() async {
    let fixture = Fixture()
    await fixture.connect()
    #expect(fixture.defaults.string(forKey: "irisd.origin") == example)
}

@MainActor @Test func aTypedBearerIsSavedBeforeTheDaemonAnswers() async {
    let fixture = Fixture([.refused(401)])
    await fixture.connect(bearer: "typed-sentinel")
    #expect(fixture.store.bearers == [example: Bearer("typed-sentinel")])
    #expect(fixture.defaults.string(forKey: "irisd.origin") == example)
}

@MainActor @Test func aRefusedBearerThatWasTypedReplacesTheSavedOne() async throws {
    let fixture = Fixture([.refused(401)])
    try fixture.keep("old-sentinel", for: example)
    await fixture.connect(bearer: "typed-sentinel")
    #expect(fixture.store.bearers == [example: Bearer("typed-sentinel")])
}

@MainActor @Test func anOriginIsRememberedWhenTheDaemonDoesNotAnswer() async {
    let fixture = Fixture([.failure(.timedOut)])
    await fixture.connect(bearer: "typed-sentinel")
    #expect(fixture.defaults.string(forKey: "irisd.origin") == example)
    #expect(fixture.store.bearers == [example: Bearer("typed-sentinel")])
}

@MainActor @Test func aRememberedOriginFillsTheField() {
    let fixture = Fixture()
    fixture.defaults.set(example, forKey: "irisd.origin")
    let later = Connection(
        fetcher: fixture.fetcher, store: fixture.store, probe: fixture.probe,
        defaults: fixture.defaults)
    #expect(later.originText == example)
}

@MainActor @Test func aRefusedOriginIsShownWithItsText() async {
    let fixture = Fixture()
    await fixture.connect(to: "http://nvr.example:8443")
    let text =
        "refusing plain HTTP to nvr.example: the bearer token and video would cross the "
        + "network unencrypted"
    #expect(fixture.connection.phase == .refused(.origin(text)))
}

@MainActor @Test func aRefusedOriginSendsNothing() async {
    let fixture = Fixture()
    await fixture.connect(to: "http://nvr.example:8443")
    #expect(fixture.fetcher.sent == [])
}

@MainActor @Test func aRefusedOriginSavesNoBearer() async {
    let fixture = Fixture()
    await fixture.connect(to: "http://nvr.example:8443")
    #expect(fixture.store.bearers == [:])
}

@MainActor @Test func aRefusedOriginIsNotRemembered() async {
    let fixture = Fixture()
    await fixture.connect(to: "http://nvr.example:8443")
    #expect(fixture.defaults.string(forKey: "irisd.origin") == nil)
}

@MainActor @Test func aTextThatIsNoBearerIsRefused() async {
    let fixture = Fixture()
    await fixture.connect(bearer: "two words")
    #expect(fixture.connection.phase == .refused(.bearerEmpty))
}

@MainActor @Test func aTextThatIsNoBearerSendsNothing() async {
    let fixture = Fixture()
    await fixture.connect(bearer: "two words")
    #expect(fixture.fetcher.sent == [])
}

@MainActor @Test func anEmptyBearerFieldUsesTheBearerSavedForThisOrigin() async throws {
    let fixture = Fixture()
    try fixture.keep("saved-sentinel", for: example)
    await fixture.connect(bearer: "")
    #expect(fixture.fetcher.sent.map(\.token) == ["saved-sentinel"])
}

@MainActor @Test func anEmptyBearerFieldWithNothingSavedIsRefused() async {
    let fixture = Fixture()
    await fixture.connect(bearer: " ")
    #expect(fixture.connection.phase == .refused(.bearerEmpty))
}

@MainActor @Test func anEmptyBearerFieldNeverUsesTheBearerOfAnotherOrigin() async throws {
    let fixture = Fixture()
    try fixture.keep("saved-sentinel", for: "https://other.example:8443")
    await fixture.connect(bearer: "")
    #expect(fixture.fetcher.sent == [])
}

@MainActor @Test func aKeychainRefusalIsShownWithItsStatus() async {
    let fixture = Fixture()
    fixture.store.refuse(with: -34018)
    await fixture.connect()
    #expect(fixture.connection.phase == .refused(.keychain(status: -34018)))
}

@MainActor @Test func aKeychainRefusalSendsNothing() async {
    let fixture = Fixture()
    fixture.store.refuse(with: -34018)
    await fixture.connect()
    #expect(fixture.fetcher.sent == [])
}

@MainActor @Test func aPendingAlertThatIsAllowedListsTheCameras() async {
    let fixture = Fixture(
        [.failure(.notConnectedToInternet)], probe: [.waitingOnLocalNetwork, .ready])
    await fixture.connect()
    #expect(fixture.connection.phase == .cameras([front]))
}

@MainActor @Test func aRequestRunsOnceMoreAfterTheProbeReaches() async {
    let fixture = Fixture([.failure(.notConnectedToInternet)], probe: [.ready])
    await fixture.connect()
    #expect(fixture.fetcher.sent.count == 2)
}

@MainActor @Test func theProbeIsAskedForTheHostOfTheOriginAtItsPort() async {
    let fixture = Fixture([.failure(.notConnectedToInternet)], probe: [.ready])
    await fixture.connect()
    let asked = ScriptedProbe.Asked(host: "nvr.example", port: 8443, deadline: .seconds(30))
    #expect(fixture.probe.asked == [asked])
}

@MainActor @Test func theProbeUsesTheDefaultPortOfHttps() async {
    let fixture = Fixture([.failure(.notConnectedToInternet)], probe: [.ready])
    await fixture.connect(to: "https://nvr.example")
    #expect(fixture.probe.asked.map(\.port) == [443])
}

@MainActor @Test func theProbeUsesTheDefaultPortOfHttp() async {
    let fixture = Fixture([.failure(.notConnectedToInternet)], probe: [.ready])
    await fixture.connect(to: "http://127.0.0.1")
    #expect(fixture.probe.asked.map(\.port) == [80])
}

@MainActor @Test func aFailureAfterTheProbeReachesIsMapped() async {
    let offline = Answer.failure(.notConnectedToInternet)
    let fixture = Fixture([offline, offline], probe: [.ready])
    await fixture.connect()
    #expect(fixture.connection.phase == .refused(.offline))
}

@MainActor @Test func aFailureAfterTheProbeReachesIsNotProbedAgain() async {
    let offline = Answer.failure(.notConnectedToInternet)
    let fixture = Fixture([offline, offline], probe: [.ready])
    await fixture.connect()
    #expect(fixture.fetcher.sent.count == 2)
}

@MainActor @Test func aDenialThroughTheDeadlineIsToldApart() async {
    let fixture = Fixture(
        [.failure(.notConnectedToInternet)], probe: [.waitingOnLocalNetwork, .deadline])
    await fixture.connect()
    #expect(fixture.connection.phase == .refused(.localNetworkDenied))
}

@MainActor @Test func aDenialSendsNoSecondRequest() async {
    let fixture = Fixture(
        [.failure(.notConnectedToInternet)], probe: [.waitingOnLocalNetwork, .deadline])
    await fixture.connect()
    #expect(fixture.fetcher.sent.count == 1)
}

@MainActor @Test func anOfflineDeviceIsOffline() async {
    let fixture = Fixture(
        [.failure(.notConnectedToInternet)], probe: [.waitingOnOther, .deadline])
    await fixture.connect()
    #expect(fixture.connection.phase == .refused(.offline))
}

@MainActor @Test func aFailureThatIsNotOfflineIsNotProbed() async {
    let fixture = Fixture([.failure(.timedOut)], probe: [.ready])
    await fixture.connect()
    #expect(fixture.probe.asked == [])
}

@MainActor @Test func aDaemonThatDoesNotAnswerIsShownWithItsOrigin() async {
    let fixture = Fixture([.failure(.timedOut)])
    await fixture.connect()
    #expect(fixture.connection.phase == .refused(.notAnswering(origin: example)))
}

@MainActor @Test func theWaitIsShownWhileTheProbeWaits() async {
    let fetcher = FakeFetcher([.failure(.notConnectedToInternet)])
    let probe = HeldProbe()
    let connection = Connection(
        fetcher: fetcher, store: MemoryStore(), probe: probe, defaults: MemoryValues())
    connection.originText = example
    let connecting = Task { await connection.connect(bearerText: "sentinel-token") }
    await probe.waitUntilEntered()
    let shown = connection.phase
    probe.release(.unreachable)
    await connecting.value
    #expect(shown == .waitingForLocalNetwork)
}

@MainActor @Test func aRefusedBearerAsksForItAgain() async {
    let fixture = Fixture([.refused(401)])
    await fixture.connect()
    let text = "listing the cameras failed with 401 Unauthorized: no"
    #expect(fixture.connection.phase == .refused(.bearerRefused(text)))
}

@MainActor @Test func aPlainHttpOriginIsMarkedUnencrypted() async {
    let fixture = Fixture()
    await fixture.connect(to: "http://127.0.0.1:8443")
    #expect(fixture.connection.isUnencrypted)
}

@MainActor @Test func anHttpsOriginIsNotMarkedUnencrypted() async {
    let fixture = Fixture()
    await fixture.connect()
    #expect(!fixture.connection.isUnencrypted)
}

@MainActor @Test func resumingUsesTheSavedOriginWithItsBearer() async throws {
    let fixture = Fixture()
    try fixture.keep("saved-sentinel", for: example)
    fixture.defaults.set(example, forKey: "irisd.origin")
    await fixture.connection.resume()
    let sent = FakeFetcher.Sent(url: example + "api/cameras", token: "saved-sentinel")
    #expect(fixture.fetcher.sent == [sent])
}

@MainActor @Test func resumingListsTheCameras() async throws {
    let fixture = Fixture()
    try fixture.keep("saved-sentinel", for: example)
    fixture.defaults.set(example, forKey: "irisd.origin")
    await fixture.connection.resume()
    #expect(fixture.connection.phase == .cameras([front]))
}

@MainActor @Test func resumingWithoutASavedOriginDoesNothing() async throws {
    let fixture = Fixture()
    try fixture.keep("saved-sentinel", for: example)
    await fixture.connection.resume()
    #expect(fixture.fetcher.sent == [])
}

@MainActor @Test func resumingWithoutASavedBearerDoesNothing() async {
    let fixture = Fixture()
    fixture.defaults.set(example, forKey: "irisd.origin")
    await fixture.connection.resume()
    #expect(fixture.fetcher.sent == [])
}

@MainActor @Test func aKeychainThatRefusesAReadAtLaunchIsShown() async {
    let fixture = Fixture()
    fixture.defaults.set(example, forKey: "irisd.origin")
    fixture.store.refuse(with: -34018)
    await fixture.connection.resume()
    #expect(fixture.connection.phase == .refused(.keychain(status: -34018)))
    #expect(fixture.fetcher.sent == [])
}

@MainActor @Test func signingOutForgetsTheBearer() async {
    let fixture = Fixture()
    await fixture.connect()
    fixture.connection.signOut()
    #expect(fixture.store.bearers == [:])
}

@MainActor @Test func signingOutReturnsToSignedOut() async {
    let fixture = Fixture()
    await fixture.connect()
    fixture.connection.signOut()
    #expect(fixture.connection.phase == .signedOut)
}

@MainActor @Test func aKeychainRefusalOnSigningOutIsShown() async {
    let fixture = Fixture()
    await fixture.connect()
    fixture.store.refuse(with: -25308)
    fixture.connection.signOut()
    #expect(fixture.connection.phase == .refused(.keychain(status: -25308)))
}

@MainActor @Test func anAttemptThatASignOutFollowsSetsNoPhase() async {
    let fetcher = FakeFetcher([.failure(.notConnectedToInternet)])
    let probe = HeldProbe()
    let connection = Connection(
        fetcher: fetcher, store: MemoryStore(), probe: probe, defaults: MemoryValues())
    connection.originText = example
    let connecting = Task { await connection.connect(bearerText: "sentinel-token") }
    await probe.waitUntilEntered()
    connection.signOut()
    probe.release(.unreachable)
    await connecting.value
    #expect(connection.phase == .signedOut)
}

@MainActor @Test func anAttemptThatASignOutFollowsSendsNoSecondRequest() async {
    let fetcher = FakeFetcher([.failure(.notConnectedToInternet)])
    let probe = HeldProbe()
    let connection = Connection(
        fetcher: fetcher, store: MemoryStore(), probe: probe, defaults: MemoryValues())
    connection.originText = example
    let connecting = Task { await connection.connect(bearerText: "sentinel-token") }
    await probe.waitUntilEntered()
    connection.signOut()
    probe.release(.reached)
    await connecting.value
    #expect(fetcher.sent.count == 1)
}

@MainActor @Test func anAttemptThatASignOutFollowsBeforeItsAnswerShowsNoWait() async {
    let fetcher = HeldFetcher()
    let connection = Connection(
        fetcher: fetcher, store: MemoryStore(), probe: ScriptedProbe(), defaults: MemoryValues())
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
    let fixture = Fixture()
    let directory = try handoff()
    defer { try? FileManager.default.removeItem(at: directory) }
    await fixture.connection.start(handoffIn: directory)
    #expect(fixture.connection.phase == .cameras([front]))
}

@MainActor @Test func aHandoffIsSentWithItsBearerToItsOrigin() async throws {
    let fixture = Fixture()
    let directory = try handoff()
    defer { try? FileManager.default.removeItem(at: directory) }
    await fixture.connection.start(handoffIn: directory)
    let sent = FakeFetcher.Sent(url: example + "api/cameras", token: "handed-token")
    #expect(fixture.fetcher.sent == [sent])
}

@MainActor @Test func aHandoffSavesItsBearerForItsOrigin() async throws {
    let fixture = Fixture()
    let directory = try handoff()
    defer { try? FileManager.default.removeItem(at: directory) }
    await fixture.connection.start(handoffIn: directory)
    #expect(fixture.store.bearers == [example: Bearer("handed-token")])
}

@MainActor @Test func aHandoffFillsTheOriginField() async throws {
    let fixture = Fixture()
    let directory = try handoff(origin: "https://nvr.example:8443")
    defer { try? FileManager.default.removeItem(at: directory) }
    await fixture.connection.start(handoffIn: directory)
    #expect(fixture.connection.originText == "https://nvr.example:8443")
}

@MainActor @Test func aHandoffWinsOverTheRememberedOrigin() async throws {
    let fixture = Fixture()
    let other = "https://other.example/"
    fixture.defaults.set(other, forKey: "irisd.origin")
    try fixture.keep("kept-token", for: other)
    let directory = try handoff()
    defer { try? FileManager.default.removeItem(at: directory) }
    await fixture.connection.start(handoffIn: directory)
    #expect(fixture.fetcher.sent.map(\.token) == ["handed-token"])
}

@MainActor @Test func aHandoffWithARefusedOriginShowsTheRefusal() async throws {
    let fixture = Fixture()
    let directory = try handoff(origin: "http://nvr.example:8443")
    defer { try? FileManager.default.removeItem(at: directory) }
    await fixture.connection.start(handoffIn: directory)
    let text =
        "refusing plain HTTP to nvr.example: the bearer token and video would cross the "
        + "network unencrypted"
    #expect(fixture.connection.phase == .refused(.origin(text)))
}

@MainActor @Test func aHandoffWithARefusedOriginSavesNoBearer() async throws {
    let fixture = Fixture()
    let directory = try handoff(origin: "http://nvr.example:8443")
    defer { try? FileManager.default.removeItem(at: directory) }
    await fixture.connection.start(handoffIn: directory)
    #expect(fixture.store.bearers.isEmpty)
}

@MainActor @Test func aLaunchWithoutAHandoffResumes() async throws {
    let fixture = Fixture()
    fixture.defaults.set(example, forKey: "irisd.origin")
    try fixture.keep("kept-token", for: example)
    let directory = try noHandoff()
    defer { try? FileManager.default.removeItem(at: directory) }
    await fixture.connection.start(handoffIn: directory)
    #expect(fixture.fetcher.sent.map(\.token) == ["kept-token"])
}

@MainActor @Test func aLaunchWithNowhereToLookResumes() async throws {
    let fixture = Fixture()
    fixture.defaults.set(example, forKey: "irisd.origin")
    try fixture.keep("kept-token", for: example)
    await fixture.connection.start(handoffIn: nil)
    #expect(fixture.connection.phase == .cameras([front]))
}

@MainActor @Test func anAppThatComesToTheFrontTakesAHandoff() async throws {
    let fixture = Fixture()
    let directory = try handoff()
    defer { try? FileManager.default.removeItem(at: directory) }
    await fixture.connection.adopt(handoffIn: directory)
    #expect(fixture.store.bearers == [example: Bearer("handed-token")])
}

@MainActor @Test func anAppThatComesToTheFrontWithoutAHandoffSendsNothing() async throws {
    let fixture = Fixture()
    fixture.defaults.set(example, forKey: "irisd.origin")
    try fixture.keep("kept-token", for: example)
    let directory = try noHandoff()
    defer { try? FileManager.default.removeItem(at: directory) }
    await fixture.connection.adopt(handoffIn: directory)
    #expect(fixture.fetcher.sent.isEmpty)
}

@MainActor @Test func anAppThatComesToTheFrontWithoutAHandoffKeepsItsPhase() async throws {
    let fixture = Fixture()
    await fixture.connect()
    let directory = try noHandoff()
    defer { try? FileManager.default.removeItem(at: directory) }
    await fixture.connection.adopt(handoffIn: directory)
    #expect(fixture.connection.phase == .cameras([front]))
}

@MainActor @Test func aHandoffReplacesTheConnectionThatIsShown() async throws {
    let fixture = Fixture()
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

@MainActor @Test func aConnectionThatIsSignedOutMakesNoTile() {
    let fixture = Fixture()
    #expect(fixture.connection.tile(for: front, kind: .sub) == nil)
}

@MainActor @Test func aConnectionThatListedItsCamerasMakesATileOfOne() async {
    let fixture = Fixture()
    await fixture.connect()
    #expect(fixture.connection.tile(for: front, kind: .sub)?.camera == front)
}

@MainActor @Test func aTileKnowsTheStreamItPlays() async {
    let fixture = Fixture()
    await fixture.connect()
    #expect(fixture.connection.tile(for: front, kind: .main)?.kind == .main)
}

@MainActor @Test func aTileOpensTheLiveFeedOfItsStreamAtTheOrigin() async throws {
    let fixture = Fixture()
    await fixture.connect()
    let tile = try #require(fixture.connection.tile(for: front, kind: .sub))
    let opened = await session(of: tile, in: fixture)
    #expect(opened?.url == "wss://nvr.example:8443/api/streams/cam1/sub/live")
}

@MainActor @Test func aTileOfTheMainStreamOpensTheFeedOfTheMainStream() async throws {
    let fixture = Fixture()
    await fixture.connect()
    let tile = try #require(fixture.connection.tile(for: front, kind: .main))
    let opened = await session(of: tile, in: fixture)
    #expect(opened?.url == "wss://nvr.example:8443/api/streams/cam1/main/live")
}

@MainActor @Test func aTileOpensItsFeedWithTheBearerOfTheConnection() async throws {
    let fixture = Fixture()
    await fixture.connect()
    let tile = try #require(fixture.connection.tile(for: front, kind: .sub))
    let opened = await session(of: tile, in: fixture)
    #expect(opened?.token == "sentinel-token")
}

@MainActor @Test func aConnectionThatSignedOutMakesNoTile() async {
    let fixture = Fixture()
    await fixture.connect()
    fixture.connection.signOut()
    #expect(fixture.connection.tile(for: front, kind: .sub) == nil)
}

@MainActor @Test func aRefusedConnectionMakesNoTile() async {
    let fixture = Fixture([.refused(401)])
    await fixture.connect()
    #expect(fixture.connection.tile(for: front, kind: .sub) == nil)
}

@MainActor @Test func aTileOfACameraWhoseIdIsNoneIsNotMade() async {
    let fixture = Fixture()
    await fixture.connect()
    let other = Camera(id: "no/such", name: "Other", provisioned: false, hasAudio: false)
    #expect(fixture.connection.tile(for: other, kind: .sub) == nil)
}

@MainActor @Test func aConnectionThatSignedOutHoldsNoOrigin() async {
    let fixture = Fixture()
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

@MainActor @Test func aConnectionThatIsSignedOutHasNoGrid() {
    let fixture = Fixture()
    #expect(fixture.connection.grid == nil)
}

@MainActor @Test func aConnectionThatListedItsCamerasHasAGridOfThem() async {
    let fixture = Fixture()
    await fixture.connect()
    #expect(fixture.connection.grid?.tiles.map(\.camera) == [front])
}

@MainActor @Test func theGridOfAConnectionRunsATileThatIsOnScreen() async throws {
    let fixture = Fixture()
    let grid = try await shownGrid(of: fixture)
    #expect(grid.tiles.map(\.view.phase) == [.connecting])
    fixture.connection.signOut()
}

@MainActor @Test func aGridMadeWhileTheSceneIsInTheBackgroundRunsNoTile() async throws {
    let fixture = Fixture()
    fixture.connection.moved(to: .background)
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    grid.appeared("cam1")
    #expect(grid.tiles.map(\.view.phase) == [.idle])
}

@MainActor @Test func aGridMadeInTheBackgroundRunsItsTilesOnceTheSceneIsActive() async throws {
    let fixture = Fixture()
    fixture.connection.moved(to: .background)
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    grid.appeared("cam1")
    fixture.connection.moved(to: .active)
    #expect(grid.tiles.map(\.view.phase) == [.connecting])
}

@MainActor @Test func aConnectionTellsItsGridOfTheScene() async throws {
    let fixture = Fixture()
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    grid.appeared("cam1")
    #expect(grid.tiles.map(\.view.phase) == [.connecting])
    fixture.connection.moved(to: .background)
    #expect(grid.tiles.map(\.view.phase) == [.idle])
}

@MainActor @Test func anInactiveSceneLeavesAGridMadeLaterActive() async throws {
    let fixture = Fixture()
    fixture.connection.moved(to: .inactive)
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    grid.appeared("cam1")
    #expect(grid.tiles.map(\.view.phase) == [.connecting])
}

@MainActor @Test func aGridMadeWhileTheSceneComesBackThroughInactiveRunsNoTile() async throws {
    let fixture = Fixture()
    fixture.connection.moved(to: .background)
    fixture.connection.moved(to: .inactive)
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    grid.appeared("cam1")
    #expect(grid.tiles.map(\.view.phase) == [.idle])
}

@MainActor @Test func aGridMadeAfterTheSceneCameBackRunsItsTiles() async throws {
    let fixture = Fixture()
    fixture.connection.moved(to: .background)
    fixture.connection.moved(to: .active)
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    grid.appeared("cam1")
    #expect(grid.tiles.map(\.view.phase) == [.connecting])
}

@MainActor @Test func aRefusedConnectionHasNoGrid() async {
    let fixture = Fixture([.refused(401)])
    await fixture.connect()
    #expect(fixture.connection.grid == nil)
}

@MainActor @Test func aConnectionThatSignedOutHasNoGrid() async {
    let fixture = Fixture()
    await fixture.connect()
    fixture.connection.signOut()
    #expect(fixture.connection.grid == nil)
}

@MainActor @Test func aConnectionThatSignedOutStopsTheTilesOfItsGrid() async throws {
    let fixture = Fixture()
    let grid = try await shownGrid(of: fixture)
    fixture.connection.signOut()
    #expect(grid.tiles.map(\.view.phase) == [.idle])
}

@MainActor @Test func aConnectionThatSignedOutStopsItsFocusedView() async throws {
    let fixture = Fixture()
    let grid = try await shownGrid(of: fixture)
    grid.focus("cam1")
    let focused = try #require(grid.focused)
    fixture.connection.signOut()
    #expect(focused.view.phase == .idle)
}

@MainActor @Test func aConnectionThatWasThenRefusedStopsTheTilesOfItsGrid() async throws {
    let fixture = Fixture([.cameras, .refused(401)])
    let grid = try await shownGrid(of: fixture)
    await fixture.connection.resume()
    #expect(grid.tiles.map(\.view.phase) == [.idle] && fixture.connection.grid == nil)
}

@MainActor @Test func aConnectionThatListsOtherCamerasMakesItsGridAfresh() async throws {
    let fixture = Fixture([.cameras, .answer(200, three)])
    let grid = try await shownGrid(of: fixture)
    await fixture.connection.resume()
    let fresh = try #require(fixture.connection.grid)
    // The grid before handed its one tile over, and holds none that it could stop.
    #expect(fresh !== grid && grid.tiles.isEmpty && fresh.tiles.count == 3)
    fixture.connection.signOut()
}

@MainActor @Test func aRefreshThatListsACameraMoreKeepsTheSessionsOfTheOthers() async throws {
    let fixture = Fixture([.cameras, .answer(200, three)])
    let grid = try await shownGrid(of: fixture)
    let tile = try #require(grid.tiles.first)
    for _ in 0..<200 where fixture.record.opened.isEmpty {
        try? await Task.sleep(for: .milliseconds(10))
    }
    await fixture.connection.resume()
    // Long enough for a session to end or to open, were the tile started again.
    try? await Task.sleep(for: .milliseconds(100))
    let fresh = try #require(fixture.connection.grid)
    #expect(fresh.tiles.map(\.id) == ["cam1", "cam2", "cam3"] && fresh.tiles.first === tile)
    #expect(tile.view.phase == .connecting)
    #expect(fixture.record.opened.count == 1 && fixture.record.closes == 0)
    fixture.connection.signOut()
}

@MainActor @Test func aRefreshThatListsACameraLessClosesItsSessionAlone() async throws {
    let fixture = Fixture([.answer(200, three), .answer(200, withoutPorch)])
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    let tiles = grid.tiles
    for tile in tiles {
        grid.appeared(tile.id)
    }
    for _ in 0..<200 where fixture.record.opened.count < 3 {
        try? await Task.sleep(for: .milliseconds(10))
    }
    await fixture.connection.resume()
    for _ in 0..<200 where fixture.record.closes < 1 {
        try? await Task.sleep(for: .milliseconds(10))
    }
    // Long enough for another session to end or to open, were a tile that stays stopped.
    try? await Task.sleep(for: .milliseconds(100))
    let fresh = try #require(fixture.connection.grid)
    #expect(fresh.tiles.count == 2 && zip(fresh.tiles, tiles).allSatisfy { $0 === $1 })
    #expect(tiles.map(\.view.phase) == [.connecting, .connecting, .idle])
    #expect(fixture.record.opened.count == 3 && fixture.record.closes == 1)
    fixture.connection.signOut()
}

@MainActor @Test func aRefreshThatListsOtherCamerasKeepsASoundThatPlays() async throws {
    let fixture = Fixture([.answer(200, heard), .answer(200, wider)])
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    grid.appeared("cam6")
    let sound = try tileSound(of: "cam6", in: grid)
    sound.toggle()
    for _ in 0..<200 where fixture.record.opened.count < 2 {
        try? await Task.sleep(for: .milliseconds(10))
    }
    await fixture.connection.resume()
    // Long enough for a session to end or to open, were the sound started again.
    try? await Task.sleep(for: .milliseconds(100))
    let fresh = try #require(fixture.connection.grid)
    #expect(try tileSound(of: "cam6", in: fresh) === sound && sound.isOn)
    #expect(sound.view.phase == .connecting)
    #expect(fixture.session.takes == 1 && fixture.session.gives == 0)
    #expect(fixture.record.opened.count == 2 && fixture.record.closes == 0)
    fixture.connection.signOut()
}

@MainActor @Test func aGridThatItsConnectionClosedStartsNoTile() async throws {
    let fixture = Fixture()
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

/// Turns on the sound of the tile of the stream `kind` of `front` and gives the session it
/// opened.
@MainActor private func soundSession(
    in fixture: Fixture, of kind: StreamKind = .main
) async throws -> Record.Opened? {
    await fixture.connect()
    let tile = try #require(fixture.connection.tile(for: front, kind: kind))
    let sound = try #require(tile.sound)
    sound.toggle()
    for _ in 0..<200 where fixture.record.opened.isEmpty {
        try? await Task.sleep(for: .milliseconds(10))
    }
    sound.toggle()
    return fixture.record.opened.first
}

@MainActor @Test func theMainTileOfACameraWithSoundHasASound() async {
    let fixture = Fixture()
    await fixture.connect()
    #expect(fixture.connection.tile(for: front, kind: .main)?.sound != nil)
}

@MainActor @Test func theSubTileOfACameraWithSoundHasASoundThatIsOff() async throws {
    let fixture = Fixture()
    await fixture.connect()
    let tile = try #require(fixture.connection.tile(for: front, kind: .sub))
    #expect(tile.sound?.isOn == false)
}

@MainActor @Test func theSubTileOfACameraWithoutSoundHasNoSound() async throws {
    let fixture = Fixture()
    await fixture.connect()
    let tile = try #require(fixture.connection.tile(for: silent, kind: .sub))
    #expect(tile.sound == nil)
}

@MainActor @Test func aTileOfTheGridWhoseSoundIsOffOpensNoAudioFeed() async throws {
    let fixture = Fixture()
    let grid = try await shownGrid(of: fixture)
    for _ in 0..<200 where fixture.record.opened.isEmpty {
        try? await Task.sleep(for: .milliseconds(10))
    }
    // Long enough for a second session to open, were one started.
    try? await Task.sleep(for: .milliseconds(100))
    #expect(grid.tiles.map(\.view.phase) == [.connecting])
    #expect(
        fixture.record.opened.map(\.url) == ["wss://nvr.example:8443/api/streams/cam1/sub/live"])
    fixture.connection.signOut()
}

@MainActor @Test func theSoundOfATileOfTheGridOpensTheAudioFeedOfItsCamera() async throws {
    let fixture = Fixture()
    let opened = try await soundSession(in: fixture, of: .sub)
    #expect(opened?.url == "wss://nvr.example:8443/api/streams/cam1/audio/live")
}

@MainActor @Test func theSoundOfATileOfTheGridTakesTheAudioOfTheConnection() async throws {
    let fixture = Fixture()
    _ = try await soundSession(in: fixture, of: .sub)
    #expect(fixture.session.takes == 1 && fixture.session.gives == 1)
}

@MainActor @Test func theMainTileOfACameraWithoutSoundHasNoSound() async throws {
    let fixture = Fixture()
    await fixture.connect()
    let tile = try #require(fixture.connection.tile(for: silent, kind: .main))
    #expect(tile.sound == nil)
}

@MainActor @Test func theSoundOfATileOpensTheAudioFeedOfItsCamera() async throws {
    let fixture = Fixture()
    let opened = try await soundSession(in: fixture)
    #expect(opened?.url == "wss://nvr.example:8443/api/streams/cam1/audio/live")
}

@MainActor @Test func theSoundOfATileOpensItsFeedWithTheBearerOfTheConnection() async throws {
    let fixture = Fixture()
    let opened = try await soundSession(in: fixture)
    #expect(opened?.token == "sentinel-token")
}

@MainActor @Test func theSoundOfATileTakesTheAudioOfTheConnection() async throws {
    let fixture = Fixture()
    _ = try await soundSession(in: fixture)
    #expect(fixture.session.takes == 1)
}

/// The rate of the timebase that times the picture of `tile`.
@MainActor private func rate(of tile: LiveTile) throws -> Double {
    let layer = try #require(tile.layer as? AVSampleBufferDisplayLayer)
    return layer.sampleBufferRenderer.timebase.rate
}

@MainActor @Test func theClockOfAPictureIsStoppedBeforeItsFirstFrame() async throws {
    let fixture = Fixture()
    await fixture.connect()
    let tile = try #require(fixture.connection.tile(for: front, kind: .main))
    #expect(try rate(of: tile) == 0)
}

@MainActor @Test func theSoundOfATileRunsTheClockOfItsPicture() async throws {
    let sound: [LiveReceived] = [.message(LiveBytes.aacInit), .message(LiveBytes.syncFragment)]
    let fixture = Fixture(live: [sound])
    await fixture.connect()
    let tile = try #require(fixture.connection.tile(for: front, kind: .main))
    tile.sound?.toggle()
    for _ in 0..<200 where try rate(of: tile) == 0 {
        try? await Task.sleep(for: .milliseconds(10))
    }
    #expect(try rate(of: tile) == 1)
    tile.sound?.toggle()
}

@MainActor @Test func theSoundOfATileOfTheGridRunsTheClockOfItsPicture() async throws {
    let sound: [LiveReceived] = [.message(LiveBytes.aacInit), .message(LiveBytes.syncFragment)]
    let fixture = Fixture(live: [sound])
    await fixture.connect()
    let tile = try #require(fixture.connection.tile(for: front, kind: .sub))
    #expect(try rate(of: tile) == 0)
    tile.sound?.toggle()
    for _ in 0..<200 where try rate(of: tile) == 0 {
        try? await Task.sleep(for: .milliseconds(10))
    }
    #expect(try rate(of: tile) == 1)
    tile.sound?.toggle()
}

/// Whether the clock of the host times the picture of `tile`. It does while the synchronizer
/// of the view holds the renderer of the picture alone. The platform times a synchronizer
/// by the clock of the audio device from the moment it holds an audio renderer. No document
/// of the platform says so, and the test of a tile whose sound plays checks it.
@MainActor private func isTimedByTheHost(_ tile: LiveTile) throws -> Bool {
    let layer = try #require(tile.layer as? AVSampleBufferDisplayLayer)
    return layer.sampleBufferRenderer.timebase.sourceClock === CMClock.hostTimeClock
}

@MainActor @Test func aTileOfTheGridHoldsNoAudioRendererBeforeItsSoundPlays() async throws {
    let fixture = Fixture()
    await fixture.connect()
    let tile = try #require(fixture.connection.tile(for: front, kind: .sub))
    #expect(tile.sound != nil)
    #expect(try isTimedByTheHost(tile))
}

@MainActor @Test func aTileOfTheGridMakesItsAudioRendererOnceItsSoundPlays() async throws {
    let sound: [LiveReceived] = [.message(LiveBytes.aacInit), .message(LiveBytes.syncFragment)]
    let fixture = Fixture(live: [sound])
    await fixture.connect()
    let tile = try #require(fixture.connection.tile(for: front, kind: .sub))
    tile.sound?.toggle()
    for _ in 0..<200 where try isTimedByTheHost(tile) {
        try? await Task.sleep(for: .milliseconds(10))
    }
    #expect(try !isTimedByTheHost(tile))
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
    let fixture = Fixture()
    #expect(try await openedRecordings(of: fixture).camera == front)
}

@MainActor @Test func theRecordingsOfAConnectionAreAskedOfItsOrigin() async throws {
    let fixture = Fixture()
    _ = try await openedRecordings(of: fixture)
    // The events are asked for beside the segments, so either request may be the last.
    let asked = fixture.fetcher.sent.map(\.url)
    let segments = "https://nvr.example:8443/api/streams/cam1/main/segments?from="
    #expect(asked.contains { $0.hasPrefix(segments) })
}

@MainActor @Test func theRecordingsOfAConnectionAreAskedWithItsBearer() async throws {
    let fixture = Fixture()
    _ = try await openedRecordings(of: fixture)
    #expect(fixture.fetcher.sent.last?.token == "sentinel-token")
}

@MainActor @Test func theRecordingsOfAConnectionOpenOnTheHourBeforeThePresent() async throws {
    let fixture = Fixture()
    let before = Int64(Date().timeIntervalSince1970 * 1_000_000)
    let playback = try await openedRecordings(of: fixture)
    let after = Int64(Date().timeIntervalSince1970 * 1_000_000)
    #expect((before...after).contains(playback.choice.endUs) && playback.choice.length == .hour)
}

@MainActor @Test func aConnectionThatSignedOutClosesItsRecordings() async throws {
    let fixture = Fixture()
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
    let fixture = Fixture()
    _ = try await exported(of: fixture)
    let url = "https://nvr.example:8443/api/cameras/cam1/export.mp4?from=10000000&to=11000000"
    #expect(fixture.downloader.asked.map(\.url) == [url])
    #expect(fixture.downloader.asked.map(\.token) == ["sentinel-token"])
}

@MainActor @Test func theExportOfAConnectionIsKeptInItsDirectory() async throws {
    let fixture = Fixture()
    let playback = try await exported(of: fixture)
    guard case .done(let file) = playback.export.phase else {
        Issue.record("the export showed \(playback.export.phase)")
        return
    }
    #expect(file.path.hasPrefix(fixture.exports.path + "/"))
}

@MainActor @Test func aConnectionThatSignedOutKeepsNoExport() async throws {
    let fixture = Fixture()
    let playback = try await exported(of: fixture)
    fixture.connection.signOut()
    #expect(playback.export.phase == .idle)
    #expect(!FileManager.default.fileExists(atPath: fixture.exports.path))
}

@MainActor @Test func theStripOfAConnectionAsksItsKeyframesAtItsOriginWithItsBearer() async throws {
    let fixture = Fixture()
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

@MainActor @Test func aConnectionThatIsSignedOutMakesNoPlayback() {
    let fixture = Fixture()
    #expect(fixture.connection.playback(of: front) == nil)
}

@MainActor @Test func aRefusedConnectionMakesNoPlayback() async {
    let fixture = Fixture([.refused(401)])
    await fixture.connect()
    #expect(fixture.connection.playback(of: front) == nil)
}

@MainActor @Test func aTileOfTheGridOfAConnectionOffersNoPictureInPicture() async throws {
    let fixture = Fixture()
    await fixture.connect()
    let tile = try #require(fixture.connection.tile(for: front, kind: .sub))
    #expect(!tile.pictureInPicture.isOffered)
}

#if os(macOS)
    @MainActor @Test func aFocusedTileOfAConnectionOffersPictureInPictureOnAMac() async throws {
        let fixture = Fixture()
        await fixture.connect()
        let tile = try #require(fixture.connection.tile(for: front, kind: .main))
        #expect(tile.pictureInPicture.isOffered)
    }

    @MainActor @Test func thePlaybackOfAConnectionOffersPictureInPictureOnAMac() async throws {
        let fixture = Fixture()
        await fixture.connect()
        let playback = try #require(fixture.connection.playback(of: front))
        #expect(playback.pictureInPicture.isOffered)
    }
#endif

@MainActor @Test func theSearchOfAConnectionAsksAtItsOriginWithItsBearer() async throws {
    let fixture = Fixture()
    await fixture.connect()
    let discovery = try #require(fixture.connection.discovery())
    await discovery.search()
    let asked = try #require(fixture.fetcher.sent.last)
    #expect(asked.url == "https://nvr.example:8443/api/onvif/devices?wait_ms=3000")
    #expect(asked.token == "sentinel-token")
}

@MainActor @Test func aConnectionThatIsSignedOutMakesNoSearch() {
    let fixture = Fixture()
    #expect(fixture.connection.discovery() == nil)
}

/// A camera that the API added, as the fixture's daemon answers its addition.
private let garage = #"{"id":"cam8","name":"Garage","provisioned":true}"#

/// The camera list of the fixture's daemon once it has added the camera `garage`.
private let withGarage = """
    [{"id":"cam1","name":"Front","provisioned":true,"has_audio":true},
    {"id":"cam8","name":"Garage","provisioned":true,"has_audio":false}]
    """

/// The request that lists the cameras of the fixture's daemon.
private let listing = FakeFetcher.Sent(url: example + "api/cameras", token: "sentinel-token")

@MainActor @Test func aSignedOutConnectionHasNoFormToAddACamera() {
    let fixture = Fixture()
    #expect(fixture.connection.addCamera() == nil)
}

@MainActor @Test func aConnectionWithCamerasHasAFormToAddOne() async {
    let fixture = Fixture()
    await fixture.connect()
    let found = DiscoveredDevice(
        endpoint: "urn:uuid:1", host: "192.0.2.5", port: 8443, https: true, name: "Garage",
        hardware: nil, location: nil)
    #expect(fixture.connection.addCamera()?.device == nil)
    #expect(fixture.connection.addCamera(picking: found)?.device == found)
}

@MainActor @Test func aCameraAddedThroughTheFormIsListedAgain() async throws {
    let fixture = Fixture([.cameras, .answer(201, garage), .answer(200, withGarage)])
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
    #expect(fixture.connection.grid?.tiles.map(\.id) == ["cam1", "cam8"])
    #expect(fixture.connection.grid !== before)
}

@MainActor @Test func aRemovedCameraIsFollowedByTheListOfTheDaemon() async {
    let fixture = Fixture([.cameras, .answer(204, "")])
    await fixture.connect()
    let refusal = await fixture.connection.remove(front)
    let removing = FakeFetcher.Sent(
        url: example + "api/cameras/cam1", token: "sentinel-token", method: "DELETE")
    #expect(refusal == nil && fixture.fetcher.sent == [listing, removing, listing])
    #expect(fixture.connection.phase == .cameras([front]))
}

@MainActor @Test func aListFollowedByTheListAfterARemovalSetsNothing() async {
    let fetcher = HeldAnswerFetcher()
    let connection = Connection(
        fetcher: fetcher, store: MemoryStore(), probe: ScriptedProbe(), defaults: MemoryValues())
    let list = #"[{"id":"cam1","name":"Front","provisioned":true,"has_audio":true}]"#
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

@MainActor @Test func aSignOutThatTheKeychainRefusesStaysShownAfterARemoval() async {
    let fetcher = HeldAnswerFetcher()
    let store = MemoryStore()
    let connection = Connection(
        fetcher: fetcher, store: store, probe: ScriptedProbe(), defaults: MemoryValues())
    let list = #"[{"id":"cam1","name":"Front","provisioned":true,"has_audio":true}]"#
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

@MainActor @Test func aRemovalThatASignOutFollowedListsNothing() async {
    let fetcher = HeldAnswerFetcher()
    let connection = Connection(
        fetcher: fetcher, store: MemoryStore(), probe: ScriptedProbe(), defaults: MemoryValues())
    let list = #"[{"id":"cam1","name":"Front","provisioned":true,"has_audio":true}]"#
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
    let fixture = Fixture([.cameras, .answer(204, ""), .answer(200, "[]")])
    let grid = try await shownGrid(of: fixture)
    grid.focus("cam1")
    _ = await fixture.connection.remove(front)
    let fresh = try #require(fixture.connection.grid)
    #expect(fresh !== grid && grid.tiles.map(\.view.phase) == [.idle])
    #expect(grid.focused == nil && fresh.focused == nil)
}

@MainActor @Test func aRemovalThatTheDaemonRefusesLeavesTheListAsItIs() async throws {
    let fixture = Fixture([.cameras, .refused(403)])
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

@MainActor @Test func aRemovalThatIsNotAnsweredLeavesTheListAsItIs() async {
    let fixture = Fixture([.cameras, .failure(.timedOut)])
    await fixture.connect()
    // The refusal names the origin that was asked, whatever the field holds since.
    fixture.connection.originText = "https://other.example"
    let refusal = await fixture.connection.remove(front)
    #expect(refusal == .notAnswering(origin: example) && fixture.fetcher.sent.count == 2)
    #expect(fixture.connection.phase == .cameras([front]))
}

@MainActor @Test func aSignedOutConnectionRemovesNothing() async {
    let fixture = Fixture()
    let refusal = await fixture.connection.remove(front)
    #expect(refusal == nil && fixture.fetcher.sent.isEmpty)
}

@MainActor @Test func aCameraThatTheApiAddedMayBeRemoved() {
    #expect(front.isRemovable)
}

@MainActor @Test func aCameraOfTheConfigurationFileMayNotBeRemoved() {
    #expect(!silent.isRemovable)
}

@MainActor @Test func aCameraThatMayNotBeRemovedIsNotAskedToBe() async throws {
    let fixture = Fixture([.answer(200, three)])
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    let refusal = await fixture.connection.remove(silent)
    #expect(refusal == nil && fixture.fetcher.sent == [listing])
    #expect(fixture.connection.grid === grid && !fixture.connection.isRefreshing)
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
    let fixture = Fixture(live: [firstFrame])
    await fixture.connect()
    let tile = try #require(fixture.connection.tile(for: silent, kind: .main))
    #expect(try await runsOnAClock(tile))
}

@MainActor @Test func theFocusedViewOfACameraWithSoundHoldsItsPictureBeforeTheSound() async throws {
    let fixture = Fixture(live: [firstFrame])
    await fixture.connect()
    let tile = try #require(fixture.connection.tile(for: front, kind: .main))
    #expect(try await runsOnAClock(tile))
}

@MainActor @Test func aTileOfTheGridShowsItsPictureOnArrival() async throws {
    let fixture = Fixture(live: [firstFrame])
    await fixture.connect()
    let tile = try #require(fixture.connection.tile(for: silent, kind: .sub))
    #expect(try await !runsOnAClock(tile))
}

@MainActor @Test func aTileOfTheGridWhoseSoundIsOffShowsItsPictureOnArrival() async throws {
    let fixture = Fixture(live: [firstFrame])
    await fixture.connect()
    let tile = try #require(fixture.connection.tile(for: front, kind: .sub))
    #expect(try await !runsOnAClock(tile))
}

/// A camera list of `front`, a yard, and a porch, in that order.
private let three = """
    [{"id":"cam1","name":"Front","provisioned":true,"has_audio":true},
    {"id":"cam2","name":"Yard","provisioned":false,"has_audio":false},
    {"id":"cam3","name":"Porch","provisioned":false,"has_audio":false}]
    """

/// The list `three` without its porch.
private let withoutPorch = """
    [{"id":"cam1","name":"Front","provisioned":true,"has_audio":true},
    {"id":"cam2","name":"Yard","provisioned":false,"has_audio":false}]
    """

/// A camera list of `front` and four cameras after it.
private let five = """
    [{"id":"cam1","name":"Front","provisioned":true,"has_audio":true},
    {"id":"cam2","name":"Yard","provisioned":false,"has_audio":false},
    {"id":"cam3","name":"Porch","provisioned":false,"has_audio":false},
    {"id":"cam4","name":"Gate","provisioned":false,"has_audio":false},
    {"id":"cam5","name":"Shed","provisioned":false,"has_audio":false}]
    """

/// The origin of the daemon at `text`.
private func origin(_ text: String = example) throws -> ApiOrigin {
    try ApiOrigin.parse(text: text)
}

@MainActor @Test func theGridOfAConnectionStandsInTheOrderKeptForItsOrigin() async throws {
    let fixture = Fixture([.answer(200, three)])
    fixture.layouts.save(try GridFixture.layout(order: ["cam3", "cam1"]), for: try origin())
    await fixture.connect()
    #expect(fixture.connection.grid?.tiles.map(\.id) == ["cam3", "cam1", "cam2"])
}

@MainActor @Test func aConnectionWithNoLayoutKeptShowsTheOrderOfTheDaemon() async {
    let fixture = Fixture([.answer(200, three)])
    await fixture.connect()
    #expect(fixture.connection.grid?.tiles.map(\.id) == ["cam1", "cam2", "cam3"])
    #expect(fixture.connection.grid?.layout == CameraLayout() && fixture.layouts.saves == 0)
}

@MainActor @Test func theLayoutOfOneOriginDoesNotArrangeTheGridOfAnother() async throws {
    let fixture = Fixture([.answer(200, three)])
    let other = try origin("https://other.example")
    fixture.layouts.save(try GridFixture.layout(order: ["cam3"]), for: other)
    await fixture.connect()
    #expect(fixture.connection.grid?.tiles.map(\.id) == ["cam1", "cam2", "cam3"])
}

@MainActor @Test func aChangeOfTheLayoutIsKeptForTheOriginOfTheConnection() async throws {
    let fixture = Fixture([.answer(200, three)])
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    grid.moveCameras(fromOffsets: [2], toOffset: 0)
    let kept = fixture.layouts.layout(for: try origin())
    #expect(fixture.layouts.saves == 1 && kept == grid.layout && kept != CameraLayout())
    #expect(fixture.layouts.layout(for: try origin("https://other.example")) == CameraLayout())
}

@MainActor @Test func aCameraListThatArrivesAgainKeepsTheLayout() async throws {
    let fixture = Fixture([.answer(200, three), .answer(200, five)])
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    grid.moveCameras(fromOffsets: [2], toOffset: 0)
    grid.put("cam2", in: try grid.addGroup(named: "Outside"))
    await fixture.connection.resume()
    let fresh = try #require(fixture.connection.grid)
    #expect(fresh !== grid && fresh.layout == grid.layout)
    #expect(fresh.tiles.map(\.id) == ["cam3", "cam1", "cam2", "cam4", "cam5"])
    #expect(fresh.openable.map(\.name) == ["Outside"])
}

@MainActor @Test func aSignOutKeepsTheLayoutOfTheOrigin() async throws {
    let fixture = Fixture([.answer(200, three), .answer(200, three)])
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    grid.moveCameras(fromOffsets: [2], toOffset: 0)
    let kept = grid.layout
    fixture.connection.signOut()
    let after = fixture.layouts.layout(for: try origin())
    #expect(after == kept && kept != CameraLayout())
    await fixture.connect()
    #expect(fixture.connection.grid?.tiles.map(\.id) == ["cam3", "cam1", "cam2"])
}

@MainActor @Test func aConnectionGivenNoStoreKeepsItsLayoutsInItsDefaults() async throws {
    let fixture = Fixture()
    let connection = Connection(
        fetcher: fixture.fetcher, store: fixture.store, probe: fixture.probe,
        defaults: fixture.defaults)
    connection.originText = example
    await connection.connect(bearerText: "sentinel-token")
    let grid = try #require(connection.grid)
    try grid.addGroup(named: "Outside")
    let kept = DefaultsLayoutStore(defaults: fixture.defaults).layout(for: try origin())
    #expect(kept == grid.layout && kept.groups.map(\.name) == ["Outside"])
    connection.signOut()
}

/// The grid of a connected `fixture` with a group of `front` that is open, and the view of
/// `front` in that group.
@MainActor private func openedGroup(of fixture: Fixture) async throws -> (LiveGrid, LiveTile) {
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    let id = try grid.addGroup(named: "Outside")
    grid.put("cam1", in: id)
    grid.openGroup(id)
    return (grid, try #require(grid.group?.tiles.first))
}

/// Brings the view of `front` in the open group of `grid` on screen, and gives the session
/// that it opened.
@MainActor private func groupSession(
    of grid: LiveGrid, in fixture: Fixture
) async throws -> Record.Opened? {
    grid.appeared("cam1", in: try #require(grid.group?.id))
    for _ in 0..<200 where fixture.record.opened.isEmpty {
        try? await Task.sleep(for: .milliseconds(10))
    }
    return fixture.record.opened.first
}

@MainActor @Test func aGroupOfAFewCamerasOfAConnectionPlaysTheMainStreamOfEach() async throws {
    let fixture = Fixture()
    let (grid, view) = try await openedGroup(of: fixture)
    #expect(view.camera == front && view.kind == .main)
    let opened = try await groupSession(of: grid, in: fixture)
    #expect(opened?.url == "wss://nvr.example:8443/api/streams/cam1/main/live")
    #expect(opened?.token == "sentinel-token")
    fixture.connection.signOut()
}

@MainActor @Test func aGroupOfFiveCamerasOfAConnectionPlaysTheSubStreamOfEach() async throws {
    let fixture = Fixture([.answer(200, five)])
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    let id = try grid.addGroup(named: "All")
    for camera in grid.cameras {
        grid.put(camera.id, in: id)
    }
    grid.openGroup(id)
    #expect(grid.group?.tiles.map(\.kind) == [.sub, .sub, .sub, .sub, .sub])
    let opened = try await groupSession(of: grid, in: fixture)
    #expect(opened?.url == "wss://nvr.example:8443/api/streams/cam1/sub/live")
    fixture.connection.signOut()
}

@MainActor @Test func aViewOfAGroupOfAConnectionOffersNoPictureInPicture() async throws {
    let fixture = Fixture()
    let (_, view) = try await openedGroup(of: fixture)
    #expect(view.kind == .main && !view.pictureInPicture.isOffered)
}

@MainActor @Test func aViewOfAGroupOfAConnectionKeepsNoAudioForAPictureThatFloats() async throws {
    let fixture = Fixture()
    let (grid, view) = try await openedGroup(of: fixture)
    _ = try await groupSession(of: grid, in: fixture)
    #expect(view.view.phase == .connecting && !view.pictureInPicture.isOpen)
    #expect(fixture.session.holds == 0)
    fixture.connection.signOut()
}

@MainActor @Test func aViewOfAGroupOfAConnectionHasTheSoundOfItsCameraWhichIsOff() async throws {
    let fixture = Fixture()
    let (grid, view) = try await openedGroup(of: fixture)
    _ = try await groupSession(of: grid, in: fixture)
    // Long enough for a second session to open, were the sound started.
    try? await Task.sleep(for: .milliseconds(100))
    #expect(view.sound?.isOn == false && fixture.session.takes == 0)
    #expect(
        fixture.record.opened.map(\.url) == ["wss://nvr.example:8443/api/streams/cam1/main/live"])
    fixture.connection.signOut()
}

@MainActor @Test func theSoundOfAViewOfAGroupOpensTheAudioFeedOfItsCamera() async throws {
    let fixture = Fixture()
    let (grid, view) = try await openedGroup(of: fixture)
    _ = try await groupSession(of: grid, in: fixture)
    view.sound?.toggle()
    for _ in 0..<200 where fixture.record.opened.count < 2 {
        try? await Task.sleep(for: .milliseconds(10))
    }
    #expect(
        fixture.record.opened.map(\.url).last
            == "wss://nvr.example:8443/api/streams/cam1/audio/live")
    #expect(fixture.session.takes == 1)
    fixture.connection.signOut()
    #expect(fixture.session.gives == 1)
}

@MainActor @Test func aSignOutStopsTheViewsOfAnOpenGroup() async throws {
    let fixture = Fixture()
    let (grid, view) = try await openedGroup(of: fixture)
    _ = try await groupSession(of: grid, in: fixture)
    fixture.connection.signOut()
    #expect(view.view.phase == .idle && grid.group == nil)
}

@MainActor @Test func aViewOfAGroupOnTheMainStreamHoldsItsPicture() async throws {
    let fixture = Fixture(live: [firstFrame])
    await fixture.connect()
    let view = try #require(fixture.connection.groupView(for: front, kind: .main))
    #expect(try await runsOnAClock(view))
}

@MainActor @Test func aViewOfAGroupOnTheSubStreamShowsItsPictureOnArrival() async throws {
    let fixture = Fixture(live: [firstFrame])
    await fixture.connect()
    let view = try #require(fixture.connection.groupView(for: front, kind: .sub))
    #expect(try await !runsOnAClock(view))
}

@MainActor @Test func aConnectionThatIsSignedOutMakesNoViewOfAGroup() {
    let fixture = Fixture()
    #expect(fixture.connection.groupView(for: front, kind: .main) == nil)
}

// What a list made again keeps of the grid before it.

/// A camera list of `front`, a drive that has sound too, and a yard that has none.
private let heard = """
    [{"id":"cam1","name":"Front","provisioned":true,"has_audio":true},
    {"id":"cam6","name":"Drive","provisioned":true,"has_audio":true},
    {"id":"cam2","name":"Yard","provisioned":false,"has_audio":false}]
    """

/// The list `heard` with a porch after it, a camera that no test of these turns on or
/// groups. A list that is asked for again and answers with it differs from `heard`, so the
/// grid is made again.
private let wider = """
    [{"id":"cam1","name":"Front","provisioned":true,"has_audio":true},
    {"id":"cam6","name":"Drive","provisioned":true,"has_audio":true},
    {"id":"cam2","name":"Yard","provisioned":false,"has_audio":false},
    {"id":"cam3","name":"Porch","provisioned":false,"has_audio":false}]
    """

/// The drive of the list `heard`. The API added it, so it may be removed.
private let drive = Camera(id: "cam6", name: "Drive", provisioned: true, hasAudio: true)

/// Keeps a layout for the origin of `fixture` with one group, of the cameras `ids`, and
/// gives the identity of the group.
@MainActor private func keptGroup(of ids: [String], in fixture: Fixture) throws -> UUID {
    var layout = CameraLayout()
    let id = try layout.addGroup(named: "Outside")
    for camera in ids {
        layout.put(camera, in: id)
    }
    fixture.layouts.save(layout, for: try origin())
    return id
}

/// The sound of the tile of the camera `id` of `grid`.
@MainActor private func tileSound(of id: String, in grid: LiveGrid) throws -> SoundSwitch {
    try #require(grid.tiles.first { $0.id == id }?.sound)
}

/// The ids of the tiles of `grid` whose sounds are on.
@MainActor private func tilesThatAreOn(in grid: LiveGrid) -> [String] {
    grid.tiles.filter { $0.sound?.isOn == true }.map(\.id)
}

@MainActor @Test func aListMadeAgainKeepsTheSoundsThatWereOn() async throws {
    let fixture = Fixture([.answer(200, heard), .answer(200, wider)])
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    try tileSound(of: "cam6", in: grid).toggle()
    await fixture.connection.resume()
    let fresh = try #require(fixture.connection.grid)
    #expect(fresh !== grid && tilesThatAreOn(in: grid).isEmpty)
    #expect(try tileSound(of: "cam6", in: fresh).isOn && !tileSound(of: "cam1", in: fresh).isOn)
}

@MainActor @Test func aListMadeAgainKeepsTheOpenGroup() async throws {
    let fixture = Fixture([.answer(200, heard), .answer(200, wider)])
    let id = try keptGroup(of: ["cam6", "cam2"], in: fixture)
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    grid.openGroup(id)
    await fixture.connection.resume()
    let fresh = try #require(fixture.connection.grid)
    #expect(fresh !== grid && grid.group == nil)
    #expect(fresh.group?.id == id && fresh.group?.tiles.map(\.id) == ["cam6", "cam2"])
}

@MainActor @Test func aListMadeAgainKeepsASoundThatWasTurnedOnInAGroup() async throws {
    let fixture = Fixture([.answer(200, heard), .answer(200, wider)])
    let id = try keptGroup(of: ["cam6", "cam1"], in: fixture)
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    try tileSound(of: "cam1", in: grid).toggle()
    grid.openGroup(id)
    for view in grid.group?.tiles ?? [] {
        view.sound?.toggle()
    }
    await fixture.connection.resume()
    let fresh = try #require(fixture.connection.grid)
    let views = try #require(fresh.group?.tiles)
    #expect(fresh !== grid && views.filter { $0.sound?.isOn == true }.map(\.id) == ["cam6"])
}

@MainActor @Test func aRefusalBetweenTwoListsLosesNothingThatTheGridShowed() async throws {
    let fixture = Fixture([.answer(200, heard), .failure(.timedOut), .answer(200, heard)])
    let id = try keptGroup(of: ["cam6", "cam2"], in: fixture)
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    try tileSound(of: "cam6", in: grid).toggle()
    grid.openGroup(id)
    await fixture.connection.resume()
    #expect(fixture.connection.phase == .refused(.notAnswering(origin: example)))
    #expect(fixture.connection.grid == nil)
    await fixture.connection.resume()
    let fresh = try #require(fixture.connection.grid)
    #expect(fresh.group?.id == id && tilesThatAreOn(in: fresh) == ["cam6"])
}

@MainActor @Test func aSignOutForgetsWhatTheGridShowed() async throws {
    let fixture = Fixture([.answer(200, heard), .answer(200, heard)])
    let id = try keptGroup(of: ["cam6", "cam2"], in: fixture)
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    try tileSound(of: "cam6", in: grid).toggle()
    grid.openGroup(id)
    fixture.connection.signOut()
    await fixture.connect()
    let fresh = try #require(fixture.connection.grid)
    #expect(fresh.tiles.map(\.id) == ["cam1", "cam6", "cam2"])
    #expect(tilesThatAreOn(in: fresh).isEmpty && fresh.group == nil)
}

@MainActor @Test func aConnectionToAnotherOriginForgetsWhatTheGridShowed() async throws {
    let fixture = Fixture([.answer(200, heard), .refused(401), .answer(200, heard)])
    let id = try keptGroup(of: ["cam6", "cam2"], in: fixture)
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    try tileSound(of: "cam6", in: grid).toggle()
    grid.openGroup(id)
    await fixture.connect(to: "https://other.example")
    #expect(fixture.connection.grid == nil)
    await fixture.connect()
    let fresh = try #require(fixture.connection.grid)
    #expect(tilesThatAreOn(in: fresh).isEmpty && fresh.group == nil)
}

@MainActor @Test func theGridOfAnotherOriginShowsNothingOfTheGridBeforeIt() async throws {
    let fixture = Fixture([.answer(200, heard), .answer(200, heard)])
    let id = try keptGroup(of: ["cam6", "cam2"], in: fixture)
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    try tileSound(of: "cam6", in: grid).toggle()
    grid.openGroup(id)
    let other = "https://other.example"
    fixture.layouts.save(fixture.layouts.layout(for: try origin()), for: try origin(other))
    await fixture.connect(to: other)
    let fresh = try #require(fixture.connection.grid)
    #expect(fresh.tiles.map(\.id) == ["cam1", "cam6", "cam2"] && fresh.layout == grid.layout)
    #expect(tilesThatAreOn(in: fresh).isEmpty && fresh.group == nil)
}

@MainActor @Test func aSoundOfACameraThatTheNextListLacksIsLeftOut() async throws {
    let fixture = Fixture([.answer(200, heard)])
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    try tileSound(of: "cam1", in: grid).toggle()
    try tileSound(of: "cam6", in: grid).toggle()
    await fixture.connection.resume()
    let fresh = try #require(fixture.connection.grid)
    #expect(fresh.tiles.map(\.id) == ["cam1"] && tilesThatAreOn(in: fresh) == ["cam1"])
}

@MainActor @Test func aGroupThatShowsNoCameraOfTheNextListIsNotOpened() async throws {
    let fixture = Fixture([.answer(200, heard)])
    let id = try keptGroup(of: ["cam6", "cam2"], in: fixture)
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    grid.openGroup(id)
    #expect(grid.group?.id == id)
    await fixture.connection.resume()
    let fresh = try #require(fixture.connection.grid)
    #expect(fresh.tiles.map(\.id) == ["cam1"] && fresh.group == nil)
}

@MainActor @Test func aRemovalOfACameraFocusedInAGroupShowsTheGroupAgain() async throws {
    let fixture = Fixture([.answer(200, heard), .answer(204, ""), .answer(200, three)])
    let id = try keptGroup(of: ["cam6", "cam2"], in: fixture)
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    grid.openGroup(id)
    grid.focus("cam6")
    #expect(grid.focused?.camera == drive)
    _ = await fixture.connection.remove(drive)
    let fresh = try #require(fixture.connection.grid)
    #expect(fresh !== grid && fresh.focused == nil)
    #expect(fresh.group?.id == id && fresh.group?.tiles.map(\.id) == ["cam2"])
}

@MainActor @Test func aListMadeTwiceShowsWhatTheGridBeforeItShowedLast() async throws {
    let fixture = Fixture([.answer(200, heard), .answer(200, wider), .answer(200, heard)])
    let id = try keptGroup(of: ["cam6", "cam2"], in: fixture)
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    try tileSound(of: "cam6", in: grid).toggle()
    grid.openGroup(id)
    await fixture.connection.resume()
    let fresh = try #require(fixture.connection.grid)
    #expect(fresh.showing == LiveGrid.Showing(group: id, sounding: ["cam6"]))
    fresh.leaveGroup()
    try tileSound(of: "cam6", in: fresh).toggle()
    try tileSound(of: "cam1", in: fresh).toggle()
    await fixture.connection.resume()
    let third = try #require(fixture.connection.grid)
    #expect(fresh !== grid && third !== fresh)
    #expect(third.showing == LiveGrid.Showing(group: nil, sounding: ["cam1"]))
}

@MainActor @Test func anOriginRefusedBeforeAnyRequestLosesNothingThatTheGridShowed() async throws {
    let fixture = Fixture([.answer(200, heard), .answer(200, heard), .answer(200, heard)])
    let id = try keptGroup(of: ["cam6", "cam2"], in: fixture)
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    try tileSound(of: "cam6", in: grid).toggle()
    grid.openGroup(id)
    // Another origin with no bearer kept and none typed is refused before any request.
    await fixture.connect(to: "https://other.example", bearer: "")
    #expect(fixture.connection.phase == .refused(.bearerEmpty))
    #expect(fixture.connection.grid == nil && fixture.fetcher.sent.count == 1)
    await fixture.connect()
    let fresh = try #require(fixture.connection.grid)
    #expect(fresh.showing == LiveGrid.Showing(group: id, sounding: ["cam6"]))
    // A text that is no origin is refused the same way.
    await fixture.connect(to: "not an origin")
    #expect(fixture.connection.grid == nil && fixture.fetcher.sent.count == 2)
    await fixture.connect()
    let third = try #require(fixture.connection.grid)
    #expect(third.showing == LiveGrid.Showing(group: id, sounding: ["cam6"]))
}

// A refresh: a list asked for again while the list of that origin is shown, with its bearer.

/// The camera list of `front` alone, as the daemon answers it.
private let frontAlone = #"[{"id":"cam1","name":"Front","provisioned":true,"has_audio":true}]"#

/// A connection whose fetcher holds each answer until a test gives it, over sessions that
/// wait.
@MainActor
private struct HeldFixture {
    let fetcher = HeldAnswerFetcher()
    let connection: Connection

    init() {
        connection = Connection(
            fetcher: fetcher, store: MemoryStore(), probe: ScriptedProbe(),
            defaults: MemoryValues(),
            sockets: ScriptedSockets([], record: Record(), held: true),
            session: CountingSession())
    }

    /// The answer of a daemon that lists the cameras of the JSON `body`.
    static func list(_ body: String) -> Received {
        Received(
            head: AnswerHead(
                status: 200, contentType: "application/json",
                finalUrl: example + "api/cameras"),
            body: Data(body.utf8))
    }

    /// Answers the request that was asked last with `received`.
    func answer(with received: Received) {
        fetcher.answer(at: fetcher.sent.count - 1, with: received)
    }

    /// Connects to the example origin, answers with the list of `front`, and gives the grid
    /// of that list.
    func listed() async throws -> LiveGrid {
        connection.originText = example
        let connecting = Task { await connection.connect(bearerText: "sentinel-token") }
        await fetcher.waitUntilEntered()
        answer(with: Self.list(frontAlone))
        await connecting.value
        return try #require(connection.grid)
    }

    /// Asks for the list again, and gives the task of it once its request waits.
    func refresh() async -> Task<Void, Never> {
        let refreshing = Task { await connection.resume() }
        await fetcher.waitUntilEntered()
        return refreshing
    }
}

@MainActor @Test func aRefreshThatListsTheSameCamerasKeepsItsGrid() async throws {
    let fixture = Fixture()
    let grid = try await shownGrid(of: fixture)
    for _ in 0..<200 where fixture.record.opened.isEmpty {
        try? await Task.sleep(for: .milliseconds(10))
    }
    await fixture.connection.resume()
    // Long enough for a session to end or to open, were the grid made again.
    try? await Task.sleep(for: .milliseconds(100))
    #expect(fixture.fetcher.sent == [listing, listing])
    #expect(fixture.connection.grid === grid && grid.tiles.map(\.view.phase) == [.connecting])
    #expect(fixture.record.opened.count == 1 && fixture.record.closes == 0)
    fixture.connection.signOut()
}

@MainActor @Test func aRefreshThatListsTheSameCamerasKeepsTheFocus() async throws {
    let fixture = Fixture()
    let grid = try await shownGrid(of: fixture)
    grid.focus("cam1")
    let focused = try #require(grid.focused)
    await fixture.connection.resume()
    #expect(fixture.connection.grid?.focused === focused && focused.view.phase == .connecting)
    fixture.connection.signOut()
}

@MainActor @Test func aRefreshThatListsTheSameCamerasKeepsTheOpenGroup() async throws {
    let fixture = Fixture([.answer(200, heard), .answer(200, heard)])
    let id = try keptGroup(of: ["cam6", "cam2"], in: fixture)
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    grid.openGroup(id)
    let views = try #require(grid.group?.tiles)
    await fixture.connection.resume()
    let after = try #require(fixture.connection.grid?.group)
    #expect(after.id == id && after.tiles.count == 2)
    #expect(zip(after.tiles, views).allSatisfy { $0 === $1 })
}

@MainActor @Test func aRefreshThatListsTheSameCamerasKeepsASoundThatIsOn() async throws {
    let fixture = Fixture([.answer(200, heard), .answer(200, heard)])
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    let sound = try tileSound(of: "cam6", in: grid)
    sound.toggle()
    await fixture.connection.resume()
    let after = try #require(fixture.connection.grid)
    #expect(try tileSound(of: "cam6", in: after) === sound && sound.isOn)
    #expect(tilesThatAreOn(in: after) == ["cam6"])
    fixture.connection.signOut()
}

@MainActor @Test func aRefreshThatListsTheSameCamerasKeepsTheOpenRecordings() async throws {
    let fixture = Fixture()
    await fixture.connect()
    let grid = try #require(fixture.connection.grid)
    grid.openRecordings(of: "cam1")
    let playback = try #require(grid.playback)
    await fixture.connection.resume()
    #expect(fixture.connection.grid?.playback === playback)
    fixture.connection.signOut()
}

@MainActor @Test func aHandoffOfTheOriginShownWithItsBearerKeepsTheGrid() async throws {
    let fixture = Fixture()
    let grid = try await shownGrid(of: fixture)
    let directory = try handoff(bearer: "sentinel-token")
    defer { try? FileManager.default.removeItem(at: directory) }
    await fixture.connection.adopt(handoffIn: directory)
    #expect(fixture.fetcher.sent == [listing, listing])
    #expect(fixture.connection.grid === grid && grid.tiles.map(\.view.phase) == [.connecting])
    fixture.connection.signOut()
}

@MainActor @Test func theListStaysWhileARefreshWaitsForItsAnswer() async throws {
    let fixture = HeldFixture()
    let grid = try await fixture.listed()
    let refreshing = await fixture.refresh()
    #expect(fixture.connection.phase == .cameras([front]) && fixture.connection.grid === grid)
    fixture.answer(with: HeldFixture.list(frontAlone))
    await refreshing.value
}

@MainActor @Test func aRefreshIsUnderWayUntilItsAnswerIsTaken() async throws {
    let fixture = HeldFixture()
    _ = try await fixture.listed()
    #expect(!fixture.connection.isRefreshing)
    let refreshing = await fixture.refresh()
    #expect(fixture.connection.isRefreshing)
    fixture.answer(with: HeldFixture.list(frontAlone))
    await refreshing.value
    #expect(!fixture.connection.isRefreshing)
}

@MainActor @Test func aFirstListIsNoRefresh() async {
    let fixture = HeldFixture()
    fixture.connection.originText = example
    let connecting = Task { await fixture.connection.connect(bearerText: "sentinel-token") }
    await fixture.fetcher.waitUntilEntered()
    #expect(fixture.connection.phase == .connecting && !fixture.connection.isRefreshing)
    fixture.answer(with: HeldFixture.list(frontAlone))
    await connecting.value
}

@MainActor @Test func aRefreshThatListsOtherCamerasIsNoLongerUnderWay() async throws {
    let fixture = HeldFixture()
    let grid = try await fixture.listed()
    let refreshing = await fixture.refresh()
    #expect(fixture.connection.isRefreshing)
    fixture.answer(with: HeldFixture.list(three))
    await refreshing.value
    #expect(!fixture.connection.isRefreshing && fixture.connection.grid !== grid)
}

@MainActor @Test func aRefreshThatFailsShowsTheRefusalWithNoRefreshUnderWay() async throws {
    let fixture = HeldFixture()
    let grid = try await fixture.listed()
    grid.appeared("cam1")
    let refreshing = await fixture.refresh()
    #expect(fixture.connection.isRefreshing && grid.tiles.map(\.view.phase) == [.connecting])
    fixture.answer(
        with: Received(
            head: AnswerHead(
                status: 401, contentType: "application/json",
                finalUrl: example + "api/cameras"),
            body: Data(#"{"error":"no"}"#.utf8)))
    await refreshing.value
    let text = "listing the cameras failed with 401 Unauthorized: no"
    #expect(fixture.connection.phase == .refused(.bearerRefused(text)))
    #expect(fixture.connection.grid == nil && grid.tiles.map(\.view.phase) == [.idle])
    #expect(!fixture.connection.isRefreshing)
}

@MainActor @Test func aRefreshThatFailsAsNotConnectedShowsTheWait() async throws {
    let fetcher = FakeFetcher([.cameras, .failure(.notConnectedToInternet)])
    let probe = HeldProbe()
    let connection = Connection(
        fetcher: fetcher, store: MemoryStore(), probe: probe, defaults: MemoryValues(),
        sockets: ScriptedSockets([], record: Record(), held: true), session: CountingSession())
    connection.originText = example
    await connection.connect(bearerText: "sentinel-token")
    let grid = try #require(connection.grid)
    let refreshing = Task { await connection.resume() }
    await probe.waitUntilEntered()
    #expect(connection.phase == .waitingForLocalNetwork && connection.grid == nil)
    #expect(!connection.isRefreshing)
    probe.release(.reached)
    await refreshing.value
    let fresh = try #require(connection.grid)
    #expect(connection.phase == .cameras([front]) && fresh !== grid)
}

@MainActor @Test func theOriginShownWithAnotherBearerConnectsAfresh() async throws {
    let fixture = HeldFixture()
    let grid = try await fixture.listed()
    let connecting = Task { await fixture.connection.connect(bearerText: "another-token") }
    await fixture.fetcher.waitUntilEntered()
    #expect(fixture.connection.phase == .connecting && fixture.connection.grid == nil)
    #expect(!fixture.connection.isRefreshing)
    fixture.answer(with: HeldFixture.list(frontAlone))
    await connecting.value
    let fresh = try #require(fixture.connection.grid)
    #expect(fresh !== grid && fixture.fetcher.sent.map(\.token).last == "another-token")
}

@MainActor @Test func aRefreshThatASignOutFollowsIsNoLongerUnderWay() async throws {
    let fixture = HeldFixture()
    _ = try await fixture.listed()
    let refreshing = await fixture.refresh()
    #expect(fixture.connection.isRefreshing)
    fixture.connection.signOut()
    #expect(!fixture.connection.isRefreshing && fixture.connection.grid == nil)
    fixture.answer(with: HeldFixture.list(frontAlone))
    await refreshing.value
    #expect(fixture.connection.phase == .signedOut && fixture.connection.grid == nil)
    #expect(!fixture.connection.isRefreshing)
}

@MainActor @Test func aRefreshThatARefusalFollowsIsNoLongerUnderWay() async throws {
    let fixture = HeldFixture()
    _ = try await fixture.listed()
    let refreshing = await fixture.refresh()
    #expect(fixture.connection.isRefreshing)
    // A text that is no origin is refused before any request.
    fixture.connection.originText = "not an origin"
    await fixture.connection.connect(bearerText: "")
    #expect(!fixture.connection.isRefreshing && fixture.connection.grid == nil)
    fixture.answer(with: HeldFixture.list(frontAlone))
    await refreshing.value
    #expect(!fixture.connection.isRefreshing && fixture.connection.grid == nil)
}

@MainActor @Test func aRefreshThatAnotherFollowsLeavesThatOneUnderWay() async throws {
    let fixture = HeldFixture()
    let grid = try await fixture.listed()
    let first = await fixture.refresh()
    let second = await fixture.refresh()
    fixture.fetcher.answer(at: 1, with: HeldFixture.list("[]"))
    await first.value
    #expect(fixture.connection.isRefreshing && fixture.connection.grid === grid)
    fixture.fetcher.answer(at: 2, with: HeldFixture.list(frontAlone))
    await second.value
    #expect(!fixture.connection.isRefreshing && fixture.connection.grid === grid)
}

@MainActor @Test func theListStaysWhileTheListAfterARemovalWaits() async throws {
    let fixture = HeldFixture()
    let grid = try await fixture.listed()
    let removing = Task { await fixture.connection.remove(front) }
    await fixture.fetcher.waitUntilEntered()
    fixture.answer(
        with: Received(
            head: AnswerHead(
                status: 204, contentType: nil, finalUrl: example + "api/cameras/cam1"),
            body: nil))
    await fixture.fetcher.waitUntilEntered()
    #expect(fixture.connection.phase == .cameras([front]) && fixture.connection.grid === grid)
    #expect(fixture.connection.isRefreshing)
    fixture.answer(with: HeldFixture.list("[]"))
    _ = await removing.value
    #expect(fixture.connection.phase == .cameras([]) && fixture.connection.grid !== grid)
}

@MainActor @Test func aListAfterARefusalIsNoRefresh() async throws {
    let fixture = HeldFixture()
    _ = try await fixture.listed()
    let refused = await fixture.refresh()
    fixture.answer(
        with: Received(
            head: AnswerHead(
                status: 401, contentType: "application/json",
                finalUrl: example + "api/cameras"),
            body: Data(#"{"error":"no"}"#.utf8)))
    await refused.value
    let connecting = await fixture.refresh()
    #expect(fixture.connection.phase == .connecting && !fixture.connection.isRefreshing)
    fixture.answer(with: HeldFixture.list(frontAlone))
    await connecting.value
    #expect(fixture.connection.phase == .cameras([front]))
}
