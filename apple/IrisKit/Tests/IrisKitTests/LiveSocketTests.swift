import Foundation
import IrisFFI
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

@Test func closingASessionEndsAReceiveThatWaits() async throws {
    let fixture = try await LiveFixture([])
    defer { fixture.stop() }
    let socket = LiveSockets().socket(to: fixture.url, bearer: bearer)
    async let waiting = socket.receive()
    try await Task.sleep(for: .milliseconds(200))
    socket.close()
    #expect(await waiting == .ended(.closed, nil))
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
    async let waiting = socket.receive()
    try await Task.sleep(for: .milliseconds(200))
    socket.close()
    #expect(await waiting == .ended(.closed, nil))
}
