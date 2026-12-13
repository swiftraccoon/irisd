import Foundation
import IrisFFI
import SwiftUI
import Testing

@testable import IrisKit

/// The cameras of `ids`, as a daemon lists them.
private func cameras(_ ids: String...) -> [Camera] {
    ids.map { Camera(id: $0, name: $0.capitalized, provisioned: false, hasAudio: false) }
}

/// The ids of `cameras`, in their order.
private func ids(_ cameras: [Camera]) -> [String] {
    cameras.map(\.id)
}

/// The layout that was stored with `order` and no group.
private func layout(order: [String]) throws -> CameraLayout {
    let stored = try JSONSerialization.data(
        withJSONObject: ["version": 2, "order": order, "groups": [Any]()])
    return CameraLayout(stored: stored)
}

/// A layout with one group that holds the cameras `ids`, put in that order, and the identity
/// of the group.
private func layout(groupOf ids: String...) throws -> (CameraLayout, UUID) {
    var layout = CameraLayout()
    let id = try layout.addGroup(named: "Outside")
    for camera in ids {
        layout.put(camera, in: id)
    }
    return (layout, id)
}

/// A layout with a group of each of `names`, in that order.
private func layout(groups names: String...) throws -> CameraLayout {
    var layout = CameraLayout()
    for name in names {
        try layout.addGroup(named: name)
    }
    return layout
}

/// The offsets among four rows that the bits of `subset` pick.
private func offsets(_ subset: Int) -> IndexSet {
    IndexSet((0..<4).filter { subset & (1 << $0) != 0 })
}

// The order of the cameras.

@Test func anEmptyLayoutKeepsTheOrderOfTheDaemon() {
    let listed = cameras("front", "yard", "porch")
    #expect(CameraLayout().ordered(listed) == listed)
}

@Test func aLayoutPutsTheCamerasItNamesFirstInItsOrder() throws {
    let layout = try layout(order: ["porch", "front"])
    #expect(ids(layout.ordered(cameras("front", "yard", "porch"))) == ["porch", "front", "yard"])
}

@Test func theCamerasALayoutDoesNotNameFollowInTheOrderOfTheDaemon() throws {
    let layout = try layout(order: ["porch"])
    let listed = cameras("yard", "front", "porch", "gate")
    #expect(ids(layout.ordered(listed)) == ["porch", "yard", "front", "gate"])
}

@Test func anIdThatTheListLacksIsSkippedInTheShownOrder() throws {
    let layout = try layout(order: ["porch", "garage", "front"])
    #expect(ids(layout.ordered(cameras("front", "porch"))) == ["porch", "front"])
}

@Test func anIdThatTheListLacksStaysStored() throws {
    let layout = try layout(order: ["porch", "garage", "front"])
    _ = layout.ordered(cameras("front", "porch"))
    #expect(layout.order == ["porch", "garage", "front"])
}

@Test func aCameraThatIsListedTwiceIsOrderedOnce() throws {
    let layout = try layout(order: ["yard"])
    #expect(ids(layout.ordered(cameras("front", "yard", "front", "yard"))) == ["yard", "front"])
}

@Test func anOrderedListHoldsTheCamerasAsTheDaemonGaveThem() throws {
    let listed = [Camera(id: "front", name: "Front door", provisioned: true, hasAudio: true)]
    #expect(try layout(order: ["front"]).ordered(listed) == listed)
}

// A move of cameras, in the shape that a list of SwiftUI reports it.

@Test func aMoveOfCamerasPlacesThemAsAListOfSwiftUIDoes() {
    let listed = cameras("front", "yard", "porch", "gate")
    for subset in 0..<16 {
        for destination in 0...4 {
            var layout = CameraLayout()
            layout.move(fromOffsets: offsets(subset), toOffset: destination, among: listed)
            var expected = ids(listed)
            expected.move(fromOffsets: offsets(subset), toOffset: destination)
            #expect(ids(layout.ordered(listed)) == expected, "\(subset) to \(destination)")
        }
    }
}

@Test func aMoveStoresTheOrderThatWasShown() {
    var layout = CameraLayout()
    layout.move(fromOffsets: [2], toOffset: 0, among: cameras("front", "yard", "porch"))
    #expect(layout.order == ["porch", "front", "yard"])
}

@Test func aMoveStartsFromTheOrderThatIsShown() throws {
    var layout = try layout(order: ["porch"])
    // The rows are porch, front, yard: the last goes first.
    layout.move(fromOffsets: [2], toOffset: 0, among: cameras("front", "yard", "porch"))
    #expect(layout.order == ["yard", "porch", "front"])
}

@Test func aCameraListedAfterAMoveFollowsTheCamerasThatWereMoved() {
    var layout = CameraLayout()
    layout.move(fromOffsets: [1], toOffset: 0, among: cameras("front", "yard"))
    #expect(ids(layout.ordered(cameras("gate", "front", "yard"))) == ["yard", "front", "gate"])
}

@Test func aMoveKeepsTheIdsOfAbsentCamerasWhereTheyStood() throws {
    var layout = try layout(order: ["front", "garage", "yard", "porch"])
    // The rows are front, yard, porch: the last goes first.
    layout.move(fromOffsets: [2], toOffset: 0, among: cameras("front", "yard", "porch"))
    #expect(layout.order == ["porch", "garage", "front", "yard"])
}

@Test func aMoveThatNamesMoreCamerasKeepsTheIdOfAnAbsentCameraWhereItStood() throws {
    let listed = cameras("front", "yard", "porch")
    for subset in 0..<8 {
        for destination in 0...3 {
            // The stored order names the first row alone, and a camera that is not listed.
            var layout = try layout(order: ["front", "garage"])
            layout.move(fromOffsets: offsets(subset), toOffset: destination, among: listed)
            #expect(layout.order.firstIndex(of: "garage") == 1, "\(subset) to \(destination)")
            #expect(layout.order.count == 4, "\(subset) to \(destination)")
        }
    }
}

@Test func aMoveAmongFewerCamerasIsShownAgainByTheStoredOrder() throws {
    var layout = try layout(order: ["front", "garage", "yard", "porch"])
    let present = cameras("yard", "front", "porch")
    layout.move(fromOffsets: [0, 1], toOffset: 3, among: present)
    #expect(ids(layout.ordered(present)) == ["porch", "front", "yard"])
}

@Test func anOffsetPastTheRowsMovesNothing() {
    var layout = CameraLayout()
    layout.move(fromOffsets: [7], toOffset: 0, among: cameras("front", "yard"))
    #expect(layout.order == ["front", "yard"])
}

@Test func aDestinationPastTheRowsIsTheEnd() {
    var layout = CameraLayout()
    layout.move(fromOffsets: [0], toOffset: 9, among: cameras("front", "yard", "porch"))
    #expect(layout.order == ["yard", "porch", "front"])
}

@Test func aDestinationBeforeTheRowsIsTheStart() {
    var layout = CameraLayout()
    layout.move(fromOffsets: [2], toOffset: -3, among: cameras("front", "yard", "porch"))
    #expect(layout.order == ["porch", "front", "yard"])
}

// The groups.

@Test func aGroupIsAddedWithItsNameTrimmed() throws {
    var layout = CameraLayout()
    let id = try layout.addGroup(named: "  Outside \n")
    #expect(layout.groups.map(\.name) == ["Outside"] && layout.groups.map(\.id) == [id])
}

@Test func aGroupIsAddedWithNoCamera() throws {
    #expect(try layout(groups: "Outside").groups.map(\.cameras) == [[]])
}

@Test func aGroupIsAddedAfterTheOthers() throws {
    #expect(try layout(groups: "Outside", "Inside").groups.map(\.name) == ["Outside", "Inside"])
}

@Test func eachGroupHasASeparateIdentity() throws {
    let layout = try layout(groups: "Outside", "Inside")
    #expect(Set(layout.groups.map(\.id)).count == 2)
}

@Test(arguments: ["", "  ", " \n\t"])
func anEmptyNameIsRefused(name: String) {
    var layout = CameraLayout()
    #expect(throws: CameraLayout.NameRefusal.empty) { try layout.addGroup(named: name) }
    #expect(layout.groups.isEmpty)
}

@Test(arguments: ["Outside", "outside", " OUTSIDE "])
func aNameThatAnotherGroupHasIsRefusedInAnyCase(name: String) throws {
    var layout = try layout(groups: "Outside")
    #expect(throws: CameraLayout.NameRefusal.taken) { try layout.addGroup(named: name) }
    #expect(layout.groups.map(\.name) == ["Outside"])
}

@Test func aRefusalOfANameSaysWhyInASentence() {
    #expect(CameraLayout.NameRefusal.empty.message == "A group needs a name.")
    #expect(CameraLayout.NameRefusal.taken.message == "Another group has that name.")
}

@Test func aRenamedGroupKeepsItsIdentity() throws {
    var layout = try layout(groups: "Outside", "Inside")
    let id = layout.groups[0].id
    try layout.renameGroup(id, to: " Garden ")
    #expect(layout.groups.map(\.name) == ["Garden", "Inside"] && layout.groups[0].id == id)
}

@Test func aRenamedGroupKeepsItsCameras() throws {
    var layout = try layout(groups: "Outside")
    let id = layout.groups[0].id
    layout.put("yard", in: id)
    try layout.renameGroup(id, to: "Garden")
    #expect(layout.groups[0].cameras == ["yard"])
}

@Test func aGroupMayTakeItsOwnNameInAnotherCase() throws {
    var layout = try layout(groups: "Outside", "Inside")
    try layout.renameGroup(layout.groups[0].id, to: "OUTSIDE")
    #expect(layout.groups.map(\.name) == ["OUTSIDE", "Inside"])
}

@Test func aRenameToTheNameOfAnotherGroupIsRefused() throws {
    var layout = try layout(groups: "Outside", "Inside")
    let id = layout.groups[1].id
    #expect(throws: CameraLayout.NameRefusal.taken) { try layout.renameGroup(id, to: "outside") }
    #expect(layout.groups.map(\.name) == ["Outside", "Inside"])
}

@Test func aRenameToAnEmptyNameIsRefused() throws {
    var layout = try layout(groups: "Outside")
    let id = layout.groups[0].id
    #expect(throws: CameraLayout.NameRefusal.empty) { try layout.renameGroup(id, to: " ") }
    #expect(layout.groups.map(\.name) == ["Outside"])
}

@Test func aRenameOfAGroupTheLayoutLacksChangesNothing() throws {
    var layout = try layout(groups: "Outside")
    let before = layout
    try layout.renameGroup(UUID(), to: "Garden")
    #expect(layout == before)
}

@Test func aRemovedGroupIsGone() throws {
    var layout = try layout(groups: "Outside", "Inside")
    layout.removeGroup(layout.groups[0].id)
    #expect(layout.groups.map(\.name) == ["Inside"])
}

@Test func theNameOfARemovedGroupIsFree() throws {
    var layout = try layout(groups: "Outside")
    layout.removeGroup(layout.groups[0].id)
    try layout.addGroup(named: "Outside")
    #expect(layout.groups.map(\.name) == ["Outside"])
}

@Test func aRemovalOfAGroupTheLayoutLacksChangesNothing() throws {
    var layout = try layout(groups: "Outside")
    let before = layout
    layout.removeGroup(UUID())
    #expect(layout == before)
}

@Test func aMoveOfGroupsPlacesThemAsAListOfSwiftUIDoes() throws {
    let names = ["Outside", "Inside", "Night", "Doors"]
    for subset in 0..<16 {
        for destination in 0...4 {
            var layout = try layout(groups: "Outside", "Inside", "Night", "Doors")
            layout.moveGroups(fromOffsets: offsets(subset), toOffset: destination)
            var expected = names
            expected.move(fromOffsets: offsets(subset), toOffset: destination)
            #expect(layout.groups.map(\.name) == expected, "\(subset) to \(destination)")
        }
    }
}

@Test func aMoveOfGroupsKeepsEachGroupWhole() throws {
    var layout = try layout(groups: "Outside", "Inside")
    layout.put("yard", in: layout.groups[0].id)
    let before = layout.groups
    layout.moveGroups(fromOffsets: [0], toOffset: 2)
    #expect(layout.groups == [before[1], before[0]])
}

@Test func aMoveOfGroupsPastTheRowsNeverTraps() throws {
    var layout = try layout(groups: "Outside", "Inside")
    layout.moveGroups(fromOffsets: [0, 5], toOffset: 40)
    #expect(layout.groups.map(\.name) == ["Inside", "Outside"])
}

@Test func aCameraPutInAGroupIsInIt() throws {
    var layout = try layout(groups: "Outside")
    let id = layout.groups[0].id
    layout.put("yard", in: id)
    #expect(layout.isMember("yard", of: id) && !layout.isMember("front", of: id))
}

@Test func aCameraPutInAGroupTwiceIsInItOnce() throws {
    var layout = try layout(groups: "Outside")
    let id = layout.groups[0].id
    layout.put("yard", in: id)
    layout.put("yard", in: id)
    #expect(layout.group(id)?.cameras == ["yard"])
}

@Test func aCameraPutInAGroupStandsAfterTheOthers() throws {
    let (layout, id) = try layout(groupOf: "yard", "front", "porch")
    #expect(layout.group(id)?.cameras == ["yard", "front", "porch"])
}

@Test func aCameraPutInAGroupAgainKeepsItsPlace() throws {
    var (layout, id) = try layout(groupOf: "yard", "front")
    layout.put("yard", in: id)
    #expect(layout.group(id)?.cameras == ["yard", "front"])
}

@Test func aCameraTakenOutOfAGroupLeavesTheOthersInTheirOrder() throws {
    var (layout, id) = try layout(groupOf: "yard", "front", "porch")
    layout.take("front", from: id)
    #expect(layout.group(id)?.cameras == ["yard", "porch"])
}

@Test func aCameraPutBackInAGroupStandsLast() throws {
    var (layout, id) = try layout(groupOf: "yard", "front", "porch")
    layout.take("yard", from: id)
    layout.put("yard", in: id)
    #expect(layout.group(id)?.cameras == ["front", "porch", "yard"])
}

@Test func aCameraTakenOutOfAGroupIsNotInIt() throws {
    var layout = try layout(groups: "Outside")
    let id = layout.groups[0].id
    layout.put("yard", in: id)
    layout.put("front", in: id)
    layout.take("yard", from: id)
    #expect(!layout.isMember("yard", of: id) && layout.isMember("front", of: id))
}

@Test func aCameraMayBeInSeveralGroups() throws {
    var layout = try layout(groups: "Outside", "Night")
    for group in layout.groups {
        layout.put("yard", in: group.id)
    }
    layout.take("yard", from: layout.groups[0].id)
    #expect(layout.groups.map(\.cameras) == [[], ["yard"]])
}

@Test func aCameraIsInNoGroupThatTheLayoutLacks() throws {
    var layout = try layout(groups: "Outside")
    let before = layout
    let stranger = UUID()
    layout.put("yard", in: stranger)
    layout.take("yard", from: stranger)
    #expect(layout == before && !layout.isMember("yard", of: stranger))
}

@Test func aLayoutGivesAGroupByItsIdentity() throws {
    let layout = try layout(groups: "Outside", "Inside")
    #expect(layout.group(layout.groups[1].id) == layout.groups[1] && layout.group(UUID()) == nil)
}

@Test func theCamerasOfAGroupStandInTheOrderOfTheGroup() throws {
    var layout = try layout(order: ["porch", "yard"])
    let id = try layout.addGroup(named: "Outside")
    for camera in ["front", "porch", "yard"] {
        layout.put(camera, in: id)
    }
    let listed = cameras("gate", "yard", "front", "porch")
    #expect(ids(layout.cameras(of: id, among: listed)) == ["front", "porch", "yard"])
}

@Test func aCameraThatIsListedTwiceIsShownOnceInAGroup() throws {
    let (layout, id) = try layout(groupOf: "yard", "front")
    let listed = cameras("front", "yard", "front", "yard")
    #expect(ids(layout.cameras(of: id, among: listed)) == ["yard", "front"])
}

@Test func aCameraThatIsListedTwiceIsShownInAGroupAsItIsListedFirst() throws {
    let (layout, id) = try layout(groupOf: "front")
    let listed = [
        Camera(id: "front", name: "Front door", provisioned: true, hasAudio: true),
        Camera(id: "front", name: "Front", provisioned: false, hasAudio: false),
    ]
    #expect(layout.cameras(of: id, among: listed) == [listed[0]])
}

@Test func theCamerasOfAGroupAreGivenAsTheDaemonGaveThem() throws {
    let (layout, id) = try layout(groupOf: "front")
    let listed = [Camera(id: "front", name: "Front door", provisioned: true, hasAudio: true)]
    #expect(layout.cameras(of: id, among: listed) == listed)
}

@Test func theCamerasOfAGroupAreThoseThatTheDaemonLists() throws {
    var layout = try layout(groups: "Outside")
    let id = layout.groups[0].id
    layout.put("yard", in: id)
    layout.put("garage", in: id)
    #expect(ids(layout.cameras(of: id, among: cameras("front", "yard"))) == ["yard"])
    #expect(layout.isMember("garage", of: id))
}

@Test func aGroupThatTheLayoutLacksHasNoCamera() {
    #expect(CameraLayout().cameras(of: UUID(), among: cameras("front")).isEmpty)
}

// A move of the cameras of a group, in the shape that a list of SwiftUI reports it.

@Test func aMoveInAGroupPlacesItsCamerasAsAListOfSwiftUIDoes() throws {
    let listed = cameras("front", "yard", "porch", "gate")
    for subset in 0..<16 {
        for destination in 0...4 {
            var (layout, id) = try layout(groupOf: "gate", "front", "porch", "yard")
            layout.move(in: id, fromOffsets: offsets(subset), toOffset: destination, among: listed)
            var expected = ["gate", "front", "porch", "yard"]
            expected.move(fromOffsets: offsets(subset), toOffset: destination)
            #expect(
                ids(layout.cameras(of: id, among: listed)) == expected,
                "\(subset) to \(destination)")
        }
    }
}

@Test func aMoveInAGroupStoresTheOrderThatWasShown() throws {
    var (layout, id) = try layout(groupOf: "front", "yard", "porch")
    layout.move(in: id, fromOffsets: [2], toOffset: 0, among: cameras("porch", "yard", "front"))
    #expect(layout.group(id)?.cameras == ["porch", "front", "yard"])
}

@Test func aMoveInAGroupKeepsTheIdsOfAbsentCamerasWhereTheyStood() throws {
    var (layout, id) = try layout(groupOf: "front", "garage", "yard", "porch")
    // The rows are front, yard, porch: the last goes first.
    layout.move(in: id, fromOffsets: [2], toOffset: 0, among: cameras("front", "yard", "porch"))
    #expect(layout.group(id)?.cameras == ["porch", "garage", "front", "yard"])
}

@Test func aMoveInAGroupCountsTheRowsThatAreShown() throws {
    var (layout, id) = try layout(groupOf: "garage", "front", "shed", "yard", "porch")
    let present = cameras("yard", "front", "porch", "gate")
    // The rows are front, yard, porch: the first two go last.
    layout.move(in: id, fromOffsets: [0, 1], toOffset: 3, among: present)
    #expect(ids(layout.cameras(of: id, among: present)) == ["porch", "front", "yard"])
    #expect(layout.group(id)?.cameras == ["garage", "porch", "shed", "front", "yard"])
}

@Test func anOffsetPastTheRowsOfAGroupMovesNothing() throws {
    var (layout, id) = try layout(groupOf: "front", "yard")
    layout.move(in: id, fromOffsets: [7], toOffset: 0, among: cameras("front", "yard"))
    #expect(layout.group(id)?.cameras == ["front", "yard"])
}

@Test func aDestinationPastTheRowsOfAGroupIsTheEnd() throws {
    var (layout, id) = try layout(groupOf: "front", "yard", "porch")
    layout.move(in: id, fromOffsets: [0], toOffset: 9, among: cameras("front", "yard", "porch"))
    #expect(layout.group(id)?.cameras == ["yard", "porch", "front"])
}

@Test func aDestinationBeforeTheRowsOfAGroupIsTheStart() throws {
    var (layout, id) = try layout(groupOf: "front", "yard", "porch")
    layout.move(in: id, fromOffsets: [2], toOffset: -3, among: cameras("front", "yard", "porch"))
    #expect(layout.group(id)?.cameras == ["porch", "front", "yard"])
}

@Test func aMoveInAGroupThatTheLayoutLacksChangesNothing() throws {
    var (layout, _) = try layout(groupOf: "front", "yard")
    let before = layout
    layout.move(in: UUID(), fromOffsets: [1], toOffset: 0, among: cameras("front", "yard"))
    #expect(layout == before)
}

@Test func aMoveInAGroupLeavesTheOtherGroupsInTheirOrder() throws {
    var (layout, first) = try layout(groupOf: "front", "yard")
    let id = try layout.addGroup(named: "Night")
    layout.put("front", in: id)
    layout.put("yard", in: id)
    layout.move(in: id, fromOffsets: [1], toOffset: 0, among: cameras("front", "yard"))
    #expect(layout.group(id)?.cameras == ["yard", "front"])
    #expect(layout.group(first)?.cameras == ["front", "yard"])
}

@Test func aMoveInAGroupLeavesTheOrderOfTheGrid() throws {
    var layout = try layout(order: ["porch", "front"])
    let id = try layout.addGroup(named: "Outside")
    let listed = cameras("front", "yard", "porch")
    for camera in listed {
        layout.put(camera.id, in: id)
    }
    layout.move(in: id, fromOffsets: [2], toOffset: 0, among: listed)
    #expect(layout.order == ["porch", "front"])
    #expect(ids(layout.ordered(listed)) == ["porch", "front", "yard"])
}

@Test func aMoveInTheGridLeavesTheOrderOfEachGroup() throws {
    var (layout, id) = try layout(groupOf: "yard", "front", "porch")
    let listed = cameras("front", "yard", "porch")
    layout.move(fromOffsets: [2], toOffset: 0, among: listed)
    #expect(ids(layout.ordered(listed)) == ["porch", "front", "yard"])
    #expect(layout.group(id)?.cameras == ["yard", "front", "porch"])
    #expect(ids(layout.cameras(of: id, among: listed)) == ["yard", "front", "porch"])
}

// The stream that the view of a group plays.

@Test func theMostMainStreamsOfAGroupAreFour() {
    #expect(CameraLayout.mostMainStreams == 4)
}

@Test(arguments: [(0, StreamKind.main), (1, .main), (4, .main), (5, .sub), (16, .sub)])
func aViewOfFewCamerasPlaysTheirMainStreams(count: Int, kind: StreamKind) {
    #expect(CameraLayout.stream(showing: count) == kind)
}

@Test func aGroupThatShowsFourCamerasPlaysTheirMainStreams() throws {
    var layout = try layout(groups: "Outside")
    let id = layout.groups[0].id
    let listed = cameras("front", "yard", "porch", "gate", "drive")
    for camera in listed.prefix(4) {
        layout.put(camera.id, in: id)
    }
    #expect(layout.stream(of: id, among: listed) == .main)
}

@Test func aGroupThatShowsFiveCamerasPlaysTheirSubStreams() throws {
    var layout = try layout(groups: "Outside")
    let id = layout.groups[0].id
    let listed = cameras("front", "yard", "porch", "gate", "drive")
    for camera in listed {
        layout.put(camera.id, in: id)
    }
    #expect(layout.stream(of: id, among: listed) == .sub)
}

@Test func aCameraThatTheDaemonDoesNotListCountsForNoStream() throws {
    var layout = try layout(groups: "Outside")
    let id = layout.groups[0].id
    let listed = cameras("front", "yard", "porch", "gate")
    for camera in ids(listed) + ["garage", "shed"] {
        layout.put(camera, in: id)
    }
    #expect(layout.stream(of: id, among: listed) == .main)
}

// The stored form.

/// A layout in the second stored form, with its keys in the order of the alphabet. The
/// cameras of a group stand in the order of the group.
private let secondForm =
    #"{"groups":[{"cameras":["yard","porch"],"id":"6F1C7A52-3B0E-4D7C-9A41-0C5E2B8D9F10","#
    + #""name":"Outside"},{"cameras":[],"id":"0A9B8C7D-6E5F-4A3B-8C2D-1E0F9A8B7C6D","#
    + #""name":"Night"}],"order":["yard","front","porch"],"version":2}"#

/// The same layout in the first stored form, which listed the cameras of a group sorted and
/// showed them in the order of the grid.
private let firstForm =
    #"{"groups":[{"cameras":["porch","yard"],"id":"6F1C7A52-3B0E-4D7C-9A41-0C5E2B8D9F10","#
    + #""name":"Outside"},{"cameras":[],"id":"0A9B8C7D-6E5F-4A3B-8C2D-1E0F9A8B7C6D","#
    + #""name":"Night"}],"order":["yard","front","porch"],"version":1}"#

@Test func aLayoutReadsItsSecondStoredForm() throws {
    let layout = CameraLayout(stored: Data(secondForm.utf8))
    let outside = try #require(UUID(uuidString: "6F1C7A52-3B0E-4D7C-9A41-0C5E2B8D9F10"))
    #expect(layout.order == ["yard", "front", "porch"])
    #expect(layout.groups.map(\.name) == ["Outside", "Night"])
    #expect(layout.groups.map(\.cameras) == [["yard", "porch"], []])
    #expect(layout.groups.first?.id == outside)
}

@Test func aLayoutIsStoredInItsSecondForm() {
    let layout = CameraLayout(stored: Data(secondForm.utf8))
    #expect(String(decoding: layout.stored(), as: UTF8.self) == secondForm)
}

@Test func aGroupOfTheSecondStoredFormKeepsItsOrderApartFromTheOrderOfTheGrid() {
    let stored =
        #"{"groups":[{"cameras":["porch","front","yard"],"#
        + #""id":"6F1C7A52-3B0E-4D7C-9A41-0C5E2B8D9F10","name":"Outside"}],"#
        + #""order":["yard","front","porch"],"version":2}"#
    let layout = CameraLayout(stored: Data(stored.utf8))
    #expect(layout.groups.map(\.cameras) == [["porch", "front", "yard"]])
    #expect(layout.order == ["yard", "front", "porch"])
}

@Test func aGroupIsStoredWithItsCamerasInTheOrderOfTheGroup() throws {
    let (layout, _) = try layout(groupOf: "yard", "front", "porch")
    let object = try JSONSerialization.jsonObject(with: layout.stored()) as? [String: Any]
    let groups = object?["groups"] as? [[String: Any]]
    #expect(groups?.first?["cameras"] as? [String] == ["yard", "front", "porch"])
}

@Test func anEmptyLayoutIsStoredWithItsVersion() {
    let stored = String(decoding: CameraLayout().stored(), as: UTF8.self)
    #expect(stored == #"{"groups":[],"order":[],"version":2}"#)
}

// The first stored form, which a device may hold.

@Test func aLayoutReadsItsFirstStoredForm() throws {
    let layout = CameraLayout(stored: Data(firstForm.utf8))
    let outside = try #require(UUID(uuidString: "6F1C7A52-3B0E-4D7C-9A41-0C5E2B8D9F10"))
    #expect(layout.order == ["yard", "front", "porch"])
    #expect(layout.groups.map(\.name) == ["Outside", "Night"])
    #expect(layout.groups.first?.id == outside)
}

@Test func aGroupOfTheFirstStoredFormHasItsCamerasInTheOrderOfTheGrid() {
    let layout = CameraLayout(stored: Data(firstForm.utf8))
    #expect(layout.groups.map(\.cameras) == [["yard", "porch"], []])
}

@Test func aGroupOfTheFirstStoredFormPutsTheCamerasThatTheOrderLacksLast() throws {
    let stored =
        #"{"groups":[{"cameras":["garage","porch","shed","yard"],"#
        + #""id":"6F1C7A52-3B0E-4D7C-9A41-0C5E2B8D9F10","name":"Outside"}],"#
        + #""order":["yard","front","porch"],"version":1}"#
    let layout = CameraLayout(stored: Data(stored.utf8))
    #expect(layout.groups.map(\.cameras) == [["yard", "porch", "garage", "shed"]])
}

@Test func aGroupOfTheFirstStoredFormShowsItsCamerasAsItDid() throws {
    let layout = CameraLayout(stored: Data(firstForm.utf8))
    let id = try #require(layout.groups.first?.id)
    let listed = cameras("front", "porch", "yard")
    #expect(ids(layout.cameras(of: id, among: listed)) == ["yard", "porch"])
}

@Test func aLayoutOfTheFirstStoredFormIsStoredInTheSecond() {
    let layout = CameraLayout(stored: Data(firstForm.utf8))
    #expect(String(decoding: layout.stored(), as: UTF8.self) == secondForm)
}

@Test func aLayoutOfTheFirstStoredFormEqualsTheSameLayoutOfTheSecond() {
    #expect(
        CameraLayout(stored: Data(firstForm.utf8)) == CameraLayout(stored: Data(secondForm.utf8)))
}

@Test func aStoredLayoutDecodesEqual() throws {
    var layout = try layout(groups: "Outside", "Night")
    layout.put("yard", in: layout.groups[0].id)
    layout.put("porch", in: layout.groups[0].id)
    layout.put("front", in: layout.groups[0].id)
    layout.move(fromOffsets: [1], toOffset: 0, among: cameras("front", "yard", "porch"))
    #expect(CameraLayout(stored: layout.stored()) == layout)
}

@Test func aLayoutCodesThroughAnyCoderEqual() throws {
    var layout = try layout(groups: "Outside")
    layout.put("yard", in: layout.groups[0].id)
    let coded = try PropertyListEncoder().encode(layout)
    #expect(try PropertyListDecoder().decode(CameraLayout.self, from: coded) == layout)
}

@Test(arguments: [
    "",
    "not a layout",
    "[]",
    "null",
    "7",
    #"{"version":2}"#,
    #"{"order":[],"groups":[]}"#,
    #"{"version":"2","order":[],"groups":[]}"#,
    #"{"version":2,"order":"front","groups":[]}"#,
    #"{"version":2,"order":[1,2],"groups":[]}"#,
    #"{"version":2,"order":[],"groups":{}}"#,
    #"{"version":2,"order":[],"groups":[{"name":"Outside","cameras":[]}]}"#,
    #"{"version":2,"order":[],"groups":[{"id":"no id","name":"Outside","cameras":[]}]}"#,
    #"{"version":2,"order":[],"groups":[{"id":"6F1C7A52-3B0E-4D7C-9A41-0C5E2B8D9F10"}]}"#,
    #"{"version":2,"order":[],"groups":[{"cameras":["porch","#,
    String(repeating: "[", count: 100_000),
])
func aMalformedStoredLayoutIsEmpty(stored: String) {
    #expect(CameraLayout(stored: Data(stored.utf8)) == CameraLayout())
}

@Test(arguments: [0, 3, -1, 1_000_000])
func aStoredLayoutOfAnotherVersionIsEmpty(version: Int) {
    let stored = #"{"version":\#(version),"order":["front"],"groups":[]}"#
    #expect(CameraLayout(stored: Data(stored.utf8)) == CameraLayout())
}

@Test func storedBytesThatAreNoTextAreAnEmptyLayout() {
    #expect(CameraLayout(stored: Data([0xff, 0xfe, 0x00, 0x80])) == CameraLayout())
}

/// A stored group with `name` and `cameras`, whose id ends in `tail`.
private func group(_ name: String, _ tail: Int = 0, cameras: String = "") -> String {
    #"{"id":"6F1C7A52-3B0E-4D7C-9A41-0C5E2B8D9F1\#(tail)","name":"\#(name)","#
        + #""cameras":[\#(cameras)]}"#
}

/// The stored forms of version V that break a rule of the layout.
private let ruleBreakers = [
    #"{"version":V,"order":["front","yard","front"],"groups":[]}"#,
    #"{"version":V,"order":[],"groups":[\#(group("Outside")),\#(group("Inside"))]}"#,
    #"{"version":V,"order":[],"groups":[\#(group("Outside", 0)),\#(group("OUTSIDE", 1))]}"#,
    #"{"version":V,"order":[],"groups":[\#(group(""))]}"#,
    #"{"version":V,"order":[],"groups":[\#(group(" Outside"))]}"#,
    #"{"version":V,"order":[],"groups":["#
        + #"\#(group("Outside", cameras: #""yard","front","yard""#))]}"#,
]

@Test(arguments: ruleBreakers, [1, 2])
func aStoredLayoutThatBreaksARuleOfTheLayoutIsEmpty(stored: String, version: Int) {
    let stored = stored.replacingOccurrences(
        of: #""version":V"#, with: #""version":\#(version)"#)
    #expect(CameraLayout(stored: Data(stored.utf8)) == CameraLayout())
}

@Test(arguments: [1, 2])
func aStoredLayoutThatKeepsTheRulesIsRead(version: Int) {
    let stored =
        #"{"version":\#(version),"order":[],"groups":["#
        + #"\#(group("Outside", 0, cameras: #""yard","front""#)),\#(group("Inside", 1))]}"#
    let layout = CameraLayout(stored: Data(stored.utf8))
    #expect(layout.groups.map(\.name) == ["Outside", "Inside"])
    #expect(layout.groups.first?.cameras.sorted() == ["front", "yard"])
}
