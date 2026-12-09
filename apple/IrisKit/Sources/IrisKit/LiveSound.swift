import Foundation
import IrisFFI

/// The input of the sound of a live view: the live decoder of `iris-client`, the pairing that
/// places the sound against its picture, and the sink that plays. A feed hands it each
/// message of a session of the audio stream.
///
/// Each sample plays at the running time that the pairing gives, by the arrival of its
/// message. A sample that the pairing does not place is dropped. A reset starts the sound
/// over in the pairing, as a session opens.
actor LiveSound: LiveTaking {
    private let decoder = LiveDecoder()
    private let sink: any SoundSink
    private let pairing: Pairing
    private let now: @Sendable () -> UInt64

    /// Makes the input of a sound that plays through `sink`, placed by `pairing`, which the
    /// input of the picture shares. `now` reads the arrival of a message in nanoseconds.
    init(
        sink: any SoundSink, pairing: Pairing,
        now: @escaping @Sendable () -> UInt64 = hostNanoseconds
    ) {
        self.sink = sink
        self.pairing = pairing
        self.now = now
    }

    func reset() async {
        decoder.reset()
        pairing.restart(.audio)
        await sink.flush()
    }

    func take(_ message: Data) async throws(LiveRefusal) -> Bool {
        let arrival = now()
        guard let item = try item(of: message, by: decoder) else {
            return false
        }
        switch item {
        case .config(let config):
            do throws(SampleBufferError) {
                try await sink.configure(config)
            } catch {
                throw error.endsSession
            }
            return false
        case .sample(let sample):
            guard case .at(let runningNs) = pairing.place(sample, of: .audio, arrivedAt: arrival)
            else {
                return false
            }
            switch await sink.take(sample, in: message, at: runningNs) {
            case .taken:
                return true
            case .outputChanged:
                await sink.flush()
                return true
            case .refused:
                return false
            }
        }
    }
}

/// The inputs of the picture and of the sound of one view that shows a camera alone, which
/// one pairing places. The picture is held half a second from its first sample on, and the
/// sound against it from the first sample of the sound on. `now` reads the arrival of a
/// message in nanoseconds.
func pairedInputs(
    picture: any PictureSink, sound: any SoundSink,
    now: @escaping @Sendable () -> UInt64 = hostNanoseconds
) -> (picture: LivePicture, sound: LiveSound) {
    let pairing = Pairing(holdsPicture: true)
    return (
        LivePicture(sink: picture, pairing: pairing, now: now),
        LiveSound(sink: sound, pairing: pairing, now: now)
    )
}

/// The input of the picture of a view of the stream `kind` of a camera whose sound the view
/// does not play. A view of the main stream shows one camera alone and holds its picture
/// half a second, so that the frames behind a keyframe, which arrive late, are shown at
/// their pace (`docs/research/15-apple-clients.md` §3.19). A tile of the grid plays a sub
/// stream and shows each frame on arrival.
func pictureInput(
    of kind: StreamKind, into sink: any PictureSink,
    now: @escaping @Sendable () -> UInt64 = hostNanoseconds
) -> LivePicture {
    LivePicture(sink: sink, pairing: kind == .main ? Pairing(holdsPicture: true) : nil, now: now)
}
