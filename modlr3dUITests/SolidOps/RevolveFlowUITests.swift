//
//  RevolveFlowUITests.swift
//  modlr3dUITests
//
//  Revolve end-to-end: sketch a rectangle beside a line, tap the fill to
//  start the profile tool, switch to Revolve, pick the line as the axis, and
//  commit the revolved body.
//

import XCTest

final class RevolveFlowUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    func testRevolveProfileAboutSketchLine() throws {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        app.launch()

        // Rectangle right of center.
        let window = app.windows.firstMatch
        XCTAssertTrue(app.buttons["SketchGroup"].waitForExistence(timeout: 10))
        startSketchTool(app, "Rect")
        // Plane pickers appear; tap the bare ground to sketch there.
        XCTAssertTrue(app.buttons["ExitSketchButton"].waitForExistence(timeout: 3))
        sleep(2) // camera animation
        lookAtSketch(app)
        let rectStart = window.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.40))
        let rectEnd = window.coordinate(withNormalizedOffset: CGVector(dx: 0.68, dy: 0.58))
        rectStart.press(forDuration: 0.15, thenDragTo: rectEnd)

        // Vertical line just left of the rectangle: the future axis.
        startSketchTool(app, "Line")
        let lineStart = window.coordinate(withNormalizedOffset: CGVector(dx: 0.44, dy: 0.35))
        let lineEnd = window.coordinate(withNormalizedOffset: CGVector(dx: 0.44, dy: 0.62))
        lineStart.press(forDuration: 0.15, thenDragTo: lineEnd)

        app.buttons["ExitSketchButton"].tap()
        dropSketchSelection(app)

        // Tap the rectangle fill → Extrude tool with a Revolve option.
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.59, dy: 0.49)).tap()
        XCTAssertTrue(app.staticTexts["Extrude"].waitForExistence(timeout: 5),
                      "Tapping a filled profile should start the profile tool")

        app.buttons["Revolve"].firstMatch.tap()
        XCTAssertTrue(
            app.staticTexts["Tap a line, edge or axis to revolve around"].waitForExistence(timeout: 3),
            "Revolve should ask for an axis line"
        )

        // Tap the line → live revolve preview with the angle field.
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.44, dy: 0.48)).tap()
        XCTAssertTrue(app.otherElements["RevolveRingHandle"].waitForExistence(timeout: 5),
                      "Picking the axis should show the ring handle")
        XCTAssertEqual(app.otherElements["RevolveRingHandle"].value as? String, "valid")
        XCTAssertTrue(app.buttons["RevolveAngleValue"].exists, "The ring's value pill reads the angle")

        // Commit: the tool closes with nothing selected.
        app.buttons["ToolApplyButton"].firstMatch.tap()
        XCTAssertTrue(app.otherElements["RevolveRingHandle"].waitForNonExistence(timeout: 10),
                      "Apply should commit the body and close the tool")

        // Three undoable commands: rect entity, line entity, revolve body.
        let undo = app.buttons["UndoButton"]
        XCTAssertTrue(undo.isEnabled)
        undo.tap() // undo revolve
        XCTAssertTrue(undo.isEnabled)
        undo.tap() // undo line entity
        XCTAssertTrue(undo.isEnabled)
        undo.tap() // undo rect entity
        XCTAssertFalse(undo.isEnabled)
    }
}
