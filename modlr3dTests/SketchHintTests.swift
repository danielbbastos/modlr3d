import XCTest
@testable import modlr3d

final class SketchHintTests: XCTestCase {
    private func title(_ tool: SketchTool?, line: LineArcMode = .automatic,
                       spline: SplineType = .fit, rect: RectangleType = .diagonal) -> String? {
        SketchHint.title(tool: tool, lineArcMode: line, splineType: spline, rectangleType: rect)
    }

    func testNoToolHasNoTitle() {
        XCTAssertNil(title(nil))
    }

    func testLineTitlesFollowMode() {
        XCTAssertEqual(title(.line, line: .automatic), L("Line, Automatic"))
        XCTAssertEqual(title(.line, line: .line), L("Line"))
        XCTAssertEqual(title(.line, line: .arc), L("Arc"))
        XCTAssertEqual(title(.arc), L("Arc"))
    }

    func testSplineAndRectangleTitlesCarryTheirType() {
        XCTAssertEqual(title(.spline, spline: .control), L("\(SplineType.control.title) Spline"))
        XCTAssertEqual(title(.rect, rect: .center), L("\(RectangleType.center.title) Rectangle"))
    }

    func testOtherToolsUseTheirRailTitle() {
        XCTAssertEqual(title(.circle), L("Circle"))
        XCTAssertEqual(title(.offset), L("Offset Edge"))
        XCTAssertEqual(title(.trim), L("Trim"))
        XCTAssertEqual(title(.text), L("Text"))
    }

    func testInstructionRouting() {
        func text(_ tool: SketchTool?, status: String?) -> String? {
            SketchHint.instruction(tool: tool, lineArcInstruction: "L", splineInstruction: "S",
                                   rectangleInstruction: "R", status: status)
        }
        XCTAssertEqual(text(.line, status: "x"), "L")
        XCTAssertEqual(text(.arc, status: "x"), "L")
        XCTAssertEqual(text(.spline, status: "x"), "S")
        XCTAssertEqual(text(.rect, status: "x"), "R")
        XCTAssertEqual(text(.text, status: "Tap to place text"), "Tap to place text")
        XCTAssertNil(text(.circle, status: nil))
        XCTAssertNil(text(nil, status: nil))
    }

    func testIconFollowsMode() {
        XCTAssertEqual(SketchHint.iconKind(tool: .line, lineArcMode: .arc, splineType: .fit, rectangleType: .diagonal),
                       .lineArc(.arc))
        XCTAssertEqual(SketchHint.iconKind(tool: .rect, lineArcMode: .line, splineType: .fit, rectangleType: .center),
                       .rectangle(.center))
        XCTAssertNil(SketchHint.iconKind(tool: nil, lineArcMode: .line, splineType: .fit, rectangleType: .center))
        // Trim and Text use SF Symbols rather than custom glyphs.
        XCTAssertNil(SketchHint.iconKind(tool: .trim, lineArcMode: .line, splineType: .fit, rectangleType: .center))
        XCTAssertNil(SketchHint.iconKind(tool: .text, lineArcMode: .line, splineType: .fit, rectangleType: .center))
        XCTAssertEqual(SketchHint.systemImage(tool: .trim), "scissors")
        XCTAssertEqual(SketchHint.systemImage(tool: .text), "textformat")
        XCTAssertNil(SketchHint.systemImage(tool: .line))
    }
}
