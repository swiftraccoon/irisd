import Foundation
import IrisFFI
import Synchronization
import Testing

@testable import IrisKit

/// The bearer of every session of these tests.
private let bearer = Bearer("sentinel-token")!

/// The limit of a message of a live feed.
private let limit = Int(liveMessageBytes())

/// What a session to a fixture that plays `steps` receives, up to `count` times.
private func received(_ steps: [LiveStep], count: Int = 1) async throws -> [LiveReceived] {
    let fixture = try await LiveFixture(steps)
    defer { fixture.stop() }
    let socket = LiveSockets().socket(to: fixture.url, bearer: bearer)
    var all: [LiveReceived] = []
    for _ in 0..<count {
        all.append(await socket.receive())
    }
    socket.close()
    return all
}

/// What a session receives from a server that answers its handshake with `reply`.
private func refused(_ reply: Reply) async throws -> (LiveReceived, FixtureServer) {
    let server = try await FixtureServer(reply)
    let url = "ws://127.0.0.1:\(server.port)/api/streams/cam1/audio/live"
    let socket = LiveSockets().socket(to: url, bearer: bearer)
    let end = await socket.receive()
    socket.close()
    return (end, server)
}

/// An error of `domain` with `code`.
private func error(_ domain: String, _ code: Int) -> NSError {
    NSError(domain: domain, code: code)
}

/// The value of `call`, or nothing when five seconds pass before it gives one.
private func bounded<T: Sendable>(_ call: @escaping @Sendable () async -> T) async -> T? {
    let settled = Mutex(false)
    return await withTaskGroup(of: Optional<T>.self) { group in
        group.addTask {
            await withCheckedContinuation { continuation in
                let job = Task {
                    let value = await call()
                    let first = settled.withLock { held in
                        defer { held = true }
                        return !held
                    }
                    if first { continuation.resume(returning: value) }
                }
                let timer = Task {
                    try? await Task.sleep(for: .seconds(5))
                    let first = settled.withLock { held in
                        defer { held = true }
                        return !held
                    }
                    if first { continuation.resume(returning: nil) }
                }
                _ = (job, timer)
            }
        }
        let result = await group.next()
        group.cancelAll()
        return result ?? nil
    }
}

/// Waits until a session of this process hears its first message within a third of `limit`,
/// and for ten seconds at most.
///
/// A test whose session must hear from its fixture inside a limit of silence waits so first.
/// The limit of a session runs from its first `receive()`, so it covers the handshake. The
/// tests of a run start together, and many of them open a connection at once. In an iOS
/// simulator the handshake of a session can then outlast a limit of 300 milliseconds. Such a
/// session ends as silent before its fixture sees it, which is not what the test is about.
private func unhurried(within limit: Duration) async throws {
    let begun = ContinuousClock.now
    while ContinuousClock.now - begun < .seconds(10) {
        let fixture = try await LiveFixture([.binary(3)])
        defer { fixture.stop() }
        let socket = LiveSockets().socket(to: fixture.url, bearer: bearer)
        let asked = ContinuousClock.now
        let first = await socket.receive()
        let took = ContinuousClock.now - asked
        socket.close()
        if first == .message(Data(count: 3)), took < limit / 3 {
            return
        }
    }
}

@Test func aSessionThatHearsNothingAfterItsHandshakeFails() async throws {
    let fixture = try await LiveFixture([])
    defer { fixture.stop() }
    let socket = LiveSockets(silence: .milliseconds(300)).socket(to: fixture.url, bearer: bearer)
    let begun = ContinuousClock.now
    let got = await bounded { await socket.receive() }
    guard let got else {
        Issue.record("the receive did not end within five seconds")
        return
    }
    #expect(got == .ended(.failed, "nothing arrived for 300 milliseconds"))
    #expect(ContinuousClock.now - begun >= .milliseconds(300))
}

@Test func aHandshakeThatIsNeverAnsweredFailsAsSilent() async throws {
    let server = try await FixtureServer(.silence)
    defer { server.stop() }
    let url = "ws://127.0.0.1:\(server.port)/api/streams/cam1/sub/live"
    let socket = LiveSockets(silence: .milliseconds(300)).socket(to: url, bearer: bearer)
    let got = await bounded { await socket.receive() }
    guard let got else {
        Issue.record("the receive did not end within five seconds")
        return
    }
    #expect(got == .ended(.failed, "nothing arrived for 300 milliseconds"))
}

@Test func aSessionThatGoesSilentAfterAMessageFails() async throws {
    try await unhurried(within: .milliseconds(300))
    let fixture = try await LiveFixture([.binary(3)])
    defer { fixture.stop() }
    let socket = LiveSockets(silence: .milliseconds(300)).socket(to: fixture.url, bearer: bearer)
    let first = await bounded { await socket.receive() }
    guard let first else {
        Issue.record("the first receive did not end within five seconds")
        return
    }
    #expect(first == .message(Data(count: 3)))
    let end = await bounded { await socket.receive() }
    guard let end else {
        Issue.record("the receive did not end within five seconds")
        return
    }
    #expect(end == .ended(.failed, "nothing arrived for 300 milliseconds"))
}

@Test func messagesCloserThanTheLimitKeepASession() async throws {
    var steps: [LiveStep] = []
    for _ in 0..<8 {
        steps.append(.binary(3))
        steps.append(.wait(.milliseconds(100)))
    }
    steps.append(.close(1000))
    try await unhurried(within: .milliseconds(300))
    let fixture = try await LiveFixture(steps)
    defer { fixture.stop() }
    let socket = LiveSockets(silence: .milliseconds(300)).socket(to: fixture.url, bearer: bearer)
    let begun = ContinuousClock.now
    var all: [LiveReceived] = []
    for _ in 0..<9 {
        let got = await bounded { await socket.receive() }
        guard let got else {
            Issue.record("a receive did not end within five seconds")
            return
        }
        all.append(got)
    }
    #expect(all == Array(repeating: .message(Data(count: 3)), count: 8) + [.ended(.closed, nil)])
    #expect(ContinuousClock.now - begun > .milliseconds(600))
}

/// The limit is that of a wait for a message. A reader that spends longer than the limit on
/// one message and then waits a little for the next has not met a silent session.
@Test func theTimeAReaderSpendsOnAMessageIsNoSilence() async throws {
    try await unhurried(within: .milliseconds(600))
    let fixture = try await LiveFixture([.binary(3), .wait(.milliseconds(1000)), .binary(5)])
    defer { fixture.stop() }
    let socket = LiveSockets(silence: .milliseconds(600)).socket(to: fixture.url, bearer: bearer)
    let first = await bounded { await socket.receive() }
    #expect(first == .message(Data(count: 3)))
    try await Task.sleep(for: .milliseconds(800))
    let second = await bounded { await socket.receive() }
    #expect(second == .message(Data(count: 5)))
    socket.close()
}

@Test func aSessionWhoseReaderIsAwayIsNotEndedAsSilent() async throws {
    try await unhurried(within: .milliseconds(300))
    let fixture = try await LiveFixture([.binary(3)])
    defer { fixture.stop() }
    let socket = LiveSockets(silence: .milliseconds(300)).socket(to: fixture.url, bearer: bearer)
    let first = await bounded { await socket.receive() }
    #expect(first == .message(Data(count: 3)))
    // No receive waits for longer than the limit, and the daemon sends nothing.
    try await Task.sleep(for: .milliseconds(700))
    #expect(fixture.endedByPeer == 0)
    let begun = ContinuousClock.now
    let end = await bounded { await socket.receive() }
    #expect(end == .ended(.failed, "nothing arrived for 300 milliseconds"))
    #expect(ContinuousClock.now - begun >= .milliseconds(300))
}

@Test func aSilentSessionGivesItsEndAgain() async throws {
    let fixture = try await LiveFixture([])
    defer { fixture.stop() }
    let socket = LiveSockets(silence: .milliseconds(300)).socket(to: fixture.url, bearer: bearer)
    let first = await bounded { await socket.receive() }
    guard let first else {
        Issue.record("the first receive did not end within five seconds")
        return
    }
    #expect(first == .ended(.failed, "nothing arrived for 300 milliseconds"))
    let begun = ContinuousClock.now
    let again = await bounded { await socket.receive() }
    guard let again else {
        Issue.record("the later receive did not end within five seconds")
        return
    }
    #expect(again == first)
    #expect(ContinuousClock.now - begun < .milliseconds(100))
}

@Test func aSilentSessionIsClosedToTheDaemon() async throws {
    try await unhurried(within: .milliseconds(300))
    let fixture = try await LiveFixture([])
    defer { fixture.stop() }
    let socket = LiveSockets(silence: .milliseconds(300)).socket(to: fixture.url, bearer: bearer)
    let end = await bounded { await socket.receive() }
    guard let end else {
        Issue.record("the receive did not end within five seconds")
        return
    }
    #expect(end == .ended(.failed, "nothing arrived for 300 milliseconds"))
    for _ in 0..<100 where fixture.endedByPeer == 0 {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(fixture.endedByPeer == 1)
}

@Test func closingASessionBeforeItsLimitEndsItAsClosed() async throws {
    let fixture = try await LiveFixture([])
    defer { fixture.stop() }
    let socket = LiveSockets(silence: .seconds(2)).socket(to: fixture.url, bearer: bearer)
    let begun = ContinuousClock.now
    let waiting = Task { await socket.receive() }
    try await Task.sleep(for: .milliseconds(200))
    socket.close()
    let end = await bounded { await waiting.value }
    guard let end else {
        Issue.record("the waiting receive did not end within five seconds")
        return
    }
    #expect(end == .ended(.closed, nil))
    #expect(ContinuousClock.now - begun < .seconds(1))
}

@Test func aCancelledTaskDoesNotEndASessionAsSilent() async throws {
    let fixture = try await LiveFixture([])
    defer { fixture.stop() }
    let socket = LiveSockets(silence: .milliseconds(600)).socket(to: fixture.url, bearer: bearer)
    let returned = Mutex(false)
    let waiting = Task {
        let end = await socket.receive()
        returned.withLock { $0 = true }
        return end
    }
    try await Task.sleep(for: .milliseconds(100))
    waiting.cancel()
    try await Task.sleep(for: .milliseconds(200))
    #expect(!returned.withLock { $0 })
    socket.close()
    let end = await bounded { await waiting.value }
    guard let end else {
        Issue.record("the waiting receive did not end within five seconds")
        return
    }
    #expect(end == .ended(.closed, nil))
}

/// What cancels the task of a reader closes the session, so the wait of a cancelled task is
/// not timed: it lasts past the limit, and the session is not closed to the daemon.
@Test func theWaitOfACancelledTaskOutlastsTheLimit() async throws {
    let fixture = try await LiveFixture([])
    defer { fixture.stop() }
    let socket = LiveSockets(silence: .milliseconds(300)).socket(to: fixture.url, bearer: bearer)
    let returned = Mutex(false)
    let waiting = Task {
        let end = await socket.receive()
        returned.withLock { $0 = true }
        return end
    }
    try await Task.sleep(for: .milliseconds(100))
    waiting.cancel()
    try await Task.sleep(for: .milliseconds(600))
    #expect(!returned.withLock { $0 })
    #expect(fixture.endedByPeer == 0)
    socket.close()
    let end = await bounded { await waiting.value }
    #expect(end == .ended(.closed, nil))
}

@Test func theLimitOfSilenceIsThatOfTheBinding() {
    #expect(LiveSockets().silence == .seconds(10))
}

@Test func theTextOfSilenceNamesWholeSeconds() {
    #expect(silenceText(.seconds(10)) == "nothing arrived for 10 seconds")
}

@Test func theTextOfSilenceNamesOneSecond() {
    #expect(silenceText(.seconds(1)) == "nothing arrived for 1 second")
}

@Test func theTextOfSilenceNamesMilliseconds() {
    #expect(silenceText(.milliseconds(300)) == "nothing arrived for 300 milliseconds")
}

@Test func aMessageLongerThanTheLimitEndsASessionAsOversized() {
    let end = ending(of: error(NSPOSIXErrorDomain, 40), closeCode: 0, status: nil)
    #expect(end == .ended(.oversized, nil))
}

@Test func aCloseOf1009EndsASessionAsOversized() {
    let end = ending(of: error(NSPOSIXErrorDomain, 57), closeCode: 1009, status: nil)
    #expect(end == .ended(.oversized, nil))
}

@Test func aHandshakeAnsweredWithAStatusEndsASessionAsRefusedWithIt() {
    let end = ending(of: error(NSURLErrorDomain, -1011), closeCode: 0, status: 404)
    #expect(end == .ended(.refused(status: 404), nil))
}

@Test func aBadResponseWithoutAStatusFailsASession() {
    let end = ending(of: error(NSURLErrorDomain, -1011), closeCode: 0, status: nil)
    #expect(end == .ended(.failed, error(NSURLErrorDomain, -1011).localizedDescription))
}

@Test func aStatusBesideAnotherErrorIsNoRefusal() {
    let end = ending(of: error(NSPOSIXErrorDomain, 57), closeCode: 0, status: 101)
    #expect(end == .ended(.closed, nil))
}

@Test func aCloseOfAnotherCodeEndsASessionAsClosed() {
    let end = ending(of: error(NSPOSIXErrorDomain, 57), closeCode: 1000, status: nil)
    #expect(end == .ended(.closed, nil))
}

@Test func aCloseCodeBesideAnotherErrorEndsASessionAsClosed() {
    let end = ending(of: error(NSURLErrorDomain, -999), closeCode: 1001, status: nil)
    #expect(end == .ended(.closed, nil))
}

@Test func aConnectionThatDropsEndsASessionAsClosed() {
    let end = ending(of: error(NSPOSIXErrorDomain, 57), closeCode: 0, status: nil)
    #expect(end == .ended(.closed, nil))
}

@Test func anotherErrorFailsASessionWithItsText() {
    let refusedConnection = error(NSURLErrorDomain, -1004)
    let end = ending(of: refusedConnection, closeCode: 0, status: nil)
    #expect(end == .ended(.failed, refusedConnection.localizedDescription))
}

@Test func aMessageAtTheLimitIsTaken() async throws {
    let all = try await received([.binary(limit), .close(1000)])
    #expect(all == [.message(Data(count: limit))])
}

@Test func aMessageOneBytePastTheLimitEndsTheSessionAsOversized() async throws {
    let all = try await received([.binary(limit + 1), .binary(1)])
    #expect(all == [.ended(.oversized, nil)])
}

@Test func aCloseOf1009FromTheDaemonEndsTheSessionAsOversized() async throws {
    let all = try await received([.binary(3), .close(1009)], count: 2)
    #expect(all == [.message(Data(count: 3)), .ended(.oversized, nil)])
}

@Test func aCloseOf1000FromTheDaemonEndsTheSessionAsClosed() async throws {
    let all = try await received([.close(1000)])
    #expect(all == [.ended(.closed, nil)])
}

@Test func aConnectionTheDaemonDropsEndsTheSessionAsClosed() async throws {
    let all = try await received([.binary(3), .drop], count: 2)
    #expect(all == [.message(Data(count: 3)), .ended(.closed, nil)])
}

@Test func aTextMessageFailsTheSession() async throws {
    let all = try await received([.text("hello"), .binary(2)])
    #expect(all == [.ended(.failed, "a text message")])
}

@Test func anEndedSessionGivesItsEndAgain() async throws {
    let all = try await received([.close(1009)], count: 3)
    #expect(all == Array(repeating: .ended(.oversized, nil), count: 3))
}

@Test func theHandshakeCarriesTheBearer() async throws {
    let fixture = try await LiveFixture([.close(1000)])
    defer { fixture.stop() }
    let socket = LiveSockets().socket(to: fixture.url, bearer: bearer)
    _ = await socket.receive()
    #expect(fixture.authorizations == ["Bearer sentinel-token"])
}

@Test func aHandshakeAnswered404EndsTheSessionAsRefusedWith404() async throws {
    let (end, server) = try await refused(.answer(status: 404))
    defer { server.stop() }
    #expect(end == .ended(.refused(status: 404), nil))
}

@Test func aHandshakeAnswered401EndsTheSessionAsRefusedWith401() async throws {
    let (end, server) = try await refused(.answer(status: 401))
    defer { server.stop() }
    #expect(end == .ended(.refused(status: 401), nil))
}

@Test func aRedirectedHandshakeIsNotFollowed() async throws {
    let target = try await FixtureServer(.answer(status: 404))
    defer { target.stop() }
    let location = "Location: http://127.0.0.1:\(target.port)/elsewhere"
    let (_, server) = try await refused(.answer(status: 301, headers: [location]))
    defer { server.stop() }
    #expect(target.heads.isEmpty)
}

@Test func aRedirectedHandshakeEndsTheSessionAsRefusedWithItsStatus() async throws {
    let location = "Location: http://127.0.0.1:\(closedPort)/elsewhere"
    let (end, server) = try await refused(.answer(status: 301, headers: [location]))
    defer { server.stop() }
    #expect(end == .ended(.refused(status: 301), nil))
}

@Test func aSecondSessionCarriesNoCookieOfTheFirst() async throws {
    let server = try await FixtureServer(.answer(status: 404, headers: ["Set-Cookie: a=b"]))
    defer { server.stop() }
    let url = "ws://127.0.0.1:\(server.port)/api/streams/cam1/audio/live"
    let sockets = LiveSockets()
    for _ in 0..<2 {
        _ = await sockets.socket(to: url, bearer: bearer).receive()
    }
    #expect(server.heads.count == 2 && !server.heads[1].lowercased().contains("cookie"))
}

@Test func aRefusedHandshakeIsNotAnsweredFromACache() async throws {
    let reply = Reply.answer(status: 404, headers: ["Cache-Control: max-age=3600"])
    let server = try await FixtureServer(reply)
    defer { server.stop() }
    let url = "ws://127.0.0.1:\(server.port)/api/streams/cam1/audio/live"
    let sockets = LiveSockets()
    for _ in 0..<2 {
        _ = await sockets.socket(to: url, bearer: bearer).receive()
    }
    #expect(server.heads.count == 2)
}

@Test func closingASessionEndsAReceiveThatWaits() async throws {
    let fixture = try await LiveFixture([])
    defer { fixture.stop() }
    let socket = LiveSockets().socket(to: fixture.url, bearer: bearer)
    let waiting = Task { await socket.receive() }
    try await Task.sleep(for: .milliseconds(200))
    socket.close()
    let end = await bounded { await waiting.value }
    guard let end else {
        Issue.record("the waiting receive did not end within five seconds")
        return
    }
    #expect(end == .ended(.closed, nil))
}

@Test func aDaemonThatDoesNotListenFailsTheSessionWithATextThatHoldsNoAddress() async {
    let url = "ws://127.0.0.1:\(closedPort)/api/streams/cam1/sub/live"
    let end = await LiveSockets().socket(to: url, bearer: bearer).receive()
    guard case .ended(.failed, let text?) = end else {
        Issue.record("the session did not fail with a text")
        return
    }
    #expect(!text.contains("127.0.0.1"))
}

@Test func aUrlThatDoesNotParseFailsTheSession() async {
    let end = await LiveSockets().socket(to: "", bearer: bearer).receive()
    #expect(end == .ended(.failed, "the live URL does not parse"))
}

@Test func aSessionThatATextMessageFailedGivesThatEndAgain() async throws {
    let all = try await received([.text("hello"), .binary(2)], count: 2)
    #expect(all == Array(repeating: .ended(.failed, "a text message"), count: 2))
}

@Test func aSessionThatATextMessageFailedIsClosed() async throws {
    let fixture = try await LiveFixture([.text("hello")])
    defer { fixture.stop() }
    let socket = LiveSockets().socket(to: fixture.url, bearer: bearer)
    _ = await socket.receive()
    for _ in 0..<100 where fixture.endedByPeer == 0 {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(fixture.endedByPeer == 1)
}

@Test func closingASessionBeforeItsHandshakeIsAnsweredEndsItAsClosed() async throws {
    let server = try await FixtureServer(.silence)
    defer { server.stop() }
    let url = "ws://127.0.0.1:\(server.port)/api/streams/cam1/sub/live"
    let socket = LiveSockets().socket(to: url, bearer: bearer)
    let waiting = Task { await socket.receive() }
    try await Task.sleep(for: .milliseconds(200))
    socket.close()
    let end = await bounded { await waiting.value }
    guard let end else {
        Issue.record("the waiting receive did not end within five seconds")
        return
    }
    #expect(end == .ended(.closed, nil))
}

@Test func aSessionClosedBeforeItConnectsGivesClosed() async throws {
    let fixture = try await LiveFixture([])
    defer { fixture.stop() }
    let socket = LiveSockets().socket(to: fixture.url, bearer: bearer)
    socket.close()
    let got = await bounded { await socket.receive() }
    guard let got else {
        Issue.record("the receive did not end within five seconds")
        return
    }
    #expect(got == .ended(.closed, nil))
    #expect(fixture.authorizations.isEmpty)
}

@Test func aSessionClosedAfterAMessageGivesClosedAtEveryCall() async throws {
    let fixture = try await LiveFixture([.binary(3)])
    defer { fixture.stop() }
    let socket = LiveSockets().socket(to: fixture.url, bearer: bearer)
    let first = await bounded { await socket.receive() }
    guard let first else {
        Issue.record("the receive did not end within five seconds")
        return
    }
    #expect(first == .message(Data(count: 3)))
    socket.close()
    for _ in 0..<2 {
        let end = await bounded { await socket.receive() }
        guard let end else {
            Issue.record("the receive did not end within five seconds")
            return
        }
        #expect(end == .ended(.closed, nil))
    }
}

@Test func aSessionClosedWhileItWaitsGivesClosedAgain() async throws {
    let fixture = try await LiveFixture([])
    defer { fixture.stop() }
    let socket = LiveSockets().socket(to: fixture.url, bearer: bearer)
    let waiting = Task { await socket.receive() }
    try await Task.sleep(for: .milliseconds(200))
    socket.close()
    let first = await bounded { await waiting.value }
    guard let first else {
        Issue.record("the waiting receive did not end within five seconds")
        return
    }
    #expect(first == .ended(.closed, nil))
    let again = await bounded { await socket.receive() }
    guard let again else {
        Issue.record("the later receive did not end within five seconds")
        return
    }
    #expect(again == .ended(.closed, nil))
}
