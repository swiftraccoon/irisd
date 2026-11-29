import Foundation
import IrisFFI
import Testing

@testable import IrisKit

/// What a check of the suite could not do.
private enum LiveCheckError: Error {
    /// A variable that names the daemon is not set.
    case notSet(String)
    /// The mark could not be opened.
    case mark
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
    return (try ApiOrigin.parse(text: api), bearer)
}

/// The cameras that the daemon lists, passed through the check of `iris-client`.
private func cameras(of origin: ApiOrigin, with bearer: Bearer) async throws -> [Camera] {
    let received = try await Transport().send(origin.cameras(), bearer: bearer)
    return try origin.checkCameras(head: received.head, body: received.body)
}

/// Leaves the line `check` in the file that `IRIS_LIVE_PASSED` names, after the lines that
/// are there: each check of the suite leaves one.
private func mark(_ check: String) throws {
    guard let passed = ProcessInfo.processInfo.environment["IRIS_LIVE_PASSED"] else {
        return
    }
    let descriptor = open(passed, O_WRONLY | O_APPEND | O_CREAT, 0o600)
    guard descriptor >= 0 else {
        throw LiveCheckError.mark
    }
    let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    try file.write(contentsOf: Data("\(check)\n".utf8))
}

/// The check against a running daemon, which `just apple-live` runs. It is off unless the
/// variable `IRIS_LIVE` is `1`. `IRISD_API` names the origin of the daemon, and `IRISD_TOKEN`
/// its bearer. No message of the suite holds either value, or the name of a camera. When a
/// check passes, it leaves its line in the file that `IRIS_LIVE_PASSED` names. `swift test`
/// ends with success when its filter matches no test, so the recipe asks for each line.
/// The suite has three checks: the camera list, a live feed, and a recording.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["IRIS_LIVE"] == "1"))
struct LiveDaemon {
    @Test func theCameraListPassesTheCheck() async throws {
        let (origin, bearer) = try daemon()
        // A count names no camera when the requirement fails.
        try #require(try await cameras(of: origin, with: bearer).count > 0)
        try mark("cameras")
    }

    /// The sub feed of the first camera gives thirty samples, read through the live decoder,
    /// within thirty seconds. The decoder refuses a fragment before its configuration, so
    /// the samples came after one.
    @Test func aLiveFeedGivesThirtySamplesAfterItsConfiguration() async throws {
        let (origin, bearer) = try daemon()
        let camera = try #require(try await cameras(of: origin, with: bearer).first?.id)
        let url = try origin.liveUrl(camera: camera, kind: .sub)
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
        var samples = 0
        while samples < 30, case .message(let message) = await socket.receive() {
            do {
                if case .sample = try decoder.decode(message: message) {
                    samples += 1
                }
            } catch LiveRefusal.Dropped {
                continue
            }
        }
        try #require(samples == 30)
        try mark("feed")
    }

    /// The last ten minutes of the sub stream of the first camera pass the checks of a
    /// recording. When the window recorded something, its entry lists media on the origin.
    /// When it recorded nothing, it has no selection. No message holds a URL of the entry,
    /// whose references carry capabilities.
    @Test func aRecordedWindowPassesItsChecks() async throws {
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
    }
}
