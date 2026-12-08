import XCTest
@testable import modlr3d

/// The rail label beside each sketch tool: its name, plus the current
/// submode for Line/Arc, Spline and Rectangle.
final class SketchToolIconKindTests: XCTestCase {
    func testSubmodeToolsShowTheirCurrentMode() {
        XCTAssertEqual(SketchToolIconKind.lineArc(.automatic).railTitle, L("Line"))
        XCTAssertEqual(SketchToolIconKind.lineArc(.automatic).modeTitle, LineArcMode.automatic.title)
        XCTAssertEqual(SketchToolIconKind.lineArc(.arc).modeTitle, LineArcMode.arc.title)
        XCTAssertEqual(SketchToolIconKind.spline(.fit).railTitle, L("Spline"))
        XCTAssertEqual(SketchToolIconKind.spline(.control).modeTitle, SplineType.control.title)
        XCTAssertEqual(SketchToolIconKind.rectangle(.center).railTitle, L("Rectangle"))
        XCTAssertEqual(SketchToolIconKind.rectangle(.center).modeTitle, RectangleType.center.title)
        XCTAssertEqual(SketchToolIconKind.rectangle(.threePoint).modeTitle, RectangleType.threePoint.title)
    }

    func testSingleModeToolsHaveNoModeLine() {
        for kind in [SketchToolIconKind.circle, .ellipse, .polygon, .mirror, .symbol, .delete] {
            XCTAssertNil(kind.modeTitle)
            XCTAssertFalse(kind.railTitle.isEmpty)
        }
    }

    func testRailActionKindsUseTheirToolNames() {
        XCTAssertEqual(SketchToolIconKind.mirror.railTitle, L("Mirror"))
        XCTAssertEqual(SketchToolIconKind.symbol.railTitle, L("Symbol"))
        XCTAssertEqual(SketchToolIconKind.delete.railTitle, L("Delete"))
        XCTAssertEqual(SketchToolIconKind.offsetEdge.railTitle, L("Offset Edge"))
        XCTAssertEqual(SketchToolIconKind.project.railTitle, L("Project"))
        XCTAssertNil(SketchToolIconKind.offsetEdge.modeTitle)
    }
}
