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

final class SketchRailLayoutTests: XCTestCase {
    private let draw = ["Line", "Spline", "Rect", "Circle", "Ellipse", "Polygon"]
    private let more = ["Text", "Offset", "Project", "Mirror", "Symbol"]

    func testDefaultLayout() {
        let s = SketchRailLayout.split(draw: draw, more: more, visibleDraw: 6, active: nil)
        XCTAssertEqual(s, .init(rail: draw, more: more))
    }

    func testMainToolActiveKeepsDefault() {
        let s = SketchRailLayout.split(draw: draw, more: more, visibleDraw: 6, active: "Circle")
        XCTAssertEqual(s, .init(rail: draw, more: more))
    }

    func testMoreToolSwapsIntoLastSlot() {
        let s = SketchRailLayout.split(draw: draw, more: more, visibleDraw: 6, active: "Project")
        XCTAssertEqual(s.rail, ["Line", "Spline", "Rect", "Circle", "Ellipse", "Project"])
        XCTAssertEqual(s.more, ["Text", "Offset", "Polygon", "Mirror", "Symbol"])
    }

    func testSwitchingBetweenMoreToolsReusesTheSameSlot() {
        let a = SketchRailLayout.split(draw: draw, more: more, visibleDraw: 6, active: "Text")
        let b = SketchRailLayout.split(draw: draw, more: more, visibleDraw: 6, active: "Symbol")
        XCTAssertEqual(a.rail.last, "Text")
        XCTAssertEqual(b.rail.last, "Symbol")
        XCTAssertEqual(b.more, ["Text", "Offset", "Project", "Mirror", "Polygon"])
        XCTAssertEqual(Array(b.rail.prefix(5)), Array(draw.prefix(5)))
    }

    func testCompactFoldsTrailingDrawToolsAndSwapsLastShown() {
        let s = SketchRailLayout.split(draw: draw, more: more, visibleDraw: 4, active: nil)
        XCTAssertEqual(s.rail, ["Line", "Spline", "Rect", "Circle"])
        XCTAssertEqual(s.more, ["Ellipse", "Polygon"] + more)
        let t = SketchRailLayout.split(draw: draw, more: more, visibleDraw: 4, active: "Polygon")
        XCTAssertEqual(t.rail, ["Line", "Spline", "Rect", "Polygon"])
        XCTAssertEqual(t.more, ["Ellipse", "Circle"] + more)
    }

    func testVisibleDrawCount() {
        XCTAssertEqual(SketchRailLayout.visibleDrawCount(drawCount: 6, available: 0, rowPitch: 50, fixedHeight: 21), 6)
        XCTAssertEqual(SketchRailLayout.visibleDrawCount(drawCount: 6, available: 9 * 50 + 21, rowPitch: 50, fixedHeight: 21), 6)
        XCTAssertEqual(SketchRailLayout.visibleDrawCount(drawCount: 6, available: 7 * 50 + 21, rowPitch: 50, fixedHeight: 21), 4)
        XCTAssertEqual(SketchRailLayout.visibleDrawCount(drawCount: 6, available: 60, rowPitch: 50, fixedHeight: 21), 1)
    }
}
