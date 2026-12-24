//
//  SketchOffsetUITests.swift
//  modlr3dUITests
//
//  Offset Edge in sketch mode (spec §1.9) — the tool a starter
//  tutorial opens with. Draw a rectangle, offset it, and prove the result is
//  a real second profile by extruding it after leaving the sketch.
//

import XCTest

final class SketchOffsetUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    /// The active rectangle's rendered top-edge midpoint. Fixed viewport
    /// fractions drift when the sketch camera or chrome changes; the endpoint
    /// markers are the pixels the user can actually see and tap.
    private func renderedTopEdge(_ app: XCUIApplication, _ window: XCUIElement) -> XCUICoordinate {
        let centers = app.descendants(matching: .any)
            .matching(identifier: "SketchPointMarker")
            .allElementsBoundByIndex
            .map { CGPoint(x: $0.frame.midX, y: $0.frame.midY) }
            .reduce(into: [CGPoint]()) { unique, point in
                if !unique.contains(where: { hypot($0.x - point.x, $0.y - point.y) < 2 }) {
                    unique.append(point)
                }
            }
        XCTAssertGreaterThanOrEqual(
            centers.count, 2, "The rectangle should expose its rendered anchor corners")
        // A just-completed diagonal rectangle advertises the two opposite
        // placement anchors, not four redundant connected-corner markers.
        // Their bounding box still defines the visible top-edge midpoint.
        let x = (centers.map(\.x).min()! + centers.map(\.x).max()!) / 2
        let y = centers.map(\.y).min()!
        let frame = window.frame
        return window.coordinate(withNormalizedOffset: CGVector(
            dx: (x - frame.minX) / frame.width,
            dy: (y - frame.minY) / frame.height))
    }

    /// Arm Offset on a fresh sketch containing one rectangle.
    private func sketchWithRectangle(_ app: XCUIApplication) -> XCUIElement {
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        app.launch()

        let window = app.windows.firstMatch
        XCTAssertTrue(app.buttons["SketchGroup"].waitForExistence(timeout: 10))
        startSketchTool(app, "Rect")

        XCTAssertTrue(app.buttons["ExitSketchButton"].waitForExistence(timeout: 3))
        lookAtSketch(app)
        sleep(2)

        window.coordinate(withNormalizedOffset: CGVector(dx: 0.34, dy: 0.38))
            .press(forDuration: 0.15,
                   thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.62, dy: 0.60)))
        XCTAssertTrue(app.buttons["UndoButton"].isEnabled, "The rectangle should be undoable")
        return window
    }

    /// The rectangle just drawn stays selected, and Offset would take it as
    /// its source at once; these tests pick the edge themselves.
    private func dropFreshSelection(_ app: XCUIApplication) {
        app.typeKey("r", modifierFlags: []) // disarm Rectangle
        dropSketchSelection(app)
    }

    func testOffsetEdgeAddsASecondProfileThatExtrudes() throws {
        let app = XCUIApplication()
        let window = sketchWithRectangle(app)
        let topEdge = renderedTopEdge(app, window)
        dropFreshSelection(app)

        startSketchTool(app, "Offset")
        XCTAssertTrue(app.staticTexts["Select edges to create an offset."].waitForExistence(timeout: 3),
                      "Arming Offset should show its bar with the pick prompt")

        let apply = app.buttons["SketchOffsetDone"]
        XCTAssertFalse(apply.exists, "Done appears only once something is picked")

        // Tap the rectangle's rendered top edge.
        topEdge.tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label ENDSWITH ' selected'"))
                        .firstMatch.waitForExistence(timeout: 3),
                      "Tapping the rectangle should pick its chain")
        XCTAssertTrue(apply.isEnabled, "A pick with a non-zero distance should enable Done")
        // Wide enough to tap the band without hitting an edge.
        replaceText(app.textFields["SketchOffsetDistanceField"].firstMatch, with: "5")

        apply.tap()

        // Committing resets the pick but leaves the tool armed for another
        // offset.
        XCTAssertTrue(app.staticTexts["Select edges to create an offset."].waitForExistence(timeout: 3))
        XCTAssertFalse(apply.exists)

        // The offset is real geometry: leaving the sketch, the band between the
        // two rectangles is its own closed region and can be extruded.
        app.buttons["ExitSketchButton"].tap()
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.306, dy: 0.49)).tap()
        XCTAssertTrue(app.buttons["ToolApplyButton"].waitForExistence(timeout: 5),
                      "The offset should produce a profile the extrude bar recognises")
    }

    func testOffsetCancelLeavesTheSketchUntouched() throws {
        let app = XCUIApplication()
        let window = sketchWithRectangle(app)
        let topEdge = renderedTopEdge(app, window)
        dropFreshSelection(app)

        startSketchTool(app, "Offset")
        XCTAssertTrue(app.staticTexts["Select edges to create an offset."].waitForExistence(timeout: 3))
        topEdge.tap()
        let picked = app.staticTexts.matching(NSPredicate(format: "label ENDSWITH ' selected'")).firstMatch
        XCTAssertTrue(picked.waitForExistence(timeout: 3))

        app.buttons["SketchOffsetCancel"].tap()

        // Cancel drops the source (the tool stays armed) and nothing was
        // added: one undo still leaves an empty redo-able rectangle behind it.
        XCTAssertTrue(app.staticTexts["Select edges to create an offset."].waitForExistence(timeout: 3))
        XCTAssertFalse(picked.exists)
        app.buttons["UndoButton"].tap()
        XCTAssertFalse(app.buttons["UndoButton"].isEnabled,
                       "Only the rectangle should have been on the undo stack")
    }
}
