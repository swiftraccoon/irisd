import Foundation
import IrisFFI
import Observation

/// The export of a range of the recordings of one camera: its download, and its file once
/// the file is whole (`docs/research/15-apple-clients.md` §3.11, §6).
///
/// The request, the check of its answer, the name of the file, and the check that the file
/// is whole are those of `iris-client`. One export runs at a time: a start while one runs
/// does nothing. The file lasts until the next export starts or the export is cleared.
@MainActor @Observable
public final class Export {
    /// What an export shows.
    public enum Phase: Equatable, Sendable {
        /// No export runs, and none is kept.
        case idle
        /// An export is downloaded: so many bytes were written when the words of the phase
        /// last changed. A count that leaves the words as they are is not shown.
        case running(bytes: Int64)
        /// The export is whole, in this file.
        case done(URL)
        /// The export was refused, or its file was not whole.
        case refused(Refusal)
    }

    /// What the export shows.
    public private(set) var phase = Phase.idle

    private let camera: Camera
    private let origin: ApiOrigin
    private let bearer: Bearer
    private let downloader: any Downloading
    private let directory: URL

    /// The download that runs.
    private var running: Task<Void, Never>?
    /// The number of the last download. A download that another followed, or that was
    /// cancelled, sets nothing when it ends.
    private var attempt = 0
    /// The last download that started.
    private var last: Task<Void, Never>?

    /// Makes the export of the recordings of `camera` at `origin`, which keeps its file in
    /// `directory`. The directory holds nothing else: an export that starts empties it.
    init(
        camera: Camera, origin: ApiOrigin, bearer: Bearer, downloader: any Downloading,
        directory: URL
    ) {
        self.camera = camera
        self.origin = origin
        self.bearer = bearer
        self.downloader = downloader
        self.directory = directory
    }

    /// Starts the export of `window` of the main stream, with its sound. The file of the
    /// export before it is removed first.
    func start(_ window: TimeWindow) {
        guard running == nil else {
            return
        }
        attempt += 1
        let mine = attempt
        // A directory that stays holds only the export before it, which no view shows.
        try? FileManager.default.removeItem(at: directory)
        let request: HttpRequest
        let file: URL
        do {
            request = try origin.export(camera: camera.id, kind: .main, window: window)
            let name = try exportName(camera: camera.id, kind: .main, from: window.fromUs())
            // Each download keeps its file in a place of its own, so one that ends late
            // cannot touch the file of the one that followed it.
            file = directory.appendingPathComponent("\(mine)").appendingPathComponent(name)
        } catch {
            phase = .refused(Refusal(error, origin: origin.url()))
            return
        }
        phase = .running(bytes: 0)
        let task = Task { await self.download(request, to: file, as: mine) }
        running = task
        last = task
    }

    /// Downloads the answer to `request` into `file`, as the download numbered `mine`, and
    /// shows how it ended unless another followed it.
    private func download(_ request: HttpRequest, to file: URL, as mine: Int) async {
        // The newest count stands for those before it: a count is shown, never queued.
        let (counts, feed) = AsyncStream.makeStream(
            of: Int64.self, bufferingPolicy: .bufferingNewest(1))
        let shown = Task {
            for await bytes in counts where mine == attempt {
                // The transfer reports far more counts than its words have values, and
                // each change of the phase has the views that read it drawn again.
                let next = Phase.running(bytes: bytes)
                if next.caption != phase.caption {
                    phase = next
                }
            }
        }
        let origin = origin
        var failure: (any Error)?
        do {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try await downloader.download(
                request, bearer: bearer, to: file,
                check: { head, body in try origin.checkExport(head: head, body: body) },
                whole: { arrived in try checkExportFile(path: arrived.path) },
                progress: { bytes in feed.yield(bytes) })
        } catch {
            failure = error
        }
        feed.finish()
        await shown.value
        guard mine == attempt else {
            // A download that another followed is not shown, so its file matters to nobody.
            try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
            return
        }
        running = nil
        if let failure {
            phase = .refused(Refusal(failure, origin: origin.url()))
        } else {
            phase = .done(file)
        }
    }

    /// Stops an export that runs: its transfer ends, and nothing of it is kept. An export
    /// that is done stays.
    public func cancel() {
        guard let running else {
            return
        }
        attempt += 1
        running.cancel()
        self.running = nil
        phase = .idle
    }

    /// Stops an export that runs, and removes the file of one that is done.
    public func clear() {
        cancel()
        // The export is idle once cleared, so a file that stays matters to nobody.
        try? FileManager.default.removeItem(at: directory)
        phase = .idle
    }

    /// Waits for the last download that started to end, though it was cancelled.
    func settled() async {
        await last?.value
    }
}

extension Export.Phase {
    /// The words a view shows about an export: the bytes written in whole mebibytes, that
    /// the file is ready, or the message of a refusal. There are none while the export is idle.
    public var caption: String? {
        switch self {
        case .idle:
            nil
        case .running(let bytes):
            "Exporting: \(bytes / 1_048_576) MiB"
        case .done:
            "The export is ready."
        case .refused(let refusal):
            refusal.message
        }
    }
}
