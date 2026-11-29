import Observation

/// The audio of the device, which an app takes while it plays sound and gives back when it
/// stops. The switch of a sound talks to the platform through this protocol.
protocol AudioSession: Sendable {
    /// Takes the audio of the device for playing.
    func take()
    /// Gives the audio of the device back.
    func give()
}

/// The sound of one live view: whether it is on, and the feed that plays it. The sound is
/// off at first (`docs/research/15-apple-clients.md` §4).
///
/// The sound plays while it is on and its view is not suspended. While it plays, its feed
/// runs and the app holds the audio of the device. The grid suspends the sound while it
/// stops the picture, and the sound stays on, so it plays again with the picture.
@MainActor @Observable
public final class SoundSwitch {
    /// Whether the sound is on.
    public private(set) var isOn = false

    /// Whether the stream has no sound to play, as the daemon answered.
    public var hasNoFeed: Bool { view.phase == .noFeed }

    /// The view of the audio feed.
    let view: LiveView

    private let session: any AudioSession
    private var suspended = false
    private var playing = false

    /// Makes the switch of the sound that `view` feeds, off, over the audio of `session`.
    init(view: LiveView, session: any AudioSession) {
        self.view = view
        self.session = session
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

    /// Turns the sound on when it is off, and off when it is on.
    public func toggle() {
        isOn.toggle()
        settle()
    }

    /// Turns the sound off, as its view is left.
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
