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

    func testCompactSizes() {
        XCTAssertEqual(ConstraintRailLayout.rowPitch, 40)
        XCTAssertLessThanOrEqual(ConstraintRailLayout.cellHeight, 36)
        XCTAssertLessThanOrEqual(ConstraintRailLayout.glyphSize, 24)
        // fixedHeight is railHeight's chrome plus the held-back middle divider.
        XCTAssertEqual(ConstraintRailLayout.fixedHeight,
                       ConstraintRailLayout.railHeight(visible: 0) + ConstraintRailLayout.middleDivider)
        // Crossing the divider after the common rows adds it once.
        let common = ConstraintRailLayout.commonCount
        XCTAssertEqual(ConstraintRailLayout.railHeight(visible: common + 2) - ConstraintRailLayout.railHeight(visible: common),
                       2 * ConstraintRailLayout.rowPitch + ConstraintRailLayout.middleDivider)
    }

    /// Every row the split shows fits under the view cube (trailing side).
    func testTrailingRailStartsBelowViewCube() {
        let top = ConstraintRailLayout.topInset(onTrailingSide: true)
        XCTAssertGreaterThanOrEqual(top, OrientationCube.rect(in: CGSize(width: 1180, height: 820)).maxY)
        XCTAssertEqual(ConstraintRailLayout.topInset(onTrailingSide: false), 72)
        let available: CGFloat = 820 - top - 80
        let split = ConstraintRailLayout.split(rowCount: 14, available: available)
        XCTAssertLessThanOrEqual(ConstraintRailLayout.railHeight(visible: split.visible), available)
    }
}

final class SketchRailLayoutTests: XCTestCase {
    // Polygon lives in the More column (first row), not among the draw tools.
    private let draw = ["Line", "Spline", "Rect", "Circle", "Ellipse"]
    private let more = ["Polygon", "Text", "Offset", "Project", "Mirror", "Symbol"]

    func testDefaultLayout() {
        let s = SketchRailLayout.split(draw: draw, more: more, visibleDraw: 5, active: nil)
        XCTAssertEqual(s, .init(rail: draw, more: more))
    }

    func testMainToolActiveKeepsDefault() {
        let s = SketchRailLayout.split(draw: draw, more: more, visibleDraw: 5, active: "Circle")
        XCTAssertEqual(s, .init(rail: draw, more: more))
    }

    func testMoreToolSwapsIntoLastSlot() {
        let s = SketchRailLayout.split(draw: draw, more: more, visibleDraw: 5, active: "Project")
        XCTAssertEqual(s.rail, ["Line", "Spline", "Rect", "Circle", "Project"])
        XCTAssertEqual(s.more, ["Polygon", "Text", "Offset", "Ellipse", "Mirror", "Symbol"])
    }

    func testArmedPolygonSwapsOntoTheRail() {
        let s = SketchRailLayout.split(draw: draw, more: more, visibleDraw: 5, active: "Polygon")
        XCTAssertEqual(s.rail, ["Line", "Spline", "Rect", "Circle", "Polygon"])
        XCTAssertEqual(s.more, ["Ellipse", "Text", "Offset", "Project", "Mirror", "Symbol"])
    }

    func testSwitchingBetweenMoreToolsReusesTheSameSlot() {
        let a = SketchRailLayout.split(draw: draw, more: more, visibleDraw: 5, active: "Text")
        let b = SketchRailLayout.split(draw: draw, more: more, visibleDraw: 5, active: "Symbol")
        XCTAssertEqual(a.rail.last, "Text")
        XCTAssertEqual(b.rail.last, "Symbol")
        XCTAssertEqual(b.more, ["Polygon", "Text", "Offset", "Project", "Mirror", "Ellipse"])
        XCTAssertEqual(Array(b.rail.prefix(4)), Array(draw.prefix(4)))
    }

    func testCompactFoldsTrailingDrawToolsAndSwapsLastShown() {
        let s = SketchRailLayout.split(draw: draw, more: more, visibleDraw: 3, active: nil)
        XCTAssertEqual(s.rail, ["Line", "Spline", "Rect"])
        XCTAssertEqual(s.more, ["Circle", "Ellipse"] + more)
        let t = SketchRailLayout.split(draw: draw, more: more, visibleDraw: 3, active: "Polygon")
        XCTAssertEqual(t.rail, ["Line", "Spline", "Polygon"])
        XCTAssertEqual(t.more, ["Circle", "Ellipse", "Rect"] + more.dropFirst())
    }

    /// Four pinned rows now: Exit, the Sketch button, More and Construct.
    func testVisibleDrawCount() {
        XCTAssertEqual(SketchRailLayout.pinnedRows, 4)
        XCTAssertEqual(SketchRailLayout.visibleDrawCount(drawCount: 5, available: 0, rowPitch: 50, fixedHeight: 40), 5)
        XCTAssertEqual(SketchRailLayout.visibleDrawCount(drawCount: 5, available: 9 * 50 + 40, rowPitch: 50, fixedHeight: 40), 5)
        XCTAssertEqual(SketchRailLayout.visibleDrawCount(drawCount: 5, available: 7 * 50 + 40, rowPitch: 50, fixedHeight: 40), 3)
        XCTAssertEqual(SketchRailLayout.visibleDrawCount(drawCount: 5, available: 60, rowPitch: 50, fixedHeight: 40), 1)
    }
}

final class ModifyRailLayoutTests: XCTestCase {
    private let rows = ["Extrude", "OffsetFace", "Revolve", "Sweep", "Loft",
                        "Chamfer", "Fillet", "Shell", "ReplaceFace", "DeleteFace", "Imprint",
                        "Union", "Subtract", "Intersect"]
    private let pitch: CGFloat = 50
    private let fixed: CGFloat = 71

    private func height(rows n: Int) -> CGFloat {
        CGFloat(n) * pitch + fixed + 2 * ModifyRailLayout.verticalMargin
    }

    func testUnknownHeightShowsAll() {
        let s = ModifyRailLayout.split(rows: rows, available: 0, active: nil, rowPitch: pitch, fixedHeight: fixed)
        XCTAssertEqual(s.rail, rows)
        XCTAssertFalse(s.showsMore)
    }

    func testEverythingFitsHasNoMore() {
        let s = ModifyRailLayout.split(rows: rows, available: height(rows: 14), active: "Chamfer",
                                       rowPitch: pitch, fixedHeight: fixed)
        XCTAssertEqual(s.rail, rows)
        XCTAssertEqual(s.more, [])
    }

    func testOverflowReservesTheMoreSlot() {
        // Ten slots: nine tools and More.
        let s = ModifyRailLayout.split(rows: rows, available: height(rows: 10), active: nil,
                                       rowPitch: pitch, fixedHeight: fixed)
        XCTAssertEqual(s.rail, Array(rows.prefix(9)))
        XCTAssertEqual(s.more, Array(rows.dropFirst(9)))
        XCTAssertTrue(s.showsMore)
        XCTAssertLessThanOrEqual(ModifyRailLayout.railHeight(s, rowPitch: pitch, fixedHeight: fixed),
                                 height(rows: 10) - 2 * ModifyRailLayout.verticalMargin)
    }

    func testMarginsAreHeldBack() {
        // Without the margins all fourteen rows would fit.
        let tight = CGFloat(14) * pitch + fixed
        let s = ModifyRailLayout.split(rows: rows, available: tight, active: nil,
                                       rowPitch: pitch, fixedHeight: fixed)
        XCTAssertTrue(s.showsMore)
        XCTAssertLessThanOrEqual(ModifyRailLayout.railHeight(s, rowPitch: pitch, fixedHeight: fixed),
                                 tight - 2 * ModifyRailLayout.verticalMargin)
    }

    func testActiveToolSwapsIntoTheLastRailSlot() {
        let s = ModifyRailLayout.split(rows: rows, available: height(rows: 10), active: "Subtract",
                                       rowPitch: pitch, fixedHeight: fixed)
        XCTAssertEqual(s.rail.last, "Subtract")
        XCTAssertEqual(s.rail.count, 9)
        XCTAssertTrue(s.more.contains("ReplaceFace"))
        XCTAssertFalse(s.more.contains("Subtract"))
        XCTAssertEqual(Set(s.rail + s.more), Set(rows))
    }

    func testActiveOnTheRailStaysPut() {
        let s = ModifyRailLayout.split(rows: rows, available: height(rows: 10), active: "Revolve",
                                       rowPitch: pitch, fixedHeight: fixed)
        XCTAssertEqual(s.rail, Array(rows.prefix(9)))
    }

    func testTinyHeightKeepsOneToolRow() {
        let s = ModifyRailLayout.split(rows: rows, available: 40, active: "Union",
                                       rowPitch: pitch, fixedHeight: fixed)
        XCTAssertEqual(s.rail, ["Union"])
        XCTAssertEqual(s.more.count, rows.count - 1)
    }

    func testSingleRowNeverMovesIntoMore() {
        let s = ModifyRailLayout.split(rows: ["Extrude"], available: 40, active: nil,
                                       rowPitch: pitch, fixedHeight: fixed)
        XCTAssertEqual(s.rail, ["Extrude"])
        XCTAssertFalse(s.showsMore)
    }
}

final class ReferenceMenuLayoutTests: XCTestCase {
    /// The main rail: Sketch, Modify, Transform, Reference, Measure.
    private func fits(_ available: CGFloat, dividers: Int = 0) -> Bool {
        ReferenceMenuLayout.fitsBelow(row: 3 + dividers, of: 5 + dividers, available: available,
                                      rowPitch: 50,
                                      railDividers: dividers, dividerPitch: 19)
    }

    func testFitsOnlyWithRoomBelowReference() {
        // Plane's seven constructions, for Axis too: a 471 pt column, 24 pt
        // below the middle.
        XCTAssertEqual(ReferenceMenuLayout.longestList, PlaneConstruction.allCases.count)
        XCTAssertTrue(fits(990))
        XCTAssertTrue(fits(2 * (471 + 24)))
        XCTAssertFalse(fits(2 * (471 + 24) - 1))
        XCTAssertTrue(fits(0), "unknown height")
    }

    func testCancelSelectionPushesReferenceDown() {
        XCTAssertFalse(fits(990, dividers: 1))
    }

    func testShortWindowMovesTheRestIntoMore() {
        let rows = PlaneConstruction.allCases.map(\.rawValue)
        XCTAssertFalse(ReferenceMenuLayout.split(rows: rows, available: 352, active: nil, rowPitch: 50).showsMore)
        let short = ReferenceMenuLayout.split(rows: rows, available: 351, active: "parallelToFaceAtPoint", rowPitch: 50)
        XCTAssertEqual(short.rail.count, 5)
        XCTAssertEqual(short.rail.last, "parallelToFaceAtPoint")
        XCTAssertEqual(Set(short.rail + short.more), Set(rows))
    }
}
