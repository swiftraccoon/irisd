import IrisFFI
import IrisKit
import SwiftUI

/// The timeline of a recorded window: what was recorded, the events, a tick at each step of
/// the model, and the playhead, each where the timeline of `iris-client` places it. A touch
/// seeks to the time under it.
struct TimelineBar: View {
    let playback: Playback

    var body: some View {
        // The model is read here, so that a change of any of these draws the bar again.
        let timeline = playback.timeline
        let segments = playback.segments
        let events = playback.events
        let playhead = playback.playheadUs
        GeometryReader { geometry in
            Canvas { context, size in
                context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Self.ground))
                guard let timeline else {
                    return
                }
                Self.draw(
                    timeline, segments: segments, events: events, playhead: playhead,
                    in: &context, size: size)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0).onEnded { touch in
                    guard let timeline else {
                        return
                    }
                    let wall = timeline.timeAtX(x: touch.location.x, width: geometry.size.width)
                    Task { await playback.seek(toWall: wall) }
                }
            )
        }
        .frame(height: 48)
        .accessibilityLabel("Timeline")
    }

    private static let ground = Color(white: 0.12)
    private static let sealed = Color(red: 0.25, green: 0.55, blue: 0.85)
    private static let open = Color(red: 0.35, green: 0.7, blue: 0.45)
    private static let event = Color(red: 0.95, green: 0.75, blue: 0.2)
    private static let tick = Color(white: 0.5)
    private static let playhead = Color(red: 1, green: 0.3, blue: 0.3)

    /// Draws the bar as the Linux viewer draws its own: the spans, then the events, the
    /// ticks, and the playhead over them.
    private static func draw(
        _ timeline: Timeline, segments: [Segment], events: [EventRecord], playhead: Int64?,
        in context: inout GraphicsContext, size: CGSize
    ) {
        let width = size.width
        let height = size.height
        func bar(_ x: Double, _ y: Double, _ wide: Double, _ high: Double, _ color: Color) {
            let rect = CGRect(x: x, y: height * y, width: wide, height: height * high)
            context.fill(Path(rect), with: .color(color))
        }
        for (span, extent) in zip(segments, timeline.spanExtents(width: width)) {
            let wide = max(extent.endX - extent.startX, 1)
            bar(extent.startX, 0.35, wide, 0.45, span.sealed ? sealed : open)
        }
        for (marked, x) in zip(events, timeline.eventXs(width: width)) {
            // A retained event is a taller white mark.
            if marked.retainUntil != nil {
                bar(x - 1, 0.05, 2, 0.3, .white)
            } else {
                bar(x - 0.5, 0.1, 1, 0.2, event)
            }
        }
        for x in timeline.tickXs(width: width) {
            bar(x, 0.85, 1, 0.15, tick)
        }
        if let playhead {
            bar(timeline.timeToX(time: playhead, width: width) - 1, 0, 2, 1, Self.playhead)
        }
    }
}

/// The playback of the recordings of one camera: the picture, the timeline, and the window a
/// person picks, with the way back to the live view.
struct PlaybackView: View {
    let grid: LiveGrid
    let playback: Playback

    /// The wall time of the playhead as a person reads it, or a dash before the player has
    /// a place.
    private var clock: String {
        guard let playhead = playback.playheadUs else {
            return "–"
        }
        let time = Date(timeIntervalSince1970: Double(playhead) / 1_000_000)
        return time.formatted(date: .abbreviated, time: .standard)
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color.black
                PictureLayer(layer: playback.layer)
                if let caption = playback.phase.caption {
                    Text(caption)
                        .font(.callout)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white)
                        .padding(8)
                }
            }
            TimelineBar(playback: playback)
            controls
        }
        .navigationTitle(playback.camera.name)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button("Live", systemImage: "chevron.backward") {
                    grid.leaveRecordings()
                }
            }
        }
        .task { await playback.open() }
        .task { await playback.follow() }
    }

    private var controls: some View {
        HStack(spacing: 12) {
            Button("Earlier", systemImage: "chevron.left") {
                Task { await playback.earlier() }
            }
            Menu(playback.choice.length.label) {
                ForEach(WindowChoice.Length.allCases) { length in
                    Button(length.label) {
                        Task { await playback.pick(length) }
                    }
                }
            }
            Button("Later", systemImage: "chevron.right") {
                Task { await playback.later() }
            }
            .disabled(!playback.canGoLater)
            Spacer()
            Text(clock)
                .font(.callout.monospacedDigit())
            Spacer()
            Button(
                playback.isPlaying ? "Pause" : "Play",
                systemImage: playback.isPlaying ? "pause.fill" : "play.fill"
            ) {
                playback.togglePlay()
            }
            .disabled(playback.phase != .ready)
        }
        .labelStyle(.iconOnly)
        .padding(8)
    }
}
