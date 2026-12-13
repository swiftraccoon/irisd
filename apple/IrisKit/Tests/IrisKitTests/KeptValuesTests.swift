import Foundation
import Testing

@testable import IrisKit

/// Requires what every keeper of values does, of `values`, under `key` and under no other
/// key. The connection and the store of layouts rely on each rule.
private func requireTheRulesOfKeptValues(_ values: any KeptValues, under key: String) {
    // A key with no value has neither a text nor data.
    #expect(values.string(forKey: key) == nil && values.data(forKey: key) == nil)
    // A text reads back as that text, and as no data.
    values.set("https://nvr.example:8443/", forKey: key)
    #expect(values.string(forKey: key) == "https://nvr.example:8443/")
    #expect(values.data(forKey: key) == nil)
    // Data takes the place of the text, and reads back as that data.
    values.set(Data([0x7b, 0x7d]), forKey: key)
    #expect(values.data(forKey: key) == Data([0x7b, 0x7d]))
    // A value of another kind gives no data, so the store of layouts takes it for none.
    let others: [Any] = [7, true, ["front", "yard"], ["version": 1], Date()]
    for other in others {
        values.set(other, forKey: key)
        #expect(values.data(forKey: key) == nil, "\(other)")
    }
    // Nothing is kept where nil was set.
    values.set(nil, forKey: key)
    #expect(values.string(forKey: key) == nil && values.data(forKey: key) == nil)
}

@Test func theValuesInMemoryKeepTheRulesOfKeptValues() {
    requireTheRulesOfKeptValues(MemoryValues(), under: "irisd.test")
}

@Test func theValuesInMemoryListTheirKeys() {
    let values = MemoryValues()
    values.set("a text", forKey: "second")
    values.set(Data(), forKey: "first")
    values.set("a text", forKey: "third")
    values.set(nil, forKey: "third")
    #expect(values.keys == ["first", "second"])
}

@Test func twoStoresInMemoryShareNoValue() {
    let values = MemoryValues()
    values.set("a text", forKey: "irisd.test")
    #expect(MemoryValues().string(forKey: "irisd.test") == nil)
}

/// The one test that reads and writes a preference domain, since the app keeps its values
/// in one. It shows that `UserDefaults` keeps the rules that the values in memory keep.
///
/// The name of its domain is fixed, so every run of the tests uses one domain: the
/// preferences daemon holds one descriptor for it, and the Library holds at most one file.
/// A name per run would leave a file at each run. The key holds a UUID, so two runs at one
/// time do not share a value, and the test removes its key when it ends.
@Test func theDefaultsKeepTheRulesOfKeptValues() throws {
    let defaults = try #require(UserDefaults(suiteName: "irisd-test"))
    let key = "irisd.test.\(UUID())"
    defer { defaults.removeObject(forKey: key) }
    requireTheRulesOfKeptValues(defaults, under: key)
}
