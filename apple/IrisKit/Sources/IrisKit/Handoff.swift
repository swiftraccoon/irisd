import Foundation

/// A connection that the build tool hands to the app, so that no one types the origin of a
/// daemon and its bearer: `just apple-device` and `just apple-mac` leave it.
///
/// It is a file of JSON, an object with the texts `origin` and `bearer`, in a directory that
/// the app alone reads at its launch and when it comes to the front. The app removes the file
/// as it takes it, so the bearer rests there only until then. The connection saves the bearer
/// in the Keychain for the origin, as it saves a typed one.
public struct Handoff: Equatable, Sendable {
    /// The text of the origin, as the tool wrote it. The connection parses it.
    let origin: String
    /// The bearer of the origin.
    let bearer: Bearer

    /// The name of the file in its directory.
    static let name = "handoff.json"

    /// The most bytes a handoff holds. A longer file is no handoff.
    static let limit = 4096

    /// The file as the tool writes it.
    private struct Wire: Decodable {
        let origin: String
        let bearer: String
    }

    /// The directory the app takes handoffs from, or nothing when it has none.
    ///
    /// On iOS it is Application Support in the container of the app, which no other app
    /// reaches. On macOS the app has no container, so it is the directory in Application
    /// Support of the person that has the bundle identifier of the app as its name.
    public static func directory() -> URL? {
        let found = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)
        guard let support = found.first else {
            return nil
        }
        #if os(macOS)
            let shared = true
        #else
            let shared = false
        #endif
        return directory(in: support, named: Bundle.main.bundleIdentifier, shared: shared)
    }

    /// The directory of handoffs under `support`, the directory of Application Support, for an
    /// app with the bundle identifier `identifier`. When apps share `support`, it is the
    /// directory there named `identifier`, and nothing without an identifier. When the app has
    /// `support` to itself, it is `support`.
    static func directory(in support: URL, named identifier: String?, shared: Bool) -> URL? {
        guard shared else {
            return support
        }
        return identifier.map { support.appendingPathComponent($0) }
    }

    /// Takes the handoff in `directory`: reads its file and removes it. It gives nothing when
    /// no file is there, when the file is longer than `limit`, when it is not the JSON of a
    /// handoff, or when its bearer is no token. Such a file is removed too.
    ///
    /// A file that cannot be removed is still taken, and is taken again at the next launch.
    static func take(from directory: URL) -> Handoff? {
        let file = directory.appendingPathComponent(name)
        guard let handle = try? FileHandle(forReadingFrom: file) else {
            return nil
        }
        let data = try? handle.read(upToCount: limit + 1)
        try? handle.close()
        try? FileManager.default.removeItem(at: file)
        guard let data, data.count <= limit,
            let wire = try? JSONDecoder().decode(Wire.self, from: data),
            let bearer = Bearer(wire.bearer)
        else {
            return nil
        }
        return Handoff(origin: wire.origin, bearer: bearer)
    }
}
