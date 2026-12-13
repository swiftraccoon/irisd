import Foundation
import Synchronization

@testable import IrisKit

/// The values that a test keeps in memory by key, in place of the defaults of the app. A
/// connection and a store of layouts that a test makes keep their values in one.
///
/// A test makes no preference domain and leaves no file outside the temporary directory,
/// with one exception. A domain for each test leaves a file in the preferences of the
/// person at every test. The preferences daemon holds a descriptor open for each while a
/// run lasts, and several runs at one time take it to its limit of open files. §9.6 of
/// `docs/research/15-apple-clients.md` records the measurement. The exception is
/// `theDefaultsKeepTheRulesOfKeptValues`, which reads `UserDefaults` over one domain of a
/// fixed name.
final class MemoryValues: KeptValues {
    /// One value that is kept: a text, data, or a value of a kind that is neither.
    private enum Value {
        case text(String)
        case data(Data)
        case other
    }

    private let state = Mutex<[String: Value]>([:])

    /// The key of each value that is kept, in order.
    var keys: [String] { state.withLock { $0.keys.sorted() } }

    func string(forKey key: String) -> String? {
        state.withLock { values in
            if case .text(let text) = values[key] { text } else { nil }
        }
    }

    func data(forKey key: String) -> Data? {
        state.withLock { values in
            if case .data(let data) = values[key] { data } else { nil }
        }
    }

    func set(_ value: Any?, forKey key: String) {
        let kept: Value? =
            switch value {
            case nil: nil
            case let text as String: .text(text)
            case let data as Data: .data(data)
            default: .other
            }
        state.withLock { $0[key] = kept }
    }
}
