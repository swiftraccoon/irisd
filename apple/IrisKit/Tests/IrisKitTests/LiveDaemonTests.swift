import Foundation
import IrisFFI
import Synchronization
import Testing

@testable import IrisKit

/// The minute of an export that `segments` hold whole: the last sixty seconds that lie
/// inside one segment and end at least sixty seconds before `nowUs`. Nothing when no
/// segment holds such a minute.
func exportMinute(in segments: [Segment], before nowUs: Int64) -> (fromUs: Int64, toUs: Int64)? {
    let latestEnd = nowUs - 60_000_000
    for segment in segments.reversed() {
        let end = min(segment.end, latestEnd)
        let start = end - 60_000_000
        if start >= segment.start {
            return (fromUs: start, toUs: end)
        }
    }
    return nil
}

/// What is wrong with `config` as the configuration of a feed of `kind`, or nothing when it
/// suits the kind.
func configurationFault(of config: LiveConfig, for kind: StreamKind) -> String? {
    switch config {
    case .hevc(let parameterSets, let width, let height):
        guard kind != .audio else { return "a picture where sound was asked for" }
        if parameterSets.count < 3 { return "fewer than three parameter sets" }
        if parameterSets.contains(where: { $0.isEmpty }) { return "an empty parameter set" }
        if width == 0 || height == 0 { return "a picture of no size" }
        return nil
    case .aac(let audioSpecificConfig, let sampleRate, let channels):
        guard kind == .audio else { return "sound where a picture was asked for" }
        if audioSpecificConfig.isEmpty { return "no AudioSpecificConfig" }
        if sampleRate == 0 { return "no sample rate" }
        if channels == 0 { return "no channel" }
        return nil
    }
}

/// The name of `kind` in a note or a message: `sub`, `main`, or `sound`.
private func name(of kind: StreamKind) -> String {
    switch kind {
    case .main: return "main"
    case .sub: return "sub"
    case .audio: return "sound"
    }
}

/// The note of a feed of `kind` that `config` configured.
func feedNote(of kind: StreamKind, with config: LiveConfig) -> String {
    let name = name(of: kind)
    switch config {
    case .hevc(let parameterSets, let width, let height):
        return "feed: \(name) HEVC \(width)x\(height), \(parameterSets.count) parameter sets"
    case .aac(_, let sampleRate, let channels):
        return "feed: \(name) AAC \(sampleRate) Hz, \(channels) channels"
    }
}

/// What a check of the suite could not do.
enum LiveCheckError: Error {
    /// A variable that names the daemon is not set.
    case notSet(String)
    /// The client refused the value of `IRISD_API`. Its words can name the host, so they
    /// are not kept.
    case origin
    /// The mark could not be opened.
    case mark
    /// The code of a `URLError`.
    case transport(Int)
    /// The code of a `CocoaError`.
    case file(Int)
    /// The domain and the code of an error that carries a `userInfo`.
    case other(String, Int)
}

/// `error` without what names a place: a `URLError` becomes its code, a `CocoaError` its code,
/// and any other error that carries a `userInfo` its domain and code. An error of the check
/// and an error with no `userInfo` stay as they are.
func withoutPlace(_ error: any Error) -> any Error {
    if error is LiveCheckError {
        return error
    }
    let failure = error as NSError
    guard !failure.userInfo.isEmpty else {
        return error
    }
    switch failure.domain {
    case NSURLErrorDomain:
        return LiveCheckError.transport(failure.code)
    case NSCocoaErrorDomain:
        return LiveCheckError.file(failure.code)
    default:
        return LiveCheckError.other(failure.domain, failure.code)
    }
}

/// The origin that `api` names, or `LiveCheckError.origin` when the client refuses it.
func origin(of api: String) throws -> ApiOrigin {
    do {
        return try ApiOrigin.parse(text: api)
    } catch {
        throw LiveCheckError.origin
    }
}

/// The origin and the bearer of the daemon that the environment names.
private func daemon() throws -> (origin: ApiOrigin, bearer: Bearer) {
    let environment = ProcessInfo.processInfo.environment
    guard let api = environment["IRISD_API"], !api.isEmpty else {
        throw LiveCheckError.notSet("IRISD_API")
    }
    guard let token = environment["IRISD_TOKEN"], let bearer = Bearer(token) else {
        throw LiveCheckError.notSet("IRISD_TOKEN")
    }
    return (try origin(of: api), bearer)
}

/// The cameras that the daemon lists, passed through the check of `iris-client`.
private func cameras(of origin: ApiOrigin, with bearer: Bearer) async throws -> [Camera] {
    let received = try await Transport().send(origin.cameras(), bearer: bearer)
    return try origin.checkCameras(head: received.head, body: received.body)
}

/// A fetcher that sends each request through `transport` and counts it.
private final class Counting: Fetching {
    private let transport: Transport
    private let requests = Mutex<Int>(0)

    /// The requests sent so far.
    var count: Int { requests.withLock { $0 } }

    init(_ transport: Transport) {
        self.transport = transport
    }

    func send(_ request: HttpRequest, bearer: Bearer) async throws -> Received {
        requests.withLock { $0 += 1 }
        return try await transport.send(request, bearer: bearer)
    }
}

/// Leaves `line` in the file that `IRIS_LIVE_PASSED` names, after the lines that are there.
private func leave(_ line: String) throws {
    guard let passed = ProcessInfo.processInfo.environment["IRIS_LIVE_PASSED"] else {
        return
    }
    let descriptor = open(passed, O_WRONLY | O_APPEND | O_CREAT, 0o600)
    guard descriptor >= 0 else {
        throw LiveCheckError.mark
    }
    let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    try file.write(contentsOf: Data("\(line)\n".utf8))
}

/// Leaves the line `check` in the file that `IRIS_LIVE_PASSED` names: each check of the
/// suite leaves one.
private func mark(_ check: String) throws {
    try leave(check)
}

/// Leaves the note `text` in the file that `IRIS_LIVE_PASSED` names, after the line of its
/// check.
private func note(_ text: String) throws {
    try leave(text)
}

/// What a feed has given: the configuration of its last `.config` item and the samples since it.
struct FeedReading {
    private(set) var config: LiveConfig?
    private(set) var samples = 0

    /// Takes one item of the live decoder: a configuration replaces the one held and sets the
    /// count to zero, and a sample adds one to the count.
    mutating func take(_ item: LiveItem) {
        switch item {
        case .config(let config):
            self.config = config
            samples = 0
        case .sample:
            samples += 1
        }
    }
}

/// The configuration and the number of samples that one session of a feed of `kind` gives
/// within thirty seconds, through the live decoder. The configuration is the last `.config`
/// item, and the samples counted are those since it. The socket closes before the call returns.
private func readFeed(
    of kind: StreamKind, camera: CameraId, origin: ApiOrigin, bearer: Bearer
) async throws -> (config: LiveConfig?, samples: Int) {
    let url = try origin.liveUrl(camera: camera, kind: kind)
    let socket = LiveSockets().socket(to: url, bearer: bearer)
    let watchdog = Task {
        try? await Task.sleep(for: .seconds(30))
        socket.close()
    }
    defer {
        watchdog.cancel()
        socket.close()
    }
    let decoder = LiveDecoder()
    var reading = FeedReading()
    while reading.samples < 30, case .message(let message) = await socket.receive() {
        do {
            reading.take(try decoder.decode(message: message))
        } catch LiveRefusal.Dropped {
            continue
        }
    }
    return (config: reading.config, samples: reading.samples)
}

/// The check against a running daemon, which `just apple-live` runs. It is off unless the
/// variable `IRIS_LIVE` is `1`. `IRISD_API` names the origin of the daemon, and `IRISD_TOKEN`
/// its bearer. No message of the suite holds either value, or the name of a camera. When a
/// check passes, it leaves its line in the file that `IRIS_LIVE_PASSED` names. A check may
/// leave a note of counts beside its line. `swift test` ends with success when its filter
/// matches no test, so the recipe asks for each line.
/// The suite has five checks: the camera list, the live feeds, a recording, the events of a day,
/// and an export of a minute.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["IRIS_LIVE"] == "1"))
struct LiveDaemon {
    @Test func theCameraListPassesTheCheck() async throws {
        do {
            let (origin, bearer) = try daemon()
            // A count names no camera when the requirement fails.
            try #require(try await cameras(of: origin, with: bearer).count > 0)
            try mark("cameras")
        } catch {
            throw withoutPlace(error)
        }
    }

    /// The sub feed, the main feed, and, when the first camera has sound, the sound feed give
    /// thirty samples each, read through the live decoder within thirty seconds, one session
    /// at a time. Each configuration suits its kind, and its note names what the init segment
    /// configured. The decoder refuses a fragment before its configuration, so the samples
    /// came after one. The picture of the main stream holds at least as many pixels as that
    /// of the sub stream. No message names a camera.
    @Test func theLiveFeedsGiveThirtySamplesAfterTheirConfigurations() async throws {
        do {
            let (origin, bearer) = try daemon()
            let camera = try #require(try await cameras(of: origin, with: bearer).first)
            let kinds: [StreamKind] = camera.hasAudio ? [.sub, .main, .audio] : [.sub, .main]
            var feedNotes: [String] = []
            var pictures: [StreamKind: LiveConfig] = [:]
            for kind in kinds {
                let read = try await readFeed(
                    of: kind, camera: camera.id, origin: origin, bearer: bearer)
                let config = try #require(read.config)
                if let fault = configurationFault(of: config, for: kind) {
                    Issue.record("the \(name(of: kind)) feed is wrong: \(fault)")
                    return
                }
                try #require(read.samples == 30)
                feedNotes.append(feedNote(of: kind, with: config))
                if kind != .audio {
                    pictures[kind] = config
                }
            }
            if let main = pictures[.main], let sub = pictures[.sub],
                case .hevc(_, let width, let height) = main,
                case .hevc(_, let subWidth, let subHeight) = sub
            {
                try #require(Int(width) * Int(height) >= Int(subWidth) * Int(subHeight))
            }
            try mark("feed")
            for feedNote in feedNotes {
                try note(feedNote)
            }
            if !camera.hasAudio {
                try note("feed: the camera has no sound")
            }
        } catch {
            throw withoutPlace(error)
        }
    }

    /// The last ten minutes of the sub stream of the first camera pass the checks of a
    /// recording. When the window recorded something, its entry lists media on the origin.
    /// When it recorded nothing, it has no selection. No message holds a URL of the entry,
    /// whose references carry capabilities.
    @Test func aRecordedWindowPassesItsChecks() async throws {
        do {
            let (origin, bearer) = try daemon()
            let camera = try #require(try await cameras(of: origin, with: bearer).first)
            let nowUs = Int64(Date().timeIntervalSince1970 * 1_000_000)
            let window = try TimeWindow(fromUs: nowUs - 600_000_000, toUs: nowUs)
            let loader = RecordingLoader(origin: origin, bearer: bearer, fetcher: Transport())
            let loaded = await loader.load(camera: camera, kind: .sub, window: window)
            guard case .success(let recording) = loaded else {
                // A refusal can name the origin, so the issue names none.
                Issue.record("the window of the recording was refused")
                return
            }
            if let selection = recording.selection {
                let entry = selection.body(name: selection.entry()) ?? Data()
                let lines = String(decoding: entry, as: UTF8.self).split(separator: "\n")
                let listsMediaOnTheOrigin = lines.contains { $0.hasPrefix(origin.url()) }
                try #require(listsMediaOnTheOrigin)
            } else {
                let recordedNothing = recording.segments.isEmpty
                try #require(recordedNothing)
            }
            try mark("recording")
        } catch {
            throw withoutPlace(error)
        }
    }

    /// The events of the last day of the first camera, read page after page by the loader of a
    /// recording through the Swift transport. Each page passes its check, and the pages end.
    /// The check leaves its line, and a note of how many events it read in how many requests.
    /// No message holds a time or a kind of an event.
    @Test func theEventsOfADayAreReadPageAfterPage() async throws {
        do {
            let (origin, bearer) = try daemon()
            let camera = try #require(try await cameras(of: origin, with: bearer).first?.id)
            let nowUs = Int64(Date().timeIntervalSince1970 * 1_000_000)
            let window = try TimeWindow(fromUs: nowUs - 86_400_000_000, toUs: nowUs)
            let fetcher = Counting(Transport())
            let loader = RecordingLoader(origin: origin, bearer: bearer, fetcher: fetcher)
            let events: [EventRecord]
            do {
                events = try await loader.events(of: camera, in: window)
            } catch {
                // A refusal can name the origin, so the issue names none.
                Issue.record("the events of the day were refused")
                return
            }
            let requests = fetcher.count
            try #require(requests >= events.count / 2000 + 1)
            try mark("events")
            try note("events: \(events.count) in \(requests) requests")
        } catch {
            throw withoutPlace(error)
        }
    }

    /// The export of a minute of the main stream of the first camera. The segments come through
    /// the Swift transport, and the export is downloaded by the app's export model over its
    /// downloader. The answer passes `checkExport` and the file passes `checkExportFile` of the
    /// binding, the phase is `.done` with that file, and the file holds bytes. The export leaves
    /// nothing in its directory once cleared. The check leaves its line, and a note of the bytes.
    /// No message holds a URL of the export, a path, or the name of a camera.
    @Test @MainActor func anExportOfAMinuteIsWhole() async throws {
        do {
            let (origin, bearer) = try daemon()
            let camera = try #require(try await cameras(of: origin, with: bearer).first)
            let nowUs = Int64(Date().timeIntervalSince1970 * 1_000_000)
            let window = try TimeWindow(fromUs: nowUs - 600_000_000, toUs: nowUs)
            let received = try await Transport().send(
                origin.segments(camera: camera.id, kind: .main, window: window), bearer: bearer)
            let segments = try origin.checkSegments(
                head: received.head, body: received.body, window: window)
            guard let minute = exportMinute(in: segments, before: nowUs) else {
                Issue.record(
                    "no segment of the last ten minutes holds a whole minute that ended a minute ago"
                )
                return
            }
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("iris-live-export-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let exportWindow = try TimeWindow(fromUs: minute.fromUs, toUs: minute.toUs)
            let export = Export(
                camera: camera, origin: origin, bearer: bearer, downloader: Downloader(),
                directory: directory)
            export.start(exportWindow)
            await export.settled()
            guard case .done(let file) = export.phase else {
                Issue.record("the export was refused, or its file was not whole")
                return
            }
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            let size = try #require(attributes[.size] as? NSNumber)
            let bytes = size.int64Value
            try #require(bytes > 0)
            export.clear()
            try #require(!FileManager.default.fileExists(atPath: directory.path))
            try mark("export")
            try note("export: \(bytes) bytes of one minute")
        } catch {
            throw withoutPlace(error)
        }
    }
}
