import Testing

@testable import IrisKit

// The token of every test is this sentinel, never a real one.
private let sentinel = "sentinel-token"

@Test func aPastedBearerIsTrimmed() {
    #expect(Bearer("  \(sentinel)\n")?.token == sentinel)
}

@Test func anEmptyTextIsNoBearer() {
    #expect(Bearer("") == nil)
}

@Test func aTextOfWhitespaceIsNoBearer() {
    #expect(Bearer(" \n") == nil)
}

@Test func aControlCharacterIsRefused() {
    #expect(Bearer("a\u{7}b") == nil)
}

@Test func aSpaceInsideIsRefused() {
    #expect(Bearer("a b") == nil)
}

@Test func aCharacterThatIsNotAsciiIsRefused() {
    #expect(Bearer("caf\u{E9}") == nil)
}

@Test func theFirstVisibleCharacterIsAdmitted() {
    #expect(Bearer("!")?.token == "!")
}

@Test func theLastVisibleCharacterIsAdmitted() {
    #expect(Bearer("~")?.token == "~")
}

@Test func aCharacterPastTheLastIsRefused() {
    #expect(Bearer("\u{7F}") == nil)
}

@Test func aDescriptionHidesTheToken() throws {
    let bearer = try #require(Bearer(sentinel))
    #expect(String(describing: bearer) == "Bearer(<redacted>)")
}

@Test func anInterpolationHidesTheToken() throws {
    let bearer = try #require(Bearer(sentinel))
    #expect("\(bearer)" == "Bearer(<redacted>)")
}

@Test func aDebugDescriptionHidesTheToken() throws {
    let bearer = try #require(Bearer(sentinel))
    #expect(String(reflecting: bearer) == "Bearer(<redacted>)")
}

@Test func aDumpHidesTheToken() throws {
    let bearer = try #require(Bearer(sentinel))
    var dumped = ""
    dump(bearer, to: &dumped)
    #expect(!dumped.contains(sentinel))
}
