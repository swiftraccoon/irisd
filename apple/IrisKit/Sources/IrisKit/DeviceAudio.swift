import AVFoundation
import Synchronization

/// The audio of the device, as the app takes it: an `AVAudioSession` of the category for
/// playing on iOS, and nothing on macOS, where an app has no audio session to take.
///
/// The session is active while a sound plays or a picture that may float keeps it. While
/// nothing plays it mixes with the sound of other apps, so a view that only may float stops
/// nobody's music (`docs/research/15-apple-clients.md` §3.14). The calls of the session
/// block, so they run on a separate queue, one after the other.
struct DeviceAudio: AudioSession {
    #if os(iOS)
        private static let queue = DispatchQueue(label: "irisd.audio-session")
        private static let holds = Mutex(AudioHolds())
    #endif

    func take() {
        change { $0.take() }
    }

    func give() {
        change { $0.give() }
    }

    func hold() {
        change { $0.hold() }
    }

    func release() {
        change { $0.release() }
    }

    /// Applies `change` to who holds the audio, and sets the session to what they want.
    private func change(_ change: @Sendable (inout AudioHolds) -> Void) {
        #if os(iOS)
            let (before, after) = Self.holds.withLock { holds in
                let before = holds.wanted
                change(&holds)
                return (before, holds.wanted)
            }
            guard before != after else {
                return
            }
            Self.queue.async {
                let session = AVAudioSession.sharedInstance()
                // A session that refuses leaves the sound to the category the app has.
                switch after {
                case .playing:
                    try? session.setCategory(.playback, mode: .moviePlayback)
                    try? session.setActive(true)
                case .quiet:
                    try? session.setCategory(
                        .playback, mode: .moviePlayback, options: .mixWithOthers)
                    try? session.setActive(true)
                case .inactive:
                    try? session.setActive(false, options: .notifyOthersOnDeactivation)
                }
            }
        #endif
    }
}
