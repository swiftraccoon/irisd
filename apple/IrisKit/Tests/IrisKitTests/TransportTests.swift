import Foundation
import IrisFFI
import Testing

@testable import IrisKit

/// The limit of a camera list, a mebibyte, as `iris-client` sets it.
private let valueLimit = 1_048_576

/// The limit of the message of a refusal, 16 KiB, as `iris-client` sets it.
private let messageLimit = 16_384

/// The body of a list of one camera.
private let oneCamera = Data(
    #"[{"id":"cam1","name":"Front","provisioned":false,"has_audio":true}]"#.utf8)

/// What one exchange with a fixture left.
private struct Exchange {
    /// The origin of the fixture.
    let origin: ApiOrigin
    /// The request that was sent.
    let request: HttpRequest
    /// What the transport handed back.
    let received: Received
    /// The head of each request the fixture received.
    let heads: [String]
}

/// Sends the request of the camera list, `times` times over one transport, to a fixture that
/// answers with `reply`.
private func exchange(_ reply: Reply, times: Int = 1) async throws -> Exchange {
    let fixture = try await FixtureServer(reply)
    defer { fixture.stop() }
    let origin = try ApiOrigin.parse(text: fixture.origin)
    let request = origin.cameras()
    let bearer = try #require(Bearer("sentinel-token"))
    let transport = Transport()
    var received = try await transport.send(request, bearer: bearer)
    for _ in 1..<times {
        received = try await transport.send(request, bearer: bearer)
    }
    return Exchange(origin: origin, request: request, received: received, heads: fixture.heads)
}

@Test func theBearerTravelsInAuthorization() async throws {
    let heads = try await exchange(.answer(status: 200, body: oneCamera)).heads
    let sent = try #require(heads.first).lowercased()
    #expect(sent.contains("authorization: bearer sentinel-token\r\n"))
}

@Test func theStatusOfTheAnswerReachesTheHead() async throws {
    let received = try await exchange(.answer(status: 503)).received
    #expect(received.head.status == 503)
}

@Test func theContentTypeOfTheAnswerReachesTheHead() async throws {
    let reply = Reply.answer(
        status: 200, headers: ["Content-Type: application/json"], body: oneCamera)
    #expect(try await exchange(reply).received.head.contentType == "application/json")
}

@Test func anAnswerWithoutAContentTypeHasNone() async throws {
    let received = try await exchange(.answer(status: 200, body: oneCamera)).received
    #expect(received.head.contentType == nil)
}

@Test func aRedirectIsNotFollowed() async throws {
    let reply = Reply.answer(status: 302, headers: ["Location: /elsewhere"])
    let exchanged = try await exchange(reply)
    #expect(exchanged.heads.count == 1)
}

@Test func aRedirectIsTheAnswer() async throws {
    let reply = Reply.answer(status: 302, headers: ["Location: /elsewhere"])
    #expect(try await exchange(reply).received.head.status == 302)
}

@Test func aRedirectKeepsTheUrlOfTheRequestAsFinal() async throws {
    let reply = Reply.answer(status: 302, headers: ["Location: /elsewhere"])
    let exchanged = try await exchange(reply)
    #expect(exchanged.received.head.finalUrl == exchanged.request.url())
}

@Test func aRedirectIsRefusedByTheCheck() async throws {
    let reply = Reply.answer(status: 302, headers: ["Location: /elsewhere"])
    let exchanged = try await exchange(reply)
    let refusal = ClientError.Refused(
        status: 302, message: "listing the cameras failed with 302 Found")
    #expect(throws: refusal) {
        try exchanged.origin.checkCameras(
            head: exchanged.received.head, body: exchanged.received.body)
    }
}

@Test func aDeclaredLengthPastTheLimitIsNotRead() async throws {
    // The fixture sends one byte and no more: `URLSession` hands over the head of an answer
    // once the first byte of its body has arrived. A transport that read on would wait.
    let reply = Reply.declared(status: 200, length: valueLimit + 1, body: Data(count: 1))
    #expect(try await exchange(reply).received.body == nil)
}

@Test func aStreamedBodyPastTheLimitIsNotHeld() async throws {
    let reply = Reply.chunked(status: 200, chunks: [Data(count: valueLimit + 1)])
    #expect(try await exchange(reply).received.body == nil)
}

@Test func aBodyAtTheLimitIsHeldWhole() async throws {
    let reply = Reply.answer(status: 200, body: Data(count: valueLimit))
    #expect(try await exchange(reply).received.body?.count == valueLimit)
}

@Test func aStreamedBodyAtTheLimitIsHeldWhole() async throws {
    let reply = Reply.chunked(status: 200, chunks: [Data(count: valueLimit)])
    #expect(try await exchange(reply).received.body?.count == valueLimit)
}

@Test func theMessageOfARefusalIsHeld() async throws {
    let message = Data(#"{"error":"provisioning is disabled"}"#.utf8)
    let received = try await exchange(.answer(status: 403, body: message)).received
    #expect(received.body == message)
}

@Test func theMessageOfARefusalAtItsLimitIsHeld() async throws {
    let reply = Reply.answer(status: 403, body: Data(count: messageLimit))
    #expect(try await exchange(reply).received.body?.count == messageLimit)
}

@Test func theMessageOfARefusalPastItsLimitIsDropped() async throws {
    let reply = Reply.answer(status: 403, body: Data(count: messageLimit + 1))
    #expect(try await exchange(reply).received.body == nil)
}

@Test func aValueCutShortFailsTheCallAsAConnectionLost() async throws {
    let reply = Reply.cutShort(status: 200, length: 100, body: Data(count: 10))
    await #expect {
        try await exchange(reply)
    } throws: { error in
        (error as? URLError)?.code == .networkConnectionLost
    }
}

@Test func theRequestAsksForNoContentCoding() async throws {
    let heads = try await exchange(.answer(status: 200, body: oneCamera)).heads
    let sent = try #require(heads.first).lowercased()
    #expect(sent.contains("accept-encoding: identity\r\n"))
}

@Test func aMessageCutShortIsDropped() async throws {
    let reply = Reply.cutShort(status: 403, length: 100, body: Data(count: 10))
    #expect(try await exchange(reply).received.body == nil)
}

@Test func aRefusalWhoseMessageIsCutShortKeepsItsStatus() async throws {
    let reply = Reply.cutShort(status: 403, length: 100, body: Data(count: 10))
    #expect(try await exchange(reply).received.head.status == 403)
}

@Test func theCameraListCrossesFromTheFixtureToTheCheck() async throws {
    let exchanged = try await exchange(.answer(status: 200, body: oneCamera))
    let cameras = try exchanged.origin.checkCameras(
        head: exchanged.received.head, body: exchanged.received.body)
    #expect(cameras == [Camera(id: "cam1", name: "Front", provisioned: false, hasAudio: true)])
}

@Test func aCookieIsNotSentBack() async throws {
    let reply = Reply.answer(status: 200, headers: ["Set-Cookie: a=b"], body: oneCamera)
    let heads = try await exchange(reply, times: 2).heads
    let second = try #require(heads.last).lowercased()
    #expect(!second.contains("cookie:"))
}

@Test func anAnswerIsNotServedFromACache() async throws {
    let reply = Reply.answer(
        status: 200, headers: ["Cache-Control: max-age=3600"], body: oneCamera)
    #expect(try await exchange(reply, times: 2).heads.count == 2)
}

@Test func aDaemonThatDoesNotListenFailsWithTheErrorOfTheSession() async throws {
    let origin = try ApiOrigin.parse(text: "http://127.0.0.1:\(closedPort)")
    let bearer = try #require(Bearer("sentinel-token"))
    await #expect {
        try await Transport().send(origin.cameras(), bearer: bearer)
    } throws: { error in
        (error as? URLError)?.code == .cannotConnectToHost
    }
}

@Test func nothingToReadSetsNoLimit() {
    #expect(limit(of: .nothing) == nil)
}

@Test func aMessageIsHeldToItsLimitWithoutFailingTheCall() {
    #expect(limit(of: .message(maxBytes: 5)) == Limit(max: 5, required: false))
}

@Test func aValueIsHeldToItsLimitOrFailsTheCall() {
    #expect(limit(of: .value(maxBytes: 7)) == Limit(max: 7, required: true))
}

@Test func aHeaderValueOfVisibleAsciiWithSpacesIsText() {
    #expect(headerText("text/html; charset=utf-8") == "text/html; charset=utf-8")
}

@Test func aHeaderValueOutsideAsciiIsNoText() {
    #expect(headerText("caf\u{E9}") == nil)
}

@Test func aHeaderValueWithAControlCharacterIsNoText() {
    #expect(headerText("a\u{7}b") == nil)
}

@Test func aHeaderThatIsAbsentIsNoText() {
    #expect(headerText(nil) == nil)
}
