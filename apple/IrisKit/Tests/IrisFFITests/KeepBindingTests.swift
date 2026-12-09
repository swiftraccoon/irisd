import Foundation
import IrisFFI
import Testing

/// The origin of these tests.
private func origin() throws -> ApiOrigin {
    try ApiOrigin.parse(text: "https://nvr.example:8443")
}

/// The head of an answer with `status` from the URL that the event 7 is kept at.
private func head(_ status: UInt16) -> AnswerHead {
    AnswerHead(
        status: status, contentType: "application/json",
        finalUrl: "https://nvr.example:8443/api/events/7/retain")
}

/// The motion `id` at `seconds`, kept until `until`.
private func motion(_ id: Int64, _ seconds: Int64, until: Int64? = nil) -> EventRecord {
    EventRecord(
        id: id, kind: .named("motion"), nvrTime: seconds * 1_000_000, retainUntil: until)
}

@Test func anEventIsKeptWithAPostAtItsPath() throws {
    let request = try origin().retainEvent(id: 7, until: 90_000_000)
    #expect(request.method() == "POST")
    #expect(request.url() == "https://nvr.example:8443/api/events/7/retain")
}

@Test func theBodyOfAKeepHoldsTheTimeAsText() throws {
    let request = try origin().retainEvent(id: 7, until: 90_000_000)
    #expect(request.body() == Data(#"{"until":"90000000"}"#.utf8))
}

@Test func theBodyOfAReleaseHoldsNull() throws {
    let request = try origin().retainEvent(id: 7, until: nil)
    #expect(request.body() == Data(#"{"until":null}"#.utf8))
}

@Test func aRequestThatSendsNothingHasNoBody() throws {
    #expect(try origin().cameras().body() == nil)
}

@Test func anEventIdThatIsNoneGivesNoKeepRequest() throws {
    #expect(throws: ClientError.self) {
        try origin().retainEvent(id: 0, until: nil)
    }
}

@Test func theAnswerOfAKeepGivesTheEventAsItIsKept() throws {
    let body = Data(#"{"id":7,"kind":"motion","nvr_time":5000000,"retain_until_us":90000000}"#.utf8)
    let kept = try origin().checkRetainEvent(head: head(200), body: body, id: 7)
    #expect(kept == motion(7, 5, until: 90_000_000))
}

@Test func anAnswerWithAnotherEventIsRefused() throws {
    let body = Data(#"{"id":8,"kind":"motion","nvr_time":5000000,"retain_until_us":null}"#.utf8)
    #expect(throws: ClientError.Answer(message: "retain response changed the event id")) {
        try origin().checkRetainEvent(head: head(200), body: body, id: 7)
    }
}

/// A timeline of the first minute with a motion at 5 s and at 31 s.
private func timeline() throws -> Timeline {
    try Timeline(
        window: try TimeWindow(fromUs: 0, toUs: 60_000_000), segments: [], selection: nil,
        events: [motion(7, 5), motion(8, 31)])
}

@Test func aTimelineGivesItsEventsInTheirOrder() throws {
    #expect(try timeline().events() == [motion(7, 5), motion(8, 31)])
}

@Test func anEventTakesThePlaceOfTheOneWithItsId() throws {
    let kept = try timeline().replacing(event: motion(8, 31, until: 90_000_000))
    #expect(kept.events() == [motion(7, 5), motion(8, 31, until: 90_000_000)])
}
