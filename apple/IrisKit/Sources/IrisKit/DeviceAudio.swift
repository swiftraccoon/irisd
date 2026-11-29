import AVFoundation

/// The audio of the device this app runs on. On iOS the app takes the audio session for
/// playback while a sound plays, so that the sound is heard with the ring switch off. It
/// gives the session back so that the sound of another app goes on
/// (`docs/research/15-apple-clients.md` §4). A Mac has no audio session, and nothing is
/// taken there.
///
/// The session is set off the main thread, in the order of the calls: a change of the
/// session can take the time of several frames.
struct DeviceAudio: AudioSession {
    #if os(iOS)
        private static let queue = DispatchQueue(label: "irisd.audio-session")
    #endif

    func take() {
        #if os(iOS)
            Self.queue.async {
                let session = AVAudioSession.sharedInstance()
                // A session that refuses leaves the sound to the category the app has.
                try? session.setCategory(.playback, mode: .moviePlayback)
                try? session.setActive(true)
            }
        #endif
    }

    func give() {
        #if os(iOS)
            Self.queue.async {
                let session = AVAudioSession.sharedInstance()
                try? session.setActive(false, options: .notifyOthersOnDeactivation)
            }
        #endif
    }
}
