import Foundation
import Testing

@testable import IrisKit

/// A directory of a test, removed when the test ends.
private struct Scratch {
    let directory: URL

    /// The file of a handoff in the directory.
    var file: URL { directory.appendingPathComponent("handoff.json") }

    /// Whether the file of a handoff is there.
    var holdsFile: Bool { FileManager.default.fileExists(atPath: file.path) }

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("iris-handoff-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// Writes `text` as the file of a handoff.
    func write(_ text: String) throws {
        try Data(text.utf8).write(to: file)
    }

    /// Removes the directory.
    func remove() {
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try? FileManager.default.removeItem(at: directory)
    }
}

/// A handoff of `origin` and `bearer` as the tool writes it.
private func json(origin: String = "https://nvr.example:8443", bearer: String = "sentinel-token")
    -> String
{
    #"{"origin":"\#(origin)","bearer":"\#(bearer)"}"#
}

@Test func aHandoffGivesItsOrigin() throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    try scratch.write(json())
    #expect(Handoff.take(from: scratch.directory)?.origin == "https://nvr.example:8443")
}

@Test func aHandoffGivesItsBearer() throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    try scratch.write(json())
    #expect(Handoff.take(from: scratch.directory)?.bearer == Bearer("sentinel-token"))
}

@Test func aHandoffIsRemovedOnceTaken() throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    try scratch.write(json())
    _ = Handoff.take(from: scratch.directory)
    #expect(!scratch.holdsFile)
}

@Test func aDirectoryWithNoFileGivesNoHandoff() throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    #expect(Handoff.take(from: scratch.directory) == nil)
}

@Test(arguments: [
    "not json",
    "{}",
    #"{"origin":"https://nvr.example:8443"}"#,
    #"{"bearer":"sentinel-token"}"#,
    #"{"origin":"https://nvr.example:8443","bearer":""}"#,
    #"{"origin":"https://nvr.example:8443","bearer":"two words"}"#,
    #"{"origin":7,"bearer":"sentinel-token"}"#,
    #"["https://nvr.example:8443","sentinel-token"]"#,
])
func aFileThatIsNoHandoffGivesNone(text: String) throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    try scratch.write(text)
    #expect(Handoff.take(from: scratch.directory) == nil)
}

@Test func aFileThatIsNoHandoffIsRemoved() throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    try scratch.write("not json")
    _ = Handoff.take(from: scratch.directory)
    #expect(!scratch.holdsFile)
}

@Test func aFileOfTheLimitIsTaken() throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let padding = String(repeating: "a", count: Handoff.limit - json(origin: "").utf8.count)
    try scratch.write(json(origin: padding))
    #expect(Handoff.take(from: scratch.directory)?.origin == padding)
}

@Test func aFileLongerThanTheLimitGivesNoHandoff() throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let padding = String(repeating: "a", count: Handoff.limit - json(origin: "").utf8.count + 1)
    try scratch.write(json(origin: padding))
    #expect(Handoff.take(from: scratch.directory) == nil)
}

@Test func aFileLongerThanTheLimitIsRemoved() throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    try scratch.write(json(origin: String(repeating: "a", count: Handoff.limit)))
    _ = Handoff.take(from: scratch.directory)
    #expect(!scratch.holdsFile)
}

@Test func aHandoffThatCannotBeRemovedIsStillTaken() throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    try scratch.write(json())
    try FileManager.default.setAttributes(
        [.posixPermissions: 0o500], ofItemAtPath: scratch.directory.path)
    #expect(Handoff.take(from: scratch.directory)?.bearer == Bearer("sentinel-token"))
}

@Test func aPrintedHandoffShowsNoBearer() throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    try scratch.write(json())
    let handoff = try #require(Handoff.take(from: scratch.directory))
    var dumped = ""
    dump(handoff, to: &dumped)
    let printed = "\(handoff) \(String(reflecting: handoff)) \(dumped)"
    #expect(!printed.contains("sentinel-token"))
}

/// The directory of Application Support in these tests.
private let support = URL(fileURLWithPath: "/support")

@Test func anAppWithItsOwnContainerTakesHandoffsInItsApplicationSupport() {
    #expect(Handoff.directory(in: support, named: "app.example", shared: false) == support)
}

@Test func anAppWithoutAContainerTakesHandoffsInADirectoryOfItsIdentifier() {
    let directory = Handoff.directory(in: support, named: "app.example", shared: true)
    #expect(directory == support.appendingPathComponent("app.example"))
}

@Test func anAppWithoutAContainerOrAnIdentifierTakesNoHandoff() {
    #expect(Handoff.directory(in: support, named: nil, shared: true) == nil)
}

@Test func anAppWithAContainerNeedsNoIdentifier() {
    #expect(Handoff.directory(in: support, named: nil, shared: false) == support)
}

@Test func aFileLongerThanTheLimitByABlankGivesNoHandoff() throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let blanks = String(repeating: " ", count: Handoff.limit - json().utf8.count + 1)
    try scratch.write(json() + blanks)
    #expect(Handoff.take(from: scratch.directory) == nil)
}
