import Foundation
import IrisFFI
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

/// A switch over an audio feed whose session waits, with what its tests read.
@MainActor
private struct Fixture {
    let session = CountingSession()
    let sound: SoundSwitch

    init() throws {
        let feed = try LiveFeed(
            origin: ApiOrigin.parse(text: "https://nvr.example:8443"), camera: "cam1",
            kind: .audio, bearer: #require(Bearer("sentinel-token")),
            sockets: ScriptedSockets([], record: Record(), held: true), pause: { _ in })
        let view = LiveView(feed: feed, taker: LiveSound(sink: SilentSink(), pairing: Pairing()))
        sound = SoundSwitch(view: view, session: session)
    }

    /// Whether the feed of the sound runs.
    var plays: Bool { sound.view.phase != .idle }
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

@MainActor @Test func aSoundTheDaemonDoesNotHaveHasNoFeed() async throws {
    let session = CountingSession()
    let feed = try LiveFeed(
        origin: ApiOrigin.parse(text: "https://nvr.example:8443"), camera: "cam1", kind: .audio,
        bearer: #require(Bearer("sentinel-token")),
        sockets: ScriptedSockets(
            [[.ended(.refused(status: 404), nil)]], record: Record(), held: false),
        pause: { _ in })
    let view = LiveView(feed: feed, taker: LiveSound(sink: SilentSink(), pairing: Pairing()))
    let sound = SoundSwitch(view: view, session: session)
    sound.toggle()
    for _ in 0..<200 where !sound.hasNoFeed {
        try? await Task.sleep(for: .milliseconds(10))
    }
    #expect(sound.hasNoFeed)
}
