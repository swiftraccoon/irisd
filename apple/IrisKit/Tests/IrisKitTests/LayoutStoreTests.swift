import Foundation
import IrisFFI
import Synchronization
import Testing

@testable import IrisKit

/// A store that keeps layouts in memory by the URL of their origin, and counts what it was
/// asked to save. The tests of what holds a layout use it in place of the defaults.
final class MemoryLayoutStore: LayoutStore {
    private struct State {
        var layouts: [String: CameraLayout] = [:]
        var saves = 0
    }

    private let state = Mutex(State())

    /// How often a layout was saved.
    var saves: Int { state.withLock { $0.saves } }

    func layout(for origin: ApiOrigin) -> CameraLayout {
        state.withLock { $0.layouts[origin.url()] ?? CameraLayout() }
    }

    func save(_ layout: CameraLayout, for origin: ApiOrigin) {
        state.withLock {
            $0.layouts[origin.url()] = layout
            $0.saves += 1
        }
    }
}

/// A store of layouts over the values that a test keeps in memory, with those values.
private struct Kept {
    let values = MemoryValues()

    /// The store over the values.
    var store: DefaultsLayoutStore { DefaultsLayoutStore(defaults: values) }
}

/// The origin of a daemon at `text`.
private func origin(_ text: String = "https://nvr.example:8443") throws -> ApiOrigin {
    try ApiOrigin.parse(text: text)
}

/// A layout with one group, named `name`, that holds the camera `yard`.
private func layout(group name: String) throws -> CameraLayout {
    var layout = CameraLayout()
    layout.put("yard", in: try layout.addGroup(named: name))
    return layout
}

/// Requires what every store of layouts does, of `store`.
private func requireTheRulesOfAStore(_ store: any LayoutStore) throws {
    let first = try origin()
    let second = try origin("https://other.example")
    // An origin with no layout has an empty one.
    #expect(store.layout(for: first) == CameraLayout())
    // A saved layout loads back equal.
    let outside = try layout(group: "Outside")
    store.save(outside, for: first)
    #expect(store.layout(for: first) == outside)
    // Two origins do not share a layout.
    #expect(store.layout(for: second) == CameraLayout())
    let night = try layout(group: "Night")
    store.save(night, for: second)
    #expect(store.layout(for: first) == outside && store.layout(for: second) == night)
    // A layout that is saved takes the place of the one before.
    store.save(CameraLayout(), for: first)
    #expect(store.layout(for: first) == CameraLayout() && store.layout(for: second) == night)
}

@Test func aSavedLayoutLoadsBackEqual() throws {
    let kept = Kept()
    let saved = try layout(group: "Outside")
    kept.store.save(saved, for: try origin())
    #expect(kept.store.layout(for: try origin()) == saved)
}

@Test func twoOriginsDoNotShareALayout() throws {
    let kept = Kept()
    let outside = try layout(group: "Outside")
    let night = try layout(group: "Night")
    kept.store.save(outside, for: try origin("https://nvr.example:8443"))
    kept.store.save(night, for: try origin("https://nvr.example:9443"))
    #expect(kept.store.layout(for: try origin("https://nvr.example:8443")) == outside)
    #expect(kept.store.layout(for: try origin("https://nvr.example:9443")) == night)
    #expect(kept.store.layout(for: try origin("http://127.0.0.1:8443")) == CameraLayout())
}

@Test func theStoreOverTheDefaultsKeepsTheRulesOfAStore() throws {
    let kept = Kept()
    try requireTheRulesOfAStore(kept.store)
}

@Test func theStoreInMemoryKeepsTheRulesOfAStore() throws {
    try requireTheRulesOfAStore(MemoryLayoutStore())
}

@Test func theStoreInMemoryCountsItsSaves() throws {
    let store = MemoryLayoutStore()
    store.save(CameraLayout(), for: try origin())
    store.save(try layout(group: "Outside"), for: try origin())
    #expect(store.saves == 2)
}

@Test func anOriginWithNoSavedLayoutHasAnEmptyOne() throws {
    let kept = Kept()
    #expect(kept.store.layout(for: try origin()) == CameraLayout())
}

@Test func garbageInTheDefaultsLoadsAsAnEmptyLayout() throws {
    let kept = Kept()
    let key = DefaultsLayoutStore.key(for: try origin())
    let garbage: [Any] = [
        "a text", 7, true, ["front", "yard"], ["version": 1], Data(), Data([0xff, 0x00, 0x7b]),
        Data("{".utf8), Data(#"{"version":3,"order":["front"],"groups":[]}"#.utf8), Date(),
    ]
    for value in garbage {
        kept.values.set(value, forKey: key)
        #expect(kept.store.layout(for: try origin()) == CameraLayout(), "\(value)")
    }
}

@Test func aLayoutSavedOverGarbageLoadsBack() throws {
    let kept = Kept()
    kept.values.set("a text", forKey: DefaultsLayoutStore.key(for: try origin()))
    let saved = try layout(group: "Outside")
    kept.store.save(saved, for: try origin())
    #expect(kept.store.layout(for: try origin()) == saved)
}

@Test func theKeyOfALayoutIsTheUrlOfItsOriginAfterAPrefix() throws {
    let key = DefaultsLayoutStore.key(for: try origin("https://nvr.example:8443"))
    #expect(key == "irisd.layout.https://nvr.example:8443/")
}

@Test func twoTextsOfOneOriginHaveOneKey() throws {
    let keys = try ["https://NVR.example:443", " https://nvr.example/ ", "https://nvr.example"]
        .map { DefaultsLayoutStore.key(for: try origin($0)) }
    #expect(Set(keys) == ["irisd.layout.https://nvr.example/"])
}

@Test func theStoreWritesOneValueUnderTheKeyOfTheOrigin() throws {
    let kept = Kept()
    let saved = try layout(group: "Outside")
    kept.store.save(saved, for: try origin())
    #expect(kept.values.keys == ["irisd.layout.https://nvr.example:8443/"])
    #expect(kept.values.data(forKey: kept.values.keys[0]) == saved.stored())
}

@MainActor @Test func theKeyOfALayoutIsNotTheKeyOfTheRememberedOrigin() throws {
    #expect(DefaultsLayoutStore.key(for: try origin()) != Connection.originKey)
    #expect(!Connection.originKey.hasPrefix(DefaultsLayoutStore.keyPrefix))
}

/// A text that carries a user name and a password is no origin, so no key holds either.
@Test func aTextWithCredentialsHasNoKey() {
    #expect(throws: ClientError.self) {
        DefaultsLayoutStore.key(for: try origin("https://viewer:sentinel-token@nvr.example"))
    }
}

/// The stored value names its version, the order, and the groups, and nothing of the
/// connection.
@Test func theStoredValueHoldsTheLayoutAlone() throws {
    let kept = Kept()
    kept.store.save(try layout(group: "Outside"), for: try origin())
    let data = try #require(kept.values.data(forKey: kept.values.keys[0]))
    let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(object.keys.sorted() == ["groups", "order", "version"])
    let groups = try #require(object["groups"] as? [[String: Any]])
    #expect(groups.map { $0.keys.sorted() } == [["cameras", "id", "name"]])
}
