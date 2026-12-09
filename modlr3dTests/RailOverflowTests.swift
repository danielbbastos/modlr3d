import XCTest
@testable import modlr3d

final class RailOverflowTests: XCTestCase {
    func testAllFitShowsEverything() {
        XCTAssertEqual(RailOverflow.visibleCount(total: 14, available: 1000, rowPitch: 50, fixedHeight: 21), 14)
    }

    func testExactFitShowsEverything() {
        XCTAssertEqual(RailOverflow.visibleCount(total: 14, available: 14 * 50 + 21, rowPitch: 50, fixedHeight: 21), 14)
    }

    func testOneShortReservesTheMoreSlot() {
        // 13 rows fit; one slot goes to More, so 12 tools stay visible.
        XCTAssertEqual(RailOverflow.visibleCount(total: 14, available: 14 * 50 + 20, rowPitch: 50, fixedHeight: 21), 12)
    }

    func testTinyHeightNeverNegative() {
        XCTAssertEqual(RailOverflow.visibleCount(total: 14, available: 0, rowPitch: 50, fixedHeight: 21), 0)
        XCTAssertEqual(RailOverflow.visibleCount(total: 14, available: 60, rowPitch: 50, fixedHeight: 21), 0)
    }
}

final class ConstraintRailLayoutTests: XCTestCase {
    func testUnknownHeightShowsAll() {
        let s = ConstraintRailLayout.split(rowCount: 10, available: 0)
        XCTAssertEqual(s, .init(visible: 10, showsMiddleDivider: true))
    }

    func testTightHeightKeepsLeadingRowsAndDropsMiddleDivider() {
        let avail = ConstraintRailLayout.fixedHeight + 5 * ConstraintRailLayout.rowPitch + 3
        let s = ConstraintRailLayout.split(rowCount: 10, available: avail)
        XCTAssertEqual(s, .init(visible: 5, showsMiddleDivider: false))
    }

    func testTinyHeightShowsNoRows() {
        XCTAssertEqual(ConstraintRailLayout.split(rowCount: 9, available: 10).visible, 0)
    }

    func testRailHeightGrowsWithRows() {
        XCTAssertLessThan(ConstraintRailLayout.railHeight(visible: 3), ConstraintRailLayout.railHeight(visible: 9))
    }
}
