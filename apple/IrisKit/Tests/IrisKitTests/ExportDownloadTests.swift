import Foundation
import IrisFFI
import Synchronization
import Testing

@testable import IrisKit

/// The header of an answer that is an MP4, and of one that is JSON.
private let mp4 = ["Content-Type: video/mp4"]
private let json = ["Content-Type: application/json"]

/// The gzip of the camera list `[{"id":"cam1","name":"Front","provisioned":false}]`, made
/// with `printf '%s' '[{"id":"cam1","name":"Front","provisioned":false}]' | gzip -n | xxd -i`.
private let gzippedCameraList = Data([
    0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03, 0x8b, 0xae, 0x56, 0xca, 0x4c,
    0x51, 0xb2, 0x52, 0x4a, 0x4e, 0xcc, 0x35, 0x54, 0xd2, 0x51, 0xca, 0x4b, 0xcc, 0x4d, 0x05,
    0xf2, 0xdc, 0x8a, 0xf2, 0xf3, 0x4a, 0x80, 0xdc, 0x82, 0xa2, 0xfc, 0xb2, 0xcc, 0xe2, 0xcc,
    0xfc, 0xbc, 0x54, 0xa0, 0x9a, 0xb4, 0xc4, 0x9c, 0xe2, 0xd4, 0xda, 0x58, 0x00, 0x5c, 0xb0,
    0x21, 0x58, 0x32, 0x00, 0x00, 0x00,
])

/// A chunk of `count` bytes of `byte`.
private func chunk(_ byte: UInt8, _ count: Int) -> Data {
    Data(repeating: byte, count: count)
}

/// What a test notes from the closures of a download, which run on other threads.
private final class Notes: Sendable {
    struct State {
        var heads: [AnswerHead] = []
        var bodies: [Data?] = []
        var progress: [Int64] = []
        var begun = 0
        var ended = 0
        /// The activities begun and not ended when the head was checked.
        var heldAtCheck: [Int] = []
        /// What each file held when it was handed over to be found whole.
        var handed: [Data?] = []
        /// Whether a file was at its place then.
        var keptWhenHanded: [Bool] = []
    }

    let state = Mutex(State())

    var heads: [AnswerHead] { state.withLock { $0.heads } }
    var bodies: [Data?] { state.withLock { $0.bodies } }
    var progress: [Int64] { state.withLock { $0.progress } }
    var begun: Int { state.withLock { $0.begun } }
    var ended: Int { state.withLock { $0.ended } }
    var heldAtCheck: [Int] { state.withLock { $0.heldAtCheck } }
    var handed: [Data?] { state.withLock { $0.handed } }
    var keptWhenHanded: [Bool] { state.withLock { $0.keptWhenHanded } }
}

/// What finds a file whole in a test.
private enum Whole: Sendable {
    /// Every file is whole.
    case always
    /// No file is whole.
    case never
    /// The check of `iris-client` over the file.
    case checked
}

/// What one download from a fixture left.
private struct Outcome {
    /// What the download threw, or nothing.
    let error: (any Error)?
    /// What is in the file, or nothing when there is no file.
    let file: Data?
    /// The head of each request the fixture received.
    let heads: [String]
    /// What the closures of the download noted.
    let notes: Notes
    /// The URL the request was sent to.
    let url: String
    /// How long the download took.
    let spent: Duration
}

/// How a test changes a download.
private struct Setup {
    /// What the check does with a head: the check of an export unless a test says.
    var passes: Bool?
    /// Cancels the download this long after it starts.
    var cancelAfter: Duration?
    /// Whether the task that awaits the download is cancelled before it calls the download.
    var cancelledFirst = false
    /// What is in the file before the download.
    var existing: Data?
    /// Whether the directory of the file exists.
    var directory = true
    /// Asks for the camera list in place of an export.
    var cameras = false
    /// What finds the file whole.
    var whole = Whole.always
}

/// Downloads the first minute of `cam1` from a fixture that answers with `reply`.
private func download(_ reply: Reply, _ setup: Setup = Setup()) async throws -> Outcome {
    let fixture = try await FixtureServer(reply)
    defer { fixture.stop() }
    let origin = try ApiOrigin.parse(text: fixture.origin)
    let window = try TimeWindow(fromUs: 0, toUs: 60_000_000)
    let request =
        setup.cameras
        ? origin.cameras() : try origin.export(camera: "cam1", kind: .main, window: window)
    let bearer = try #require(Bearer("sentinel-token"))
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("iris-download-tests-\(UUID().uuidString)")
    if setup.directory {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("export.mp4")
    if let existing = setup.existing {
        try existing.write(to: file)
    }
    let notes = Notes()
    let downloader = Downloader(activity: {
        notes.state.withLock { $0.begun += 1 }
        return { notes.state.withLock { $0.ended += 1 } }
    })
    let passes = setup.passes
    let whole = setup.whole
    let cancelledFirst = setup.cancelledFirst
    let running = Task {
        if cancelledFirst {
            withUnsafeCurrentTask { $0?.cancel() }
        }
        try await downloader.download(
            request, bearer: bearer, to: file,
            check: { head, body in
                notes.state.withLock { state in
                    state.heads.append(head)
                    state.bodies.append(body)
                    state.heldAtCheck.append(state.begun - state.ended)
                }
                switch passes {
                case nil:
                    try origin.checkExport(head: head, body: body)
                case true?:
                    return
                case false?:
                    throw URLError(.userAuthenticationRequired)
                }
            },
            whole: { handed in
                let kept = FileManager.default.fileExists(atPath: file.path)
                notes.state.withLock { state in
                    state.handed.append(try? Data(contentsOf: handed))
                    state.keptWhenHanded.append(kept)
                }
                switch whole {
                case .always:
                    return
                case .never:
                    throw ClientError.File(message: "the export ends early")
                case .checked:
                    try checkExportFile(path: handed.path)
                }
            },
            progress: { bytes in notes.state.withLock { $0.progress.append(bytes) } })
    }
    if let cancelAfter = setup.cancelAfter {
        try await Task.sleep(for: cancelAfter)
        running.cancel()
    }
    let clock = ContinuousClock()
    let begun = clock.now
    var thrown: (any Error)?
    do {
        try await running.value
    } catch {
        thrown = error
    }
    return Outcome(
        error: thrown, file: try? Data(contentsOf: file), heads: fixture.heads, notes: notes,
        url: request.url(), spent: clock.now - begun)
}

/// An export of two chunks that ends whole.
private let whole = Reply.stream(
    status: 200, headers: mp4, chunks: [chunk(1, 70_000), chunk(2, 30_000)], ending: .whole)

@Test func anExportThatPassesIsKeptInTheFile() async throws {
    let outcome = try await download(whole)
    #expect(outcome.error == nil)
    #expect(outcome.file == chunk(1, 70_000) + chunk(2, 30_000))
}

@Test func anExportIsAskedAtTheUrlOfItsRequest() async throws {
    let sent = try #require(try await download(whole).heads.first)
    #expect(sent.hasPrefix("GET /api/cameras/cam1/export.mp4?from=0&to=60000000 HTTP/1.1\r\n"))
}

@Test func anExportIsAskedWithTheBearer() async throws {
    let sent = try #require(try await download(whole).heads.first).lowercased()
    #expect(sent.contains("authorization: bearer sentinel-token\r\n"))
}

@Test func anExportIsAskedWithNoContentCoding() async throws {
    let sent = try #require(try await download(whole).heads.first).lowercased()
    #expect(sent.contains("accept-encoding: identity\r\n"))
}

@Test func theCheckTakesTheHeadOfTheAnswerBeforeAnyOfItsBody() async throws {
    let outcome = try await download(whole)
    let head = try #require(outcome.notes.heads.first)
    #expect(outcome.notes.heads.count == 1)
    #expect(head.status == 200 && head.contentType == "video/mp4" && head.finalUrl == outcome.url)
    #expect(outcome.notes.bodies == [nil])
}

@Test func aRefusedExportThrowsItsRefusalWithTheMessageOfTheDaemon() async throws {
    let reply = Reply.answer(status: 404, headers: json, body: Data(#"{"error":"not found"}"#.utf8))
    let outcome = try await download(reply)
    let refusal = ClientError.Refused(
        status: 404, message: "requesting the export failed with 404 Not Found: not found")
    #expect(outcome.error as? ClientError == refusal)
    #expect(outcome.file == nil)
}

@Test func aRefusalWithNoBodyThrowsItsStatus() async throws {
    let outcome = try await download(.answer(status: 401))
    let refusal = ClientError.Refused(
        status: 401, message: "requesting the export failed with 401 Unauthorized")
    #expect(outcome.error as? ClientError == refusal)
}

@Test func aMessageLongerThanItsLimitIsNotHeld() async throws {
    let long = Data(#"{"error":""#.utf8) + chunk(0x61, 16_384) + Data(#""}"#.utf8)
    let outcome = try await download(.answer(status: 404, headers: json, body: long))
    #expect(outcome.notes.bodies == [nil])
    let refusal = ClientError.Refused(
        status: 404, message: "requesting the export failed with 404 Not Found")
    #expect(outcome.error as? ClientError == refusal)
}

@Test func aMessageThatGrowsPastItsLimitIsNotHeld() async throws {
    let long = Data(#"{"error":""#.utf8) + chunk(0x61, 16_384) + Data(#""}"#.utf8)
    let reply = Reply.stream(status: 404, headers: json, chunks: [long], ending: .whole)
    let outcome = try await download(reply)
    #expect(outcome.notes.bodies == [nil])
    #expect(outcome.error is ClientError)
}

@Test func aMessageOneByteOverItsLimitIsNotHeld() async throws {
    let over = Data(#"{"error":""#.utf8) + chunk(0x61, 16_385 - 12) + Data(#""}"#.utf8)
    let outcome = try await download(.answer(status: 404, headers: json, body: over))
    #expect(over.count == 16_385 && outcome.notes.bodies == [nil])
}

@Test func aMessageThatGrowsOneByteOverItsLimitIsNotHeld() async throws {
    let over = Data(#"{"error":""#.utf8) + chunk(0x61, 16_385 - 12) + Data(#""}"#.utf8)
    let reply = Reply.stream(status: 404, headers: json, chunks: [over], ending: .whole)
    let outcome = try await download(reply)
    #expect(outcome.notes.bodies == [nil])
}

@Test func aStreamedMessageOfTheLimitIsHeld() async throws {
    let most = Data(#"{"error":""#.utf8) + chunk(0x61, 16_384 - 12) + Data(#""}"#.utf8)
    let reply = Reply.stream(status: 404, headers: json, chunks: [most], ending: .whole)
    let outcome = try await download(reply)
    #expect(most.count == 16_384 && outcome.notes.bodies == [most])
}

@Test func aMessageWhoseConnectionBreaksLeavesTheRefusalWithoutIt() async throws {
    let part = Data(#"{"error":"not"#.utf8)
    let reply = Reply.stream(status: 404, headers: json, chunks: [part], ending: .reset)
    let outcome = try await download(reply)
    #expect(outcome.notes.bodies == [nil])
    let refusal = ClientError.Refused(
        status: 404, message: "requesting the export failed with 404 Not Found")
    #expect(outcome.error as? ClientError == refusal)
}

@Test func aBodyWhoseConnectionBreaksFailsTheDownload() async throws {
    let reply = Reply.stream(
        status: 200, headers: mp4, chunks: [ExportFixture.cutShort], ending: .reset)
    let outcome = try await download(reply)
    #expect((outcome.error as? URLError)?.code == .networkConnectionLost)
    #expect(outcome.file == nil && outcome.notes.handed.isEmpty)
}

@Test func aMessageOfTheLimitIsHeld() async throws {
    let most = Data(#"{"error":""#.utf8) + chunk(0x61, 16_384 - 12) + Data(#""}"#.utf8)
    let outcome = try await download(.answer(status: 404, headers: json, body: most))
    #expect(outcome.notes.bodies == [most])
}

/// The system ends the read of a body cut short without an error, so the check takes the
/// part that arrived, and `iris-client` reads no message from it.
@Test func aMessageCutShortLeavesTheRefusalWithoutIt() async throws {
    let part = Data(#"{"error":"not"#.utf8)
    let reply = Reply.stream(status: 404, headers: json, chunks: [part], ending: .cut)
    let outcome = try await download(reply)
    #expect(outcome.notes.bodies == [part])
    let refusal = ClientError.Refused(
        status: 404, message: "requesting the export failed with 404 Not Found")
    #expect(outcome.error as? ClientError == refusal)
}

@Test func anAnswerOfAnotherContentTypeIsRefusedFromItsHead() async throws {
    // The body never ends, so a download that waited for it would not return.
    let reply = Reply.stream(
        status: 200, headers: ["Content-Type: text/html"], chunks: [chunk(1, 1_000)], ending: .open)
    let outcome = try await download(reply)
    #expect(outcome.error as? ClientError == .Answer(message: "response is not video/mp4"))
    #expect(outcome.file == nil)
}

@Test func aHeadThatTheCheckRefusesKeepsNoFile() async throws {
    let outcome = try await download(whole, Setup(passes: false))
    #expect((outcome.error as? URLError)?.code == .userAuthenticationRequired)
    #expect(outcome.file == nil && outcome.notes.progress.isEmpty)
}

@Test func theFileIsHandedOverWholeBeforeItIsKept() async throws {
    let outcome = try await download(whole)
    #expect(outcome.notes.handed == [chunk(1, 70_000) + chunk(2, 30_000)])
    #expect(outcome.notes.keptWhenHanded == [false])
}

@Test func aFileThatIsNotWholeIsNotKept() async throws {
    let outcome = try await download(whole, Setup(whole: .never))
    #expect(outcome.error as? ClientError == .File(message: "the export ends early"))
    #expect(outcome.file == nil)
}

@Test func aFileThatIsNotWholeLeavesAFileThatWasThere() async throws {
    let outcome = try await download(whole, Setup(existing: Data("old".utf8), whole: .never))
    #expect(outcome.file == Data("old".utf8))
}

/// The system ends such a transfer without an error and keeps the part that arrived
/// (`docs/research/15-apple-clients.md` §3.11), so the check of the file is what refuses it.
@Test func theTransferOfABodyCutShortEndsWithoutAnError() async throws {
    let reply = Reply.stream(
        status: 200, headers: mp4, chunks: [ExportFixture.cutShort], ending: .cut)
    let outcome = try await download(reply)
    #expect(outcome.error == nil && outcome.file == ExportFixture.cutShort)
}

@Test func anExportCutShortIsRefusedByTheCheckOfItsFile() async throws {
    let reply = Reply.stream(
        status: 200, headers: mp4, chunks: [ExportFixture.cutShort], ending: .cut)
    let outcome = try await download(reply, Setup(whole: .checked))
    let fault = ClientError.File(message: "the export ends early: it holds 2000 ms of 4000 ms")
    #expect(outcome.error as? ClientError == fault)
    #expect(outcome.file == nil)
}

@Test func anExportCutInsideAFragmentIsRefusedByTheCheckOfItsFile() async throws {
    let cut = ExportFixture.whole.dropLast(60)
    let reply = Reply.stream(status: 200, headers: mp4, chunks: [Data(cut)], ending: .cut)
    let outcome = try await download(reply, Setup(whole: .checked))
    let start = ExportFixture.cutShort.count
    #expect(
        outcome.error as? ClientError == .File(message: "the export is damaged at byte \(start)"))
    #expect(outcome.file == nil)
}

@Test func aWholeExportPassesTheCheckOfItsFile() async throws {
    let reply = Reply.stream(
        status: 200, headers: mp4,
        chunks: [
            ExportFixture.initSegment, ExportFixture.firstFragment, ExportFixture.secondFragment,
        ],
        ending: .whole)
    let outcome = try await download(reply, Setup(whole: .checked))
    #expect(outcome.error == nil && outcome.file == ExportFixture.whole)
}

@Test func aCancelledDownloadStopsAtOnce() async throws {
    let reply = Reply.stream(status: 200, headers: mp4, chunks: [chunk(1, 70_000)], ending: .open)
    let outcome = try await download(reply, Setup(cancelAfter: .milliseconds(300)))
    #expect((outcome.error as? URLError)?.code == .cancelled)
    #expect(outcome.file == nil)
    #expect(outcome.spent < .seconds(2))
}

@Test func aDownloadCancelledBeforeItsHeadStops() async throws {
    let outcome = try await download(.silence, Setup(cancelAfter: .milliseconds(300)))
    #expect((outcome.error as? URLError)?.code == .cancelled)
    #expect(outcome.notes.heads.isEmpty && outcome.spent < .seconds(2))
}

@Test func aDownloadCancelledBeforeItStartsEndsAsCancelled() async throws {
    let outcome = try await download(whole, Setup(cancelledFirst: true))
    #expect((outcome.error as? URLError)?.code == .cancelled)
    #expect(outcome.file == nil)
}

@Test func aDownloadCancelledBeforeItStartsAsksNothing() async throws {
    let outcome = try await download(whole, Setup(cancelledFirst: true))
    #expect(outcome.heads.isEmpty && outcome.notes.heads.isEmpty)
}

@Test func aDownloadCancelledBeforeItStartsBeginsNoActivity() async throws {
    let notes = try await download(whole, Setup(cancelledFirst: true)).notes
    #expect(notes.begun == 0 && notes.ended == 0)
}

/// A cancel that ends the session of a download ends its task at once, though nothing has
/// started the task and nothing waits for it yet.
@Test func aTransferThatEndedBeforeItsEndIsAwaitedGivesThatEnd() async throws {
    let origin = try ApiOrigin.parse(text: "https://nvr.example:8443")
    let request = try origin.export(
        camera: "cam1", kind: .main, window: TimeWindow(fromUs: 0, toUs: 60_000_000))
    let file = FileManager.default.temporaryDirectory
        .appendingPathComponent("iris-download-tests-\(UUID().uuidString).mp4")
    let run = DownloadRun(
        request: request, file: file, check: { _, _ in }, whole: { _ in }, progress: { _ in })
    let session = URLSession(
        configuration: sessionConfiguration(), delegate: run, delegateQueue: nil)
    let task = session.dataTask(
        with: try urlRequest(for: request, bearer: #require(Bearer("sentinel-token"))))
    session.invalidateAndCancel()
    // The end of the task reaches the delegate on the queue of the session.
    for _ in 0..<250 where task.state != .completed {
        try await Task.sleep(for: .milliseconds(20))
    }
    try await Task.sleep(for: .milliseconds(100))
    let ended = Mutex<URLError.Code??>(nil)
    Task {
        do {
            try await run.end(of: task)
            ended.withLock { $0 = .some(nil) }
        } catch {
            ended.withLock { $0 = .some((error as? URLError)?.code) }
        }
    }
    for _ in 0..<250 where ended.withLock({ $0 }) == nil {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(ended.withLock { $0 } == .some(.cancelled))
    #expect(!FileManager.default.fileExists(atPath: file.path))
}

@Test func progressCountsTheBytesWritten() async throws {
    let chunks = (0..<8).map { chunk(UInt8($0), 65_536) }
    let reply = Reply.stream(status: 200, headers: mp4, chunks: chunks, ending: .whole)
    let progress = try await download(reply).notes.progress
    let total: Int64 = 8 * 65_536
    #expect(progress.last == total)
    #expect(progress == progress.sorted())
}

@Test func aRedirectOfAnExportIsNotFollowed() async throws {
    let reply = Reply.answer(status: 302, headers: ["Location: http://127.0.0.1:9/elsewhere"])
    let outcome = try await download(reply)
    let refusal = ClientError.Refused(
        status: 302, message: "requesting the export failed with 302 Found")
    #expect(outcome.error as? ClientError == refusal)
    #expect(outcome.heads.count == 1)
}

@Test func aFileThatWasThereIsReplaced() async throws {
    let outcome = try await download(whole, Setup(existing: Data("old".utf8)))
    #expect(outcome.error == nil)
    #expect(outcome.file == chunk(1, 70_000) + chunk(2, 30_000))
}

@Test func aFileThatCannotBeKeptFailsTheDownload() async throws {
    let outcome = try await download(whole, Setup(directory: false))
    #expect(outcome.error is CocoaError)
    #expect(outcome.file == nil)
}

@Test func anAnswerThatPassesItsCheckWithABodyReadIsNoDownload() async throws {
    // The camera list is a value, which a transport reads whole: it is no file to keep.
    let list = Data(#"[{"id":"cam1","name":"Front","provisioned":false,"has_audio":true}]"#.utf8)
    let reply = Reply.answer(status: 200, headers: json, body: list)
    let outcome = try await download(reply, Setup(passes: true, cameras: true))
    #expect((outcome.error as? URLError)?.code == .badServerResponse)
    #expect(outcome.file == nil && outcome.notes.bodies == [list])
}

@Test func anActivityIsHeldFromBeforeTheCheckToTheEndOfADownload() async throws {
    let notes = try await download(whole).notes
    #expect(notes.heldAtCheck == [1])
    #expect(notes.begun == 1 && notes.ended == 1)
}

@Test func anActivityEndsWhenADownloadFails() async throws {
    let notes = try await download(.answer(status: 404)).notes
    #expect(notes.begun == 1 && notes.ended == 1)
}

@Test func anActivityEndsWhenADownloadIsCancelled() async throws {
    let reply = Reply.stream(status: 200, headers: mp4, chunks: [chunk(1, 70_000)], ending: .open)
    let notes = try await download(reply, Setup(cancelAfter: .milliseconds(300))).notes
    #expect(notes.begun == 1 && notes.ended == 1)
}

@Test func anExportInACodingNotAskedForFailsTheDownload() async throws {
    let reply = Reply.answer(
        status: 200, headers: mp4 + ["Content-Encoding: gzip"], body: gzippedCameraList)
    let outcome = try await download(reply)
    #expect((outcome.error as? URLError)?.code == .cannotDecodeContentData)
    #expect(outcome.file == nil && outcome.notes.handed.isEmpty)
}

/// The check of the head runs before the coding of an answer is judged, so a coded answer
/// whose head the check refuses fails with the refusal of the check.
@Test func aCodedHeadThatTheCheckRefusesFailsWithTheRefusalOfTheCheck() async throws {
    // The body never ends, so a download that waited for it would not return.
    let reply = Reply.stream(
        status: 200, headers: ["Content-Type: text/html", "Content-Encoding: gzip"],
        chunks: [chunk(1, 1_000)], ending: .open)
    let outcome = try await download(reply)
    #expect(outcome.error as? ClientError == .Answer(message: "response is not video/mp4"))
    #expect(!(outcome.error is URLError))
    #expect(outcome.file == nil)
}

@Test func aRefusedExportInACodingNotAskedForKeepsItsStatusWithoutItsMessage() async throws {
    let reply = Reply.answer(
        status: 404, headers: json + ["Content-Encoding: gzip"], body: gzippedCameraList)
    let outcome = try await download(reply)
    #expect(outcome.notes.bodies == [nil])
    let refusal = ClientError.Refused(
        status: 404, message: "requesting the export failed with 404 Not Found")
    #expect(outcome.error as? ClientError == refusal)
    #expect(outcome.file == nil)
}

@Test func anExportThatNamesTheIdentityCodingIsKeptInTheFile() async throws {
    let reply = Reply.stream(
        status: 200, headers: mp4 + ["Content-Encoding: Identity"],
        chunks: [chunk(1, 70_000), chunk(2, 30_000)], ending: .whole)
    let outcome = try await download(reply)
    #expect(outcome.error == nil)
    #expect(outcome.file == chunk(1, 70_000) + chunk(2, 30_000))
}
