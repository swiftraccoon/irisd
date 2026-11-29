import IrisFFI

/// The window of a recording that a person picks: how long it is and where it ends. Playback
/// opens on the last hour, a menu picks another length, and two steps move the window one
/// length earlier or later (`docs/research/15-apple-clients.md` §6). The present is handed
/// in, in microseconds since the Unix epoch, so the choice reads no clock.
public struct WindowChoice: Equatable, Sendable {
    /// How long a window is.
    public enum Length: CaseIterable, Identifiable, Sendable {
        case quarterHour
        case hour
        case sixHours
        case day

        public var id: Self { self }

        /// The length in microseconds.
        public var microseconds: Int64 {
            let minute: Int64 = 60_000_000
            return switch self {
            case .quarterHour: 15 * minute
            case .hour: 60 * minute
            case .sixHours: 6 * 60 * minute
            case .day: 24 * 60 * minute
            }
        }

        /// The words a menu shows for the length.
        public var label: String {
            switch self {
            case .quarterHour: "15 minutes"
            case .hour: "1 hour"
            case .sixHours: "6 hours"
            case .day: "24 hours"
            }
        }
    }

    /// How long the window is.
    public private(set) var length = Length.hour
    /// The instant the window ends before, in microseconds since the Unix epoch.
    public private(set) var endUs: Int64

    /// The last hour before `nowUs`.
    public init(endingAt nowUs: Int64) {
        endUs = nowUs
    }

    /// Whether a later window holds a time before `nowUs`.
    public func canGoLater(nowUs: Int64) -> Bool {
        endUs < nowUs
    }

    /// Steps the window one length earlier. A step past the range of time stays.
    public mutating func earlier() {
        let (stepped, overflow) = endUs.subtractingReportingOverflow(length.microseconds)
        if !overflow {
            endUs = stepped
        }
    }

    /// Steps the window one length later, and never past `nowUs`. A window that ends at or
    /// after `nowUs` stays.
    public mutating func later(nowUs: Int64) {
        let (stepped, overflow) = endUs.addingReportingOverflow(length.microseconds)
        endUs = max(endUs, min(overflow ? .max : stepped, nowUs))
    }

    /// Makes the window `length` long, with the end it has.
    public mutating func pick(_ length: Length) {
        self.length = length
    }

    /// The window as the API takes it: one length up to its end, cut at the start of the
    /// range of time.
    ///
    /// - Throws: the `ClientError` of the binding for a window that ends where the range of
    ///   time starts.
    public func window() throws -> TimeWindow {
        let (start, overflow) = endUs.subtractingReportingOverflow(length.microseconds)
        return try TimeWindow(fromUs: overflow ? .min : start, toUs: endUs)
    }
}
