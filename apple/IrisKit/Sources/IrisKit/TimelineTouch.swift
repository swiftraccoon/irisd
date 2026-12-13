import CoreGraphics

/// What a touch on the bar of the timeline asks for. A tap seeks to the time under it. A
/// touch that moves is a drag, and these rules decide what a drag does.
public enum TimelineTouch {
    /// How far a touch moves, in points, before the bar takes it as a drag. A column that
    /// scrolls takes a touch that moves up or down before that. With a drag taken at 10
    /// points the column did not scroll from the bar, and at 20 it did.
    public static let dragStart: CGFloat = 20

    /// Whether a drag that moved by `translation` from where it began seeks to where it
    /// ended. A drag that moves at least as far along the bar as up or down seeks. One
    /// that moves farther up or down does not: it scrolls the column that holds the bar.
    public static func seeks(movedBy translation: CGSize) -> Bool {
        abs(translation.height) <= abs(translation.width)
    }
}
