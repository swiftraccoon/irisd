import CoreGraphics
import IrisFFI
import IrisKit
import Testing

/// The window of one minute.
private func minute() throws -> TimeWindow {
    try TimeWindow(fromUs: 0, toUs: 60_000_000)
}

/// The window of ten minutes.
private func tenMinutes() throws -> TimeWindow {
    try TimeWindow(fromUs: 0, toUs: 600_000_000)
}

/// An event with the id `id` at `micros`, retained until `retainUntil` when it is set.
private func event(_ id: Int64, at micros: Int64, retainUntil: Int64? = nil) -> EventRecord {
    EventRecord(id: id, kind: .named("motion"), nvrTime: micros, retainUntil: retainUntil)
}

/// The timeline of `window` with `segments` and `events`.
private func timeline(window: TimeWindow, segments: [Segment], events: [EventRecord]) throws
    -> Timeline
{
    try Timeline(window: window, segments: segments, selection: nil, events: events)
}

/// The bar of these tests: 600 points wide and 40 high.
private let bar = CGSize(width: 600, height: 40)

@Test func aSealedSpanIsFilledInItsBand() throws {
    let segments = [Segment(start: 10_000_000, end: 12_000_000, sealed: true)]
    let timeline = try timeline(window: try minute(), segments: segments, events: [])
    let fills = TimelineFills.ground(timeline, segments: segments, events: [], size: bar)
    #expect(
        fills == [
            TimelineFill(part: .sealed, rect: CGRect(x: 100, y: 14, width: 20, height: 18))
        ])
}

@Test func anOpenSpanIsMarkedOpen() throws {
    let segments = [Segment(start: 30_000_000, end: 32_000_000, sealed: false)]
    let timeline = try timeline(window: try minute(), segments: segments, events: [])
    let fills = TimelineFills.ground(timeline, segments: segments, events: [], size: bar)
    #expect(
        fills == [
            TimelineFill(part: .open, rect: CGRect(x: 300, y: 14, width: 20, height: 18))
        ])
}

@Test func aSpanNarrowerThanAPointIsAPointWide() throws {
    let segments = [Segment(start: 30_000_000, end: 30_000_000, sealed: true)]
    let timeline = try timeline(window: try minute(), segments: segments, events: [])
    let fills = TimelineFills.ground(timeline, segments: segments, events: [], size: bar)
    #expect(
        fills == [
            TimelineFill(part: .sealed, rect: CGRect(x: 300, y: 14, width: 1, height: 18))
        ])
}

@Test func anEventIsAThinMark() throws {
    let events = [event(7, at: 5_000_000)]
    let timeline = try timeline(window: try minute(), segments: [], events: events)
    let fills = TimelineFills.ground(timeline, segments: [], events: events, size: bar)
    #expect(
        fills == [
            TimelineFill(part: .event, rect: CGRect(x: 49.5, y: 4, width: 1, height: 8))
        ])
}

@Test func aKeptEventIsATallerMark() throws {
    let events = [event(7, at: 5_000_000, retainUntil: 9_000_000_000)]
    let timeline = try timeline(window: try minute(), segments: [], events: events)
    let fills = TimelineFills.ground(timeline, segments: [], events: events, size: bar)
    #expect(
        fills == [
            TimelineFill(part: .kept, rect: CGRect(x: 49, y: 2, width: 2, height: 12))
        ])
}

@Test func aTickIsFilledAtTheFootOfTheBar() throws {
    let segments = [Segment(start: 10_000_000, end: 12_000_000, sealed: true)]
    let events = [event(7, at: 5_000_000)]
    let timeline = try timeline(window: try tenMinutes(), segments: segments, events: events)
    let fills = TimelineFills.ground(timeline, segments: segments, events: events, size: bar)
    #expect(
        fills == [
            TimelineFill(part: .sealed, rect: CGRect(x: 10, y: 14, width: 2, height: 18)),
            TimelineFill(part: .event, rect: CGRect(x: 4.5, y: 4, width: 1, height: 8)),
            TimelineFill(part: .tick, rect: CGRect(x: 300, y: 34, width: 1, height: 6)),
        ])
}

@Test func theGroundIsSpansThenEventsThenTicks() throws {
    let segments = [
        Segment(start: 10_000_000, end: 12_000_000, sealed: true),
        Segment(start: 30_000_000, end: 31_000_000, sealed: false),
    ]
    let events = [event(7, at: 5_000_000), event(8, at: 15_000_000, retainUntil: 9_000_000_000)]
    let timeline = try timeline(window: try tenMinutes(), segments: segments, events: events)
    let fills = TimelineFills.ground(timeline, segments: segments, events: events, size: bar)
    #expect(
        fills == [
            TimelineFill(part: .sealed, rect: CGRect(x: 10, y: 14, width: 2, height: 18)),
            TimelineFill(part: .open, rect: CGRect(x: 30, y: 14, width: 1, height: 18)),
            TimelineFill(part: .event, rect: CGRect(x: 4.5, y: 4, width: 1, height: 8)),
            TimelineFill(part: .kept, rect: CGRect(x: 14, y: 2, width: 2, height: 12)),
            TimelineFill(part: .tick, rect: CGRect(x: 300, y: 34, width: 1, height: 6)),
        ])
}

@Test func aWindowWithNothingRecordedHasOnlyTicks() throws {
    let timeline = try timeline(window: try tenMinutes(), segments: [], events: [])
    let fills = TimelineFills.ground(timeline, segments: [], events: [], size: bar)
    #expect(
        fills == [
            TimelineFill(part: .tick, rect: CGRect(x: 300, y: 34, width: 1, height: 6))
        ])
}

@Test func theRangeNeedsBothMarks() throws {
    let timeline = try timeline(window: try minute(), segments: [], events: [])
    let fills = TimelineFills.overlay(
        timeline, markIn: 15_000_000, markOut: nil, playhead: nil, size: bar)
    #expect(
        fills == [
            TimelineFill(part: .mark, rect: CGRect(x: 149.5, y: 0, width: 1, height: 40))
        ])
}

@Test func theRangeIsFilledBeforeItsMarks() throws {
    let timeline = try timeline(window: try minute(), segments: [], events: [])
    let fills = TimelineFills.overlay(
        timeline, markIn: 15_000_000, markOut: 45_000_000, playhead: nil, size: bar)
    #expect(
        fills == [
            TimelineFill(part: .range, rect: CGRect(x: 150, y: 0, width: 300, height: 40)),
            TimelineFill(part: .mark, rect: CGRect(x: 149.5, y: 0, width: 1, height: 40)),
            TimelineFill(part: .mark, rect: CGRect(x: 449.5, y: 0, width: 1, height: 40)),
        ])
}

@Test func thePlayheadIsFilledLast() throws {
    let timeline = try timeline(window: try minute(), segments: [], events: [])
    let fills = TimelineFills.overlay(
        timeline, markIn: 15_000_000, markOut: 45_000_000, playhead: 30_000_000, size: bar)
    #expect(
        fills == [
            TimelineFill(part: .range, rect: CGRect(x: 150, y: 0, width: 300, height: 40)),
            TimelineFill(part: .mark, rect: CGRect(x: 149.5, y: 0, width: 1, height: 40)),
            TimelineFill(part: .mark, rect: CGRect(x: 449.5, y: 0, width: 1, height: 40)),
            TimelineFill(part: .playhead, rect: CGRect(x: 299, y: 0, width: 2, height: 40)),
        ])
}

@Test func noPlayheadGivesNoFillForIt() throws {
    let timeline = try timeline(window: try minute(), segments: [], events: [])
    let fills = TimelineFills.overlay(
        timeline, markIn: 15_000_000, markOut: 45_000_000, playhead: nil, size: bar)
    #expect(
        fills == [
            TimelineFill(part: .range, rect: CGRect(x: 150, y: 0, width: 300, height: 40)),
            TimelineFill(part: .mark, rect: CGRect(x: 149.5, y: 0, width: 1, height: 40)),
            TimelineFill(part: .mark, rect: CGRect(x: 449.5, y: 0, width: 1, height: 40)),
        ])
}

@Test func nothingSetGivesNoOverlay() throws {
    let timeline = try timeline(window: try minute(), segments: [], events: [])
    let fills = TimelineFills.overlay(timeline, markIn: nil, markOut: nil, playhead: nil, size: bar)
    #expect(fills.isEmpty)
}
