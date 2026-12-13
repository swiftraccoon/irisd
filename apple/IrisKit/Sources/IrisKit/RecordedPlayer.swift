import AVFoundation
import CoreMedia
import QuartzCore

/// The microseconds of `seconds`, a time that a player gives: nothing for a time that is no
/// number or lies before zero, and the most a count holds for a time past its range.
func microseconds(ofSeconds seconds: Double) -> UInt64? {
    guard seconds.isFinite, seconds >= 0 else {
        return nil
    }
    let microseconds = seconds * 1_000_000
    // Two to the power of 64 is the first number past the range of the count.
    return microseconds < 0x1p64 ? UInt64(microseconds) : .max
}

/// The player of the platform behind the protocol of the model: an `AVPlayer`, whose picture
/// is drawn in an `AVPlayerLayer` that a view hosts. The player asks the loader for the
/// playlists of the recording, through the delegate of its asset, and fetches the media
/// itself (`docs/research/15-apple-clients.md` §3.10).
///
/// The player holds the audio of the device while it plays, and gives it back when it is
/// paused or closed.
@MainActor
final class AVRecordedPlayer: RecordedPlayer {
    let layer: CALayer
    let floating: (any Floating)?

    private let player = AVPlayer()
    private let session: any AudioSession
    /// The queue that the player asks the loader on.
    private let queue = DispatchQueue(label: "irisd.playlists")
    private var item: AVPlayerItem?
    private var holdsAudio = false

    /// Makes a player that holds the audio of `session` while it plays.
    init(session: any AudioSession) {
        self.session = session
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspect
        self.layer = layer
        floating = IrisKit.floating(over: layer)
    }

    /// The place of the player, once its item is ready and the place is a time.
    var positionUs: UInt64? {
        guard item?.status == .readyToPlay else {
            return nil
        }
        return microseconds(ofSeconds: player.currentTime().seconds)
    }

    var isPlaying: Bool {
        player.rate != 0
    }

    /// The description of the error of an item that failed. It names no URL.
    var failure: String? {
        guard let item, item.status == .failed else {
            return nil
        }
        return item.error?.localizedDescription ?? "the player failed"
    }

    func open(_ entry: URL, loader: PlaylistLoader) {
        let asset = AVURLAsset(url: entry)
        asset.resourceLoader.setDelegate(loader, queue: queue)
        let item = AVPlayerItem(asset: asset)
        self.item = item
        player.replaceCurrentItem(with: item)
    }

    func close() {
        pause()
        player.replaceCurrentItem(with: nil)
        item = nil
    }

    func play() {
        if !holdsAudio {
            holdsAudio = true
            session.take()
        }
        player.play()
    }

    func pause() {
        player.pause()
        if holdsAudio {
            holdsAudio = false
            session.give()
        }
    }

    func seek(toUs offsetUs: UInt64, toleranceUs: UInt64) async {
        let scale: CMTimeScale = 1_000_000
        let place = CMTime(value: Int64(clamping: offsetUs), timescale: scale)
        let tolerance = CMTime(value: Int64(clamping: toleranceUs), timescale: scale)
        _ = await player.seek(to: place, toleranceBefore: tolerance, toleranceAfter: tolerance)
    }
}
