//
//  SweepLoftUITests.swift
//  modlr3dUITests
//
//  Sweep end-to-end: sketch a circle beside a 2-segment chained line path,
//  tap the fill to start the profile tool, arm Sweep, tap the two lines to
//  chain the path, commit, and undo. Plus a Loft flow smoke: arm Loft from a
//  fill, tap a second fill (section count updates), commit (coplanar
//  sections are rejected with an error), and cancel back out. Real loft
//  geometry is covered by SweepLoftTests (unit).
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
            app.staticTexts["1 section — tap more profile fills"].waitForExistence(timeout: 3),
            "Loft should prompt for more sections"
        )
        let apply = app.buttons["ToolApplyButton"]
        XCTAssertFalse(apply.isEnabled, "One section can't loft")

        // Add the second rectangle: the section count updates.
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.61, dy: 0.49)).tap()
        XCTAssertTrue(app.staticTexts["2 sections — tap more profile fills"].waitForExistence(timeout: 3),
                      "Tapping another fill should append a loft section")

        // Commit: coplanar sections can't loft — the tool errors and stays.
        XCTAssertTrue(apply.isEnabled)
        apply.tap()
        XCTAssertTrue(app.staticTexts["Something Went Wrong"].waitForExistence(timeout: 3),
                      "Coplanar loft sections should be rejected")
        app.buttons["OK"].tap()

        XCTAssertTrue(app.staticTexts["2 sections — tap more profile fills"].exists,
                      "The refused loft keeps its sections")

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
}
