import AVFoundation
import Foundation
import Testing

@testable import IrisKit

/// A player over an audio session that counts, with that session.
@MainActor private func player() -> (AVRecordedPlayer, CountingSession) {
    let session = CountingSession()
    return (AVRecordedPlayer(session: session), session)
}

/// The URL of the entry of a recording.
private let entry = URL(string: "iris-playlist://recording/vod.m3u8")

@MainActor @Test func thePictureOfAPlayerIsDrawnInAPlayerLayer() {
    #expect(player().0.layer is AVPlayerLayer)
}

@MainActor @Test func thePictureOfAPlayerFitsInsideItsLayer() {
    #expect((player().0.layer as? AVPlayerLayer)?.videoGravity == .resizeAspect)
}

@MainActor @Test func aPlayerThatOpenedNothingHasNoPlace() {
    #expect(player().0.positionUs == nil)
}

@MainActor @Test func aPlayerThatOpenedNothingHasNotFailed() {
    #expect(player().0.failure == nil)
}

@MainActor @Test func aPlayerThatOpenedNothingDoesNotPlay() {
    #expect(!player().0.isPlaying)
}

@MainActor @Test func aPlayerThatIsToldToPlayTakesTheAudioOfTheDevice() {
    let (player, session) = player()
    player.play()
    #expect(session.takes == 1 && session.gives == 0)
}

@MainActor @Test func aPlayerThatIsToldToPlayPlays() {
    let (player, _) = player()
    player.play()
    #expect(player.isPlaying)
}

@MainActor @Test func aPlayerToldToPlayTwiceTakesTheAudioOnce() {
    let (player, session) = player()
    player.play()
    player.play()
    #expect(session.takes == 1)
}

@MainActor @Test func aPausedPlayerGivesTheAudioBack() {
    let (player, session) = player()
    player.play()
    player.pause()
    #expect(session.gives == 1 && !player.isPlaying)
}

@MainActor @Test func aPlayerThatNeverPlayedGivesNothingBack() {
    let (player, session) = player()
    player.pause()
    player.close()
    #expect(session.gives == 0)
}

@MainActor @Test func aClosedPlayerGivesTheAudioBack() {
    let (player, session) = player()
    player.play()
    player.close()
    #expect(session.gives == 1 && !player.isPlaying)
}

@MainActor @Test func aPlayerWhoseLoaderHoldsNoPlaylistFails() async throws {
    let (player, _) = player()
    player.open(try #require(entry), loader: PlaylistLoader())
    for _ in 0..<500 where player.failure == nil {
        try? await Task.sleep(for: .milliseconds(10))
    }
    #expect(player.failure != nil)
}

@MainActor @Test func aPlayerThatFailedHasNoPlace() async throws {
    let (player, _) = player()
    player.open(try #require(entry), loader: PlaylistLoader())
    for _ in 0..<500 where player.failure == nil {
        try? await Task.sleep(for: .milliseconds(10))
    }
    #expect(player.positionUs == nil)
}

@MainActor @Test func aClosedPlayerHasNotFailed() async throws {
    let (player, _) = player()
    player.open(try #require(entry), loader: PlaylistLoader())
    for _ in 0..<500 where player.failure == nil {
        try? await Task.sleep(for: .milliseconds(10))
    }
    player.close()
    #expect(player.failure == nil)
}

@MainActor @Test func aSeekOfAPlayerThatOpenedNothingReturns() async {
    let (player, _) = player()
    await player.seek(toUs: 2_500_000, toleranceUs: 500_000)
    #expect(player.positionUs == nil)
}

@Test func aTimeOfAPlayerIsCountedInMicroseconds() {
    #expect(microseconds(ofSeconds: 0) == 0)
    #expect(microseconds(ofSeconds: 2.5) == 2_500_000)
}

@Test func aTimeOfAPlayerThatIsNoNumberOrLiesBeforeZeroHasNoMicroseconds() {
    #expect(microseconds(ofSeconds: .nan) == nil)
    #expect(microseconds(ofSeconds: .infinity) == nil)
    #expect(microseconds(ofSeconds: -0.5) == nil)
}

@Test func aTimeOfAPlayerPastTheRangeOfItsCountIsTheMostTheCountHolds() {
    #expect(microseconds(ofSeconds: 1e14) == .max)
    #expect(microseconds(ofSeconds: .greatestFiniteMagnitude) == .max)
}

@Test func aTimeOfAPlayerInsideTheRangeOfItsCountIsCounted() {
    // Ten to the power of 19 microseconds is the last power of ten that a count holds.
    #expect(microseconds(ofSeconds: 1e13) == 10_000_000_000_000_000_000)
}

/// Why a player fails that opens the entry with `loader`, read for five seconds at most.
@MainActor private func failure(with loader: PlaylistLoader) async throws -> String? {
    let (player, _) = player()
    player.open(try #require(entry), loader: loader)
    for _ in 0..<500 where player.failure == nil {
        try? await Task.sleep(for: .milliseconds(10))
    }
    return player.failure
}

@MainActor @Test func aPlayerAsksItsLoaderForThePlaylist() async throws {
    // The media of the sample recording is at a host that does not exist. A player that
    // was handed its playlist fails on the media, and one that was handed none on the
    // playlist: the two failures differ only when the loader was asked.
    let holding = PlaylistLoader()
    holding.hold(try await sampleRecording().selection)
    let onTheMedia = try await failure(with: holding)
    let onThePlaylist = try await failure(with: PlaylistLoader())
    #expect(onTheMedia != nil && onThePlaylist != nil && onTheMedia != onThePlaylist)
}
