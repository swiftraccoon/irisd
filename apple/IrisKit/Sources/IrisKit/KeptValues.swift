import Foundation

/// The values that the app keeps between launches, by key: the origin that it remembers,
/// and the layout of each origin. `UserDefaults` is one, and the app keeps them in its
/// standard defaults.
///
/// The connection and the store of layouts reach their values through this protocol. A test
/// hands them values that it keeps in memory, so no test makes a preference domain.
public protocol KeptValues: AnyObject, Sendable {
    /// The text kept under `key`, or nil when nothing is kept there. What a keeper gives for a
    /// value that is neither a text nor data is not fixed.
    func string(forKey key: String) -> String?
    /// The data kept under `key`, or nil when what is kept there is no data.
    func data(forKey key: String) -> Data?
    /// Keeps `value` under `key`, in place of any value kept there. A `value` of nil keeps
    /// nothing there. The app keeps a text or data, and a keeper need take no other value.
    func set(_ value: Any?, forKey key: String)
}

extension UserDefaults: KeptValues {}
