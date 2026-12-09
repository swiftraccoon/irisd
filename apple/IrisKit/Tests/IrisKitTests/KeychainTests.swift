import Foundation
import IrisFFI
import Security
import Synchronization
import Testing

@testable import IrisKit

/// A value of a query or of the attributes of a call, as the fake keeps it.
private enum Recorded: Equatable, Sendable {
    case text(String)
    case flag(Bool)
    case data(Data)
    case other
}

/// One call the store made, with what it passed.
private struct Call: Sendable {
    /// `add`, `update`, `copyMatching`, or `delete`.
    let name: String
    /// The query of the call, and for `add` the attributes of the item.
    let query: [String: Recorded]
    /// The attributes that an `update` sets.
    let changes: [String: Recorded]
}

/// The item layer of the tests. It keeps items in memory by service and account, as the
/// Keychain does, and records each call. A test may set the status that a call answers.
private final class FakeItems: KeychainItems {
    private struct State {
        var items: [[String]: Data] = [:]
        var calls: [Call] = []
        var refused: [String: OSStatus] = [:]
    }

    private let state = Mutex(State())

    /// Each call, in order.
    var calls: [Call] { state.withLock { $0.calls } }

    /// Makes each call named `name` answer `status` and change nothing.
    func refuse(_ name: String, with status: OSStatus) {
        state.withLock { $0.refused[name] = status }
    }

    /// Puts `data` in the item of `service` and `account`, as another writer would.
    func plant(_ data: Data, service: String, account: String) {
        state.withLock { $0.items[[service, account]] = data }
    }

    private static func recorded(_ values: [String: Any]) -> [String: Recorded] {
        values.mapValues { value in
            if let text = value as? String {
                .text(text)
            } else if let data = value as? Data {
                .data(data)
            } else if let flag = value as? Bool {
                .flag(flag)
            } else {
                .other
            }
        }
    }

    private static func key(_ query: [String: Any]) -> [String] {
        [kSecAttrService, kSecAttrAccount].map { query[$0 as String] as? String ?? "" }
    }

    /// Records a call, and runs `change` on the items unless a test set its status.
    private func call(
        _ name: String, _ query: [String: Any], changes: [String: Any] = [:],
        _ change: (inout [[String]: Data]) -> OSStatus
    ) -> OSStatus {
        state.withLock { state in
            state.calls.append(
                Call(name: name, query: Self.recorded(query), changes: Self.recorded(changes)))
            if let status = state.refused[name] {
                return status
            }
            return change(&state.items)
        }
    }

    func add(_ attributes: [String: Any]) -> OSStatus {
        let key = Self.key(attributes)
        let data = attributes[kSecValueData as String] as? Data ?? Data()
        return call("add", attributes) { items in
            guard items[key] == nil else {
                return errSecDuplicateItem
            }
            items[key] = data
            return errSecSuccess
        }
    }

    func update(_ query: [String: Any], with attributes: [String: Any]) -> OSStatus {
        let key = Self.key(query)
        let data = attributes[kSecValueData as String] as? Data ?? Data()
        return call("update", query, changes: attributes) { items in
            guard items[key] != nil else {
                return errSecItemNotFound
            }
            items[key] = data
            return errSecSuccess
        }
    }

    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, data: Data?) {
        let key = Self.key(query)
        var found: Data?
        let status = call("copyMatching", query) { items in
            found = items[key]
            return found == nil ? errSecItemNotFound : errSecSuccess
        }
        return (status, status == errSecSuccess ? found : nil)
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        let key = Self.key(query)
        return call("delete", query) { items in
            items.removeValue(forKey: key) == nil ? errSecItemNotFound : errSecSuccess
        }
    }
}

/// A store over a fake item layer, with an origin and a bearer for its tests.
private struct Fixture {
    let items = FakeItems()
    let store: KeychainStore
    let origin: ApiOrigin
    let other: ApiOrigin
    let bearer: Bearer

    init() throws {
        store = KeychainStore(service: "test service", items: items)
        origin = try ApiOrigin.parse(text: "https://nvr.example:8443")
        other = try ApiOrigin.parse(text: "https://other.example:8443")
        bearer = try #require(Bearer("sentinel-token"))
    }

    /// A fixture after one call of each kind: a save that adds, a save that updates, a read,
    /// and a forget.
    static func afterEveryCall() throws -> Fixture {
        let fixture = try Fixture()
        try fixture.store.save(fixture.bearer, for: fixture.origin)
        try fixture.store.save(fixture.bearer, for: fixture.origin)
        _ = try fixture.store.bearer(for: fixture.origin)
        try fixture.store.forget(for: fixture.origin)
        return fixture
    }

    /// The value that each recorded call passes for `key`, in order.
    func passed(_ key: CFString) -> [Recorded?] {
        items.calls.map { $0.query[key as String] }
    }

    /// The attributes of the one call that added an item.
    func added() throws -> [String: Recorded] {
        try #require(items.calls.first { $0.name == "add" }).query
    }
}

@Test func aSavedBearerReadsBack() throws {
    let fixture = try Fixture()
    try fixture.store.save(fixture.bearer, for: fixture.origin)
    #expect(try fixture.store.bearer(for: fixture.origin) == fixture.bearer)
}

@Test func anOriginWithNothingSavedHasNoBearer() throws {
    let fixture = try Fixture()
    #expect(try fixture.store.bearer(for: fixture.origin) == nil)
}

@Test func savingAgainUpdatesTheItem() throws {
    let fixture = try Fixture()
    try fixture.store.save(fixture.bearer, for: fixture.origin)
    try fixture.store.save(fixture.bearer, for: fixture.origin)
    #expect(fixture.items.calls.map(\.name) == ["update", "add", "update"])
}

@Test func savingAgainReplacesTheToken() throws {
    let fixture = try Fixture()
    let later = try #require(Bearer("later-sentinel"))
    try fixture.store.save(fixture.bearer, for: fixture.origin)
    try fixture.store.save(later, for: fixture.origin)
    #expect(try fixture.store.bearer(for: fixture.origin) == later)
}

@Test func aBearerBelongsToItsOrigin() throws {
    let fixture = try Fixture()
    try fixture.store.save(fixture.bearer, for: fixture.origin)
    #expect(try fixture.store.bearer(for: fixture.other) == nil)
}

@Test func twoSpellingsOfAnOriginShareABearer() throws {
    let fixture = try Fixture()
    let typed = try ApiOrigin.parse(text: "HTTPS://NVR.example:443")
    let plain = try ApiOrigin.parse(text: "https://nvr.example")
    try fixture.store.save(fixture.bearer, for: typed)
    #expect(try fixture.store.bearer(for: plain) == fixture.bearer)
}

@Test func forgettingRemovesTheBearer() throws {
    let fixture = try Fixture()
    try fixture.store.save(fixture.bearer, for: fixture.origin)
    try fixture.store.forget(for: fixture.origin)
    #expect(try fixture.store.bearer(for: fixture.origin) == nil)
}

@Test func forgettingNothingSucceeds() throws {
    let fixture = try Fixture()
    try fixture.store.forget(for: fixture.origin)
    #expect(fixture.items.calls.map(\.name) == ["delete"])
}

@Test func everyCallNamesAGenericPassword() throws {
    let passed = try Fixture.afterEveryCall().passed(kSecClass)
    #expect(passed == Array(repeating: .text(kSecClassGenericPassword as String), count: 5))
}

@Test func everyCallNamesTheService() throws {
    let passed = try Fixture.afterEveryCall().passed(kSecAttrService)
    #expect(passed == Array(repeating: .text("test service"), count: 5))
}

@Test func everyCallNamesTheUrlOfTheOriginAsItsAccount() throws {
    let passed = try Fixture.afterEveryCall().passed(kSecAttrAccount)
    #expect(passed == Array(repeating: .text("https://nvr.example:8443/"), count: 5))
}

@Test func everyCallNamesTheDataProtectionKeychain() throws {
    let passed = try Fixture.afterEveryCall().passed(kSecUseDataProtectionKeychain)
    #expect(passed == Array(repeating: .flag(true), count: 5))
}

@Test func anAddedItemHoldsTheTokenAsItsData() throws {
    let added = try Fixture.afterEveryCall().added()
    #expect(added[kSecValueData as String] == .data(Data("sentinel-token".utf8)))
}

@Test func anAddedItemIsReadableOnlyWhenUnlockedOnThisDevice() throws {
    let added = try Fixture.afterEveryCall().added()
    let expected = Recorded.text(kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
    #expect(added[kSecAttrAccessible as String] == expected)
}

@Test func anAddedItemIsNeverSynchronized() throws {
    let added = try Fixture.afterEveryCall().added()
    #expect(added[kSecAttrSynchronizable as String] == nil)
}

@Test func anUpdateSetsTheTokenAsTheData() throws {
    let calls = try Fixture.afterEveryCall().items.calls
    let update = try #require(calls.last { $0.name == "update" })
    #expect(update.changes == [kSecValueData as String: .data(Data("sentinel-token".utf8))])
}

@Test func aReadAsksForTheData() throws {
    let calls = try Fixture.afterEveryCall().items.calls
    let read = try #require(calls.first { $0.name == "copyMatching" })
    #expect(read.query[kSecReturnData as String] == .flag(true))
}

@Test func aReadAsksForOneItem() throws {
    let calls = try Fixture.afterEveryCall().items.calls
    let read = try #require(calls.first { $0.name == "copyMatching" })
    #expect(read.query[kSecMatchLimit as String] == .text(kSecMatchLimitOne as String))
}

@Test func aRefusedUpdateIsTheErrorOfTheSave() throws {
    let fixture = try Fixture()
    fixture.items.refuse("update", with: errSecMissingEntitlement)
    #expect(throws: KeychainError(status: errSecMissingEntitlement)) {
        try fixture.store.save(fixture.bearer, for: fixture.origin)
    }
}

@Test func aRefusedAddIsTheErrorOfTheSave() throws {
    let fixture = try Fixture()
    // The update finds no item, and the add that follows is refused.
    fixture.items.refuse("add", with: errSecInteractionNotAllowed)
    #expect(throws: KeychainError(status: errSecInteractionNotAllowed)) {
        try fixture.store.save(fixture.bearer, for: fixture.origin)
    }
}

@Test func aRefusedReadIsItsError() throws {
    let fixture = try Fixture()
    fixture.items.refuse("copyMatching", with: errSecInteractionNotAllowed)
    #expect(throws: KeychainError(status: errSecInteractionNotAllowed)) {
        try fixture.store.bearer(for: fixture.origin)
    }
}

@Test func aRefusedDeleteIsItsError() throws {
    let fixture = try Fixture()
    fixture.items.refuse("delete", with: errSecMissingEntitlement)
    #expect(throws: KeychainError(status: errSecMissingEntitlement)) {
        try fixture.store.forget(for: fixture.origin)
    }
}

@Test func aStoredValueThatIsNoBearerReadsAsNone() throws {
    let fixture = try Fixture()
    fixture.items.plant(
        Data("two words".utf8), service: "test service", account: "https://nvr.example:8443/")
    #expect(try fixture.store.bearer(for: fixture.origin) == nil)
}

@Test func theKeychainOfTheSystemRefusesAnUnsignedTestBinary() throws {
    // `swift test` runs a binary with no application identifier, which the data protection
    // keychain refuses. A run that were allowed would leave no item behind.
    let store = KeychainStore(service: "irisd test of an unsigned binary", items: SystemKeychain())
    let fixture = try Fixture()
    defer { try? store.forget(for: fixture.origin) }
    #expect(throws: KeychainError(status: errSecMissingEntitlement)) {
        try store.save(fixture.bearer, for: fixture.origin)
    }
}
