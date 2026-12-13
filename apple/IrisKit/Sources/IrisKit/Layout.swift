import Foundation
import IrisFFI

/// A group of cameras that the owner of a device made: a name and the ids of its cameras, in
/// the order of the group. A camera may be in several groups. A group keeps its identity when
/// its name changes. The layout that holds a group changes it, so the rules of the layout
/// hold for each.
public struct CameraGroup: Codable, Equatable, Identifiable, Sendable {
    /// What tells the group from every other, whatever its name.
    public let id: UUID
    /// The name that the owner gave it: trimmed, not empty, and the name of no other group
    /// of the layout in any letter case.
    public fileprivate(set) var name: String
    /// The ids of the cameras of the group, each once, in the order that the owner gave them
    /// in this group. An id that the daemon does not list is kept, and keeps its place.
    public fileprivate(set) var cameras: [String]
}

/// How the owner of a device arranged the cameras of one daemon: the order of the tiles of
/// the grid, and the groups. It is a preference of the viewer, kept on the device for each
/// origin, and the daemon knows nothing of it.
///
/// Each group has a separate order for its cameras. A move in the order of the grid changes
/// the order of no group, and a move in a group changes no other order.
///
/// The layout names cameras by their ids and holds no camera. Each rule that shows cameras
/// takes the list of the daemon, so a layout outlives the lists it was made over. An id that
/// a list lacks is ignored and stays stored, and its camera stands where it stood once the
/// daemon lists it again.
public struct CameraLayout: Codable, Equatable, Sendable {
    /// Why a layout refused a name for a group.
    public enum NameRefusal: Error, Equatable, Sendable {
        /// The name is empty once it is trimmed.
        case empty
        /// Another group of the layout has the name, in the same letter case or another.
        case taken

        /// What to mend, in a sentence a person reads.
        public var message: String {
            switch self {
            case .empty: "A group needs a name."
            case .taken: "Another group has that name."
            }
        }
    }

    /// The most cameras that the view of a group plays on their main streams. A group that
    /// shows more plays the sub stream of each. That a device shows four main streams at
    /// once is unverified: none has shown them.
    public static let mostMainStreams = 4

    /// The version of the stored form that this type writes. It reads this one and each
    /// before it.
    static let version = 2

    /// The ids of the cameras in the order of the owner, each once. The cameras that it does
    /// not name follow the ones it names.
    public private(set) var order: [String]

    /// The groups, in the order of the owner.
    public private(set) var groups: [CameraGroup]

    /// The layout of an owner who arranged nothing: the order of the daemon, and no group.
    public init() {
        order = []
        groups = []
    }

    /// The cameras of `cameras` in the order of the grid. Those that the order names come
    /// first, in that order, and the others follow as the daemon listed them. An id that the
    /// order names and the list lacks is skipped. A camera that is listed twice is taken once.
    public func ordered(_ cameras: [Camera]) -> [Camera] {
        var listed: [String: Camera] = [:]
        for camera in cameras where listed[camera.id] == nil {
            listed[camera.id] = camera
        }
        var placed = Set(order)
        return order.compactMap { listed[$0] } + cameras.filter { placed.insert($0.id).inserted }
    }

    /// Moves cameras as a list of SwiftUI reports a move of its rows, where the rows are
    /// `ordered(cameras)`. The rows at the offsets `source` go before the row that stood at
    /// `destination`, in the order they had.
    ///
    /// The stored order then names every camera of `cameras`, so the same list is ordered as
    /// the rows stand after the move. A stored id that `cameras` lacks keeps its place among
    /// the ids. An offset past the rows moves nothing, and a destination past them is their
    /// nearer end.
    public mutating func move(
        fromOffsets source: IndexSet, toOffset destination: Int, among cameras: [Camera]
    ) {
        let shown = ordered(cameras).map(\.id)
        let named = Set(order)
        order = Self.moved(
            order + shown.filter { !named.contains($0) }, shown: shown, fromOffsets: source,
            toOffset: destination)
    }

    /// Moves the cameras of the group `group` as a list of SwiftUI reports a move of its
    /// rows, where the rows are `cameras(of:among:)`. The rows at the offsets `source` go
    /// before the row that stood at `destination`, in the order they had.
    ///
    /// An id of the group that `cameras` lacks keeps its place among the ids. An offset past
    /// the rows moves nothing, and a destination past them is their nearer end. The order of
    /// the grid and the other groups stay as they were, and a group that the layout lacks
    /// moves nothing.
    public mutating func move(
        in group: UUID, fromOffsets source: IndexSet, toOffset destination: Int,
        among cameras: [Camera]
    ) {
        guard let index = groups.firstIndex(where: { $0.id == group }) else {
            return
        }
        groups[index].cameras = Self.moved(
            groups[index].cameras, shown: self.cameras(of: group, among: cameras).map(\.id),
            fromOffsets: source, toOffset: destination)
    }

    /// The ids of `stored` after a move of the rows `shown`, which are ids of `stored` in the
    /// order they stand there. Each id that is shown takes the id that the move left in its
    /// row, and each other id keeps its place.
    private static func moved(
        _ stored: [String], shown: [String], fromOffsets source: IndexSet,
        toOffset destination: Int
    ) -> [String] {
        let present = Set(shown)
        var moved = Self.moved(shown, fromOffsets: source, toOffset: destination).makeIterator()
        return stored.map { present.contains($0) ? moved.next() ?? $0 : $0 }
    }

    /// The rows of `rows` after those at the offsets `source` went before the row that stood
    /// at `destination`. An offset past the rows names no row.
    private static func moved<Row>(
        _ rows: [Row], fromOffsets source: IndexSet, toOffset destination: Int
    ) -> [Row] {
        let stay = rows.indices.filter { !source.contains($0) }
        let before = stay.filter { $0 < destination }
        let after = stay.filter { $0 >= destination }
        return (before + rows.indices.filter(source.contains) + after).map { rows[$0] }
    }

    /// The group whose identity is `id`, or nothing when the layout has none.
    public func group(_ id: UUID) -> CameraGroup? {
        groups.first { $0.id == id }
    }

    /// Adds a group named `name`, trimmed, after the other groups and with no camera. It
    /// gives the identity of the group.
    ///
    /// - Throws: `NameRefusal` for a name that is empty or that another group has.
    @discardableResult
    public mutating func addGroup(named name: String) throws(NameRefusal) -> UUID {
        let group = CameraGroup(id: UUID(), name: try accepted(name, for: nil), cameras: [])
        groups.append(group)
        return group.id
    }

    /// Names the group `id` as `name`, trimmed. The group keeps its identity, its cameras,
    /// and its place. It may take its own name in another letter case. A group that the
    /// layout lacks is not named.
    ///
    /// - Throws: `NameRefusal` for a name that is empty or that another group has.
    public mutating func renameGroup(_ id: UUID, to name: String) throws(NameRefusal) {
        guard let index = groups.firstIndex(where: { $0.id == id }) else {
            return
        }
        groups[index].name = try accepted(name, for: id)
    }

    /// The name that the group `id` may take for `name`: trimmed, not empty, and the name of
    /// no other group in any letter case.
    private func accepted(_ name: String, for id: UUID?) throws(NameRefusal) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw .empty
        }
        guard !groups.contains(where: { $0.id != id && Self.same($0.name, trimmed) }) else {
            throw .taken
        }
        return trimmed
    }

    /// Whether two names are one name without regard to letter case.
    private static func same(_ one: String, _ other: String) -> Bool {
        one.caseInsensitiveCompare(other) == .orderedSame
    }

    /// Removes the group `id`. The cameras that were in it stay in the order and in the other
    /// groups.
    public mutating func removeGroup(_ id: UUID) {
        groups.removeAll { $0.id == id }
    }

    /// Moves groups as a list of SwiftUI reports a move of its rows, where the rows are
    /// `groups`. An offset past the rows moves nothing, and a destination past them is their
    /// nearer end.
    public mutating func moveGroups(fromOffsets source: IndexSet, toOffset destination: Int) {
        groups = Self.moved(groups, fromOffsets: source, toOffset: destination)
    }

    /// Puts the camera `camera` in the group `group`, after the cameras of the group. A
    /// camera that is in the group keeps its place. A group that the layout lacks takes none.
    public mutating func put(_ camera: String, in group: UUID) {
        guard let index = groups.firstIndex(where: { $0.id == group }),
            !groups[index].cameras.contains(camera)
        else {
            return
        }
        groups[index].cameras.append(camera)
    }

    /// Takes the camera `camera` out of the group `group`. It stays in the order and in the
    /// other groups, and the cameras that stay in the group keep their order.
    public mutating func take(_ camera: String, from group: UUID) {
        guard let index = groups.firstIndex(where: { $0.id == group }) else {
            return
        }
        groups[index].cameras.removeAll { $0 == camera }
    }

    /// Whether the camera `camera` is in the group `group`.
    public func isMember(_ camera: String, of group: UUID) -> Bool {
        self.group(group)?.cameras.contains(camera) ?? false
    }

    /// The cameras that the group `group` shows: those of `cameras` that are in it, in the
    /// order of the group. An id of the group that the list lacks is skipped, and a camera
    /// that is listed twice is taken once, as it is listed first. A group that the layout
    /// lacks shows none.
    public func cameras(of group: UUID, among cameras: [Camera]) -> [Camera] {
        guard let group = self.group(group) else {
            return []
        }
        return group.cameras.compactMap { id in cameras.first { $0.id == id } }
    }

    /// The stream that a view of `count` cameras plays for each: the main stream for at most
    /// `mostMainStreams` cameras, and the sub stream for more.
    public static func stream(showing count: Int) -> StreamKind {
        count <= mostMainStreams ? .main : .sub
    }

    /// The stream that the view of the group `group` plays for each camera it shows, by the
    /// count of `cameras(of:among:)`. A camera of the group that `cameras` lacks is not shown,
    /// and does not count.
    public func stream(of group: UUID, among cameras: [Camera]) -> StreamKind {
        Self.stream(showing: self.cameras(of: group, among: cameras).count)
    }

    /// The layout that `data` stores, in the stored form of this version or of one before
    /// it. Data that is no such form, or that breaks a rule of the layout, gives the empty
    /// layout: nothing that is stored can make this fail.
    public init(stored data: Data) {
        self = (try? JSONDecoder().decode(Self.self, from: data)) ?? Self()
    }

    /// The stored form of the layout: a JSON object of its version, its order, and its
    /// groups. Each group lists its cameras in the order of the group. The keys are sorted,
    /// so one layout always has one stored form. Equal layouts may have different ones: two
    /// names that differ in their Unicode form alone are equal, and their bytes differ.
    public func stored() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        // The encoder refuses no text, no identity, and no list of them.
        return (try? encoder.encode(self)) ?? Data()
    }

    private enum CodingKeys: CodingKey {
        case version
        case order
        case groups
    }

    /// Reads a stored form of this version, or of one before it.
    ///
    /// The first version listed the cameras of a group in no order of the group, and showed
    /// them in the order of the grid. A group of that version takes that order for the
    /// cameras that the stored order names: they come first, in that order. The other
    /// cameras of the group follow as the group stored them, which need not be the order it
    /// showed them in.
    ///
    /// - Throws: `DecodingError` for a form of a later version, and for one that this type
    ///   does not write. That is an id twice in the order or in a group, two groups of one
    ///   identity, or a name that the layout refuses.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func corrupted(_ key: CodingKeys, _ why: String) -> DecodingError {
            .dataCorruptedError(forKey: key, in: container, debugDescription: why)
        }
        let version = try container.decode(Int.self, forKey: .version)
        guard (1...Self.version).contains(version) else {
            throw corrupted(.version, "the version is not from 1 to \(Self.version)")
        }
        let order = try container.decode([String].self, forKey: .order)
        guard Set(order).count == order.count else {
            throw corrupted(.order, "an id stands twice in the order")
        }
        self.init()
        self.order = order
        for var group in try container.decode([CameraGroup].self, forKey: .groups) {
            let members = Set(group.cameras)
            guard self.group(group.id) == nil, members.count == group.cameras.count,
                (try? accepted(group.name, for: nil)) == group.name
            else {
                throw corrupted(.groups, "a group breaks a rule of the layout")
            }
            if version == 1 {
                let named = Set(order)
                group.cameras =
                    order.filter(members.contains) + group.cameras.filter { !named.contains($0) }
            }
            groups.append(group)
        }
    }

    /// Writes the stored form, with its version.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.version, forKey: .version)
        try container.encode(order, forKey: .order)
        try container.encode(groups, forKey: .groups)
    }
}
