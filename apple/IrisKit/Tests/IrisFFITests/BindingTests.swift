import Foundation
import IrisFFI
import Testing

// Each export of `iris-ffi` is called here through the Swift that UniFFI generates. The texts
// are those the tests of the crate assert in Rust.

/// The origin every test of a request and of a check uses.
private func exampleOrigin() throws -> ApiOrigin {
    try ApiOrigin.parse(text: "https://nvr.example:8443")
}

/// The head of an answer of `status` that came from `finalUrl`, with a JSON content type.
private func head(_ status: UInt16, from finalUrl: String) -> AnswerHead {
    AnswerHead(status: status, contentType: "application/json", finalUrl: finalUrl)
}

/// The URL that the request of the camera list names on the example origin.
private let camerasUrl = "https://nvr.example:8443/api/cameras"

@Test func anHttpsOriginIsParsed() throws {
    let origin = try exampleOrigin()
    #expect(origin.url() == "https://nvr.example:8443/")
}

@Test func anHttpsOriginIsEncrypted() throws {
    #expect(try exampleOrigin().isEncrypted())
}

@Test func plainHttpIsAdmittedOnTheLoopback() throws {
    let origin = try ApiOrigin.parse(text: "http://127.0.0.1:8443")
    #expect(!origin.isEncrypted())
}

@Test func plainHttpIsAdmittedAtAPrivateAddress() throws {
    let address = [10, 0, 0, 0].map(String.init).joined(separator: ".")
    let origin = try ApiOrigin.parse(text: "http://\(address):8443")
    #expect(origin.url() == "http://\(address):8443/")
}

@Test func plainHttpIsRefusedAtAPublicAddress() {
    let refusal = ClientError.Origin(
        message: "refusing plain HTTP to 192.0.2.7: the bearer token and video would cross the "
            + "network unencrypted")
    #expect(throws: refusal) {
        try ApiOrigin.parse(text: "http://192.0.2.7:8443")
    }
}

@Test func aTextWithoutASchemeIsRefusedWithTheReasonOfTheParser() {
    let refusal = ClientError.Origin(
        message: "the API URL does not parse: relative URL without a base")
    #expect(throws: refusal) {
        try ApiOrigin.parse(text: "nvr.example")
    }
}

@Test func anOriginWithAPathIsRefused() {
    let refusal = ClientError.Origin(
        message: "the API URL must name only the daemon's origin, such as "
            + "https://nvr.example:8443; a path, query, or fragment is not supported")
    #expect(throws: refusal) {
        try ApiOrigin.parse(text: "https://nvr.example:8443/api")
    }
}

@Test func theCameraListIsAGet() throws {
    #expect(try exampleOrigin().cameras().method() == "GET")
}

@Test func theCameraListIsAskedAtTheCamerasPath() throws {
    #expect(try exampleOrigin().cameras().url() == camerasUrl)
}

@Test func theCameraListWaitsThirtySecondsForProgress() throws {
    #expect(try exampleOrigin().cameras().readIdle() == 30)
}

@Test func aJsonAnswerOf200IsReadAsAValue() throws {
    let read = try exampleOrigin().cameras().bodyToRead(
        status: 200, contentType: "application/json")
    #expect(read == .value(maxBytes: 1_048_576))
}

@Test func aRefusedStatusIsReadAsAMessage() throws {
    let read = try exampleOrigin().cameras().bodyToRead(status: 403, contentType: nil)
    #expect(read == .message(maxBytes: 16_384))
}

@Test func aCameraListPassesTheCheck() throws {
    let body = Data(
        #"[{"id":"cam1","name":"Front","provisioned":false,"has_audio":true}]"#.utf8)
    let cameras = try exampleOrigin().checkCameras(head: head(200, from: camerasUrl), body: body)
    #expect(cameras == [Camera(id: "cam1", name: "Front", provisioned: false, hasAudio: true)])
}

@Test func aRefusalKeepsItsStatusWithTheMessageOfTheDaemon() throws {
    let origin = try exampleOrigin()
    let body = Data(#"{"error":"the bearer is not valid"}"#.utf8)
    let refusal = ClientError.Refused(
        status: 401,
        message: "listing the cameras failed with 401 Unauthorized: the bearer is not valid")
    #expect(throws: refusal) {
        try origin.checkCameras(head: head(401, from: camerasUrl), body: body)
    }
}

@Test func anAnswerFromAnotherOriginIsRefused() throws {
    let origin = try exampleOrigin()
    let refusal = ClientError.Answer(
        message: "the answer to listing the cameras came from another origin")
    #expect(throws: refusal) {
        try origin.checkCameras(
            head: head(200, from: "https://other.example/api/cameras"), body: Data("[]".utf8))
    }
}

@Test func aValueNotHandedOverIsTooLarge() throws {
    let origin = try exampleOrigin()
    let refusal = ClientError.Answer(
        message: "the answer to listing the cameras exceeds its byte limit")
    #expect(throws: refusal) {
        try origin.checkCameras(head: head(200, from: camerasUrl), body: nil)
    }
}

@Test func everyExportedNameResolvesBesideFoundation() {
    // A name that collided with a type of Foundation would not compile here.
    let exported: [Any.Type] = [
        AnswerHead.self, ApiOrigin.self, BodyRead.self, Camera.self, CameraId.self,
        ClientError.self, HttpRequest.self, LiveConfig.self, LiveDecoder.self, LiveItem.self,
        LiveRefusal.self, LiveSample.self, Next.self, Reconnect.self, SessionEnd.self,
        StreamKind.self,
    ]
    #expect(exported.count == 16)
}
