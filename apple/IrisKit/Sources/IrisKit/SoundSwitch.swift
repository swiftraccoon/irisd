import Observation

/// The audio of the device, which an app takes while it plays sound and gives back when it
/// stops. The switch of a sound talks to the platform through this protocol.
protocol AudioSession: Sendable {
    /// Takes the audio of the device for playing.
    func take()
    /// Gives the audio of the device back.
    func give()
    /// Keeps the audio of the device quietly, beside the sound of other apps, for a picture
    /// that may float: an iPhone floats none without it
    /// (`docs/research/15-apple-clients.md` §3.14).
    func hold()
    /// Lets go of what `hold()` keeps.
    func release()
}

/// Who holds the audio of the device: those that play sound, and those that keep it quietly
/// for a picture that may float.
struct AudioHolds: Equatable, Sendable {
    /// What the audio session of the device should be.
    enum Wanted: Equatable, Sendable {
        /// Nobody holds it.
        case inactive
        /// Somebody keeps it quietly and nobody plays: it mixes with the sound of other apps.
        case quiet
        /// Somebody plays sound.
        case playing
    }

    private var playing = 0
    private var quiet = 0

    /// What the session should be.
    var wanted: Wanted {
        if playing > 0 {
            .playing
        } else if quiet > 0 {
            .quiet
        } else {
            .inactive
        }
    }

    /// A sound starts to play.
    mutating func take() {
        playing += 1
    }

    /// A sound stops. A stop that no start matches changes nothing.
    mutating func give() {
        playing = max(playing - 1, 0)
    }

    /// A picture that may float keeps the audio quietly.
    mutating func hold() {
        quiet += 1
    }

    /// A quiet hold is let go. One that no hold matches changes nothing.
    mutating func release() {
        quiet = max(quiet - 1, 0)
    }
}

/// The sound of one live view: whether it is on, and the feed that plays it. The sound is
/// off at first (`docs/research/15-apple-clients.md` §4).
///
/// The sound plays while it is on and its view is not suspended. While it plays, its feed
/// runs and the app holds the audio of the device. The grid suspends the sound while it
/// stops the picture, and the sound stays on, so it plays again with the picture.
///
/// A sound whose stream has no feed, as the daemon answers, cannot play. It turns itself
/// off, which gives the audio of the device back, and it stays off.
@MainActor @Observable
public final class SoundSwitch {
    /// Whether the sound is on.
    public private(set) var isOn = false

    /// Whether the stream has no sound to play, as the daemon answered.
    public var hasNoFeed: Bool { view.phase == .noFeed }

    /// How the sound of a switch stands: what a person who looks at its button is told.
    public enum Standing: Equatable, Sendable {
        /// The sound is off.
        case off
        /// The sound is on and nothing plays yet: its feed has delivered nothing, or the
        /// sound is suspended with its picture.
        case waiting
        /// The sound is on and its feed is live.
        case playing
        /// The sound is on and its feed failed or was refused. The feed tries again.
        case failing
        /// The stream has no sound to play, as the daemon answered. The sound stays off.
        case noFeed
    }

    /// How the sound stands.
    public var standing: Standing {
        guard !hasNoFeed else {
            return .noFeed
        }
        guard isOn else {
            return .off
        }
        switch view.phase {
        case .live:
            return .playing
        case .oversized, .refused, .failed:
            return .failing
        case .idle, .connecting, .noFeed:
            return .waiting
        }
    }

    /// The view of the audio feed.
    let view: LiveView

    private let session: any AudioSession
    private var suspended = false
    private var playing = false

    /// Makes the switch of the sound that `view` feeds, off, over the audio of `session`.
    init(view: LiveView, session: any AudioSession) {
        self.view = view
        self.session = session
        view.onNoFeed = { [weak self] in self?.turnOff() }
    }

    /// Starts or stops the feed so that the sound plays while it is on and not suspended.
    private func settle() {
        let play = isOn && !suspended
        guard play != playing else {
            return
        }
        playing = play
        if play {
            session.take()
            view.start()
        } else {
            view.stop()
            session.give()
        }
    }

    /// Turns the sound on when it is off, and off when it is on. A sound whose stream has
    /// no feed stays off.
    public func toggle() {
        guard isOn || !hasNoFeed else {
            return
        }
        isOn.toggle()
        settle()
    }

    /// Turns the sound off, as its view is left, or as its stream has no feed.
    func turnOff() {
        isOn = false
        settle()
    }

    /// Stops the sound while its picture is stopped. The sound stays on.
    func suspend() {
        suspended = true
        settle()
    }

    /// Plays the sound again, when it is on, once its picture runs.
    func resume() {
        suspended = false
        settle()
    }
}
