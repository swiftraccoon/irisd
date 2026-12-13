import CoreGraphics
import IrisKit
import Testing

@Test func aDragOnTheBarThatMovesAlongItSeeks() {
    #expect(TimelineTouch.seeks(movedBy: CGSize(width: 120, height: 0)))
    #expect(TimelineTouch.seeks(movedBy: CGSize(width: -120, height: 0)))
}

@Test func aDragOnTheBarThatMovesUpOrDownDoesNotSeek() {
    #expect(!TimelineTouch.seeks(movedBy: CGSize(width: 0, height: 120)))
    #expect(!TimelineTouch.seeks(movedBy: CGSize(width: 0, height: -120)))
}

@Test func aSlantedDragOnTheBarSeeksWhenItMovesAtLeastAsFarAlong() {
    #expect(TimelineTouch.seeks(movedBy: CGSize(width: 60, height: 60)))
    #expect(TimelineTouch.seeks(movedBy: CGSize(width: -80, height: 60)))
    #expect(!TimelineTouch.seeks(movedBy: CGSize(width: 59, height: 60)))
    #expect(!TimelineTouch.seeks(movedBy: CGSize(width: -59, height: -60)))
}

@Test func aDragOnTheBarStartsNoSoonerThanAColumnThatScrollsAllows() {
    // By touch on a simulator, a drag taken at 10 points kept the column from scrolling.
    #expect(TimelineTouch.dragStart >= 20)
}
