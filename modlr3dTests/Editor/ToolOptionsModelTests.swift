import SwiftData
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

    private func place(_ container: CGFloat, _ gapMin: CGFloat, _ gapMax: CGFloat,
                       head: CGFloat = 150, actions: CGFloat = 200, description: CGFloat = 300)
        -> ToolPillLayout.Placement {
        ToolPillLayout.placement(container: container, gapMin: gapMin, gapMax: gapMax,
                                 cubeMinX: container - 34 - 104, head: head, actions: actions,
                                 description: description, padding: 36)
    }

    func testPlacementInTheBar() {
        // Wide iPad: centred at its ideal width (362 + 36).
        XCTAssertEqual(place(1180, 260, 900), .init(belowBar: false, width: 398, centerX: 590))
        // Not centred, but head and actions each fit the gap: the gap's width.
        XCTAssertEqual(place(1180, 500, 900), .init(belowBar: false, width: 400, centerX: 700))
        // The threshold: the gap less padding equal to the widest segment.
        XCTAssertFalse(place(1180, 500, 736).belowBar)
        XCTAssertTrue(place(1180, 500, 735.5).belowBar)
        // Unmeasured with room: the gap, as before.
        XCTAssertEqual(place(1180, 500, 900, head: 0, actions: 0), .init(belowBar: false, width: 400, centerX: 700))
    }

    func testPlacementBelowTheBarOnAPhone() {
        // 393 pt wide, no gap: the strip runs from 12 to the cube's left less 20 (235).
        for gap: (CGFloat, CGFloat) in [(196, 196), (200, 190)] {
            let p = place(393, gap.0, gap.1)
            XCTAssertTrue(p.belowBar)
            XCTAssertEqual(p.width, 223)
            XCTAssertGreaterThanOrEqual(p.centerX - p.width / 2, 12)
            XCTAssertLessThanOrEqual(p.centerX + p.width / 2, 235)
        }
        // Short: pushed left just enough to end at the strip's end.
        XCTAssertEqual(place(393, 200, 190, head: 40, actions: 60, description: 0),
                       .init(belowBar: true, width: 148, centerX: 161))
        // Shorter: centred on the container.
        XCTAssertEqual(place(393, 200, 190, head: 10, actions: 16, description: 0),
                       .init(belowBar: true, width: 74, centerX: 196.5))
        // Unmeasured: the whole strip.
        XCTAssertEqual(place(393, 200, 190, head: 0, actions: 0),
                       .init(belowBar: true, width: 223, centerX: 123.5))
        // A long description is capped to the strip.
        XCTAssertEqual(place(393, 200, 190, description: 5000).width, 223)
        // No strip at all: never negative.
        XCTAssertEqual(ToolPillLayout.placement(container: 100, gapMin: 50, gapMax: 50, cubeMinX: 10,
                                                head: 10, actions: 10, description: 0, padding: 36).width, 0)
    }

    func testRows() {
        XCTAssertEqual(ToolPillLayout.rows(widths: [], available: 100, spacing: 8), [])
        XCTAssertEqual(ToolPillLayout.rows(widths: [30, 30, 30], available: 106, spacing: 8), [0..<3])
        XCTAssertEqual(ToolPillLayout.rows(widths: [30, 30, 30], available: 105, spacing: 8), [0..<2, 2..<3])
        // Wider than the room: a row of its own.
        XCTAssertEqual(ToolPillLayout.rows(widths: [20, 200, 20], available: 100, spacing: 8),
                       [0..<1, 1..<2, 2..<3])
    }

    func testChromeTop() {
        XCTAssertEqual(ToolPillLayout.chromeTop(margin: 24, pillBottom: 0, safeTop: 60), 24)
        XCTAssertEqual(ToolPillLayout.chromeTop(margin: 24, pillBottom: 200, safeTop: 60), 148)
        XCTAssertEqual(ToolPillLayout.chromeTop(margin: 24, pillBottom: 70, safeTop: 60), 24)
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

    func testCancelRouteReturnsToExtrudeFromPicks() {
        typealias R = ToolRailRules
        XCTAssertEqual(R.cancelRoute(pickingRevolveAxis: true, pickingSweepPath: false, pickingLoftProfiles: false), .revolveAxisPick)
        XCTAssertEqual(R.cancelRoute(pickingRevolveAxis: false, pickingSweepPath: true, pickingLoftProfiles: false), .sweepPathPick)
        XCTAssertEqual(R.cancelRoute(pickingRevolveAxis: false, pickingSweepPath: false, pickingLoftProfiles: true), .loftProfilePick)
        XCTAssertEqual(R.cancelRoute(pickingRevolveAxis: false, pickingSweepPath: false, pickingLoftProfiles: false), .tool)
    }

    func testCanSwitchProfileTool() {
        typealias R = ToolRailRules
        XCTAssertTrue(R.canSwitchProfileTool(hasSketch: true, extruding: true, picking: false))
        XCTAssertTrue(R.canSwitchProfileTool(hasSketch: true, extruding: false, picking: true))
        XCTAssertFalse(R.canSwitchProfileTool(hasSketch: false, extruding: true, picking: false))
    }

    func testShowsExtrudeDistanceOnlyForPlainExtrude() {
        typealias R = ToolRailRules
        XCTAssertTrue(R.showsExtrudeDistance(isExtrudeKind: true, offsetFace: false, isDiameter: false, faceTransformActive: false, picking: false))
        XCTAssertFalse(R.showsExtrudeDistance(isExtrudeKind: true, offsetFace: true, isDiameter: false, faceTransformActive: false, picking: false))
        XCTAssertFalse(R.showsExtrudeDistance(isExtrudeKind: true, offsetFace: false, isDiameter: true, faceTransformActive: false, picking: false))
        XCTAssertFalse(R.showsExtrudeDistance(isExtrudeKind: true, offsetFace: false, isDiameter: false, faceTransformActive: true, picking: false))
        XCTAssertFalse(R.showsExtrudeDistance(isExtrudeKind: true, offsetFace: false, isDiameter: false, faceTransformActive: false, picking: true))
        XCTAssertFalse(R.showsExtrudeDistance(isExtrudeKind: false, offsetFace: false, isDiameter: false, faceTransformActive: false, picking: false))
    }

    func testValuePillUsableNeedsItOnScreen() {
        XCTAssertTrue(ToolRailRules.valuePillUsable(toolHasValuePill: true, onScreen: true))
        XCTAssertFalse(ToolRailRules.valuePillUsable(toolHasValuePill: true, onScreen: false))
        XCTAssertFalse(ToolRailRules.valuePillUsable(toolHasValuePill: false, onScreen: true))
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

    // MARK: Auto Result settled on the first release

    func testAFacesPrismFollowsTheDragDirection() {
        XCTAssertEqual(BooleanOverride.autoResolved(isFaceSource: true, distance: 5,
                                                    pushesIn: false, touchesBody: true), .union)
        XCTAssertEqual(BooleanOverride.autoResolved(isFaceSource: true, distance: -5,
                                                    pushesIn: false, touchesBody: true), .subtract)
    }

    func testASketchProfileCutsJoinsOrStandsAlone() {
        XCTAssertEqual(BooleanOverride.autoResolved(isFaceSource: false, distance: -3,
                                                    pushesIn: true, touchesBody: true), .subtract)
        XCTAssertEqual(BooleanOverride.autoResolved(isFaceSource: false, distance: 3,
                                                    pushesIn: false, touchesBody: true), .union)
        XCTAssertEqual(BooleanOverride.autoResolved(isFaceSource: false, distance: 3,
                                                    pushesIn: false, touchesBody: false), .newBody)
    }
}

/// The body tools that moved off the bottom bars into the top tool pill and
/// the options popover.
@MainActor
final class BodyToolModelTests: XCTestCase {
    func testActiveToolFollowsTheMode() {
        XCTAssertEqual(BodyTool.active(mode: .pickingBlendEdges(.chamfer), scaleEntryActive: false,
                                       editingPrimitive: false), .chamfer)
        XCTAssertEqual(BodyTool.active(mode: .pickingBlendEdges(.fillet), scaleEntryActive: false,
                                       editingPrimitive: false), .fillet)
        XCTAssertEqual(BodyTool.active(mode: .pickingShellFaces, scaleEntryActive: false,
                                       editingPrimitive: false), .shell)
        XCTAssertEqual(BodyTool.active(mode: .pickingReplaceFace, scaleEntryActive: false,
                                       editingPrimitive: false), .replaceFace)
        XCTAssertEqual(BodyTool.active(mode: .pickingDeleteFaces, scaleEntryActive: false,
                                       editingPrimitive: false), .deleteFace)
        XCTAssertEqual(BodyTool.active(mode: .pickingAxisReferences, scaleEntryActive: false,
                                       editingPrimitive: false), .axis)
        XCTAssertEqual(BodyTool.active(mode: .pickingPlaneReferences, scaleEntryActive: false,
                                       editingPrimitive: false), .plane)
        XCTAssertEqual(BodyTool.active(mode: .rotatingAroundAxis, scaleEntryActive: false,
                                       editingPrimitive: false), .rotate)
        XCTAssertEqual(BodyTool.active(mode: .patterning, scaleEntryActive: false,
                                       editingPrimitive: false), .pattern)
        XCTAssertNil(BodyTool.active(mode: .idle, scaleEntryActive: false, editingPrimitive: false))
        XCTAssertNil(BodyTool.active(mode: .extruding, scaleEntryActive: false, editingPrimitive: false))
    }

    func testScaleEntryWinsAndPrimitiveNeedsAPrimitive() {
        let id = BodyID()
        XCTAssertEqual(BodyTool.active(mode: .selected(id), scaleEntryActive: true, editingPrimitive: false), .scale)
        XCTAssertEqual(BodyTool.active(mode: .editingPrimitive(id), scaleEntryActive: false,
                                       editingPrimitive: true), .primitive)
        XCTAssertNil(BodyTool.active(mode: .editingPrimitive(id), scaleEntryActive: false, editingPrimitive: false))
    }

    func testModifyGroupSwapsTheRail() {
        for tool: BodyTool in [.chamfer, .fillet, .shell, .replaceFace, .deleteFace, .imprint] {
            XCTAssertTrue(tool.isModifyGroup, "\(tool)")
        }
        for tool: BodyTool in [.axis, .plane, .scale, .rotate, .pattern, .primitive] {
            XCTAssertFalse(tool.isModifyGroup, "\(tool)")
        }
        XCTAssertFalse(BodyTool.imprint.usesToolPill)
        XCTAssertTrue(BodyTool.chamfer.usesToolPill)
    }

    func testToolsWithAnArrowCarryAValuePill() {
        XCTAssertTrue(BodyTool.shell.hasValuePill)
        XCTAssertTrue(BodyTool.plane.hasValuePill, "Offset Plane's distance rides its arrow")
        XCTAssertTrue(BodyTool.pattern.hasValuePill, "Pattern's badges ride its arrow")
        for tool: BodyTool in [.chamfer, .fillet, .scale, .move, .primitive] {
            XCTAssertTrue(tool.hasValuePill, "\(tool)")
            XCTAssertEqual(tool.optionsLocation(.valuePill, pillOnScreen: true, railRowLit: true), .valuePill, "\(tool)")
            XCTAssertEqual(tool.optionsLocation(.valuePill, pillOnScreen: false, railRowLit: true), .topPill, "\(tool)")
        }
        // Picks only, or a drag anywhere: no arrow to sit by.
        for tool: BodyTool in [.axis, .rotate, .mirror, .union, .subtract, .intersect] {
            XCTAssertFalse(tool.hasValuePill, "\(tool)")
            XCTAssertEqual(tool.optionsLocation(.valuePill, pillOnScreen: true, railRowLit: true), .topPill, "\(tool)")
        }
        // Only while the pill is drawn.
        XCTAssertEqual(BodyTool.plane.optionsLocation(.valuePill, pillOnScreen: true, railRowLit: true), .valuePill)
        XCTAssertEqual(BodyTool.plane.optionsLocation(.valuePill, pillOnScreen: false, railRowLit: true), .topPill)
        XCTAssertEqual(BodyTool.pattern.optionsLocation(.valuePill, pillOnScreen: true, railRowLit: true), .valuePill)
        XCTAssertEqual(BodyTool.pattern.optionsLocation(.valuePill, pillOnScreen: false, railRowLit: true), .topPill)
        XCTAssertEqual(BodyTool.pattern.optionsLocation(.topPill, pillOnScreen: true, railRowLit: true), .topPill)
        XCTAssertEqual(BodyTool.pattern.optionsLocation(.railLabel, pillOnScreen: true, railRowLit: true), .railLabel)
    }

    func testLoftHasOneOptionsButton() {
        XCTAssertEqual(LoftGizmoOverlay.optionsSide([.start, .end]), .end)
        XCTAssertEqual(LoftGizmoOverlay.optionsSide([.start]), .start)
        XCTAssertNil(LoftGizmoOverlay.optionsSide([]), "both ends G0: no arrow")
    }

    func testOptions() {
        XCTAssertTrue(BodyTool.fillet.hasOptions(rotateHasAxis: false))
        XCTAssertFalse(BodyTool.deleteFace.hasOptions(rotateHasAxis: true))
        XCTAssertFalse(BodyTool.replaceFace.hasOptions(rotateHasAxis: true))
        XCTAssertFalse(BodyTool.rotate.hasOptions(rotateHasAxis: false))
        XCTAssertTrue(BodyTool.rotate.hasOptions(rotateHasAxis: true))
    }

    func testOptionsLocationFallsBackToTheTopPill() {
        // Shell: beside the arrow's value pill, while that is drawn.
        XCTAssertEqual(BodyTool.shell.optionsLocation(.valuePill, pillOnScreen: true, railRowLit: true), .valuePill)
        XCTAssertEqual(BodyTool.shell.optionsLocation(.valuePill, pillOnScreen: false, railRowLit: true), .topPill)
        XCTAssertEqual(BodyTool.shell.optionsLocation(.topPill, pillOnScreen: true, railRowLit: true), .topPill)
        XCTAssertEqual(BodyTool.shell.optionsLocation(.railLabel, pillOnScreen: true, railRowLit: true), .railLabel)
        // The rail label only where the tool's row is lit.
        XCTAssertEqual(BodyTool.chamfer.optionsLocation(.railLabel, pillOnScreen: false, railRowLit: true), .railLabel)
        for tool: BodyTool in [.scale, .rotate, .mirror, .plane, .axis, .pattern, .union] {
            XCTAssertEqual(tool.optionsLocation(.railLabel, pillOnScreen: true, railRowLit: true), .railLabel, "\(tool)")
            XCTAssertEqual(tool.optionsLocation(.railLabel, pillOnScreen: true, railRowLit: false), .topPill, "\(tool)")
        }
        // Move/Rotate is lit for these, not a row of their own.
        for tool: BodyTool in [.primitive, .move] {
            XCTAssertEqual(tool.optionsLocation(.railLabel, pillOnScreen: true, railRowLit: true), .topPill, "\(tool)")
        }
        XCTAssertEqual(BodyTool.plane.optionsLocation(.topPill, pillOnScreen: false, railRowLit: true), .topPill)
    }

    func testBlendStatus() {
        XCTAssertNil(BodyToolText.blendStatus(edgeCount: 0, failure: "x"))
        XCTAssertEqual(BodyToolText.blendStatus(edgeCount: 3, failure: nil),
                       .init(text: "3 edges selected", isFailure: false))
        XCTAssertEqual(BodyToolText.blendStatus(edgeCount: 1, failure: nil)?.text, "1 edge selected")
        XCTAssertEqual(BodyToolText.blendStatus(edgeCount: 2, failure: "Too big"),
                       .init(text: "Too big", isFailure: true))
    }

    func testShellAndDeleteFaceStatus() {
        XCTAssertNil(BodyToolText.shellStatus(hasBody: false, openFaces: 2))
        XCTAssertEqual(BodyToolText.shellStatus(hasBody: true, openFaces: 2)?.text, "2 faces open")
        XCTAssertNil(BodyToolText.deleteFaceStatus(hasBody: true, count: 0, hasPreview: false))
        XCTAssertEqual(BodyToolText.deleteFaceStatus(hasBody: true, count: 2, hasPreview: true)?.text,
                       "2 faces to delete")
        XCTAssertEqual(BodyToolText.deleteFaceStatus(hasBody: true, count: 1, hasPreview: false)?.isFailure, true)
    }

    func testReplaceFaceStages() {
        XCTAssertEqual(BodyToolText.replaceFaceInstruction(hasSource: false, hasTarget: false),
                       "Tap the face to replace")
        XCTAssertEqual(BodyToolText.replaceFaceInstruction(hasSource: true, hasTarget: false),
                       "Now tap the face to move it to")
        XCTAssertEqual(BodyToolText.replaceFaceStatus(refusal: "not parallel"),
                       .init(text: "Not parallel", isFailure: true))
        XCTAssertNil(BodyToolText.replaceFaceStatus(refusal: nil))
    }

    func testToolPillFailureStatusSeparatesFromInlineStatus() {
        let info = ToolPillContent(
            glyph: .modify(.patternLinear),
            title: "Pattern",
            status: "2 edges selected",
            statusIsFailure: false,
            description: "Drag the center or a ring to pattern",
            showsOptions: false,
            applyEnabled: true,
            cancel: {},
            apply: {}
        )
        XCTAssertEqual(info.inlineStatus, "2 edges selected")
        XCTAssertNil(info.failureStatus)

        let failure = ToolPillContent(
            glyph: .modify(.patternLinear),
            title: "Pattern",
            status: "Set a quantity of 2 or more",
            statusIsFailure: true,
            description: "Drag the center or a ring to pattern",
            showsOptions: false,
            applyEnabled: false,
            cancel: {},
            apply: {}
        )
        XCTAssertNil(failure.inlineStatus)
        XCTAssertEqual(failure.failureStatus, "Set a quantity of 2 or more")
    }

    func testTranslateToolModel() {
        XCTAssertEqual(BodyTool.active(mode: .translating, scaleEntryActive: false,
                                       editingPrimitive: false), .translate)
        XCTAssertFalse(BodyTool.translate.isModifyGroup)
        XCTAssertTrue(BodyTool.translate.usesToolPill)
        XCTAssertTrue(BodyTool.translate.hasOptions(rotateHasAxis: false))
        XCTAssertTrue(BodyTool.translate.hasValuePill)
        XCTAssertTrue(BodyTool.translate.hasRailRow)

        XCTAssertEqual(BodyTool.translate.optionsLocation(.valuePill, pillOnScreen: true, railRowLit: true),
                       .valuePill)
        XCTAssertEqual(BodyTool.translate.optionsLocation(.valuePill, pillOnScreen: false, railRowLit: true),
                       .topPill)
        XCTAssertEqual(BodyTool.translate.optionsLocation(.topPill, pillOnScreen: true, railRowLit: true),
                       .topPill)
        XCTAssertEqual(BodyTool.translate.optionsLocation(.topPill, pillOnScreen: false, railRowLit: false),
                       .topPill)
        XCTAssertEqual(BodyTool.translate.optionsLocation(.railLabel, pillOnScreen: true, railRowLit: true),
                       .railLabel)
        XCTAssertEqual(BodyTool.translate.optionsLocation(.railLabel, pillOnScreen: true, railRowLit: false),
                       .topPill)

        let bodyID = BodyID()
        XCTAssertNil(BodyTool.active(mode: .faceSelected(bodyID), scaleEntryActive: false,
                                     editingPrimitive: false, faceMoveActive: false))
        XCTAssertEqual(BodyTool.active(mode: .faceSelected(bodyID), scaleEntryActive: false,
                                       editingPrimitive: false, faceMoveActive: true), .translate)
    }

    func testModifyToolIconKindFromCreateTool() {
        let expected: [CreateTool: ModifyToolIconKind] = [
            .extrude: .extrude,
            .revolve: .revolve,
            .sweep: .sweep,
            .loft: .loft,
        ]
        for tool in CreateTool.allCases {
            XCTAssertEqual(ModifyToolIconKind(tool), expected[tool])
        }
    }

    private static var retainedViewModels: [EditorViewModel] = []

    @MainActor
    private func makeViewModel() throws -> EditorViewModel {
        let schema = Schema([Project.self, PersistedBody.self, PersistedSketch.self,
                             PersistedPlane.self, PersistedImage.self, PersistedSymbol.self])
        let container = try ModelContainer(
            for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let project = Project(name: "Tool Pill Icons")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retainedViewModels.append(vm)
        return vm
    }

    @MainActor
    func testToolPillGlyphMatchesPaletteForBodyTools() throws {
        let vm = try makeViewModel()

        vm.mode = .pickingBlendEdges(.chamfer)
        XCTAssertEqual(ToolPillContent.make(vm).glyph, .modify(.chamfer))

        vm.mode = .pickingBlendEdges(.fillet)
        XCTAssertEqual(ToolPillContent.make(vm).glyph, .modify(.fillet))

        vm.mode = .pickingShellFaces
        XCTAssertEqual(ToolPillContent.make(vm).glyph, .modify(.shell))

        vm.mode = .pickingReplaceFace
        XCTAssertEqual(ToolPillContent.make(vm).glyph, .modify(.replaceFace))

        vm.mode = .pickingDeleteFaces
        XCTAssertEqual(ToolPillContent.make(vm).glyph, .modify(.deleteFace))

        vm.mode = .pickingAxisReferences
        for construction in AxisConstruction.allCases {
            vm.axisConstruction = construction
            XCTAssertEqual(ToolPillContent.make(vm).glyph, .reference(.axisConstruction(construction)))
        }

        vm.mode = .pickingPlaneReferences
        for construction in PlaneConstruction.allCases {
            vm.planeConstruction = construction
            XCTAssertEqual(ToolPillContent.make(vm).glyph, .reference(.planeConstruction(construction)))
        }

        vm.mode = .idle
        vm.scaleEntryActive = true
        XCTAssertEqual(ToolPillContent.make(vm).glyph, .modify(.scale))
        vm.scaleEntryActive = false

        vm.mode = .rotatingAroundAxis
        XCTAssertEqual(ToolPillContent.make(vm).glyph, .modify(.rotate))

        vm.mode = .patterning
        vm.patternState = .init(kind: .linear)
        XCTAssertEqual(ToolPillContent.make(vm).glyph, .modify(.patternLinear))
        vm.patternState = .init(kind: .circular)
        XCTAssertEqual(ToolPillContent.make(vm).glyph, .modify(.patternCircular))
        vm.patternState = .init(kind: .alongPath)
        XCTAssertEqual(ToolPillContent.make(vm).glyph, .modify(.patternAlongPath))
        vm.patternState = nil

        vm.mode = .pickingMirrorPlane
        XCTAssertEqual(ToolPillContent.make(vm).glyph, .modify(.mirror))

        vm.mode = .pickingBooleanTool(.union)
        XCTAssertEqual(ToolPillContent.make(vm).glyph, .modify(.union))
        vm.mode = .pickingBooleanTool(.subtract)
        XCTAssertEqual(ToolPillContent.make(vm).glyph, .modify(.subtract))
        vm.mode = .pickingBooleanTool(.intersect)
        XCTAssertEqual(ToolPillContent.make(vm).glyph, .modify(.intersect))

        vm.mode = .translating
        XCTAssertEqual(ToolPillContent.make(vm).glyph, .modify(.translate))
    }

    @MainActor
    func testToolPillGlyphMatchesPaletteForExtrudeFamily() throws {
        let vm = try makeViewModel()

        vm.mode = .extruding
        XCTAssertEqual(ToolPillState.glyph(vm), .modify(.offsetFace))

        vm.faceMoveActive = true
        XCTAssertEqual(ToolPillState.glyph(vm), .modify(.translate))
        vm.faceMoveActive = false

        vm.faceScaleActive = true
        XCTAssertEqual(ToolPillState.glyph(vm), .modify(.scale))
        vm.faceScaleActive = false

        vm.faceRotateActive = true
        XCTAssertEqual(ToolPillState.glyph(vm), .modify(.rotate))
        vm.faceRotateActive = false
    }
}
