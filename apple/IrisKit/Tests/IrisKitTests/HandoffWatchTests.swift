import Foundation
import Synchronization
import Testing

@testable import IrisKit

/// Counts the reports of a watch, and lets a test wait for one.
private final class Reports: Sendable {
    private let count = Mutex(0)
    private let stream = AsyncStream<Void>.makeStream()

    /// How many reports arrived.
    var total: Int { count.withLock { $0 } }

    /// Takes a report.
    func report() {
        count.withLock { $0 += 1 }
        stream.continuation.yield()
    }

    /// Whether a report arrives within `time`.
    func arrives(within time: Duration) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await _ in self.stream.stream {
                    return true
                }
                return false
            }
            group.addTask {
                try? await Task.sleep(for: time)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }
}

/// A directory for a test of the watch, under the temporary directory.
private func scratch() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("iris-watch-\(UUID())")
}

/// Moves a file into `directory` under the name of a handoff, as the build tool does.
private func place(in directory: URL) throws {
    let part = directory.appendingPathComponent("handoff.json.part")
    try Data("{}".utf8).write(to: part)
    try FileManager.default.moveItem(
        at: part, to: directory.appendingPathComponent("handoff.json"))
}

@Test func aWatchMakesItsDirectory() throws {
    let directory = scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let watch = HandoffWatch(directory: directory) {}
    var isDirectory: ObjCBool = false
    let exists = FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory)
    #expect(watch != nil && exists && isDirectory.boolValue)
}

@Test func aFileThatArrivesIsReported() async throws {
    let directory = scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let reports = Reports()
    let watch = try #require(HandoffWatch(directory: directory) { reports.report() })
    try place(in: directory)
    #expect(await reports.arrives(within: .seconds(5)))
    withExtendedLifetime(watch) {}
}

@Test func aDirectoryWhereNothingArrivesIsNotReported() async throws {
    let directory = scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let reports = Reports()
    let watch = try #require(HandoffWatch(directory: directory) { reports.report() })
    #expect(await !reports.arrives(within: .milliseconds(300)))
    withExtendedLifetime(watch) {}
}

@Test func aWatchThatIsDroppedReportsNothing() async throws {
    let directory = scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let reports = Reports()
    var watch = HandoffWatch(directory: directory) { reports.report() }
    try #require(watch != nil)
    watch = nil
    try place(in: directory)
    #expect(await !reports.arrives(within: .milliseconds(300)))
}

@Test func aDirectoryThatCannotBeMadeGivesNoWatch() throws {
    let directory = scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    try Data().write(to: directory)
    #expect(HandoffWatch(directory: directory.appendingPathComponent("inside")) {} == nil)
}
