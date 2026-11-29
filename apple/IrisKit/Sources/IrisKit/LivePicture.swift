import Foundation
import IrisFFI

/// The input of a live view: the live decoder of `iris-client` and the sink that draws. A
/// feed hands it each message of a session. An init segment configures the sink, and a
/// fragment gives its one sample to the sink.
///
/// It follows what `iris-client` says of each refusal. A fragment that the decoder drops is
/// dropped, and the feed reads on. A refusal that ends the session is passed to the feed,
/// which ends it. A decoder that the system took away ends the session too: the sink is
/// flushed, and the fresh session opens at a sync frame
/// (`docs/research/15-apple-clients.md` §4).
actor LivePicture: LiveTaking {
    private let decoder = LiveDecoder()
    private let sink: any PictureSink
    private let pairing: Pairing?
    private let now: @Sendable () -> UInt64

    /// Makes the input of a view that draws into `sink`. With `pairing`, the pairing says
    /// when each sample is shown, by its arrival as `now` reads it in nanoseconds. Without
    /// one, each sample is shown on arrival.
    init(
        sink: any PictureSink, pairing: Pairing? = nil,
        now: @escaping @Sendable () -> UInt64 = hostNanoseconds
    ) {
        self.sink = sink
        self.pairing = pairing
        self.now = now
    }

    func reset() async {
        decoder.reset()
        pairing?.restart(.video)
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
            let showing = pairing?.place(sample, of: .video, arrivedAt: arrival) ?? .onArrival
            switch await sink.take(sample, in: message, showing: showing) {
            case .taken, .decodeFailed:
                return true
            case .refused:
                return false
            case .decoderLost:
                await sink.flush()
                throw .Ended(message: "the decoder was lost")
            }
        }
    }
}
