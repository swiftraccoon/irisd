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

/// The inputs of the picture and of the sound of one view of a main stream, which one
/// pairing places. Such a view is the focused one, which shows a camera alone, or a view of
/// a group of a few cameras. The picture is held half a second from its first sample on, and the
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
/// does not play. A view of the main stream shows one camera alone, or a few in a group.
/// It holds its picture half a second, so that the frames behind a keyframe, which arrive
/// late, are shown at their pace (`docs/research/15-apple-clients.md` §3.19). A view of a
/// sub stream, as a tile of the grid is, shows each frame on arrival.
func pictureInput(
    of kind: StreamKind, into sink: any PictureSink,
    now: @escaping @Sendable () -> UInt64 = hostNanoseconds
) -> LivePicture {
    LivePicture(sink: sink, pairing: kind == .main ? Pairing(holdsPicture: true) : nil, now: now)
}

/// The inputs of the picture and of the sound of a tile of the grid, which one pairing
/// places. `now` reads the arrival of a message in nanoseconds.
///
/// The pairing does not hold the picture. While the sound has not played, each frame is shown
/// on arrival, as in a tile without sound. The first fragment of the sound puts the clock of
/// `iris-client` in force, by the rule of `docs/research/13-audio.md` §10.4. From then both
/// feeds are held half a second, and the sound is with its picture. A frame that arrives
/// after that fragment is shown half a second after its arrival, so the picture stands still
/// that long, once.
///
/// The clock keeps its mapping in force. So the picture stays held once the sound has
/// played, with the sound on or off, for as long as the tile lives. A pairing that holds the
/// picture from its first frame, as that of the focused view does, would show every tile of
/// a camera with sound half a second late while its sound is off.
///
/// How far the sound of a tile is from its picture is unverified, and so is the picture as
/// the hold begins: no sound of a tile was heard on a device.
func tileInputs(
    picture: any PictureSink, sound: any SoundSink,
    now: @escaping @Sendable () -> UInt64 = hostNanoseconds
) -> (picture: LivePicture, sound: LiveSound) {
    let pairing = Pairing()
    return (
        LivePicture(sink: picture, pairing: pairing, now: now),
        LiveSound(sink: sound, pairing: pairing, now: now)
    )
}

/// The inputs of a tile of the grid that draws into `sink`, for a camera with sound. The sound
/// plays through an audio renderer under the synchronizer of `sink`, which is made when the
/// sound first plays.
@MainActor
func tileInputs(over sink: LayerSink) -> (picture: LivePicture, sound: LiveSound) {
    tileInputs(picture: sink, sound: DeferredSink { AudioSink(under: sink.synchronizer) })
}

/// A sink of sound that makes the sink it plays through when its first configuration
/// arrives, and keeps it from then on. The first init segment of the audio feed brings that
/// configuration, and the feed runs only while the sound plays. So a tile of the grid whose
/// sound was never on holds no audio renderer, and its picture is drawn as that of a tile
/// without sound is.
@MainActor
final class DeferredSink: SoundSink {
    private let make: @MainActor () -> any SoundSink
    private var sink: (any SoundSink)?

    /// Makes a sink that plays through the sink that `make` gives, which it asks for once.
    init(_ make: @escaping @MainActor () -> any SoundSink) {
        self.make = make
    }

    func configure(_ config: LiveConfig) async throws(SampleBufferError) {
        let sink = sink ?? make()
        self.sink = sink
        try await sink.configure(config)
    }

    func take(_ sample: LiveSample, in message: Data, at runningNs: Int64) async -> SoundResult {
        guard let sink else {
            return .refused("no configuration")
        }
        return await sink.take(sample, in: message, at: runningNs)
    }

    func flush() async {
        await sink?.flush()
    }
}
