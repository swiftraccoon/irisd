import Foundation
import IrisFFI
import Testing

/// The origin of these tests.
private func origin() throws -> ApiOrigin {
    try ApiOrigin.parse(text: "https://nvr.example:8443")
}

/// The first minute of time.
private func minute() throws -> TimeWindow {
    try TimeWindow(fromUs: 0, toUs: 60_000_000)
}

/// The URL that the export of the main stream of `cam1` is asked at.
private let url = "https://nvr.example:8443/api/cameras/cam1/export.mp4?from=0&to=60000000"

/// The head of an answer with `status` and `contentType` from the URL of the export.
private func head(_ status: UInt16, _ contentType: String) -> AnswerHead {
    AnswerHead(status: status, contentType: contentType, finalUrl: url)
}

@Test func theExportOfAMainStreamIsAskedOfItsCameraForTheWindow() throws {
    let request = try origin().export(camera: "cam1", kind: .main, window: try minute())
    #expect(request.url() == url && request.method() == "GET")
}

@Test func theExportOfASubStreamIsAskedOfTheStream() throws {
    let request = try origin().export(camera: "cam1", kind: .sub, window: try minute())
    let sub = "https://nvr.example:8443/api/streams/cam1/sub/export.mp4?from=0&to=60000000"
    #expect(request.url() == sub)
}

@Test func aTextThatIsNoCameraIdGivesNoExportRequest() throws {
    let refusal = ClientError.Answer(
        message: "camera id \"Front Door\" must be 1-32 characters from [a-z0-9_-]")
    #expect(throws: refusal) {
        try origin().export(camera: "Front Door", kind: .main, window: try minute())
    }
}

@Test func noneOfTheBodyOfAnExportIsReadBeforeItsCheck() throws {
    let request = try origin().export(camera: "cam1", kind: .main, window: try minute())
    #expect(request.bodyToRead(status: 200, contentType: "video/mp4") == .nothing)
}

@Test func theMessageOfARefusedExportIsRead() throws {
    let request = try origin().export(camera: "cam1", kind: .main, window: try minute())
    let read = request.bodyToRead(status: 404, contentType: "application/json")
    #expect(read == .message(maxBytes: 16_384))
}

@Test func anExportOf200ThatIsAnMp4PassesItsCheck() throws {
    try origin().checkExport(head: head(200, "video/mp4"), body: nil)
}

@Test func anExportOfAnotherContentTypeIsRefused() throws {
    #expect(throws: ClientError.Answer(message: "response is not video/mp4")) {
        try origin().checkExport(head: head(200, "text/html"), body: nil)
    }
}

@Test func anExportRefusedWith404KeepsTheMessageOfTheDaemon() throws {
    let refusal = ClientError.Refused(
        status: 404, message: "requesting the export failed with 404 Not Found: not found")
    #expect(throws: refusal) {
        try origin().checkExport(
            head: head(404, "application/json"), body: Data(#"{"error":"not found"}"#.utf8))
    }
}

@Test func anExportNameNamesItsStreamAtItsUtcStart() throws {
    let name = try exportName(camera: "cam1", kind: .sub, from: 1_793_571_648_056_937)
    #expect(name == "cam1-sub-20261101T222048Z.mp4")
}

@Test func aTextThatIsNoCameraIdGivesNoExportName() {
    let refusal = ClientError.Answer(
        message: "camera id \"Front Door\" must be 1-32 characters from [a-z0-9_-]")
    #expect(throws: refusal) {
        try exportName(camera: "Front Door", kind: .main, from: 0)
    }
}

/// A file of a test in the temporary directory, which holds `bytes` when there are any.
private func file(holding bytes: Data?) throws -> URL {
    let file = FileManager.default.temporaryDirectory
        .appendingPathComponent("iris-binding-export-\(UUID().uuidString).mp4")
    try bytes?.write(to: file)
    return file
}

@Test func aFileThatIsNotThereIsRefusedAsUnread() throws {
    let missing = try file(holding: nil)
    do {
        try checkExportFile(path: missing.path)
        Issue.record("a file that is not there passed")
    } catch ClientError.File(let message) {
        #expect(message.hasPrefix("reading the export failed: "))
    }
}

@Test func aFileThatIsNoExportIsRefusedAsDamaged() throws {
    let text = try file(holding: Data("<html>not an export</html>".utf8))
    defer { try? FileManager.default.removeItem(at: text) }
    #expect(throws: ClientError.File(message: "the export is damaged at byte 0")) {
        try checkExportFile(path: text.path)
    }
}
