import Synchronization
import Testing

@testable import IrisKit

/// The first answer of a decision that takes `events` in order.
private func decided(_ events: [ProbeEvent]) -> ProbeResult? {
    var decision = ProbeDecision()
    for event in events {
        if let result = decision.take(event) {
            return result
        }
    }
    return nil
}

@Test func aReadyConnectionIsReached() {
    #expect(decided([.ready]) == .reached)
}

@Test func aPendingAlertThatIsAllowedIsReached() {
    #expect(decided([.waitingOnLocalNetwork, .ready]) == .reached)
}

@Test func aDenialThroughTheDeadlineIsDenied() {
    let events: [ProbeEvent] = [.waitingOnLocalNetwork, .waitingOnLocalNetwork, .deadline]
    #expect(decided(events) == .localNetworkDenied)
}

@Test func anotherWaitAfterADenialIsUnreachableAtTheDeadline() {
    #expect(decided([.waitingOnLocalNetwork, .waitingOnOther, .deadline]) == .unreachable)
}

@Test func aDenialAfterAnotherWaitIsDeniedAtTheDeadline() {
    #expect(decided([.waitingOnOther, .waitingOnLocalNetwork, .deadline]) == .localNetworkDenied)
}

@Test func aDeadlineWithNoWaitIsUnreachable() {
    #expect(decided([.deadline]) == .unreachable)
}

@Test func aFailedConnectionIsUnreachableAtOnce() {
    #expect(decided([.waitingOnLocalNetwork, .failed]) == .unreachable)
}

@Test func aWaitOnTheLocalNetworkKeepsTheDecisionOpen() {
    #expect(decided([.waitingOnLocalNetwork]) == nil)
}

@Test func aWaitOnAnotherPathKeepsTheDecisionOpen() {
    #expect(decided([.waitingOnOther]) == nil)
}

/// A probe of the port of a fixture that listens, with what it answered and how long it took.
private func probedWhileListening() async throws -> (result: ProbeResult, took: Duration) {
    let fixture = try await FixtureServer(.answer(status: 200))
    defer { fixture.stop() }
    let clock = ContinuousClock()
    let started = clock.now
    let result = await LocalNetworkProbe().probe(
        host: "127.0.0.1", port: fixture.port, within: .seconds(10))
    return (result, clock.now - started)
}

/// A probe, with a time of one second, of a port that refuses every connection.
private func probedWhileClosed() async -> (result: ProbeResult, took: Duration) {
    let clock = ContinuousClock()
    let started = clock.now
    let result = await LocalNetworkProbe().probe(
        host: "127.0.0.1", port: closedPort, within: .seconds(1))
    return (result, clock.now - started)
}

@Test func aListeningAddressIsReached() async throws {
    #expect(try await probedWhileListening().result == .reached)
}

@Test func aReachedProbeAnswersBeforeItsTimeIsUp() async throws {
    #expect(try await probedWhileListening().took < .seconds(5))
}

@Test func aClosedPortIsUnreachable() async throws {
    #expect(await probedWhileClosed().result == .unreachable)
}

@Test func aProbeOfAClosedPortWaitsForItsTime() async throws {
    #expect(await probedWhileClosed().took >= .milliseconds(900))
}

@Test func aProbeOfAClosedPortAnswersWhenItsTimeIsUp() async throws {
    #expect(await probedWhileClosed().took < .seconds(3))
}

/// The answer of a caller that waits for `deciding`.
private func answer(of deciding: Deciding) async -> ProbeResult {
    await withCheckedContinuation { deciding.begin($0) }
}

/// The value of `task` within two seconds, or nothing when the two seconds pass first.
private func withinTwoSeconds(of task: Task<ProbeResult, Never>) async -> ProbeResult? {
    let settled = Mutex(false)
    return await withTaskGroup(of: ProbeResult?.self) { group in
        group.addTask {
            await withCheckedContinuation { continuation in
                let job = Task {
                    let result = await task.value
                    let first = settled.withLock { held in
                        defer { held = true }
                        return !held
                    }
                    if first { continuation.resume(returning: result) }
                }
                let timer = Task {
                    try? await Task.sleep(for: .seconds(2))
                    let first = settled.withLock { held in
                        defer { held = true }
                        return !held
                    }
                    if first { continuation.resume(returning: nil) }
                }
                _ = (job, timer)
            }
        }
        let result = await group.next()
        group.cancelAll()
        return result ?? nil
    }
}

/// The answer of a caller that waits for `deciding`, or nothing when two seconds pass first.
private func answerWithinTwoSeconds(of deciding: Deciding) async -> ProbeResult? {
    await withinTwoSeconds(of: Task { await answer(of: deciding) })
}

@Test func aDeadlineBeforeTheCallerWaitsIsAnswered() async {
    let deciding = Deciding()
    deciding.take(.deadline)
    let result = await answerWithinTwoSeconds(of: deciding)
    #expect(result != nil, "no answer within two seconds: the caller waits for ever")
    #expect(result == .unreachable)
}

@Test func aDenialBeforeTheCallerWaitsIsDeniedAtTheDeadline() async {
    let deciding = Deciding()
    deciding.take(.waitingOnLocalNetwork)
    deciding.take(.deadline)
    let result = await answerWithinTwoSeconds(of: deciding)
    #expect(result != nil, "no answer within two seconds: the caller waits for ever")
    #expect(result == .localNetworkDenied)
}

@Test func anEventAfterTheAnswerChangesNothing() async {
    let deciding = Deciding()
    deciding.take(.failed)
    deciding.take(.ready)
    let result = await answerWithinTwoSeconds(of: deciding)
    #expect(result != nil, "no answer within two seconds: the caller waits for ever")
    #expect(result == .unreachable)
}

@Test func aCallerThatWaitsIsAnsweredByALaterEvent() async {
    let deciding = Deciding()
    let registered = Mutex(false)
    let child = Task {
        await withCheckedContinuation { waiter in
            deciding.begin(waiter)
            registered.withLock { $0 = true }
        }
    }
    while !registered.withLock({ $0 }) {
        await Task.yield()
    }
    deciding.take(.ready)
    let result = await withinTwoSeconds(of: child)
    #expect(result != nil, "no answer within two seconds: the caller waits for ever")
    #expect(result == .reached)
}

@Test func aSecondAnswerIsNotGivenToTheCaller() async {
    let deciding = Deciding()
    let registered = Mutex(false)
    let child = Task {
        await withCheckedContinuation { waiter in
            deciding.begin(waiter)
            registered.withLock { $0 = true }
        }
    }
    while !registered.withLock({ $0 }) {
        await Task.yield()
    }
    deciding.take(.ready)
    deciding.take(.deadline)
    let result = await withinTwoSeconds(of: child)
    #expect(result != nil, "no answer within two seconds: the caller waits for ever")
    #expect(result == .reached)
}
