//
//  SweepLoftUITests.swift
//  modlr3dUITests
//
//  Sweep end-to-end: sketch a circle beside a 2-segment chained line path,
//  tap the fill to start the profile tool, arm Sweep, tap the two lines to
//  chain the path, commit, and undo. Plus Loft: arm it from a fill, tap a
//  second fill on the same plane (refused at once, Apply off), and cancel
//  back out; and the full flow with two profiles on different planes, an
//  end set to Normal from its badge, and Done. Loft geometry and the tool's
//  states are covered by LoftDesignTests and LoftToolTests (unit).
//

import XCTest

final class SweepLoftUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    func testSweepCircleAlongTwoSegmentLinePath() throws {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        app.launch()

        let window = app.windows.firstMatch

        // Circle left of center on the ground plane.
        XCTAssertTrue(app.buttons["SketchGroup"].waitForExistence(timeout: 10))
        app.buttons["SketchGroup"].tap() // enters a sketch
        tapRailItem(app, id: "Circle")
        XCTAssertTrue(app.buttons["ExitSketchButton"].waitForExistence(timeout: 3))
        sleep(2) // camera animation
        lookAtSketch(app)
        let circleCenter = window.coordinate(withNormalizedOffset: CGVector(dx: 0.40, dy: 0.50))
        let circleEdge = window.coordinate(withNormalizedOffset: CGVector(dx: 0.48, dy: 0.50))
        circleCenter.press(forDuration: 0.15, thenDragTo: circleEdge)

        // Two chained line segments to the right: the future sweep path.
        // They start well clear of the circle's rim: strokes now run from the
        // touch-down (2026-09-04), so the circle above is its full 0.08 of
        // the width, and a line begun within the rim's grab tolerance
        // (~0.5 mm, ≈45 pt at this zoom) resizes the circle instead.
        startSketchTool(app, "Line")
        let lineStart = window.coordinate(withNormalizedOffset: CGVector(dx: 0.58, dy: 0.50))
        let lineElbow = window.coordinate(withNormalizedOffset: CGVector(dx: 0.70, dy: 0.50))
        let lineEnd = window.coordinate(withNormalizedOffset: CGVector(dx: 0.70, dy: 0.36))
        lineStart.press(forDuration: 0.15, thenDragTo: lineElbow)
        lineElbow.press(forDuration: 0.15, thenDragTo: lineEnd)

        app.buttons["ExitSketchButton"].tap()

        // Tap the circle fill → Extrude tool with a Sweep option.
        sleep(1)
        circleCenter.tap()
        XCTAssertTrue(app.staticTexts["Extrude"].waitForExistence(timeout: 5),
                      "Tapping a filled profile should start the profile tool")

        app.buttons["Sweep"].firstMatch.tap()
        XCTAssertTrue(
            app.staticTexts["Tap sketch lines or arcs to build the path"].waitForExistence(timeout: 3),
            "Sweep should prompt for path entities"
        )

        // Chain both line segments into the spine.
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.64, dy: 0.50)).tap()
        XCTAssertTrue(app.staticTexts["1 path segment"].waitForExistence(timeout: 3),
                      "The first tapped line should join the path")
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.70, dy: 0.43)).tap()
        XCTAssertTrue(app.staticTexts["2 path segments"].waitForExistence(timeout: 3),
                      "The second tapped line should chain onto the path")

        // The settings float: they stay put while the twist arrow, which
        // carries their button, moves; and they can be dragged by the header.
        XCTAssertTrue(app.descendants(matching: .any)["SweepTwistHandle"].firstMatch.waitForExistence(timeout: 5))
        app.buttons["ToolOptionsButton"].firstMatch.tap()
        let title = app.staticTexts["ToolOptionsWindowTitle"]
        XCTAssertTrue(title.waitForExistence(timeout: 3))
        let before = title.frame
        let pill = app.buttons["SweepTwistValue"].firstMatch
        let pillBefore = pill.frame
        for _ in 0..<3 { app.buttons["SweepTwistPlus"].firstMatch.tap() }
        XCTAssertEqual(pill.value as? String, "15°")
        XCTAssertNotEqual(pill.frame, pillBefore, "the arrow turned")
        XCTAssertEqual(title.frame, before, "the window did not follow it")
        let grip = title.coordinate(withNormalizedOffset: CGVector(dx: 1.5, dy: 0.5))
        grip.press(forDuration: 0.1, thenDragTo: grip.withOffset(CGVector(dx: -60, dy: 90)))
        XCTAssertEqual(title.frame.minX, before.minX - 60, accuracy: 12)
        for _ in 0..<3 { app.buttons["SweepTwistMinus"].firstMatch.tap() }
        app.buttons["ToolOptionsClose"].firstMatch.tap()
        XCTAssertFalse(title.waitForExistence(timeout: 1))

        // Commit: the tool closes on the swept body. Done waits for the exact
        // build off the main thread.
        app.buttons["ToolApplyButton"].tap()
        XCTAssertTrue(app.buttons["ToolApplyButton"].waitForNonExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["Something Went Wrong"].exists)
        XCTAssertFalse(app.staticTexts["Tap sketch lines or arcs to build the path"].exists)

        // Four undoable commands: circle, line 1, line 2, sweep body.
        let undo = app.buttons["UndoButton"]
        for _ in 0..<4 {
            XCTAssertTrue(undo.isEnabled)
            undo.tap()
        }
        XCTAssertFalse(undo.isEnabled, "Exactly four undoable commands expected")
    }

    func testLoftFlowCollectsSectionsAndRejectsCoplanarCommit() throws {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        app.launch()

        let window = app.windows.firstMatch

        // Two rectangles of different sizes on the ground plane.
        XCTAssertTrue(app.buttons["SketchGroup"].waitForExistence(timeout: 10))
        startSketchTool(app, "Rect")
        XCTAssertTrue(app.buttons["ExitSketchButton"].waitForExistence(timeout: 3))
        sleep(2) // camera animation
        lookAtSketch(app)
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.34, dy: 0.40))
            .press(forDuration: 0.15, thenDragTo:
                window.coordinate(withNormalizedOffset: CGVector(dx: 0.48, dy: 0.56)))
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.56, dy: 0.44))
            .press(forDuration: 0.15, thenDragTo:
                window.coordinate(withNormalizedOffset: CGVector(dx: 0.66, dy: 0.54)))

        app.buttons["ExitSketchButton"].tap()
        dropSketchSelection(app)

        // Tap the first fill → Extrude tool with a Loft option.
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.41, dy: 0.48)).tap()
        XCTAssertTrue(app.staticTexts["Extrude"].waitForExistence(timeout: 5))

        app.buttons["Loft"].firstMatch.tap()
        XCTAssertTrue(
            app.staticTexts["Tap profiles or flat faces to add loft sections"].waitForExistence(timeout: 3),
            "Loft should prompt for more sections"
        )
        let apply = app.buttons["ToolApplyButton"]
        XCTAssertFalse(apply.isEnabled, "One section can't loft")

        // The second rectangle lies in the same plane: refused at once, and
        // the sections stay.
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.61, dy: 0.49)).tap()
        let coplanar = "The sections all lie in one plane. Move one of them off it."
        XCTAssertTrue(app.staticTexts[coplanar].waitForExistence(timeout: 3),
                      "Coplanar loft sections should be refused")
        XCTAssertFalse(apply.isEnabled, "A loft that can't be built has no Apply")
        openToolOptions(app)
        XCTAssertTrue(app.descendants(matching: .any)["LoftSectionChip-1"].waitForExistence(timeout: 3),
                      "The refused loft keeps its sections")
        XCTAssertTrue(app.descendants(matching: .any)["LoftError"].exists)
        app.buttons["ToolOptionsClose"].firstMatch.tap()

        // Cancel back to Extrude, then out entirely. (The rail lists Extrude
        // all along, so the tool pill's instruction tells the two apart.)
        let cancel = app.buttons["ToolCancelButton"]
        cancel.tap()
        XCTAssertTrue(app.staticTexts["Drag the arrow, or type a distance"].waitForExistence(timeout: 3),
                      "Cancelling the loft pick should return to Extrude")
        cancel.tap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 3))
        XCTAssertFalse(app.staticTexts["Extrude"].exists)

        // Only the two sketch entities are undoable.
        let undo = app.buttons["UndoButton"]
        for _ in 0..<2 {
            XCTAssertTrue(undo.isEnabled)
            undo.tap()
        }
        XCTAssertFalse(undo.isEnabled)
    }

    func testLoftTwoProfilesOnDifferentPlanesWithANormalEnd() throws {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        app.launchEnvironment["M3D_DEBUG_SEED_CYLINDER"] = "1"
        app.launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(app.buttons["SketchGroup"].waitForExistence(timeout: 10))

        // A circle on the cylinder's flat top: select the cap, sketch on it.
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.33)).tap()
        if !app.staticTexts["Face selected — drag it to push or pull"].waitForExistence(timeout: 2) {
            window.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.33)).tap()
        }
        XCTAssertTrue(app.staticTexts["Face selected — drag it to push or pull"].waitForExistence(timeout: 3))
        app.buttons["SketchGroup"].tap()
        tapRailItem(app, id: "Circle")
        XCTAssertTrue(app.buttons["ExitSketchButton"].waitForExistence(timeout: 3))
        lookAtSketch(app)
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.50))
            .press(forDuration: 0.15, thenDragTo:
                window.coordinate(withNormalizedOffset: CGVector(dx: 0.56, dy: 0.50)))
        app.buttons["ExitSketchButton"].tap()
        dropSketchSelection(app)

        // A rectangle on the ground beside it.
        startSketchTool(app, "Rect")
        XCTAssertTrue(app.buttons["ExitSketchButton"].waitForExistence(timeout: 3))
        lookAtSketch(app)
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.70))
            .press(forDuration: 0.15, thenDragTo:
                window.coordinate(withNormalizedOffset: CGVector(dx: 0.26, dy: 0.84)))
        app.buttons["ExitSketchButton"].tap()
        dropSketchSelection(app, at: CGVector(dx: 0.90, dy: 0.20))

        // Loft from the rectangle to the circle.
        let rectangle = app.descendants(matching: .any)["LoftStartBadge"]
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.19, dy: 0.77)).tap()
        XCTAssertTrue(app.staticTexts["Extrude"].waitForExistence(timeout: 5))
        app.buttons["LoftButton"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Tap profiles or flat faces to add loft sections"]
            .waitForExistence(timeout: 3))
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.33)).tap()
        XCTAssertTrue(rectangle.waitForExistence(timeout: 5), "two sections: the loft and its badges show")
        XCTAssertEqual(rectangle.value as? String, "G0")

        // Normal at the start, from its badge.
        rectangle.tap()
        app.buttons["LoftStartBadge-normal"].firstMatch.tap()
        XCTAssertTrue(app.descendants(matching: .any)["LoftStartHandle"].waitForExistence(timeout: 3),
                      "off G0 the end gets its arrow")
        XCTAssertEqual(rectangle.value as? String, "Normal")
        XCTAssertEqual(app.buttons["LoftStartValue"].firstMatch.value as? String, "1.0")

        // Done: one body, one more undo step.
        let apply = app.buttons["ToolApplyButton"]
        XCTAssertTrue(apply.isEnabled)
        apply.tap()
        XCTAssertTrue(apply.waitForNonExistence(timeout: 15))
        XCTAssertFalse(app.staticTexts["Something Went Wrong"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["LoftStartBadge"].exists)
    }
}
