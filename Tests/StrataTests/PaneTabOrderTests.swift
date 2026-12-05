import Testing
@testable import Strata

struct PaneTabOrderTests {
    @Test func aNewTabOpensRightAfterTheOneOnShow() {
        #expect(PaneTabOrder.insertion(afterShown: 0) == 1)
        #expect(PaneTabOrder.insertion(afterShown: 4) == 5)
    }

    @Test func closingTheTabOnShowShowsItsRightNeighbourElseTheLeftOne() {
        #expect(PaneTabOrder.shownAfterClosing(1, shown: 1, count: 3) == 1)
        #expect(PaneTabOrder.shownAfterClosing(2, shown: 2, count: 3) == 1)
    }

    @Test func closingAnotherTabKeepsTheSameTabOnShow() {
        #expect(PaneTabOrder.shownAfterClosing(0, shown: 2, count: 3) == 1)
        #expect(PaneTabOrder.shownAfterClosing(2, shown: 0, count: 3) == 0)
    }

    @Test func aSidesOnlyTabOrAnIndexOutOfRangeCannotBeClosed() {
        #expect(PaneTabOrder.shownAfterClosing(0, shown: 0, count: 1) == nil)
        #expect(PaneTabOrder.shownAfterClosing(3, shown: 0, count: 3) == nil)
        #expect(PaneTabOrder.shownAfterClosing(-1, shown: 0, count: 3) == nil)
    }

    @Test func reorderingNeverChangesWhichTabIsOnShow() {
        #expect(PaneTabOrder.shownAfterMoving(from: 0, to: 2, shown: 0, count: 3) == 2)
        #expect(PaneTabOrder.shownAfterMoving(from: 0, to: 2, shown: 1, count: 3) == 0)
        #expect(PaneTabOrder.shownAfterMoving(from: 2, to: 0, shown: 1, count: 3) == 2)
        #expect(PaneTabOrder.shownAfterMoving(from: 1, to: 1, shown: 0, count: 3) == 0)
    }

    @Test func movingOutOfRangeChangesNothing() {
        #expect(PaneTabOrder.shownAfterMoving(from: 3, to: 0, shown: 0, count: 3) == nil)
        #expect(PaneTabOrder.shownAfterMoving(from: -1, to: 0, shown: 0, count: 3) == nil)
        #expect(PaneTabOrder.shownAfterMoving(from: 0, to: 3, shown: 0, count: 3) == nil)
        #expect(PaneTabOrder.shownAfterMoving(from: 0, to: -1, shown: 0, count: 3) == nil)
    }

    @Test func aDropPositionStaysWithinTheList() {
        #expect(PaneTabOrder.clamped(-1, count: 2) == 0)
        #expect(PaneTabOrder.clamped(9, count: 2) == 2)
        #expect(PaneTabOrder.clamped(1, count: 2) == 1)
    }
}
