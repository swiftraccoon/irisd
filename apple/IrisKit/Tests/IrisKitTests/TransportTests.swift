import Foundation
import IrisFFI
import Synchronization
import Testing

@testable import IrisKit

/// The limit of a camera list, a mebibyte, as `iris-client` sets it.
private let valueLimit = 1_048_576

/// The limit of the message of a refusal, 16 KiB, as `iris-client` sets it.
private let messageLimit = 16_384

/// The body of a list of one camera.
private let oneCamera = Data(
    #"[{"id":"cam1","name":"Front","provisioned":false,"has_audio":true}]"#.utf8)

/// The gzip of the camera list `[{"id":"cam1","name":"Front","provisioned":false}]`, made
/// with `printf '%s' '[{"id":"cam1","name":"Front","provisioned":false}]' | gzip -n | xxd -i`.
private let gzippedCameras = Data([
    0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03, 0x8b, 0xae, 0x56, 0xca, 0x4c,
    0x51, 0xb2, 0x52, 0x4a, 0x4e, 0xcc, 0x35, 0x54, 0xd2, 0x51, 0xca, 0x4b, 0xcc, 0x4d, 0x05,
    0xf2, 0xdc, 0x8a, 0xf2, 0xf3, 0x4a, 0x80, 0xdc, 0x82, 0xa2, 0xfc, 0xb2, 0xcc, 0xe2, 0xcc,
    0xfc, 0xbc, 0x54, 0xa0, 0x9a, 0xb4, 0xc4, 0x9c, 0xe2, 0xd4, 0xda, 0x58, 0x00, 0x5c, 0xb0,
    0x21, 0x58, 0x32, 0x00, 0x00, 0x00,
])

/// What a task that sent a request ended with.
private enum Outcome: Sendable {
    /// The answer that the transport gave.
    case answer(Received)
    /// The error that the call threw, as its text.
    case failed(String)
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

@Test func aBodyThatArrivesInPiecesIsHeldWholeInTheirOrder() async throws {
    let pieces = (1...6).map { Data(repeating: UInt8($0), count: 170_000) }
    let reply = Reply.chunked(status: 200, chunks: pieces)
    #expect(try await exchange(reply).received.body == pieces.reduce(Data(), +))
}

@Test func aBodyThatALaterPieceCarriesPastTheLimitIsNotHeld() async throws {
    let reply = Reply.chunked(status: 200, chunks: [Data(count: valueLimit), Data(count: 1)])
    #expect(try await exchange(reply).received.body == nil)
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

@Test func aValueInACodingNotAskedForFailsTheCall() async throws {
    let reply = Reply.answer(
        status: 200, headers: ["Content-Type: application/json", "Content-Encoding: gzip"],
        body: gzippedCameras)
    await #expect {
        try await exchange(reply)
    } throws: { error in
        (error as? URLError)?.code == .cannotDecodeContentData
    }
}

@Test func aRefusalInACodingNotAskedForKeepsItsStatusWithoutItsMessage() async throws {
    let reply = Reply.answer(
        status: 403, headers: ["Content-Type: text/plain", "Content-Encoding: gzip"],
        body: gzippedCameras)
    let received = try await exchange(reply).received
    #expect(received.head.status == 403)
    #expect(received.body == nil)
}

@Test func anAnswerThatNamesTheIdentityCodingIsHeld() async throws {
    let reply = Reply.answer(
        status: 200, headers: ["Content-Type: application/json", "Content-Encoding: Identity"],
        body: oneCamera)
    #expect(try await exchange(reply).received.body == oneCamera)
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

@Test func aSessionOfTheViewerKeepsNoCookie() {
    let configuration = sessionConfiguration()
    #expect(configuration.httpCookieStorage == nil && !configuration.httpShouldSetCookies)
}

@Test func aSessionOfTheViewerKeepsNoCache() {
    let configuration = sessionConfiguration()
    #expect(configuration.urlCache == nil)
    #expect(configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
}

@Test func aSessionOfTheViewerDoesNotWaitForConnectivity() {
    #expect(!sessionConfiguration().waitsForConnectivity)
}

@Test func aRequestIsAuthorizedWithTheBearerInAuthorization() throws {
    var request = URLRequest(url: try #require(URL(string: "https://nvr.example:8443/")))
    request.authorize(with: try #require(Bearer("sentinel-token")))
    #expect(request.allHTTPHeaderFields == ["Authorization": "Bearer sentinel-token"])
}

/// What the head of an answer to the request of the camera list says, an answer with
/// `status` and the header fields `fields`.
private func cameraListAnswered(_ status: Int, _ fields: [String: String]) throws -> Answered {
    let request = try ApiOrigin.parse(text: "https://nvr.example:8443").cameras()
    let url = try #require(URL(string: request.url()))
    let response = try #require(
        HTTPURLResponse(
            url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: fields))
    return try answered(response, to: request)
}

@Test func theHeadOfAnAnswerSaysItsStatusWithItsContentType() throws {
    let said = try cameraListAnswered(200, ["Content-Type": "application/json"])
    #expect(said.head.status == 200 && said.head.contentType == "application/json")
}

@Test func theHeadOfAnAnswerHasTheUrlOfItsRequestAsFinal() throws {
    let said = try cameraListAnswered(200, ["Content-Type": "application/json"])
    #expect(said.head.finalUrl == "https://nvr.example:8443/api/cameras")
}

@Test func theHeadOfAValueSaysTheLimitOfItsBody() throws {
    let said = try cameraListAnswered(200, ["Content-Type": "application/json"])
    #expect(said.limit == Limit(max: UInt64(valueLimit), required: true))
}

@Test func theHeadOfARefusalSaysTheLimitOfItsMessage() throws {
    let said = try cameraListAnswered(403, ["Content-Type": "application/json"])
    #expect(said.limit == Limit(max: UInt64(messageLimit), required: false))
}

@Test func theHeadOfAnAnswerSaysTheLengthItDeclares() throws {
    #expect(try cameraListAnswered(200, ["Content-Length": "67"]).declared == 67)
    #expect(try cameraListAnswered(200, [:]).declared < 0)
}

@Test func theHeadOfAnAnswerSaysWhetherItIsCoded() throws {
    #expect(try cameraListAnswered(200, ["Content-Encoding": "gzip"]).coded)
    #expect(try !cameraListAnswered(200, ["Content-Encoding": " Identity "]).coded)
}

@Test func aResponseThatIsNoAnswerOfHttpIsABadResponse() throws {
    let request = try ApiOrigin.parse(text: "https://nvr.example:8443").cameras()
    let response = URLResponse(
        url: try #require(URL(string: request.url())), mimeType: nil,
        expectedContentLength: 0, textEncodingName: nil)
    #expect {
        try answered(response, to: request)
    } throws: { error in
        (error as? URLError)?.code == .badServerResponse
    }
}

/// What a fixture received of the request that keeps the event 7 until `until`.
private func kept(until: Int64?) async throws -> (head: String, body: Data) {
    let fixture = try await FixtureServer(.answer(status: 200))
    defer { fixture.stop() }
    let origin = try ApiOrigin.parse(text: fixture.origin)
    let request = try origin.retainEvent(id: 7, until: until)
    _ = try await Transport().send(request, bearer: try #require(Bearer("sentinel-token")))
    return (try #require(fixture.heads.first), try #require(fixture.bodies.first))
}

@Test func aRequestWithABodyIsSentWithItsMethodAtItsPath() async throws {
    let head = try await kept(until: 90_000_000).head
    #expect(head.hasPrefix("POST /api/events/7/retain HTTP/1.1\r\n"))
}

@Test func theBodyOfARequestIsSentAsItIs() async throws {
    #expect(try await kept(until: 90_000_000).body == Data(#"{"until":"90000000"}"#.utf8))
    #expect(try await kept(until: nil).body == Data(#"{"until":null}"#.utf8))
}

@Test func aRequestWithABodySaysThatItIsJson() async throws {
    let head = try await kept(until: 90_000_000).head.lowercased()
    #expect(head.contains("content-type: application/json\r\n"))
    #expect(head.contains("content-length: 20\r\n"))
}

@Test func aRequestWithABodyCarriesTheBearer() async throws {
    let head = try await kept(until: nil).head.lowercased()
    #expect(head.contains("authorization: bearer sentinel-token\r\n"))
}

@Test func aRemovalIsSentAsADeleteWithNoBody() async throws {
    let fixture = try await FixtureServer(.answer(status: 204))
    defer { fixture.stop() }
    let origin = try ApiOrigin.parse(text: fixture.origin)
    let request = try origin.removeCamera(camera: "cam8")
    let received = try await Transport().send(
        request, bearer: try #require(Bearer("sentinel-token")))
    let head = try #require(fixture.heads.first)
    #expect(head.hasPrefix("DELETE /api/cameras/cam8 HTTP/1.1\r\n"))
    #expect(head.lowercased().contains("authorization: bearer sentinel-token\r\n"))
    #expect(fixture.bodies == [Data()] && received.head.status == 204)
    try origin.checkRemoveCamera(head: received.head, body: received.body)
}

@Test func aRequestWithNoBodySendsNone() async throws {
    let fixture = try await FixtureServer(.answer(status: 200, body: oneCamera))
    defer { fixture.stop() }
    let origin = try ApiOrigin.parse(text: fixture.origin)
    _ = try await Transport().send(origin.cameras(), bearer: try #require(Bearer("sentinel-token")))
    #expect(fixture.bodies == [Data()])
}

@Test func aCancelledRequestEndsWithoutItsAnswer() async throws {
    let fixture = try await FixtureServer(.silence)
    defer { fixture.stop() }
    let origin = try ApiOrigin.parse(text: fixture.origin)
    let bearer = try #require(Bearer("sentinel-token"))
    let job = Task { () -> Outcome in
        do {
            return .answer(try await Transport().send(origin.cameras(), bearer: bearer))
        } catch {
            return .failed(error.localizedDescription)
        }
    }
    try await Task.sleep(for: .milliseconds(200))
    job.cancel()
    let outcome = await bounded { await job.value }
    guard let outcome else {
        Issue.record("the cancelled send did not end within five seconds")
        return
    }
    guard case .failed = outcome else {
        Issue.record("the cancelled send gave an answer")
        return
    }
}

@Test func aRequestCancelledDuringItsBodyEndsWithoutItsAnswer() async throws {
    let reply = Reply.stream(
        status: 200, headers: ["Content-Type: application/json"],
        chunks: [Data(count: 1)], ending: .open)
    let fixture = try await FixtureServer(reply)
    defer { fixture.stop() }
    let origin = try ApiOrigin.parse(text: fixture.origin)
    let bearer = try #require(Bearer("sentinel-token"))
    let job = Task { () -> Outcome in
        do {
            return .answer(try await Transport().send(origin.cameras(), bearer: bearer))
        } catch {
            return .failed(error.localizedDescription)
        }
    }
    for _ in 0..<100 where fixture.heads.isEmpty {
        try await Task.sleep(for: .milliseconds(20))
    }
    try await Task.sleep(for: .milliseconds(200))
    job.cancel()
    let outcome = await bounded { await job.value }
    guard let outcome else {
        Issue.record("the cancelled send did not end within five seconds")
        return
    }
    guard case .failed = outcome else {
        Issue.record("the cancelled send gave an answer")
        return
    }
}
