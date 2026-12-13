import IrisFFI
import IrisKit
import SwiftUI

/// The wall time `micros`, in microseconds since the Unix epoch, as a person reads a time of
/// day.
private func clock(_ micros: Int64) -> String {
    Date(timeIntervalSince1970: Double(micros) / 1_000_000)
        .formatted(date: .omitted, time: .standard)
}

/// The wall time `micros`, in microseconds since the Unix epoch, as a person reads a day and
/// its time of day.
private func dayAndClock(_ micros: Int64) -> String {
    Date(timeIntervalSince1970: Double(micros) / 1_000_000)
        .formatted(date: .abbreviated, time: .standard)
}

#if os(iOS)
    /// The margins of a row of controls. The touch areas of its buttons give a row of an
    /// iPhone its height, so it keeps a margin at its sides alone.
    private let rowMargins: Edge.Set = .horizontal
    /// The margins of the row of the window. On an iPhone it ends in a touch area at each
    /// side, whose picture stands 16 points in, so it keeps none.
    private let windowRowMargins: Edge.Set = []
    /// The space between two controls of the row of the window. On an iPhone their touch
    /// areas keep the pictures apart.
    private let windowRowSpacing: CGFloat = 0
#else
    /// The margins of a row of controls.
    private let rowMargins: Edge.Set = [.horizontal, .bottom]
    /// The margins of the row of the window.
    private let windowRowMargins: Edge.Set = .all
    /// The space between two controls of the row of the window.
    private let windowRowSpacing: CGFloat = 12
#endif

/// The timeline of a recorded window: what was recorded, the events, the ticks, and the
/// playhead. A tick stands at each time the timeline of `iris-client` marks: every five
/// minutes of a window of two hours or less, and every hour of a longer one. The bar shows
/// the marks of an export too, with the range between them. The timeline of `iris-client`
/// places each. A tap seeks to the time under it, and a drag to the time under where it
/// ends, unless it moved up or down (`TimelineTouch`).
///
/// To accessibility the bar is one element whose value is the time at the playhead. It is
/// adjusted a twelfth of the window later or earlier (`Playback.step(_:)`).
///
/// Two views draw the bar, one over the other. `Ground` draws what the window shows
/// wherever the player is, and `Overlay` draws the marks and the playhead over it. A
/// reading of the player moves the playhead alone, so it draws `Overlay` again and leaves
/// `Ground` as it was drawn.
struct TimelineBar: View {
    let playback: Playback

    var body: some View {
        // The playhead is read here for the value of the bar alone. Its change runs this
        // body, which hands `Ground` the model it has, so the body of `Ground` does not
        // run for it.
        let playhead = playback.playheadUs
        GeometryReader { geometry in
            Ground(playback: playback)
                .overlay { Overlay(playback: playback) }
                .contentShape(Rectangle())
                .gesture(
                    SpatialTapGesture().onEnded { touch in
                        seek(toX: touch.location.x, of: geometry.size.width)
                    }
                )
                // A drag is taken once it has moved `dragStart`, and runs beside the
                // gesture of a column that scrolls: a drag taken sooner keeps the column
                // from it.
                .simultaneousGesture(
                    DragGesture(minimumDistance: TimelineTouch.dragStart).onEnded { touch in
                        if TimelineTouch.seeks(movedBy: touch.translation) {
                            seek(toX: touch.location.x, of: geometry.size.width)
                        }
                    }
                )
        }
        .frame(height: 48)
        .accessibilityElement()
        .accessibilityLabel("Timeline")
        .accessibilityValue(playhead.map(dayAndClock) ?? "")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                Task { await playback.step(.later) }
            case .decrement:
                Task { await playback.step(.earlier) }
            @unknown default:
                break
            }
        }
    }

    /// Seeks to the time under `x` of a bar `width` wide.
    private func seek(toX x: CGFloat, of width: CGFloat) {
        guard let timeline = playback.timeline else {
            return
        }
        let wall = timeline.timeAtX(x: x, width: width)
        Task { await playback.seek(toWall: wall) }
    }

    /// What the bar shows of a window wherever the player is: its ground, then the spans,
    /// the events, and the ticks (`TimelineFills.ground`), as the Linux viewer draws them.
    ///
    /// It reads the timeline, the spans, and the events of the model, and nothing that a
    /// reading of the player sets. So its body runs, and its canvas is drawn, when a window
    /// opens or goes and when an event is kept or released, and not as the player plays.
    private struct Ground: View {
        let playback: Playback

        var body: some View {
            // The model is read here, so that a change of any of these draws the ground
            // again.
            let timeline = playback.timeline
            let segments = playback.segments
            let events = playback.events
            Canvas { context, size in
                context.fill(
                    Path(CGRect(origin: .zero, size: size)), with: .color(TimelineBar.ground))
                guard let timeline else {
                    return
                }
                TimelineBar.fill(
                    TimelineFills.ground(
                        timeline, segments: segments, events: events, size: size),
                    in: &context)
            }
        }
    }

    /// What the bar shows over its ground: the range between the two marks with each mark,
    /// and the playhead over them (`TimelineFills.overlay`). Where it fills nothing, the
    /// ground shows through.
    ///
    /// It reads the playhead and the marks, so each reading of a player that plays draws
    /// it again: four rectangles at most.
    private struct Overlay: View {
        let playback: Playback

        var body: some View {
            // The model is read here, so that a change of any of these draws the overlay
            // again.
            let timeline = playback.timeline
            let markIn = playback.markInUs
            let markOut = playback.markOutUs
            let playhead = playback.playheadUs
            Canvas { context, size in
                guard let timeline else {
                    return
                }
                TimelineBar.fill(
                    TimelineFills.overlay(
                        timeline, markIn: markIn, markOut: markOut, playhead: playhead,
                        size: size),
                    in: &context)
            }
        }
    }

    /// The colour of the bar where nothing is drawn over it.
    private static let ground = Color(white: 0.12)
    /// The colour of a recorded span whose file the daemon has closed.
    private static let sealed = Color(red: 0.25, green: 0.55, blue: 0.85)
    /// The colour of a recorded span whose file still grows.
    private static let open = Color(red: 0.35, green: 0.7, blue: 0.45)
    /// The colour of an event that is not kept. A kept event is white.
    private static let event = Color(red: 0.95, green: 0.75, blue: 0.2)
    /// The colour of a tick.
    private static let tick = Color(white: 0.5)
    /// The colour of the playhead.
    private static let playhead = Color(red: 1, green: 0.3, blue: 0.3)
    /// The colour of the range between the two marks, which lets the ground show through.
    /// A mark is white.
    private static let marked = Color(white: 1, opacity: 0.18)

    /// Fills each rectangle of `fills` in `context` with the colour of its part, in order.
    private static func fill(_ fills: [TimelineFill], in context: inout GraphicsContext) {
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
///
/// To accessibility a cell with a time is a button named by that time, and a cell without
/// one, which a touch does nothing to, is hidden.
struct ThumbnailStrip: View {
    let playback: Playback

    var body: some View {
        let thumbnails = playback.thumbnails
        HStack(spacing: 1) {
            ForEach(0..<Thumbnails.count, id: \.self) { index in
                let time = thumbnails.times[index]
                Color(white: 0.08)
                    .frame(maxWidth: .infinity)
                    .frame(height: 40)
                    .overlay { picture(thumbnails.slots[index]) }
                    .clipped()
                    .contentShape(Rectangle())
                    .onTapGesture { seek(to: time) }
                    .accessibilityElement()
                    .accessibilityLabel(time.map { "Picture at \(clock($0))" } ?? "")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { seek(to: time) }
                    .accessibilityHidden(time == nil)
            }
        }
    }

    /// Seeks to `time`, the time of a cell, when the cell has one.
    private func seek(to time: Int64?) {
        if let time {
            Task { await playback.seek(toWall: time) }
        }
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
        // Side by side where the row has the room, and one under the other where it lacks
        // it, as under large text: words squeezed beside the buttons break inside a word.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                event
                Spacer()
                refusal
            }
            VStack(alignment: .leading, spacing: 0) {
                event
                refusal
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .touchAreaForButtons()
        .padding(rowMargins, 8)
        // The sheet is set outside the touch areas, so the buttons of its list and of its
        // bar stay as the system draws them there.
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
                            Text(clock(event.nvrTime))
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

    /// The way to the list, and the event at the playhead with the button that keeps it or
    /// releases it.
    @ViewBuilder private var event: some View {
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
    }

    /// Why the daemon would not keep or release the event, when it would not.
    @ViewBuilder private var refusal: some View {
        if let refusal = playback.keepRefusal {
            Text(refusal.message)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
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
                .disabled(!playback.canExport)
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
                    // The label is the one the system gives a share link, with its touch
                    // area. The link keeps the style that the system gives it, as the menu
                    // of the window does.
                    ShareLink(item: file) {
                        Label("Share…", systemImage: "square.and.arrow.up")
                            .touchArea()
                    }
                    .buttonStyle(.automatic)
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
        .touchAreaForButtons()
        .padding(rowMargins, 8)
    }

    /// The words of the model about `phase`.
    private func words(of phase: Export.Phase) -> some View {
        Text(phase.caption ?? "")
            .font(.callout)
            .foregroundStyle(.secondary)
    }
}

/// The time at the playhead on one line, or a dash before the player has a place. It shows
/// the day and the time. Where the row lacks the room for both it draws them smaller, and
/// where that lacks the room too it draws the time alone, which shrinks before it is cut. A
/// row is narrow beside the picture, and under large text.
///
/// The clock is a view apart from `PlaybackView`, so a reading of the player that moves the
/// playhead runs the body of the clock and not the body of the screen.
struct PlayheadClock: View {
    let playback: Playback

    var body: some View {
        if let playhead = playback.playheadUs {
            ViewThatFits(in: .horizontal) {
                Text(dayAndClock(playhead))
                    .font(.callout.monospacedDigit())
                Text(dayAndClock(playhead))
                    .font(.caption.monospacedDigit())
                Text(clock(playhead))
                    .font(.callout.monospacedDigit())
                    .minimumScaleFactor(0.4)
            }
            .lineLimit(1)
        } else {
            Text(verbatim: "–")
                .font(.callout.monospacedDigit())
        }
    }
}

/// The playback of the recordings of one camera: the picture, the timeline, and the window a
/// person picks, with the way back to the live view.
///
/// The controls stand under the picture. On an iPhone held on its side they stand beside
/// it, in a column, and the picture takes the height of the screen.
///
/// The body of the screen reads nothing that a reading of the player sets while the player
/// plays on: the playhead is read by `PlayheadClock`, by `TimelineBar`, and by nothing else.
struct PlaybackView: View {
    let grid: LiveGrid
    let playback: Playback

    #if os(iOS)
        /// The width of the column of controls beside the picture: about that of the
        /// content of an iPhone held upright, so each row fits there as it does under the
        /// picture.
        private static let columnWidth: CGFloat = 360

        /// The class of the height of the screen, which is compact on an iPhone held on
        /// its side.
        @Environment(\.verticalSizeClass) private var verticalSizeClass

        /// Whether the controls stand beside the picture: where the height is compact, and
        /// controls under the picture would leave it the lesser part of that height.
        private var isBeside: Bool { verticalSizeClass == .compact }
    #else
        /// Whether the controls stand beside the picture, which they never do on a Mac.
        private var isBeside: Bool { false }
    #endif

    var body: some View {
        // One layout holds the picture and the controls and changes its direction, where a
        // branch would make two views of each. A turn of the phone moves the same views, so
        // the tasks under them run on: the recording is not opened again, and it plays on.
        let layout =
            isBeside ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
        layout {
            picture
            column
        }
        .navigationTitle(playback.camera.name)
        .titleInTheBar()
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button("Live", systemImage: "chevron.backward") {
                    grid.leaveRecordings()
                }
                // A bar of a Mac draws the picture alone, so the pointer is told what it
                // does.
                .help("Live")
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

    /// The picture of the player, under the words of a window that shows none. It takes
    /// the room that the controls leave.
    private var picture: some View {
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
    }

    /// The controls, under the picture or beside it. Beside it they are a column of
    /// `columnWidth` that scrolls when its rows are taller than the screen, so the picture
    /// never scrolls. Under it the column is as tall as its rows and does not scroll. An
    /// iPhone has the scroll view either way, so a turn keeps the rows and what they hold:
    /// an open list of events stays open.
    @ViewBuilder private var column: some View {
        #if os(iOS)
            ScrollView {
                rows
            }
            .scrollDisabled(!isBeside)
            .scrollBounceBehavior(.basedOnSize)
            .frame(width: isBeside ? Self.columnWidth : nil)
            .fixedSize(horizontal: false, vertical: !isBeside)
        #else
            rows
        #endif
    }

    /// The rows of controls from the top: the thumbnails, the timeline, the window and the
    /// player, the marks, the events, and the export.
    private var rows: some View {
        VStack(spacing: 0) {
            ThumbnailStrip(playback: playback)
            TimelineBar(playback: playback)
            controls
            marks
            EventRow(playback: playback)
            ExportRow(playback: playback)
        }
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
            .disabled(!playback.canClearMarks)
            Spacer()
            if let words = playback.marksCaption {
                Text(words)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .disabled(playback.phase != .ready)
        .touchAreaForButtons()
        .padding(rowMargins, 8)
    }

    /// The window and the player: the steps to the window before and after, the menu of
    /// its length, the time at the playhead, and the button that plays and pauses.
    private var controls: some View {
        HStack(spacing: windowRowSpacing) {
            Button("Earlier", systemImage: "chevron.left") {
                Task { await playback.earlier() }
            }
            // The menu and its items keep the style that the system gives them, and the
            // label of the menu takes the touch area itself.
            Menu {
                ForEach(WindowChoice.Length.allCases) { length in
                    Button(length.label) {
                        Task { await playback.pick(length) }
                    }
                }
            } label: {
                Text(playback.choice.length.label)
                    .touchArea()
            }
            .buttonStyle(.automatic)
            Button("Later", systemImage: "chevron.right") {
                Task { await playback.later() }
            }
            .disabled(!playback.canGoLater)
            Spacer(minLength: 0)
            PlayheadClock(playback: playback)
            Spacer(minLength: 0)
            Button(
                playback.isPlaying ? "Pause" : "Play",
                systemImage: playback.isPlaying ? "pause.fill" : "play.fill"
            ) {
                playback.togglePlay()
            }
            .disabled(playback.phase != .ready)
        }
        .labelStyle(.iconOnly)
        .touchAreaForButtons()
        .padding(windowRowMargins, 8)
    }
}
