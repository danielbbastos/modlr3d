import XCTest
import SwiftUI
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

    func testNewRailKindsHaveTitlesAndNoModeLine() {
        let expected: [(SketchToolIconKind, String)] = [
            (.exitSketch, "Exit Sketch"), (.normalToSketch, "Normal to Sketch"), (.more, "More"),
            (.construct, "Construct"),
            (.dimension, "Dimension"), (.disconnect, "Disconnect"),
        ]
        for (kind, title) in expected {
            XCTAssertEqual(kind.railTitle, title)
            XCTAssertNil(kind.modeTitle)
        }
    }

    func testConstraintKindsTitles() {
        let expected: [(SketchConstraintKind, String)] = [
            (.coincident, "Coincident"), (.horizontal, "Horizontal"), (.vertical, "Vertical"),
            (.parallel, "Parallel"), (.perpendicular, "Perpendicular"), (.tangent, "Tangent"),
            (.fixed, "Lock"), (.equalLength, "Equal Length"), (.equalRadius, "Equal Radius"),
            (.concentric, "Concentric"), (.midpoint, "Midpoint"), (.symmetric, "Symmetric"),
            (.colinear, "Collinear"),
        ]
        for (kind, title) in expected {
            XCTAssertEqual(SketchToolIconKind.constraint(kind).railTitle, title)
            XCTAssertNil(SketchToolIconKind.constraint(kind).modeTitle)
        }
    }

    func testSketchMenuKindsHaveTitlesAndNoModeLine() {
        let expected: [(SketchToolIconKind, String)] = [
            (.sketchMenu, "Sketch"), (.renameSketch, "Rename"), (.moveSketchToPlane, "Move to Plane"),
            (.mergeSketches, "Merge Sketches"), (.newSketchHere, "New Sketch on Same Plane"),
        ]
        for (kind, title) in expected {
            XCTAssertEqual(kind.railTitle, title)
            XCTAssertNil(kind.modeTitle)
        }
    }

    func testHandGlyphIsAClosedPathWithCreases() {
        XCTAssertFalse(SketchToolIcon.handPath.isEmpty)
        XCTAssertFalse(SketchToolIcon.handCreases.isEmpty)
        let box = SketchToolIcon.handPath.boundingRect
        XCTAssertEqual(box.minY, -1, accuracy: 0.01, "fingertip at the top")
        XCTAssertEqual(box.maxY, 21.5, accuracy: 0.01)
    }
}
