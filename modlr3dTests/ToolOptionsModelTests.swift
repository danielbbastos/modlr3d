import XCTest
@testable import modlr3d

/// The pure decisions behind the Extrude-family tool options: where the
/// options button sits, how the top tool pill wraps, what it counts, and
/// which rail rows light.
final class ToolOptionsModelTests: XCTestCase {

    // MARK: ModifyToolOptionsLocation

    func testRawValuesAndDefault() {
        XCTAssertEqual(ModifyToolOptionsLocation.valuePill.rawValue, "valuePill")
        XCTAssertEqual(ModifyToolOptionsLocation.railLabel.rawValue, "railLabel")
        XCTAssertEqual(ModifyToolOptionsLocation.topPill.rawValue, "topPill")
        XCTAssertEqual(ModifyToolOptionsLocation.default, .valuePill)
        XCTAssertEqual(ModifyToolOptionsLocation.allCases.count, 3)
        XCTAssertEqual(ModifyToolOptionsLocation(rawValue: "nonsense"), nil)
    }

    func testValuePillFallsBackToTopPillWithoutAPill() {
        XCTAssertEqual(ModifyToolOptionsLocation.valuePill.effective(hasValuePill: true), .valuePill)
        XCTAssertEqual(ModifyToolOptionsLocation.valuePill.effective(hasValuePill: false), .topPill)
    }

    func testOtherLocationsIgnoreTheValuePill() {
        for hasPill in [true, false] {
            XCTAssertEqual(ModifyToolOptionsLocation.railLabel.effective(hasValuePill: hasPill), .railLabel)
            XCTAssertEqual(ModifyToolOptionsLocation.topPill.effective(hasValuePill: hasPill), .topPill)
        }
    }

    func testRailLabelFallsBackWithoutALitRow() {
        XCTAssertEqual(ModifyToolOptionsLocation.railLabel.effective(hasValuePill: true, hasActiveRailRow: false),
                       .topPill)
    }

    func testTitlesAreDistinct() {
        let titles = ModifyToolOptionsLocation.allCases.map(\.title)
        XCTAssertEqual(Set(titles).count, 3)
    }

    // MARK: ToolPillLayout

    func testTheDescriptionAlwaysHasItsOwnLine() {
        // Head + actions + gap = 192: the description never joins them,
        // however much room there is.
        XCTAssertEqual(ToolPillLayout.arrangement(available: 2000, head: 100, actions: 80, description: 120),
                       .twoLines)
        XCTAssertEqual(ToolPillLayout.arrangement(available: 300, head: 100, actions: 80, description: 120),
                       .twoLines)
    }

    func testActionsDropToAThirdLine() {
        // Head + actions + gap = 192 does not fit in 150.
        XCTAssertEqual(ToolPillLayout.arrangement(available: 150, head: 100, actions: 80, description: 120),
                       .threeLines)
    }

    func testExactBoundaries() {
        XCTAssertEqual(ToolPillLayout.arrangement(available: 192, head: 100, actions: 80, description: 120),
                       .twoLines)
        XCTAssertEqual(ToolPillLayout.arrangement(available: 191.5, head: 100, actions: 80, description: 120),
                       .threeLines)
    }

    func testAnEmptyDescriptionLeavesOneLine() {
        XCTAssertEqual(ToolPillLayout.arrangement(available: 192, head: 100, actions: 80, description: 0),
                       .oneLine)
        XCTAssertEqual(ToolPillLayout.arrangement(available: 191, head: 100, actions: 80, description: 0),
                       .threeLines)
    }

    func testALongDescriptionNeverNeedsMoreThanItsOwnLine() {
        // The description wraps last: its length alone never forces three lines.
        XCTAssertEqual(ToolPillLayout.arrangement(available: 200, head: 100, actions: 80, description: 5000),
                       .twoLines)
    }

    func testCustomSpacing() {
        XCTAssertEqual(ToolPillLayout.arrangement(available: 190, head: 100, actions: 80, description: 120,
                                                  spacing: 10), .twoLines)
        XCTAssertEqual(ToolPillLayout.arrangement(available: 189, head: 100, actions: 80, description: 120,
                                                  spacing: 10), .threeLines)
    }

    // MARK: Pick counts

    private func count(offsetFace: Bool = false, faces: Int = 1, body: Bool = false, sketch: Bool = false,
                       path: Int = 0, profiles: Int = 0, sweep: Bool = false, loft: Bool = false) -> String? {
        ToolPillText.pickCount(offsetFace: offsetFace, offsetFaceCount: faces, hasSourceBody: body,
                               hasSketch: sketch, sweepPathCount: path, loftProfileCount: profiles,
                               isSweep: sweep, isLoft: loft)
    }

    func testPickCountText() {
        XCTAssertEqual(count(offsetFace: true, faces: 1, body: true), L("1 face"))
        XCTAssertEqual(count(offsetFace: true, faces: 3, body: true), L("\(3) faces"))
        XCTAssertEqual(count(body: true), L("1 face"))
        XCTAssertEqual(count(sketch: true), L("1 profile"))
        XCTAssertNil(count())
    }

    func testPickCountForSweepAndLoft() {
        XCTAssertEqual(count(path: 1, sweep: true), L("\(1) path segment"))
        XCTAssertEqual(count(path: 2, sweep: true), L("\(2) path segments"))
        XCTAssertEqual(count(profiles: 1, loft: true), L("\(1) section"))
        XCTAssertEqual(count(profiles: 3, loft: true), L("\(3) sections"))
    }

    // MARK: Rail rules

    func testExtrudeIsLitOnlyForThePlainPull() {
        XCTAssertTrue(ToolRailRules.extrudeActive(isExtrudeKind: true, offsetFace: false, picking: false))
        XCTAssertFalse(ToolRailRules.extrudeActive(isExtrudeKind: true, offsetFace: true, picking: false))
        XCTAssertFalse(ToolRailRules.extrudeActive(isExtrudeKind: true, offsetFace: false, picking: true))
        XCTAssertFalse(ToolRailRules.extrudeActive(isExtrudeKind: false, offsetFace: false, picking: false))
    }

    func testExtrudeTapSwitchesOnlyFromOffsetFaceOnOneFlatFace() {
        XCTAssertEqual(ToolRailRules.extrudeTap(offsetFace: true, curvedRegion: false, offsetFaceCount: 1),
                       .switchToExtrude)
        XCTAssertEqual(ToolRailRules.extrudeTap(offsetFace: true, curvedRegion: true, offsetFaceCount: 1), .nothing)
        XCTAssertEqual(ToolRailRules.extrudeTap(offsetFace: true, curvedRegion: false, offsetFaceCount: 2), .nothing)
        XCTAssertEqual(ToolRailRules.extrudeTap(offsetFace: false, curvedRegion: false, offsetFaceCount: 1), .nothing)
    }

    func testOffsetFaceEnabled() {
        XCTAssertTrue(ToolRailRules.offsetFaceEnabled(offsetFace: true, canOffsetFace: false))
        XCTAssertTrue(ToolRailRules.offsetFaceEnabled(offsetFace: false, canOffsetFace: true))
        XCTAssertFalse(ToolRailRules.offsetFaceEnabled(offsetFace: false, canOffsetFace: false))
    }

    func testOptionsExistExceptForFaceTransformsAndCurvedRegions() {
        XCTAssertTrue(ToolRailRules.hasOptions(faceTransformActive: false, curvedRegion: false, offsetFace: false))
        XCTAssertTrue(ToolRailRules.hasOptions(faceTransformActive: false, curvedRegion: true, offsetFace: true))
        XCTAssertFalse(ToolRailRules.hasOptions(faceTransformActive: false, curvedRegion: true, offsetFace: false))
        XCTAssertFalse(ToolRailRules.hasOptions(faceTransformActive: true, curvedRegion: false, offsetFace: false))
    }

    func testOffsetFaceGlyphHasATitleAndNoModeLine() {
        XCTAssertEqual(SketchToolIconKind.offsetFace.railTitle, L("Offset Face"))
        XCTAssertNil(SketchToolIconKind.offsetFace.modeTitle)
    }
}
