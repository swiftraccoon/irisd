import Foundation
import IrisFFI
import Testing

/// The origin of these tests.
private func origin() throws -> ApiOrigin {
    try ApiOrigin.parse(text: "https://nvr.example:8443")
}

/// The URL that the keyframe of the main stream of `cam1` at 5 s is asked at.
private let url = "https://nvr.example:8443/api/streams/cam1/main/keyframe?t=5000000"

/// The head of an answer with `status` and `contentType` from the URL of the keyframe.
private func head(_ status: UInt16, _ contentType: String) -> AnswerHead {
    AnswerHead(status: status, contentType: contentType, finalUrl: url)
}

@Test func aStripHasEachRecordedSlotAtItsMiddle() throws {
    let window = try TimeWindow(fromUs: 0, toUs: 60_000_000)
    let recorded = Segment(start: 30_000_000, end: 60_000_000, sealed: true)
    let strip = thumbnailTimes(window: window, segments: [recorded], slots: 4)
    let kept = [
        ThumbnailSlot(slot: 2, time: 37_500_000), ThumbnailSlot(slot: 3, time: 52_500_000),
    ]
    #expect(strip == kept)
}

@Test func aStripOfAWindowWithNothingRecordedHasNoSlot() throws {
    let window = try TimeWindow(fromUs: 0, toUs: 60_000_000)
    #expect(thumbnailTimes(window: window, segments: [], slots: 12).isEmpty)
}

@Test func aKeyframeIsAskedOfItsStreamAtItsTime() throws {
    let request = try origin().keyframe(camera: "cam1", kind: .main, time: 5_000_000)
    #expect(request.url() == url && request.method() == "GET")
}

@Test func aTextThatIsNoCameraIdGivesNoKeyframeRequest() throws {
    let refusal = ClientError.Answer(
        message: "camera id \"Front Door\" must be 1-32 characters from [a-z0-9_-]")
    #expect(throws: refusal) {
        try origin().keyframe(camera: "Front Door", kind: .main, time: 0)
    }
}

@Test func aKeyframeAnswerWithABodyIsAKeyframe() throws {
    #expect(try origin().checkKeyframe(head: head(200, "video/mp4"), body: Data([1, 2, 3])))
}

@Test func a404SaysThatNoKeyframeIsRecordedThere() throws {
    #expect(try !origin().checkKeyframe(head: head(404, "application/json"), body: nil))
}

@Test func aKeyframeAnswerWithAnEmptyBodyIsRefused() throws {
    #expect(throws: ClientError.Answer(message: "keyframe response is empty")) {
        try origin().checkKeyframe(head: head(200, "video/mp4"), body: Data())
    }
}
