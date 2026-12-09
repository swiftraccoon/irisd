import IrisFFI
import Synchronization

/// The nanoseconds of `ticks` of media time, rounded down as the sound clock of `iris-client`
/// rounds them, or nothing for a time below zero and for one whose nanoseconds pass the range
/// of the clock.
private func nanoseconds(ofTicks ticks: Int64) -> Int64? {
    guard ticks >= 0 else {
        return nil
    }
    return Int64(exactly: Int128(ticks) * 1_000_000_000 / Int128(mediaTimescale()))
}

/// The picture and the sound of one camera on one clock: when each sample of the two feeds is
/// shown. It hands each fragment to the sound clock of `iris-client`, and keeps the offsets
/// that the clock puts in force (`docs/research/15-apple-clients.md` §4). The clock holds
/// both feeds half a second. In a pairing made with `Pairing()` the hold runs from the first
/// fragment of the sound on; in one made with `Pairing(holdsPicture: true)` it runs from the
/// first fragment of either feed.
///
/// A sample plays at its media time, less the media time of the first fragment of its feed
/// since the feed started, plus the offset of its feed. The time is a running time: the time
/// of the clock that the arrivals are read from. A pairing that does not hold the picture
/// shows the picture on arrival until the sound's first fragment.
///
/// The feeds run apart, so the pairing is behind a lock.
final class Pairing: Sendable {
    /// One feed on the clock.
    private struct Feed {
        /// The media time of the first fragment since the feed started, in nanoseconds.
        var first: Int64?
        /// The offset in force, in nanoseconds of running time.
        var offset: Int64?
    }

    private struct State {
        var video = Feed()
        var audio = Feed()

        subscript(feed: Medium) -> Feed {
            get {
                switch feed {
                case .video: video
                case .audio: audio
                }
            }
            set {
                switch feed {
                case .video: video = newValue
                case .audio: audio = newValue
                }
            }
        }
    }

    private let clock: SoundClock
    private let state = Mutex(State())

    /// Makes a pairing. One that holds the picture places the picture from its first
    /// fragment, with sound or without: the pairing of a view that shows one camera alone.
    init(holdsPicture: Bool = false) {
        clock = holdsPicture ? SoundClock.holdingPicture() : SoundClock()
    }

    /// Starts `feed` over, as a session of it opens: its next fragment places it anew. The
    /// offsets of the other feed stay in force.
    func restart(_ feed: Medium) {
        state.withLock { state in
            clock.restart(feed: feed)
            state[feed] = Feed()
        }
    }

    /// Notes the fragment of `sample`, a sample of `feed` that arrived at the running time
    /// `runningNs` in nanoseconds, and says how the sample is shown. Its media time is its
    /// decode time, which the daemon writes as the media time of its fragment.
    ///
    /// A sample that the clock would refuse is not placed and leaves the pairing as it was.
    /// That is one with a decode time below zero, one with a decode time whose nanoseconds
    /// pass the range of the clock, or one whose arrival time is past `Int64.max`.
    func place(_ sample: LiveSample, of feed: Medium, arrivedAt runningNs: UInt64) -> Showing {
        guard let media = nanoseconds(ofTicks: sample.decodeTime), Int64(exactly: runningNs) != nil
        else {
            return .onArrival
        }
        return state.withLock { state in
            let first = state[feed].first ?? media
            state[feed].first = first
            let placed = clock.fragment(
                feed: feed, mediaTicks: sample.decodeTime, runningNs: runningNs)
            // The clock gives the offset of each feed that has one: a feed without one has
            // had no fragment since it started, and holds none here either.
            if let placed {
                state.video.offset = placed.videoOffsetNs
                state.audio.offset = placed.audioOffsetNs
            }
            guard let offset = state[feed].offset else {
                return .onArrival
            }
            let (at, overflow) = (media - first).addingReportingOverflow(offset)
            return overflow ? .onArrival : .at(runningNs: at)
        }
    }
}
