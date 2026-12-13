import CoreGraphics
import Foundation
import IrisFFI
import Observation

/// What makes an image from a keyframe: the decoder of the platform, behind a protocol, so
/// that the tests of the model run without one.
protocol ImageMaking: Sendable {
    /// The image of `keyframe`, an init segment and one fragment of one sample, or nothing
    /// when none can be made from it.
    func image(from keyframe: Data) async -> CGImage?
}

/// The strip of thumbnails over the timeline of a recorded window: one image for each slot
/// that shows a recording (`docs/research/15-apple-clients.md` §3.12, §6).
@MainActor @Observable
public final class Thumbnails {
    /// What a slot of the strip shows.
    public enum Slot: Sendable {
        /// No window is loaded.
        case empty
        /// The keyframe of the slot is fetched.
        case loading
        /// The picture at the time of the slot.
        case image(CGImage)
        /// Nothing was recorded at the time of the slot, or no image could be made.
        case nothing
    }

    /// How many slots a strip has, as in the Linux viewer.
    public static let count = 12
    /// How many keyframes are fetched at once, as in the Linux viewer.
    static let atOnce = 2

    /// What each slot shows, from the start of the window.
    public private(set) var slots = [Slot](repeating: .empty, count: Thumbnails.count)
    /// The time of each slot that shows a recording, in microseconds since the Unix epoch.
    public private(set) var times = [Int64?](repeating: nil, count: Thumbnails.count)

    private let camera: Camera
    private let origin: ApiOrigin
    private let bearer: Bearer
    private let fetcher: any Fetching
    private let maker: any ImageMaking

    /// The number of the last load. A keyframe of a load that another followed, or that
    /// was cleared, sets nothing.
    private var attempt = 0
    /// The last load that started.
    private var last: Task<Void, Never>?

    /// Makes the strip of the recordings of `camera` at `origin`.
    init(
        camera: Camera, origin: ApiOrigin, bearer: Bearer, fetcher: any Fetching,
        maker: any ImageMaking
    ) {
        self.camera = camera
        self.origin = origin
        self.bearer = bearer
        self.fetcher = fetcher
        self.maker = maker
    }

    /// Loads the strip of `window`, of which the stream recorded `segments`. Each slot that
    /// `iris-client` places in a recording shows its keyframe of the main stream once that
    /// arrives, and every other slot shows nothing. A load takes the place of the one
    /// before it.
    func load(window: TimeWindow, segments: [Segment]) {
        clear()
        let mine = attempt
        slots = [Slot](repeating: .nothing, count: Self.count)
        // A slot outside the strip is dropped here, once, for the marks below and for the
        // fetch, which both index the strip by it.
        let kept = thumbnailTimes(window: window, segments: segments, slots: UInt32(Self.count))
            .filter { slots.indices.contains(Int($0.slot)) }
        for slot in kept {
            slots[Int(slot.slot)] = .loading
            times[Int(slot.slot)] = slot.time
        }
        last = Task { await self.fetch(kept, as: mine) }
    }

    /// Fetches the keyframe of each of `kept`, two at once, as the load numbered `mine`.
    /// Each of `kept` is a slot of the strip.
    private func fetch(_ kept: [ThumbnailSlot], as mine: Int) async {
        var waiting = kept.makeIterator()
        await withTaskGroup(of: (Int, CGImage?).self) { group in
            let start = { (slot: ThumbnailSlot) in
                group.addTask { (Int(slot.slot), await self.image(at: slot.time)) }
            }
            for _ in 0..<Self.atOnce {
                waiting.next().map(start)
            }
            for await (index, image) in group where mine == attempt {
                slots[index] = image.map(Slot.image) ?? .nothing
                waiting.next().map(start)
            }
        }
    }

    /// The image of the keyframe of the main stream at `time`, or nothing when none is
    /// recorded there, the request fails, or no image can be made.
    private nonisolated func image(at time: Int64) async -> CGImage? {
        do {
            let request = try origin.keyframe(camera: camera.id, kind: .main, time: time)
            let received = try await fetcher.send(request, bearer: bearer)
            guard try origin.checkKeyframe(head: received.head, body: received.body),
                let keyframe = received.body
            else {
                return nil
            }
            return await maker.image(from: keyframe)
        } catch {
            return nil
        }
    }

    /// Empties the strip. The requests of a load that were not sent are not sent, and a
    /// keyframe that arrives sets nothing.
    func clear() {
        attempt += 1
        last?.cancel()
        slots = [Slot](repeating: .empty, count: Self.count)
        times = [Int64?](repeating: nil, count: Self.count)
    }

    /// Waits for the last load that started to end.
    func settled() async {
        await last?.value
    }
}
