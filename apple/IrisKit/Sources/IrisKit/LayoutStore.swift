import Foundation
import IrisFFI

/// What keeps the layout of each origin between runs of the app. The app talks to its
/// defaults through this protocol, so the tests of what holds a layout keep layouts in memory.
///
/// A layout belongs to its origin: the cameras of two daemons share neither an order nor a
/// group. A store never fails. An origin with no layout has the empty one, and so has an
/// origin whose kept value is no layout.
public protocol LayoutStore {
    /// The layout kept for `origin`, or the empty layout when none is kept.
    func layout(for origin: ApiOrigin) -> CameraLayout
    /// Keeps `layout` for `origin`, in place of any layout kept for it.
    func save(_ layout: CameraLayout, for origin: ApiOrigin)
}

/// The store of layouts in the defaults of the app.
///
/// A layout is kept as its stored form, under a key that is `keyPrefix` and the URL of its
/// origin. Neither can hold a credential. An origin is a scheme, a host, and a port:
/// `iris-client` makes no origin of a text with a user name or a password. The value is the
/// ids of cameras, the names of groups, and their identities. The bearer of an origin is kept
/// in the Keychain alone, and the store is handed none.
public struct DefaultsLayoutStore: LayoutStore {
    /// What the key of every layout starts with. The key of the remembered origin,
    /// `Connection.originKey`, does not start with it.
    static let keyPrefix = "irisd.layout."

    private let defaults: any KeptValues

    /// Makes the store over `defaults`: the defaults of the app, or the values that a test
    /// keeps in memory.
    public init(defaults: any KeptValues) {
        self.defaults = defaults
    }

    /// The key of the layout of `origin`. Two texts of one origin have one key, since the URL
    /// of an origin is written one way.
    static func key(for origin: ApiOrigin) -> String {
        keyPrefix + origin.url()
    }

    public func layout(for origin: ApiOrigin) -> CameraLayout {
        // A value that is no data was not saved here, and is treated as none.
        defaults.data(forKey: Self.key(for: origin)).map(CameraLayout.init(stored:))
            ?? CameraLayout()
    }

    public func save(_ layout: CameraLayout, for origin: ApiOrigin) {
        defaults.set(layout.stored(), forKey: Self.key(for: origin))
    }
}
