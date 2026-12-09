import IrisFFI
import IrisKit
import SwiftUI

/// The timeline of a recorded window: what was recorded, the events, a tick at each step of
/// the model, and the playhead. It shows the marks of an export too, with the range between
/// them. The timeline of `iris-client` places each. A touch seeks to the time under it.
struct TimelineBar: View {
    let playback: Playback

    var body: some View {
        // The model is read here, so that a change of any of these draws the bar again.
        let timeline = playback.timeline
        let segments = playback.segments
        let events = playback.events
        let playhead = playback.playheadUs
        let marks = [playback.markInUs, playback.markOutUs]
        GeometryReader { geometry in
            Canvas { context, size in
                context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Self.ground))
                guard let timeline else {
                    return
                }
                Self.draw(
                    timeline, segments: segments, events: events, marks: marks,
                    playhead: playhead, in: &context, size: size)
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
    private static let marked = Color(white: 1, opacity: 0.18)

    /// Draws the bar as the Linux viewer draws its own: the spans, then the events, the
    /// ticks, the range between the two marks with each mark, and the playhead over them.
    private static func draw(
        _ timeline: Timeline, segments: [Segment], events: [EventRecord], marks: [Int64?],
        playhead: Int64?, in context: inout GraphicsContext, size: CGSize
    ) {
        let fills =
            TimelineFills.ground(timeline, segments: segments, events: events, size: size)
            + TimelineFills.overlay(
                timeline, markIn: marks[0], markOut: marks[1], playhead: playhead, size: size)
        for fill in fills {
            context.fill(Path(fill.rect), with: .color(colour(of: fill.part)))
        }
    }

    /// The colour the bar fills a rectangle of `part` with.
    private static func colour(of part: TimelineFill.Part) -> Color {
        switch part {
        case .sealed: return sealed
        case .open: return open
        case .event: return event
        case .kept: return .white
        case .tick: return tick
        case .range: return marked
        case .mark: return .white
        case .playhead: return Self.playhead
        }
    }
}

/// The strip of thumbnails over the timeline: one picture for each twelfth of the window
/// that shows a recording. A touch on a picture seeks to its time.
///
/// A picture is laid over its cell and cut to it. A picture that fills a cell is wider than
/// the cell on a narrow screen, and as the content of the cell it would widen the strip and
/// the whole view past the screen.
struct ThumbnailStrip: View {
    let playback: Playback

    var body: some View {
        let thumbnails = playback.thumbnails
        HStack(spacing: 1) {
            ForEach(0..<Thumbnails.count, id: \.self) { index in
                Color(white: 0.08)
                    .frame(maxWidth: .infinity)
                    .frame(height: 40)
                    .overlay { picture(thumbnails.slots[index]) }
                    .clipped()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if let time = thumbnails.times[index] {
                            Task { await playback.seek(toWall: time) }
                        }
                    }
            }
        }
        .accessibilityLabel("Thumbnails")
    }

    /// The picture of a slot, or nothing while the slot has none and its dark cell shows.
    @ViewBuilder
    private func picture(_ slot: Thumbnails.Slot) -> some View {
        if case .image(let image) = slot {
            Image(decorative: image, scale: 1)
                .resizable()
                .scaledToFill()
        }
    }
}

/// The event at the playhead, with the button that keeps it or releases it, and the way to
/// the list of the events of the window. A touch on an event of the list seeks to it.
struct EventRow: View {
    let playback: Playback

    /// Whether the list of events is open.
    @State private var listing = false

    var body: some View {
        HStack(spacing: 12) {
            Button("Events", systemImage: "list.bullet") {
                listing = true
            }
            .disabled(playback.events.isEmpty)
            if let event = playback.eventAtPlayhead {
                Text(event.words)
                    .font(.callout)
                Button(event.retainUntil == nil ? "Keep" : "Release") {
                    Task { await playback.toggleKeep() }
                }
            }
            Spacer()
            if let refusal = playback.keepRefusal {
                Text(refusal.message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding([.horizontal, .bottom], 8)
        .sheet(isPresented: $listing) {
            NavigationStack {
                List(playback.events, id: \.id) { event in
                    Button {
                        listing = false
                        Task { await playback.seek(toWall: event.nvrTime) }
                    } label: {
                        HStack {
                            Text(event.words)
                            Spacer()
                            Text(Self.clock(event.nvrTime))
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .navigationTitle("Events")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") {
                            listing = false
                        }
                    }
                }
            }
            #if os(macOS)
                .frame(minWidth: 360, minHeight: 420)
            #endif
        }
    }

    /// The wall time `micros` as a person reads it.
    private static func clock(_ micros: Int64) -> String {
        Date(timeIntervalSince1970: Double(micros) / 1_000_000)
            .formatted(date: .omitted, time: .standard)
    }
}

/// The export of the marked range: the button that starts it, its progress with the way to
/// stop it, and the file once it is whole. An iPhone shares the file through the share
/// sheet, and a Mac moves it to where a person says. A refusal shows with what to do.
struct ExportRow: View {
    let playback: Playback

    /// Whether the panel that asks where to save is open.
    @State private var saving = false

    var body: some View {
        let export = playback.export
        HStack(spacing: 12) {
            switch export.phase {
            case .idle:
                Button("Export", systemImage: "square.and.arrow.down") {
                    playback.exportMarked()
                }
                .disabled(!canExport)
                Spacer()
            case .running:
                ProgressView()
                    .controlSize(.small)
                words(of: export.phase)
                Spacer()
                Button("Cancel") {
                    export.cancel()
                }
            case .done(let file):
                words(of: export.phase)
                Spacer()
                #if os(macOS)
                    Button("Save…") {
                        saving = true
                    }
                    .fileMover(isPresented: $saving, file: file) { result in
                        // The file that was moved is no file of the export any more.
                        if case .success = result {
                            export.clear()
                        }
                    }
                #else
                    ShareLink(item: file)
                #endif
                Button("Discard", systemImage: "xmark") {
                    export.clear()
                }
                .labelStyle(.iconOnly)
            case .refused(let refusal):
                VStack(alignment: .leading, spacing: 2) {
                    words(of: export.phase)
                    Text(refusal.advice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Dismiss", systemImage: "xmark") {
                    export.clear()
                }
                .labelStyle(.iconOnly)
            }
        }
        .padding([.horizontal, .bottom], 8)
    }

    /// Whether the marks make a range that the API takes.
    private var canExport: Bool {
        if case .range = playback.marked {
            return true
        }
        return false
    }

    /// The words of the model about `phase`.
    private func words(of phase: Export.Phase) -> some View {
        Text(phase.caption ?? "")
            .font(.callout)
            .foregroundStyle(.secondary)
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
            ThumbnailStrip(playback: playback)
            TimelineBar(playback: playback)
            controls
            marks
            EventRow(playback: playback)
            ExportRow(playback: playback)
        }
        .navigationTitle(playback.camera.name)
        .titleInTheBar()
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button("Live", systemImage: "chevron.backward") {
                    grid.leaveRecordings()
                }
            }
            if playback.pictureInPicture.isOffered {
                ToolbarItem {
                    PictureInPictureButton(pictureInPicture: playback.pictureInPicture)
                }
            }
        }
        .task { await playback.open() }
        .task { await playback.follow() }
    }

    /// The two marks of an export, the way to clear them, and what they make.
    private var marks: some View {
        HStack(spacing: 12) {
            Button("Mark in") {
                playback.markIn()
            }
            Button("Mark out") {
                playback.markOut()
            }
            Button("Clear marks", systemImage: "xmark") {
                playback.clearMarks()
            }
            .labelStyle(.iconOnly)
            .disabled(playback.markInUs == nil && playback.markOutUs == nil)
            Spacer()
            if let words = playback.marksCaption {
                Text(words)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .disabled(playback.phase != .ready)
        .padding([.horizontal, .bottom], 8)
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
            // The clock stays on one line on a narrow screen, and shrinks before it wraps.
            Text(clock)
                .font(.callout.monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.6)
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
