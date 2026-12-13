import CoreGraphics
import IrisFFI

/// One rectangle that the timeline bar fills, in the coordinates of the bar.
public struct TimelineFill: Equatable, Sendable {
    /// What a rectangle of the bar shows, which decides its colour.
    public enum Part: Equatable, Sendable {
        /// A recorded span whose file the daemon has closed.
        case sealed
        /// A recorded span whose file still grows.
        case open
        /// An event that is not retained.
        case event
        /// An event whose footage is retained.
        case kept
        /// A tick of the timeline: one every five minutes of a window of two hours or less,
        /// and one every hour of a longer window.
        case tick
        /// The range between the two export marks.
        case range
        /// An export mark.
        case mark
        /// The time the player shows.
        case playhead
    }

    /// What the rectangle shows.
    public let part: Part
    /// The rectangle, in the coordinates of the bar.
    public let rect: CGRect

    /// Makes the rectangle of `part` with `rect`, in the coordinates of the bar.
    public init(part: Part, rect: CGRect) {
        self.part = part
        self.rect = rect
    }
}

/// The rectangles of the timeline bar, in the order they are drawn.
public enum TimelineFills {
    /// What the bar shows of a window wherever the player is: the spans, then the events,
    /// then the ticks.
    public static func ground(
        _ timeline: Timeline, segments: [Segment], events: [EventRecord], size: CGSize
    ) -> [TimelineFill] {
        let width = size.width
        let height = size.height
        var fills: [TimelineFill] = []
        for (span, extent) in zip(segments, timeline.spanExtents(width: width)) {
            let wide = max(extent.endX - extent.startX, 1)
            fills.append(
                TimelineFill(
                    part: span.sealed ? .sealed : .open,
                    rect: CGRect(
                        x: extent.startX, y: height * 0.35, width: wide,
                        height: height * 0.45)))
        }
        for (event, x) in zip(events, timeline.eventXs(width: width)) {
            if event.retainUntil != nil {
                fills.append(
                    TimelineFill(
                        part: .kept,
                        rect: CGRect(x: x - 1, y: height * 0.05, width: 2, height: height * 0.3)))
            } else {
                fills.append(
                    TimelineFill(
                        part: .event,
                        rect: CGRect(x: x - 0.5, y: height * 0.1, width: 1, height: height * 0.2)))
            }
        }
        for x in timeline.tickXs(width: width) {
            fills.append(
                TimelineFill(
                    part: .tick,
                    rect: CGRect(x: x, y: height * 0.85, width: 1, height: height * 0.15)))
        }
        return fills
    }

    /// What the bar shows over the ground: the range between the two marks when both are
    /// set, then each mark that is set, then the playhead when there is one.
    public static func overlay(
        _ timeline: Timeline, markIn: Int64?, markOut: Int64?, playhead: Int64?, size: CGSize
    ) -> [TimelineFill] {
        let width = size.width
        let height = size.height
        var fills: [TimelineFill] = []
        if let markIn, let markOut {
            let range = timeline.extent(from: markIn, to: markOut, width: width)
            fills.append(
                TimelineFill(
                    part: .range,
                    rect: CGRect(
                        x: range.startX, y: 0, width: max(range.endX - range.startX, 1),
                        height: height)))
        }
        for mark in [markIn, markOut].compactMap(\.self) {
            let x = timeline.timeToX(time: mark, width: width)
            fills.append(
                TimelineFill(
                    part: .mark, rect: CGRect(x: x - 0.5, y: 0, width: 1, height: height)))
        }
        if let playhead {
            let x = timeline.timeToX(time: playhead, width: width)
            fills.append(
                TimelineFill(
                    part: .playhead, rect: CGRect(x: x - 1, y: 0, width: 2, height: height)))
        }
        return fills
    }
}
