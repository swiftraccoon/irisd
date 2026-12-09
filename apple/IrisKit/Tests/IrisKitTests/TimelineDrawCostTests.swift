import CoreGraphics
import Foundation
import IrisFFI
import IrisKit
import SwiftUI
import Testing

/// A day's timeline and the spans and events it was made from.
private struct Day {
    let timeline: Timeline
    let segments: [Segment]
    let events: [EventRecord]
}

/// A day of 144 sealed spans of ten minutes and `count` events spread evenly, every
/// fiftieth kept.
private func day(count: Int) throws -> Day {
    let segments = (0..<144).map { index in
        Segment(
            start: Int64(index) * 600_000_000,
            end: Int64(index + 1) * 600_000_000,
            sealed: true)
    }
    let step = 86_400_000_000 / Int64(count)
    let events = (0..<count).map { index in
        let time = Int64(index) * step
        let retainUntil = index % 50 == 0 ? time + 3_600_000_000 : nil
        return EventRecord(
            id: Int64(index + 1), kind: .named("motion"), nvrTime: time,
            retainUntil: retainUntil)
    }
    let window = try TimeWindow(fromUs: 0, toUs: 86_400_000_000)
    let timeline = try Timeline(
        window: window, segments: segments, selection: nil, events: events)
    return Day(timeline: timeline, segments: segments, events: events)
}

/// The length of `duration` in microseconds.
private func micros(_ duration: Duration) -> Double {
    let parts = duration.components
    return Double(parts.seconds) * 1_000_000 + Double(parts.attoseconds) / 1_000_000_000_000
}

/// The median of `values`.
private func median(_ values: [Double]) -> Double {
    let sorted = values.sorted()
    let middle = sorted.count / 2
    if sorted.count % 2 == 0 {
        return (sorted[middle - 1] + sorted[middle]) / 2
    }
    return sorted[middle]
}

/// The median time of filling `fills` into a bitmap of the bar at scale 3.
private func bitmapMedian(fills: [TimelineFill]) -> Double {
    let context = CGContext(
        data: nil, width: 1170, height: 144, bitsPerComponent: 8, bytesPerRow: 1170 * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    guard let context else { return 0 }
    context.scaleBy(x: 3, y: 3)
    context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    let clock = ContinuousClock()
    var times: [Double] = []
    for _ in 0..<20 {
        let begun = clock.now
        for fill in fills {
            context.fill(fill.rect)
        }
        times.append(micros(clock.now - begun))
    }
    return median(times)
}

/// The colour of a fill of `part`, as the app fills it.
private func colour(of part: TimelineFill.Part) -> Color {
    switch part {
    case .sealed: return Color(red: 0.25, green: 0.55, blue: 0.85)
    case .open: return Color(red: 0.35, green: 0.7, blue: 0.45)
    case .event: return Color(red: 0.95, green: 0.75, blue: 0.2)
    case .kept: return .white
    case .tick: return Color(white: 0.5)
    case .range: return Color(white: 1, opacity: 0.18)
    case .mark: return .white
    case .playhead: return Color(red: 1, green: 0.3, blue: 0.3)
    }
}

/// The median time of rendering `fills` in a Canvas of the bar at scale 3, or nothing when
/// no image comes.
@MainActor private func canvasMedian(fills: [TimelineFill]) -> Double? {
    let canvas = Canvas { context, _ in
        for fill in fills {
            context.fill(Path(fill.rect), with: .color(colour(of: fill.part)))
        }
    }
    .frame(width: 390, height: 48)
    let clock = ContinuousClock()
    var times: [Double] = []
    for _ in 0..<20 {
        let renderer = ImageRenderer(content: canvas)
        renderer.scale = 3
        let begun = clock.now
        guard renderer.cgImage != nil else { return nil }
        times.append(micros(clock.now - begun))
    }
    return median(times)
}

/// The cost of drawing a day's timeline, measured when `IRIS_MEASURE` is `1`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["IRIS_MEASURE"] == "1"))
struct TimelineDrawCostTests {
    /// Measures the ground fills, the bitmap fills, and the canvas render at three counts.
    @MainActor @Test func theCostOfADay() throws {
        let bar = CGSize(width: 390, height: 48)
        let clock = ContinuousClock()
        for count in [1_000, 20_000, 100_000] {
            let day = try day(count: count)
            var fills: [TimelineFill] = []
            var groundTimes: [Double] = []
            for _ in 0..<20 {
                let begun = clock.now
                fills = TimelineFills.ground(
                    day.timeline, segments: day.segments, events: day.events, size: bar)
                groundTimes.append(micros(clock.now - begun))
            }
            let bitmap = bitmapMedian(fills: fills)
            let canvas = canvasMedian(fills: fills)
            let canvasText = canvas.map { String(Int($0.rounded())) } ?? "none"
            let line =
                "timeline-cost: events=\(count) fills=\(fills.count) "
                + "ground_us=\(Int(median(groundTimes).rounded()))/"
                + "\(Int((groundTimes.max() ?? 0).rounded())) "
                + "bitmap_us=\(Int(bitmap.rounded())) canvas_us=\(canvasText)"
            print(line)
            #expect(fills.count == 144 + count + 23)
        }
    }
}
