import Foundation
import IrisFFI
import LiveBytes
import Synchronization
import Testing

@testable import IrisKit

/// An audio session that counts how often it was taken and given back.
final class CountingSession: AudioSession {
    private let counts = Mutex((takes: 0, gives: 0))
    private let quiet = Mutex((holds: 0, releases: 0))

    /// How often the session was held quietly.
    var holds: Int { quiet.withLock { $0.holds } }
    /// How often a quiet hold was let go.
    var releases: Int { quiet.withLock { $0.releases } }

    func hold() {
        quiet.withLock { $0.holds += 1 }
    }

    func release() {
        quiet.withLock { $0.releases += 1 }
    }

    /// How often the session was taken.
    var takes: Int { counts.withLock { $0.takes } }
    /// How often the session was given back.
    var gives: Int { counts.withLock { $0.gives } }

    func take() {
        counts.withLock { $0.takes += 1 }
    }

    func give() {
        counts.withLock { $0.gives += 1 }
    }
}

/// A switch over an audio feed, with what its tests read.
@MainActor
private struct Fixture {
    let session = CountingSession()
    /// What the sessions of the feed did, and each pause between two of them.
    let record = Record()
    let sound: SoundSwitch

    /// Makes a switch whose feed gives `sessions`, one list for each session. A session
    /// waits after its list, and the feed waits for ever between two sessions.
    init(_ sessions: [[LiveReceived]] = []) throws {
        let feed = try LiveFeed(
            origin: ApiOrigin.parse(text: "https://nvr.example:8443"), camera: "cam1",
            kind: .audio, bearer: #require(Bearer("sentinel-token")),
            sockets: ScriptedSockets(sessions, record: record, held: true),
            pause: { [record] duration in
                _ = record.pause(duration)
                try? await Task.sleep(for: .seconds(3600))
            })
        let view = LiveView(feed: feed, taker: LiveSound(sink: SilentSink(), pairing: Pairing()))
        sound = SoundSwitch(view: view, session: session)
    }

    /// Whether the feed of the sound runs.
    var plays: Bool { sound.view.phase != .idle }

    /// Waits until `condition` holds, for two seconds at most.
    func until(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<200 where !condition() {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// A sink of sound that takes every sample and plays none.
private struct SilentSink: SoundSink {
    func configure(_ config: LiveConfig) async throws(SampleBufferError) {}

    func take(_ sample: LiveSample, in message: Data, at runningNs: Int64) async -> SoundResult {
        .taken
    }

    func flush() async {}
}

@MainActor @Test func aSoundIsOffAtFirst() throws {
    let fixture = try Fixture()
    #expect(!fixture.sound.isOn && !fixture.plays && fixture.session.takes == 0)
}

@MainActor @Test func aSoundThatIsToggledIsOn() throws {
    let fixture = try Fixture()
    fixture.sound.toggle()
    #expect(fixture.sound.isOn)
}

@MainActor @Test func aSoundThatIsOnRunsItsFeed() throws {
    let fixture = try Fixture()
    fixture.sound.toggle()
    #expect(fixture.plays)
}

@MainActor @Test func aSoundThatIsOnTakesTheAudioOfTheDevice() throws {
    let fixture = try Fixture()
    fixture.sound.toggle()
    #expect(fixture.session.takes == 1 && fixture.session.gives == 0)
}

@MainActor @Test func aSoundToggledTwiceIsOff() throws {
    let fixture = try Fixture()
    fixture.sound.toggle()
    fixture.sound.toggle()
    #expect(!fixture.sound.isOn && !fixture.plays)
}

@MainActor @Test func aSoundThatIsTurnedOffGivesTheAudioBack() throws {
    let fixture = try Fixture()
    fixture.sound.toggle()
    fixture.sound.toggle()
    #expect(fixture.session.takes == 1 && fixture.session.gives == 1)
}

@MainActor @Test func turningOffASoundThatIsOnStopsIt() throws {
    let fixture = try Fixture()
    fixture.sound.toggle()
    fixture.sound.turnOff()
    #expect(!fixture.sound.isOn && !fixture.plays && fixture.session.gives == 1)
}

@MainActor @Test func turningOffASoundThatIsOffGivesNothingBack() throws {
    let fixture = try Fixture()
    fixture.sound.turnOff()
    #expect(!fixture.sound.isOn && fixture.session.gives == 0)
}

@MainActor @Test func aSuspendedSoundStopsItsFeed() throws {
    let fixture = try Fixture()
    fixture.sound.toggle()
    fixture.sound.suspend()
    #expect(!fixture.plays)
}

@MainActor @Test func aSuspendedSoundStaysOn() throws {
    let fixture = try Fixture()
    fixture.sound.toggle()
    fixture.sound.suspend()
    #expect(fixture.sound.isOn)
}

@MainActor @Test func aSuspendedSoundGivesTheAudioBack() throws {
    let fixture = try Fixture()
    fixture.sound.toggle()
    fixture.sound.suspend()
    #expect(fixture.session.gives == 1)
}

@MainActor @Test func aResumedSoundThatIsOnPlaysAgain() throws {
    let fixture = try Fixture()
    fixture.sound.toggle()
    fixture.sound.suspend()
    fixture.sound.resume()
    #expect(fixture.plays && fixture.session.takes == 2)
}

@MainActor @Test func aSoundThatIsOffIsNotStartedByAResume() throws {
    let fixture = try Fixture()
    fixture.sound.suspend()
    fixture.sound.resume()
    #expect(!fixture.plays && fixture.session.takes == 0 && fixture.session.gives == 0)
}

@MainActor @Test func aSoundTurnedOnWhileSuspendedWaitsForTheResume() throws {
    let fixture = try Fixture()
    fixture.sound.suspend()
    fixture.sound.toggle()
    #expect(fixture.sound.isOn && !fixture.plays && fixture.session.takes == 0)
}

@MainActor @Test func aSoundTurnedOnWhileSuspendedPlaysOnceResumed() throws {
    let fixture = try Fixture()
    fixture.sound.suspend()
    fixture.sound.toggle()
    fixture.sound.resume()
    #expect(fixture.plays && fixture.session.takes == 1)
}

@MainActor @Test func aSoundThatPlaysIsNotTakenAgainByAResume() throws {
    let fixture = try Fixture()
    fixture.sound.toggle()
    fixture.sound.resume()
    fixture.sound.resume()
    #expect(fixture.session.takes == 1)
}

@MainActor @Test func aSoundSuspendedTwiceGivesTheAudioBackOnce() throws {
    let fixture = try Fixture()
    fixture.sound.toggle()
    fixture.sound.suspend()
    fixture.sound.suspend()
    #expect(fixture.session.gives == 1)
}

@MainActor @Test func aSoundWhoseFeedRunsHasAFeed() throws {
    let fixture = try Fixture()
    fixture.sound.toggle()
    #expect(!fixture.sound.hasNoFeed)
}

/// A switch that was turned on over an audio feed that the daemon answers with 404, once it
/// has no feed, with the session it plays over and what its sockets did.
@MainActor private func refused() async throws -> (SoundSwitch, CountingSession, Record) {
    let session = CountingSession()
    let record = Record()
    let feed = try LiveFeed(
        origin: ApiOrigin.parse(text: "https://nvr.example:8443"), camera: "cam1", kind: .audio,
        bearer: #require(Bearer("sentinel-token")),
        sockets: ScriptedSockets(
            [[.ended(.refused(status: 404), nil)]], record: record, held: false),
        pause: { _ in })
    let view = LiveView(feed: feed, taker: LiveSound(sink: SilentSink(), pairing: Pairing()))
    let sound = SoundSwitch(view: view, session: session)
    sound.toggle()
    for _ in 0..<200 where !sound.hasNoFeed {
        try? await Task.sleep(for: .milliseconds(10))
    }
    return (sound, session, record)
}

@MainActor @Test func aSoundTheDaemonDoesNotHaveHasNoFeed() async throws {
    let (sound, _, _) = try await refused()
    #expect(sound.hasNoFeed)
}

@MainActor @Test func aSoundWhoseStreamHasNoFeedTurnsItselfOff() async throws {
    let (sound, _, _) = try await refused()
    #expect(sound.hasNoFeed && !sound.isOn)
}

@MainActor @Test func aSoundWhoseStreamHasNoFeedGivesTheAudioBack() async throws {
    let (sound, session, _) = try await refused()
    #expect(sound.hasNoFeed && session.takes == 1 && session.gives == 1)
}

@MainActor @Test func aSoundWhoseStreamHasNoFeedStaysOffWhenItIsToggled() async throws {
    let (sound, session, record) = try await refused()
    sound.toggle()
    // Long enough for a session to open, were the feed started again.
    try? await Task.sleep(for: .milliseconds(100))
    #expect(sound.hasNoFeed && !sound.isOn)
    #expect(session.takes == 1 && record.opened.count == 1)
}

@MainActor @Test func aSoundWhoseStreamHasNoFeedIsNotPlayedByAResume() async throws {
    let (sound, session, _) = try await refused()
    sound.suspend()
    sound.resume()
    #expect(!sound.isOn && session.takes == 1 && session.gives == 1)
}

// How the sound stands.

@MainActor @Test func aSoundThatWasNotTurnedOnStandsOff() throws {
    #expect(try Fixture().sound.standing == .off)
}

@MainActor @Test func aSoundTurnedOnIsWaitingBeforeItsFeedIsLive() throws {
    let fixture = try Fixture()
    fixture.sound.toggle()
    #expect(fixture.sound.view.phase == .connecting && fixture.sound.standing == .waiting)
}

@MainActor @Test func aSoundWhoseFeedIsLiveIsPlaying() async throws {
    let fixture = try Fixture([[.message(LiveBytes.aacInit), .message(LiveBytes.syncFragment)]])
    fixture.sound.toggle()
    await fixture.until { fixture.sound.view.phase == .live }
    #expect(fixture.sound.standing == .playing)
    fixture.sound.toggle()
}

/// Each end of a session after which a feed of sound tries again, with the text of a failure.
private let endsThatRetry: [(SessionEnd, String?)] = [
    (.oversized, nil), (.refused(status: 503), nil), (.failed, "a text message"),
]

@MainActor @Test(arguments: endsThatRetry)
func aSoundWhoseFeedFailedIsFailingWhileTheFeedTriesAgain(
    end: SessionEnd, detail: String?
) async throws {
    let fixture = try Fixture([[.ended(end, detail)]])
    fixture.sound.toggle()
    await fixture.until { fixture.record.pauses.count == 1 }
    #expect(fixture.record.pauses.count == 1)
    #expect(fixture.sound.isOn && fixture.sound.standing == .failing)
    fixture.sound.toggle()
}

@MainActor @Test func aRefusalThatTheFeedRetriesLeavesTheSoundOn() async throws {
    let fixture = try Fixture([[.ended(.refused(status: 503), nil)]])
    fixture.sound.toggle()
    await fixture.until { fixture.record.pauses.count == 1 }
    #expect(fixture.sound.view.phase == .refused(status: 503) && !fixture.sound.hasNoFeed)
    #expect(fixture.sound.isOn && fixture.session.takes == 1 && fixture.session.gives == 0)
    fixture.sound.toggle()
}

@MainActor @Test func aSuspendedSoundThatIsOnIsWaiting() async throws {
    let fixture = try Fixture([[.message(LiveBytes.aacInit), .message(LiveBytes.syncFragment)]])
    fixture.sound.toggle()
    await fixture.until { fixture.sound.view.phase == .live }
    fixture.sound.suspend()
    #expect(fixture.sound.isOn && fixture.sound.standing == .waiting)
}

@MainActor @Test func aSoundWhoseStreamHasNoFeedStandsWithoutAFeed() async throws {
    let (sound, _, _) = try await refused()
    #expect(sound.standing == .noFeed)
}
