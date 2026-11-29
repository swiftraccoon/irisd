import IrisFFI
import Testing

@testable import IrisKit

/// Microseconds in an hour.
private let hour: Int64 = 3_600_000_000

/// The present of these tests: 100 hours after the epoch.
private let now = 100 * hour

/// The two instants of the window of `choice`, in hours after the epoch.
private func hours(of choice: WindowChoice) throws -> [Double] {
    let window = try choice.window()
    return [Double(window.fromUs()) / Double(hour), Double(window.toUs()) / Double(hour)]
}

@Test(arguments: zip(WindowChoice.Length.allCases, [hour / 4, hour, 6 * hour, 24 * hour]))
func aLengthHasItsMicroseconds(length: WindowChoice.Length, microseconds: Int64) {
    #expect(length.microseconds == microseconds)
}

@Test(
    arguments: zip(
        WindowChoice.Length.allCases, ["15 minutes", "1 hour", "6 hours", "24 hours"]))
func aLengthHasItsLabel(length: WindowChoice.Length, label: String) {
    #expect(length.label == label)
}

@Test func aChoiceOpensOnTheLastHour() throws {
    #expect(try hours(of: WindowChoice(endingAt: now)) == [99, 100])
}

@Test func anEarlierWindowLiesOneLengthBack() throws {
    var choice = WindowChoice(endingAt: now)
    choice.earlier()
    #expect(try hours(of: choice) == [98, 99])
}

@Test func aLaterWindowLiesOneLengthOn() throws {
    var choice = WindowChoice(endingAt: now)
    choice.earlier()
    choice.earlier()
    choice.later(nowUs: now)
    #expect(try hours(of: choice) == [98, 99])
}

@Test func aLaterWindowNeverEndsPastThePresent() throws {
    var choice = WindowChoice(endingAt: now)
    choice.earlier()
    choice.later(nowUs: now - hour / 2)
    #expect(try hours(of: choice) == [98.5, 99.5])
}

@Test func aWindowThatEndsAtThePresentHasNoneLater() {
    #expect(!WindowChoice(endingAt: now).canGoLater(nowUs: now))
}

@Test func aWindowThatEndsBeforeThePresentHasOneLater() {
    var choice = WindowChoice(endingAt: now)
    choice.earlier()
    #expect(choice.canGoLater(nowUs: now))
}

@Test func aLaterStepAtThePresentFollowsThePresent() throws {
    var choice = WindowChoice(endingAt: now)
    choice.later(nowUs: now + hour)
    #expect(try hours(of: choice) == [100, 101])
}

@Test func aPickedLengthKeepsTheEndOfTheWindow() throws {
    var choice = WindowChoice(endingAt: now)
    choice.pick(.sixHours)
    #expect(try hours(of: choice) == [94, 100])
}

@Test func aStepAfterAPickIsOneOfTheNewLength() throws {
    var choice = WindowChoice(endingAt: now)
    choice.pick(.day)
    choice.earlier()
    #expect(try hours(of: choice) == [52, 76])
}

@Test func aChoiceKnowsTheLengthThatWasPicked() {
    var choice = WindowChoice(endingAt: now)
    choice.pick(.quarterHour)
    #expect(choice.length == .quarterHour)
}

@Test func aStepPastTheStartOfTimeStays() {
    var choice = WindowChoice(endingAt: .min + 1)
    choice.earlier()
    #expect(choice.endUs == .min + 1)
}

@Test func aWindowAtTheStartOfTimeIsCutThere() throws {
    let window = try WindowChoice(endingAt: .min + 1).window()
    #expect(window.fromUs() == .min && window.toUs() == .min + 1)
}

@Test func aWindowThatEndsAtTheStartOfTimeIsRefused() {
    #expect(throws: ClientError.Answer(message: "invalid time range")) {
        try WindowChoice(endingAt: .min).window()
    }
}

@Test func aLaterStepPastTheEndOfTimeStopsAtThePresent() {
    var choice = WindowChoice(endingAt: .max - 1)
    choice.later(nowUs: .max)
    #expect(choice.endUs == .max)
}

@Test func aLaterStepNeverMovesTheWindowBack() {
    var choice = WindowChoice(endingAt: now)
    choice.later(nowUs: now - hour)
    #expect(choice.endUs == now)
}
