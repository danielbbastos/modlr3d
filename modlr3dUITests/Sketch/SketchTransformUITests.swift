//
//  SketchTransformUITests.swift
//  modlr3dUITests
//
//  Plan §B6 transform flows: body Rotate Around Axis (world X + typed 45°
//  commit, undoable).
//

import XCTest

final class SketchTransformUITests: XCTestCase {

    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    func testRotateAroundWorldAxisTypedAngleCommitUndo() throws {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        app.launchEnvironment["M3D_DEBUG_SEED"] = "1"
        app.launch()
        XCTAssertTrue(app.buttons["SketchGroup"].waitForExistence(timeout: 10))
        sleep(1) // camera fit settles

        // Seeded box is selected: arm Rotate Around Axis.
        tapPaletteTool(app, group: "Transform", id: "RotateAxisButton")
        XCTAssertTrue(
            app.staticTexts["Tap an edge or axis to rotate around"].waitForExistence(timeout: 3),
            "Rotate Around Axis should prompt for an axis"
        )

        // Open tool options to pick World X axis and type the angle.
        XCTAssertTrue(app.buttons["ToolOptionsButton"].firstMatch.waitForExistence(timeout: 3))
        app.buttons["ToolOptionsButton"].firstMatch.tap()
        let axisMenu = app.buttons["RotateAxisMenu"]
        XCTAssertTrue(axisMenu.waitForExistence(timeout: 3))
        axisMenu.tap()
        let xAxis = app.buttons["RotateAxisX"]
        if xAxis.waitForExistence(timeout: 1) {
            xAxis.tap()
        } else {
            app.buttons["X axis"].tap()
        }
        let angleField = app.textFields["RotateAxisAngle"]
        XCTAssertTrue(angleField.waitForExistence(timeout: 3),
                      "Choosing an axis should show the angle field")

        // Type an exact 45° and commit. The angle field opens the number pad,
        // not the keyboard; `replaceText` drives whichever is in front.
        replaceText(angleField, with: "45")
        let apply = app.buttons["RotateAxisApply"]
        // The first tap may only close the popover.
        for _ in 0..<2 where apply.exists {
            apply.tap()
            sleep(1)
        }
        XCTAssertFalse(angleField.waitForExistence(timeout: 2),
                       "Committing should dismiss the rotate tool")

        // Two undoable commands: seed Add and the rotation.
        let undo = app.buttons["UndoButton"]
        XCTAssertTrue(undo.isEnabled)
        undo.tap()
        XCTAssertTrue(undo.isEnabled, "Rotation should undo first, leaving the seed Add")
        undo.tap()
        XCTAssertFalse(undo.isEnabled, "Both commands undone — stack should be empty")
    }
}
