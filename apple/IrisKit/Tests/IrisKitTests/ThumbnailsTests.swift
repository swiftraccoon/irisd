import CoreGraphics
import Foundation
import IrisFFI
import Synchronization
import Testing

@testable import IrisKit

/// A picture of one pixel.
private func pixel() -> CGImage? {
    let context = CGContext(
        data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    return context?.makeImage()
}

/// A maker of images that a test scripts: it makes a picture from any keyframe but those a
/// test names, and records each keyframe it was handed.
final class FakeMaker: ImageMaking, Sendable {
    private let state = Mutex<(handed: [Data], unreadable: Set<Data>)>(([], []))

    /// Each keyframe that was handed over, sorted.
    var handed: [Data] { state.withLock { $0.handed }.sorted { $0.first ?? 0 < $1.first ?? 0 } }

    /// No image is made from `keyframe`.
    func refuse(_ keyframe: Data) {
        state.withLock { _ = $0.unreadable.insert(keyframe) }
    }

    func image(from keyframe: Data) async -> CGImage? {
        let readable = state.withLock { state in
            state.handed.append(keyframe)
            return !state.unreadable.contains(keyframe)
        }
        return readable ? pixel() : nil
    }
}

/// A daemon that answers keyframe requests, which a test scripts by the second asked for.
final class KeyframeDaemon: Fetching, Sendable {
    /// What a keyframe request is answered with.
    enum Reply: Sendable {
        /// The keyframe: one byte, the second asked for.
        case keyframe
        /// Nothing is recorded there.
        case nothing
        /// The request fails.
        case failure
        /// An answer of 200 that is a page of text.
        case page
    }

    struct Sent: Equatable, Sendable {
        let path: String
        let second: Int64
        let token: String
    }

    private struct State {
        var sent: [Sent] = []
        var replies: [Int64: Reply] = [:]
        var flying = 0
        var most = 0
        var held = false
        var cancelled = 0
    }

    private let state = Mutex(State())

    /// Each request, in order.
    var sent: [Sent] { state.withLock { $0.sent } }
    /// The most requests that were unanswered at once.
    var most: Int { state.withLock { $0.most } }
    /// How many requests were cancelled while they waited.
    var cancelled: Int { state.withLock { $0.cancelled } }

    /// The request for the second `second` is answered with `reply`.
    func answer(_ second: Int64, with reply: Reply) {
        state.withLock { $0.replies[second] = reply }
    }

    /// Requests wait while `held`.
    func hold(_ held: Bool) {
        state.withLock { $0.held = held }
    }

    func send(_ request: HttpRequest, bearer: Bearer) async throws -> Received {
        let url = try #require(URLComponents(string: request.url()))
        let micros = Int64(url.queryItems?.first { $0.name == "t" }?.value ?? "") ?? -1
        let second = micros / 1_000_000
        let reply = state.withLock { state in
            state.sent.append(Sent(path: url.path, second: second, token: bearer.token))
            state.flying += 1
            state.most = max(state.most, state.flying)
            return state.replies[second] ?? .keyframe
        }
        defer { state.withLock { $0.flying -= 1 } }
        repeat {
            try? await Task.sleep(for: .milliseconds(3))
        } while state.withLock({ $0.held }) && !Task.isCancelled
        if Task.isCancelled {
            state.withLock { $0.cancelled += 1 }
            throw URLError(.cancelled)
        }
        switch reply {
        case .keyframe:
            let head = AnswerHead(status: 200, contentType: "video/mp4", finalUrl: request.url())
            return Received(head: head, body: Data([UInt8(truncatingIfNeeded: second)]))
        case .nothing:
            let head = AnswerHead(
                status: 404, contentType: "application/json", finalUrl: request.url())
            return Received(head: head, body: nil)
        case .failure:
            throw URLError(.timedOut)
        case .page:
            let head = AnswerHead(status: 200, contentType: "text/html", finalUrl: request.url())
            return Received(head: head, body: Data("<html>".utf8))
        }
    }
}

/// A camera with sound.
private let front = Camera(id: "cam1", name: "Front", provisioned: false, hasAudio: true)

/// A strip of `camera` at the origin of the tests, over `daemon` and `maker`.
@MainActor func sampleThumbnails(
    of camera: Camera, over daemon: KeyframeDaemon = KeyframeDaemon(),
    maker: FakeMaker = FakeMaker()
) throws -> Thumbnails {
    Thumbnails(
        camera: camera, origin: try ApiOrigin.parse(text: "https://nvr.example:8443"),
        bearer: try #require(Bearer("sentinel-token")), fetcher: daemon, maker: maker)
}

/// A strip over a daemon and a maker that a test scripts.
@MainActor
private struct Fixture {
    let daemon = KeyframeDaemon()
    let maker = FakeMaker()
    let thumbnails: Thumbnails

    init() throws {
        thumbnails = try sampleThumbnails(of: front, over: daemon, maker: maker)
    }

    /// A span from `start` to `end` seconds.
    func span(_ start: Int64, _ end: Int64) -> Segment {
        Segment(start: start * 1_000_000, end: end * 1_000_000, sealed: true)
    }

    /// Loads the strip of the first two minutes, recorded from `start` to `end` seconds, to
    /// its end. A slot is ten seconds, with its time at its fifth second.
    func load(recorded start: Int64 = 0, to end: Int64 = 120) async throws {
        thumbnails.load(
            window: try TimeWindow(fromUs: 0, toUs: 120_000_000), segments: [span(start, end)])
        await thumbnails.settled()
    }

    /// What each slot shows, as a letter.
    var shown: String { thumbnails.shown }
}

extension Thumbnails {
    /// What each slot shows, as a letter: empty, loading, image, or nothing.
    var shown: String {
        String(
            slots.map { slot -> Character in
                switch slot {
                case .empty: "e"
                case .loading: "l"
                case .image: "i"
                case .nothing: "n"
                }
            })
    }
}

@MainActor @Test func aStripIsEmptyUntilItIsLoaded() throws {
    let fixture = try Fixture()
    #expect(fixture.shown == "eeeeeeeeeeee")
    #expect(fixture.thumbnails.times == [Int64?](repeating: nil, count: 12))
}

@MainActor @Test func aStripHasTwelveSlots() {
    #expect(Thumbnails.count == 12)
}

@MainActor @Test func aWindowRecordedWholeShowsAnImageInEverySlot() async throws {
    let fixture = try Fixture()
    try await fixture.load()
    #expect(fixture.shown == "iiiiiiiiiiii")
}

@MainActor @Test func aSlotWhoseTimeWasNotRecordedShowsNothing() async throws {
    let fixture = try Fixture()
    try await fixture.load(recorded: 60, to: 120)
    #expect(fixture.shown == "nnnnnniiiiii")
}

@MainActor @Test func aSlotThatShowsARecordingHasItsTime() async throws {
    let fixture = try Fixture()
    try await fixture.load(recorded: 100, to: 120)
    let times = [Int64?](repeating: nil, count: 10) + [105_000_000, 115_000_000]
    #expect(fixture.thumbnails.times == times)
}

@MainActor @Test func theKeyframeOfEachSlotIsAskedOfTheMainStreamAtItsTime() async throws {
    let fixture = try Fixture()
    try await fixture.load(recorded: 90, to: 120)
    #expect(Set(fixture.daemon.sent.map(\.path)) == ["/api/streams/cam1/main/keyframe"])
    #expect(fixture.daemon.sent.map(\.second).sorted() == [95, 105, 115])
}

@MainActor @Test func aKeyframeIsAskedWithTheBearer() async throws {
    let fixture = try Fixture()
    try await fixture.load(recorded: 110, to: 120)
    #expect(fixture.daemon.sent.map(\.token) == ["sentinel-token"])
}

@MainActor @Test func twoKeyframesAreFetchedAtOnce() async throws {
    let fixture = try Fixture()
    try await fixture.load()
    #expect(fixture.daemon.sent.count == 12 && fixture.daemon.most == 2)
}

@MainActor @Test func theBodyOfAKeyframeAnswerIsWhatAnImageIsMadeFrom() async throws {
    let fixture = try Fixture()
    try await fixture.load(recorded: 100, to: 120)
    #expect(fixture.maker.handed == [Data([105]), Data([115])])
}

@MainActor @Test func aSlotWhoseKeyframeIsNotThereShowsNothing() async throws {
    let fixture = try Fixture()
    fixture.daemon.answer(105, with: .nothing)
    try await fixture.load(recorded: 100, to: 120)
    #expect(fixture.shown.suffix(2) == "ni")
}

@MainActor @Test func aSlotWhoseRequestFailsShowsNothingWhileTheOthersLoad() async throws {
    let fixture = try Fixture()
    fixture.daemon.answer(5, with: .failure)
    try await fixture.load()
    #expect(fixture.shown == "niiiiiiiiiii")
}

@MainActor @Test func aSlotWhoseKeyframeMakesNoImageShowsNothing() async throws {
    let fixture = try Fixture()
    fixture.maker.refuse(Data([115]))
    try await fixture.load(recorded: 100, to: 120)
    #expect(fixture.shown.suffix(2) == "in")
}

@MainActor @Test func aSlotWhoseAnswerIsNoKeyframeShowsNothing() async throws {
    let fixture = try Fixture()
    fixture.daemon.answer(105, with: .page)
    try await fixture.load(recorded: 100, to: 120)
    #expect(fixture.shown.suffix(2) == "ni")
    #expect(fixture.maker.handed == [Data([115])])
}

@MainActor @Test func clearingCancelsTheRequestsThatWereSent() async throws {
    let fixture = try Fixture()
    fixture.daemon.hold(true)
    fixture.thumbnails.load(
        window: try TimeWindow(fromUs: 0, toUs: 120_000_000), segments: [fixture.span(0, 120)])
    for _ in 0..<200 where fixture.daemon.sent.count < 2 {
        try? await Task.sleep(for: .milliseconds(2))
    }
    fixture.thumbnails.clear()
    await fixture.thumbnails.settled()
    #expect(fixture.daemon.cancelled == 2)
}

@MainActor @Test func aSlotIsLoadingWhileItsKeyframeIsFetched() async throws {
    let fixture = try Fixture()
    fixture.daemon.hold(true)
    fixture.thumbnails.load(
        window: try TimeWindow(fromUs: 0, toUs: 120_000_000), segments: [fixture.span(100, 120)])
    #expect(fixture.shown == "nnnnnnnnnnll")
    fixture.daemon.hold(false)
    await fixture.thumbnails.settled()
}

@MainActor @Test func clearingEmptiesTheStrip() async throws {
    let fixture = try Fixture()
    try await fixture.load()
    fixture.thumbnails.clear()
    #expect(fixture.shown == "eeeeeeeeeeee")
    #expect(fixture.thumbnails.times == [Int64?](repeating: nil, count: 12))
}

@MainActor @Test func aKeyframeThatArrivesAfterTheStripWasClearedSetsNothing() async throws {
    let fixture = try Fixture()
    fixture.daemon.hold(true)
    fixture.thumbnails.load(
        window: try TimeWindow(fromUs: 0, toUs: 120_000_000), segments: [fixture.span(0, 120)])
    fixture.thumbnails.clear()
    fixture.daemon.hold(false)
    await fixture.thumbnails.settled()
    #expect(fixture.shown == "eeeeeeeeeeee")
}

@MainActor @Test func clearingStopsTheRequestsThatWereNotSent() async throws {
    let fixture = try Fixture()
    fixture.daemon.hold(true)
    fixture.thumbnails.load(
        window: try TimeWindow(fromUs: 0, toUs: 120_000_000), segments: [fixture.span(0, 120)])
    for _ in 0..<200 where fixture.daemon.sent.count < 2 {
        try? await Task.sleep(for: .milliseconds(2))
    }
    fixture.thumbnails.clear()
    fixture.daemon.hold(false)
    await fixture.thumbnails.settled()
    #expect(fixture.daemon.sent.count == 2)
}

@MainActor @Test func aStripThatIsLoadedAgainShowsTheWindowOfTheLastLoad() async throws {
    let fixture = try Fixture()
    fixture.daemon.hold(true)
    fixture.thumbnails.load(
        window: try TimeWindow(fromUs: 0, toUs: 120_000_000), segments: [fixture.span(0, 120)])
    fixture.thumbnails.load(
        window: try TimeWindow(fromUs: 0, toUs: 120_000_000), segments: [fixture.span(100, 120)])
    fixture.daemon.hold(false)
    await fixture.thumbnails.settled()
    #expect(fixture.shown == "nnnnnnnnnnii")
}
