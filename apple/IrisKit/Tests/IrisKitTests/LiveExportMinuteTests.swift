import IrisFFI
import Testing

/// The instant the tests name their times against, in microseconds since the Unix epoch.
private let nowUs: Int64 = 1_700_000_000_000_000

/// The minute that `exportMinute` picks out of segments.
struct LiveExportMinute {
    @Test func aSegmentThatReachesThePresentGivesItsLatestMinute() {
        let minute = exportMinute(
            in: [Segment(start: nowUs - 600_000_000, end: nowUs, sealed: true)], before: nowUs)
        guard let minute = minute else {
            Issue.record("the segment held no minute")
            return
        }
        #expect(minute.fromUs == nowUs - 120_000_000)
        #expect(minute.toUs == nowUs - 60_000_000)
    }

    @Test func aSegmentThatEndedNinetySecondsAgoGivesTheMinuteThatEndsThere() {
        let segments = [
            Segment(start: nowUs - 300_000_000, end: nowUs - 90_000_000, sealed: true),
            Segment(start: nowUs - 30_000_000, end: nowUs, sealed: true),
        ]
        let minute = exportMinute(in: segments, before: nowUs)
        guard let minute = minute else {
            Issue.record("the segments held no minute")
            return
        }
        #expect(minute.fromUs == nowUs - 150_000_000)
        #expect(minute.toUs == nowUs - 90_000_000)
    }

    @Test func aSegmentThatBeginsAtTheBoundaryHoldsTheMinute() {
        let minute = exportMinute(
            in: [Segment(start: nowUs - 120_000_000, end: nowUs, sealed: true)], before: nowUs)
        guard let minute = minute else {
            Issue.record("the segment held no minute")
            return
        }
        #expect(minute.fromUs == nowUs - 120_000_000)
        #expect(minute.toUs == nowUs - 60_000_000)
    }

    @Test func aSegmentThatBeginsPastTheBoundaryHoldsNoMinute() {
        let minute = exportMinute(
            in: [Segment(start: nowUs - 119_999_999, end: nowUs, sealed: true)], before: nowUs)
        guard case .none = minute else {
            Issue.record("the segment held a minute")
            return
        }
    }

    @Test func aSegmentOfThirtySecondsHoldsNoMinute() {
        let minute = exportMinute(
            in: [Segment(start: nowUs - 30_000_000, end: nowUs, sealed: true)], before: nowUs)
        guard case .none = minute else {
            Issue.record("the segment held a minute")
            return
        }
    }

    @Test func noSegmentHoldsAMinute() {
        guard case .none = exportMinute(in: [], before: nowUs) else {
            Issue.record("no segment held a minute")
            return
        }
    }

    @Test func twoSegmentsThatHoldMinutesGiveTheLaterOne() {
        let segments = [
            Segment(start: nowUs - 600_000_000, end: nowUs - 300_000_000, sealed: true),
            Segment(start: nowUs - 300_000_000, end: nowUs - 120_000_000, sealed: true),
        ]
        let minute = exportMinute(in: segments, before: nowUs)
        guard let minute = minute else {
            Issue.record("the segments held no minute")
            return
        }
        #expect(minute.fromUs == nowUs - 180_000_000)
        #expect(minute.toUs == nowUs - 120_000_000)
    }
}
