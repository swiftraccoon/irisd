import Foundation
import IrisFFI
import Synchronization
import Testing

@testable import IrisKit

/// A downloader that a test scripts. It runs the check of the head and the check of the
/// file that it is handed, as the downloader of the platform does.
final class FakeDownloader: Downloading, Sendable {
    /// What a download does.
    struct Script: Sendable {
        /// The status and the content type of the answer.
        var status: UInt16 = 200
        var contentType: String? = "video/mp4"
        /// The body the transfer writes.
        var body = ExportFixture.whole
        /// What the transfer throws once the head passed, in place of writing its body.
        var failure: URLError.Code?
        /// The bytes that progress reports before the transfer ends.
        var progress: [Int64] = []
        /// Whether the transfer waits to be released or cancelled before it ends.
        var waits = false
    }

    /// One download that was asked for.
    struct Asked: Equatable, Sendable {
        let url: String
        let token: String
        let file: URL
    }

    private struct State {
        var script = Script()
        var asked: [Asked] = []
        var cancelled = 0
        var released = false
        var reported = 0
        var directories: [URL] = []
    }

    private let state = Mutex(State())

    /// What the next downloads do.
    var script: Script {
        get { state.withLock { $0.script } }
        set { state.withLock { $0.script = newValue } }
    }
    /// Each download that was asked for, in order.
    var asked: [Asked] { state.withLock { $0.asked } }
    /// How many downloads were cancelled.
    var cancelled: Int { state.withLock { $0.cancelled } }
    /// How many counts of bytes the downloads reported.
    var reported: Int { state.withLock { $0.reported } }

    /// Lets the downloads that wait end.
    func release() {
        state.withLock { $0.released = true }
    }

    /// Removes `directory` once the downloader is released, as the export over it is then.
    func removeAtEnd(_ directory: URL) {
        state.withLock { $0.directories.append(directory) }
    }

    deinit {
        for directory in state.withLock({ $0.directories }) {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    func download(
        _ request: HttpRequest, bearer: Bearer, to file: URL,
        check: @escaping @Sendable (AnswerHead, Data?) throws -> Void,
        whole: @escaping @Sendable (URL) throws -> Void,
        progress: @escaping @Sendable (Int64) -> Void
    ) async throws {
        let script = state.withLock { state in
            state.asked.append(Asked(url: request.url(), token: bearer.token, file: file))
            return state.script
        }
        let head = AnswerHead(
            status: script.status, contentType: script.contentType, finalUrl: request.url())
        try check(head, nil)
        script.progress.forEach(progress)
        state.withLock { $0.reported += script.progress.count }
        while script.waits, !state.withLock({ $0.released }) {
            if Task.isCancelled {
                state.withLock { $0.cancelled += 1 }
                throw URLError(.cancelled)
            }
            try? await Task.sleep(for: .milliseconds(2))
        }
        if let failure = script.failure {
            throw URLError(failure)
        }
        let arrived = file.deletingLastPathComponent()
            .appendingPathComponent("arrived-\(UUID().uuidString).tmp")
        try script.body.write(to: arrived)
        defer { try? FileManager.default.removeItem(at: arrived) }
        try whole(arrived)
        try? FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: arrived, to: file)
    }
}

/// A camera with sound.
private let front = Camera(id: "cam1", name: "Front", provisioned: false, hasAudio: true)

/// An export of `camera` at the origin of the tests, over `downloader`, which keeps its file
/// in a separate directory under the temporary directory. The directory is removed once the
/// export and `downloader` are released.
@MainActor func sampleExport(
    of camera: Camera, over downloader: FakeDownloader = FakeDownloader()
) throws -> Export {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("iris-export-tests-\(UUID().uuidString)")
    downloader.removeAtEnd(directory)
    return Export(
        camera: camera, origin: try ApiOrigin.parse(text: "https://nvr.example:8443"),
        bearer: try #require(Bearer("sentinel-token")), downloader: downloader,
        directory: directory)
}

/// An export over a downloader that a test scripts, with a directory that is removed at the
/// end of the test.
@MainActor
private final class Fixture {
    let downloader = FakeDownloader()
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("iris-export-tests-\(UUID().uuidString)")
    let export: Export

    init(camera: Camera = front) throws {
        export = Export(
            camera: camera, origin: try ApiOrigin.parse(text: "https://nvr.example:8443"),
            bearer: try #require(Bearer("sentinel-token")), downloader: downloader,
            directory: directory)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    /// The window from 10 s to 14 s.
    func window() throws -> TimeWindow {
        try TimeWindow(fromUs: 10_000_000, toUs: 14_000_000)
    }

    /// Runs an export of the window to its end.
    func run() async throws {
        export.start(try window())
        await export.settled()
    }

    /// The names of the files under the directory, sorted.
    var files: [String] {
        let all = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)
        let urls = (all?.allObjects as? [URL]) ?? []
        return urls.filter { !$0.hasDirectoryPath }.map(\.lastPathComponent).sorted()
    }

    /// Where the export numbered `attempt` keeps its file, under `name`.
    func kept(_ attempt: Int = 1, as name: String = name) -> URL {
        directory.appendingPathComponent("\(attempt)").appendingPathComponent(name)
    }

    /// Waits until the export shows `phase`, for a second at most.
    func shows(_ phase: Export.Phase) async -> Bool {
        for _ in 0..<200 where export.phase != phase {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return export.phase == phase
    }
}

/// The name of the export of the main stream of `cam1` from 10 s.
private let name = "cam1-main-19700101T000010Z.mp4"

@MainActor @Test func theDirectoryOfASampleExportIsRemovedOnceTheExportIsReleased() async throws {
    var export: Export? = try sampleExport(of: front)
    export?.start(try TimeWindow(fromUs: 10_000_000, toUs: 14_000_000))
    await export?.settled()
    guard case .done(let file) = export?.phase else {
        Issue.record("the export showed \(String(describing: export?.phase))")
        return
    }
    let directory = file.deletingLastPathComponent().deletingLastPathComponent()
    #expect(FileManager.default.fileExists(atPath: file.path))
    #expect(directory.lastPathComponent.hasPrefix("iris-export-tests-"))
    export = nil
    #expect(!FileManager.default.fileExists(atPath: directory.path))
}

@MainActor @Test func anExportIsIdleUntilItIsStarted() throws {
    #expect(try Fixture().export.phase == .idle)
}

@MainActor @Test func anExportThatArrivedWholeIsDoneWithItsFile() async throws {
    let fixture = try Fixture()
    try await fixture.run()
    #expect(fixture.export.phase == .done(fixture.kept()))
    #expect(try Data(contentsOf: fixture.kept()) == ExportFixture.whole)
}

@MainActor @Test func anExportAsksForTheMainStreamOfItsCameraForTheWindow() async throws {
    let fixture = try Fixture()
    try await fixture.run()
    let url = "https://nvr.example:8443/api/cameras/cam1/export.mp4?from=10000000&to=14000000"
    #expect(fixture.downloader.asked.map(\.url) == [url])
}

@MainActor @Test func anExportIsAskedWithTheBearerOfTheConnection() async throws {
    let fixture = try Fixture()
    try await fixture.run()
    #expect(fixture.downloader.asked.map(\.token) == ["sentinel-token"])
}

@MainActor @Test func anExportIsKeptUnderItsNameInAPlaceOfItsOwn() async throws {
    let fixture = try Fixture()
    try await fixture.run()
    #expect(fixture.downloader.asked.map(\.file) == [fixture.kept()])
    #expect(fixture.files == [name])
}

@MainActor @Test func anExportThatRunsShowsNoBytesAtFirst() async throws {
    let fixture = try Fixture()
    fixture.downloader.script.waits = true
    fixture.export.start(try fixture.window())
    #expect(fixture.export.phase == .running(bytes: 0))
    fixture.downloader.release()
    await fixture.export.settled()
}

@MainActor @Test func anExportThatRunsShowsTheBytesWritten() async throws {
    let fixture = try Fixture()
    fixture.downloader.script.waits = true
    fixture.downloader.script.progress = [5, 70_000, 3_000_000]
    fixture.export.start(try fixture.window())
    #expect(await fixture.shows(.running(bytes: 3_000_000)))
    fixture.downloader.release()
    await fixture.export.settled()
}

/// The words of an export that runs count whole mebibytes, so a count below the next one
/// changes nothing that a view shows.
@MainActor @Test func aCountOfBytesThatLeavesTheWordsOfAnExportAsTheyAreIsNotShown() async throws {
    let fixture = try Fixture()
    fixture.downloader.script.waits = true
    fixture.downloader.script.progress = [5, 70_000, 1_048_575]
    fixture.export.start(try fixture.window())
    for _ in 0..<200 where fixture.downloader.reported < 3 {
        try? await Task.sleep(for: .milliseconds(5))
    }
    #expect(fixture.downloader.reported == 3)
    // The export takes each count in a task of the main actor, which runs while this waits.
    try await Task.sleep(for: .milliseconds(50))
    #expect(fixture.export.phase == .running(bytes: 0))
    fixture.downloader.release()
    await fixture.export.settled()
}

@MainActor @Test func theFirstCountOfBytesInAMebibyteIsShown() async throws {
    let fixture = try Fixture()
    fixture.downloader.script.waits = true
    fixture.downloader.script.progress = [1_048_576]
    fixture.export.start(try fixture.window())
    #expect(await fixture.shows(.running(bytes: 1_048_576)))
    fixture.downloader.release()
    await fixture.export.settled()
}

@MainActor @Test func anExportThatTheDaemonRefusesShowsItsRefusal() async throws {
    let fixture = try Fixture()
    fixture.downloader.script.status = 404
    fixture.downloader.script.contentType = "application/json"
    try await fixture.run()
    let text = "requesting the export failed with 404 Not Found"
    #expect(fixture.export.phase == .refused(.refused(text)))
    #expect(fixture.files.isEmpty)
}

@MainActor @Test func anExportCutShortIsRefusedAsNotWhole() async throws {
    let fixture = try Fixture()
    fixture.downloader.script.body = ExportFixture.cutShort
    try await fixture.run()
    let text = "the export ends early: it holds 2000 ms of 4000 ms"
    #expect(fixture.export.phase == .refused(.file(text)))
    #expect(fixture.files.isEmpty)
}

@MainActor @Test func anExportWhoseTransferFailsShowsWhy() async throws {
    let fixture = try Fixture()
    fixture.downloader.script.failure = .timedOut
    try await fixture.run()
    let refusal = Refusal.notAnswering(origin: "https://nvr.example:8443/")
    #expect(fixture.export.phase == .refused(refusal))
}

@MainActor @Test func anExportOfACameraWhoseIdIsNoneIsRefusedUnasked() async throws {
    let fixture = try Fixture(
        camera: Camera(id: "Front Door", name: "Front", provisioned: false, hasAudio: true))
    try await fixture.run()
    let text = "camera id \"Front Door\" must be 1-32 characters from [a-z0-9_-]"
    #expect(fixture.export.phase == .refused(.answer(text)))
    #expect(fixture.downloader.asked.isEmpty)
}

@MainActor @Test func aCancelledExportIsIdleAtOnce() async throws {
    let fixture = try Fixture()
    fixture.downloader.script.waits = true
    fixture.export.start(try fixture.window())
    fixture.export.cancel()
    #expect(fixture.export.phase == .idle)
    await fixture.export.settled()
}

@MainActor @Test func aCancelledExportStopsItsTransfer() async throws {
    let fixture = try Fixture()
    fixture.downloader.script.waits = true
    fixture.export.start(try fixture.window())
    fixture.export.cancel()
    await fixture.export.settled()
    #expect(fixture.downloader.cancelled == 1)
}

@MainActor @Test func aCancelledExportShowsNoBytesOfItsTransfer() async throws {
    let fixture = try Fixture()
    fixture.downloader.script.waits = true
    fixture.downloader.script.progress = [5]
    fixture.export.start(try fixture.window())
    fixture.export.cancel()
    await fixture.export.settled()
    #expect(fixture.export.phase == .idle)
}

@MainActor @Test func aCancelledExportKeepsNoFile() async throws {
    let fixture = try Fixture()
    fixture.downloader.script.waits = true
    fixture.export.start(try fixture.window())
    fixture.export.cancel()
    await fixture.export.settled()
    #expect(fixture.files.isEmpty)
}

@MainActor @Test func aCancelOfNoExportDoesNothing() throws {
    let fixture = try Fixture()
    fixture.export.cancel()
    #expect(fixture.export.phase == .idle)
}

@MainActor @Test func aCancelLeavesAnExportThatIsDone() async throws {
    let fixture = try Fixture()
    try await fixture.run()
    fixture.export.cancel()
    #expect(fixture.export.phase == .done(fixture.kept()))
    #expect(fixture.files == [name])
}

@MainActor @Test func aSecondStartWhileAnExportRunsDoesNothing() async throws {
    let fixture = try Fixture()
    fixture.downloader.script.waits = true
    fixture.export.start(try fixture.window())
    fixture.export.start(try TimeWindow(fromUs: 20_000_000, toUs: 24_000_000))
    fixture.downloader.release()
    await fixture.export.settled()
    #expect(fixture.downloader.asked.count == 1)
    #expect(fixture.export.phase == .done(fixture.kept()))
}

@MainActor @Test func anExportThatStartsRemovesTheFileOfTheOneBefore() async throws {
    let fixture = try Fixture()
    try await fixture.run()
    fixture.export.start(try TimeWindow(fromUs: 20_000_000, toUs: 24_000_000))
    await fixture.export.settled()
    #expect(fixture.files == ["cam1-main-19700101T000020Z.mp4"])
}

@MainActor @Test func anExportThatStartsAfterARefusalRuns() async throws {
    let fixture = try Fixture()
    fixture.downloader.script.status = 404
    try await fixture.run()
    fixture.downloader.script.status = 200
    try await fixture.run()
    #expect(fixture.export.phase == .done(fixture.kept(2)))
}

@MainActor @Test func clearingRemovesTheFileOfAnExportThatIsDone() async throws {
    let fixture = try Fixture()
    try await fixture.run()
    fixture.export.clear()
    #expect(fixture.export.phase == .idle && fixture.files.isEmpty)
}

@MainActor @Test func clearingStopsAnExportThatRuns() async throws {
    let fixture = try Fixture()
    fixture.downloader.script.waits = true
    fixture.export.start(try fixture.window())
    fixture.export.clear()
    await fixture.export.settled()
    #expect(fixture.downloader.cancelled == 1 && fixture.export.phase == .idle)
}

@MainActor @Test func clearingLeavesNoRefusal() async throws {
    let fixture = try Fixture()
    fixture.downloader.script.status = 404
    try await fixture.run()
    fixture.export.clear()
    #expect(fixture.export.phase == .idle)
}

@MainActor @Test func anExportThatEndsAfterItWasCancelledSetsNothing() async throws {
    let fixture = try Fixture()
    fixture.downloader.script.waits = true
    fixture.export.start(try fixture.window())
    fixture.export.cancel()
    // The transfer ends whole though it was cancelled: it must not show as done.
    fixture.downloader.release()
    await fixture.export.settled()
    #expect(fixture.export.phase == .idle && fixture.files.isEmpty)
}

/// A transfer that was cancelled ends after the export that followed it, for the same
/// range. Its file must not take the place of the one that is done.
@MainActor @Test func anExportThatEndsLateLeavesTheFileOfTheOneThatFollowedIt() async throws {
    let fixture = try Fixture()
    fixture.downloader.script.waits = true
    fixture.downloader.script.body = ExportFixture.cutShort
    fixture.export.start(try fixture.window())
    let late = Task { await fixture.export.settled() }
    fixture.export.cancel()
    fixture.downloader.script = FakeDownloader.Script()
    fixture.export.start(try fixture.window())
    await fixture.export.settled()
    fixture.downloader.release()
    await late.value
    #expect(fixture.export.phase == .done(fixture.kept(3)))
    #expect(try Data(contentsOf: fixture.kept(3)) == ExportFixture.whole)
    // The transfer that was cancelled ends in a task that nothing here waits for, and its
    // file lies beside the other until it ends: the wait is for that end, a second at most.
    for _ in 0..<200 where fixture.files != [name] {
        try? await Task.sleep(for: .milliseconds(5))
    }
    #expect(fixture.files == [name])
}

@MainActor @Test func anExportMayStartAgainAtOnceAfterACancel() async throws {
    let fixture = try Fixture()
    fixture.downloader.script.waits = true
    fixture.export.start(try fixture.window())
    fixture.export.cancel()
    fixture.downloader.script.waits = false
    fixture.export.start(try fixture.window())
    await fixture.export.settled()
    #expect(fixture.export.phase == .done(fixture.kept(3)))
}

/// Each phase of an export with the words a view shows about it.
private let words: [(Export.Phase, String?)] = [
    (.idle, nil),
    (.running(bytes: 0), "Exporting: 0 MiB"),
    (.running(bytes: 1_048_575), "Exporting: 0 MiB"),
    (.running(bytes: 1_048_576), "Exporting: 1 MiB"),
    (.running(bytes: 640_000_000), "Exporting: 610 MiB"),
    (.done(URL(fileURLWithPath: "cam1-main-19700101T000010Z.mp4")), "The export is ready."),
    (.refused(.file("the export ends early")), "the export ends early"),
    (.refused(.offline), Refusal.offline.message),
]

@Test(arguments: words)
func aPhaseOfAnExportHasItsWords(phase: Export.Phase, words: String?) {
    #expect(phase.caption == words)
}
