import Foundation
import IrisFFI
import Security

/// A status of the Keychain that the store does not expect, such as a missing entitlement or a
/// locked device. The app shows that the bearer could not be kept or read.
public struct KeychainError: Error, Equatable, Sendable {
    /// The status that the call of the Keychain returned.
    public let status: OSStatus
}

/// What keeps the bearer of each origin between runs of the app. The app talks to the Keychain
/// through this protocol, so its tests keep bearers in memory.
public protocol BearerStore: Sendable {
    /// The bearer kept for `origin`, or nothing when none is kept.
    func bearer(for origin: ApiOrigin) throws(KeychainError) -> Bearer?
    /// Keeps `bearer` for `origin`, in place of any bearer kept for it.
    func save(_ bearer: Bearer, for origin: ApiOrigin) throws(KeychainError)
    /// Forgets the bearer of `origin`. Forgetting when none is kept succeeds.
    func forget(for origin: ApiOrigin) throws(KeychainError)
}

/// The four calls of the Keychain that the store makes. The store is tested over a layer that
/// answers them from memory: the data protection keychain refuses a test binary, which has no
/// application identifier (`docs/research/15-apple-clients.md` §3.7).
protocol KeychainItems: Sendable {
    func add(_ attributes: [String: Any]) -> OSStatus
    func update(_ query: [String: Any], with attributes: [String: Any]) -> OSStatus
    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, data: Data?)
    func delete(_ query: [String: Any]) -> OSStatus
}

/// The Keychain of the system, through the four `SecItem` functions.
struct SystemKeychain: KeychainItems {
    func add(_ attributes: [String: Any]) -> OSStatus {
        SecItemAdd(attributes as CFDictionary, nil)
    }

    func update(_ query: [String: Any], with attributes: [String: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }

    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, data: Data?) {
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        return (status, found as? Data)
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        SecItemDelete(query as CFDictionary)
    }
}

/// The store of bearers in the data protection keychain, on macOS as on iOS.
///
/// A bearer is a generic password whose service is `irisd API bearer` and whose account is the
/// URL of its origin, so a bearer belongs to its origin. Its data is readable only while the
/// device is unlocked, and the item moves to no other device: it is not synchronized, and a
/// backup restored elsewhere does not hold it.
public struct KeychainStore: BearerStore {
    private let service: String
    private let items: any KeychainItems

    /// Makes the store of the app, over the Keychain of the system.
    public init() {
        self.init(service: "irisd API bearer", items: SystemKeychain())
    }

    /// Makes a store of the items of `service` over `items`.
    init(service: String, items: any KeychainItems) {
        self.service = service
        self.items = items
    }

    /// What names the item of `origin` in every call.
    private func query(for origin: ApiOrigin) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: origin.url(),
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    /// Passes a status that is success, and throws any other as the error of the store.
    private func expect(_ status: OSStatus) throws(KeychainError) {
        guard status == errSecSuccess else {
            throw KeychainError(status: status)
        }
    }

    public func bearer(for origin: ApiOrigin) throws(KeychainError) -> Bearer? {
        var query = query(for: origin)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let found = items.copyMatching(query)
        if found.status == errSecItemNotFound {
            return nil
        }
        try expect(found.status)
        // A value that is no bearer was not saved here, and is treated as none.
        return found.data.flatMap { Bearer(String(decoding: $0, as: UTF8.self)) }
    }

    public func save(_ bearer: Bearer, for origin: ApiOrigin) throws(KeychainError) {
        let query = query(for: origin)
        let data = Data(bearer.token.utf8)
        let updated = items.update(query, with: [kSecValueData as String: data])
        guard updated == errSecItemNotFound else {
            return try expect(updated)
        }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        try expect(items.add(item))
    }

    public func forget(for origin: ApiOrigin) throws(KeychainError) {
        let deleted = items.delete(query(for: origin))
        if deleted != errSecItemNotFound {
            try expect(deleted)
        }
    }
}
