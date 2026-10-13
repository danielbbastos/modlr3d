//
//  ItemsUITests.swift
//  openshape3dUITests
//
//  Items Manager v1 (spec §11): sketch auto-hide after extrude, eye toggle,
//  rename, and context-menu delete with undo restore.
//

import XCTest

final class ItemsUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    private func drawRectangle(in app: XCUIApplication) {
        let window = app.windows.firstMatch
        XCTAssertTrue(app.buttons["SketchGroup"].waitForExistence(timeout: 10))
        startSketchTool(app, "Rect")
        XCTAssertTrue(app.staticTexts["Choose a sketch plane"].waitForExistence(timeout: 3))
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.80, dy: 0.78)).tap()
        XCTAssertTrue(app.staticTexts["Sketching on ground plane"].waitForExistence(timeout: 3))
        sleep(2) // camera animation
        lookAtSketch(app)
        let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.42, dy: 0.42))
        let end = window.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.60))
        start.press(forDuration: 0.15, thenDragTo: end)

        app.buttons["Exit Sketching"].tap()
    }

    /// the reference app: a plane's Items row selects the plane — the row highlights,
    /// the info bar reads "1 plane" — and Sketch then starts on that plane
    /// with no plane picker (QA-01).
    func testPlaneRowSelectsPlaneReadsOnePlaneAndSketchStartsOnIt() throws {
        let app = XCUIApplication()
        app.launchEnvironment["OS3D_FRESH"] = "1"
        app.launchEnvironment["OS3D_RESET_STORE"] = "1"
        app.launchEnvironment["OS3D_DEBUG_SEED"] = "1"
        app.launch()
        XCTAssertTrue(app.buttons["SketchGroup"].waitForExistence(timeout: 10))
        sleep(1) // camera fit settles
        let window = app.windows.firstMatch

        // Deselect the seeded box, tap its top face, offset a plane from it.
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.85)).tap()
        sleep(1) // stay clear of the double-tap window
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).tap()
        XCTAssertTrue(
            app.staticTexts["Face selected — drag it to push or pull"].waitForExistence(timeout: 3)
        )
        app.buttons["Offset Plane"].tap()
        let addPlane = app.buttons["Add Plane"]
        XCTAssertTrue(addPlane.waitForExistence(timeout: 3))
        addPlane.tap()

        app.buttons["ItemsButton"].tap()
        let row = app.otherElements["ItemRow-Plane 1"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 3))
        XCTAssertFalse(row.isSelected)
        XCTAssertFalse(app.staticTexts["1 plane"].exists)
        row.tap()
        XCTAssertTrue(row.isSelected, "Tapping the plane row should highlight it")
        XCTAssertTrue(app.staticTexts["1 plane"].waitForExistence(timeout: 3),
                      "The info bar should read '1 plane' for a selected plane")

        // Sketch with the plane selected starts on it — no plane picker.
        startSketchTool(app, "Line")
        XCTAssertTrue(app.staticTexts["Sketching on plane"].waitForExistence(timeout: 3),
                      "Sketch should start on the selected plane")
        XCTAssertFalse(app.staticTexts["Choose a sketch plane"].exists)
        XCTAssertFalse(app.staticTexts["1 plane"].exists)
    }

    func testItemsPanelVisibilityRenameAndDelete() throws {
        let app = XCUIApplication()
        app.launchEnvironment["OS3D_FRESH"] = "1"
        app.launchEnvironment["OS3D_RESET_STORE"] = "1"
        app.launch()

        // Create a body: rect sketch + extrude.
        drawRectangle(in: app)
        let window = app.windows.firstMatch
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.53, dy: 0.51)).tap()
        XCTAssertTrue(app.staticTexts["Extrude"].waitForExistence(timeout: 5))
        typeExtrudeHeight(app)
        XCTAssertFalse(app.staticTexts["Extrude"].exists)

        // Open the Items panel.
        app.buttons["ItemsButton"].tap()
        XCTAssertTrue(app.staticTexts["Bodies"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Sketches"].exists)
        XCTAssertTrue(app.staticTexts["Planes"].exists)

        // the reference app parity (spec §11): extrude auto-hides the sketch it
        // consumed, but the row stays listed and the eye toggles it back.
        let sketchEye = app.buttons["ItemEye-Sketch 1"]
        XCTAssertTrue(sketchEye.waitForExistence(timeout: 3),
                      "The consumed sketch should still be listed")
        XCTAssertEqual(sketchEye.value as? String, "hidden",
                       "Extrude should auto-hide the sketch it consumed")
        sketchEye.tap() // show again
        XCTAssertEqual(sketchEye.value as? String, "visible",
                       "The eye should un-hide the consumed sketch")
        sketchEye.tap() // back to hidden
        XCTAssertEqual(sketchEye.value as? String, "hidden")

        // Rename the extruded body.
        let nameField = app.descendants(matching: .any)["ItemName-Extrude"].firstMatch
        XCTAssertTrue(nameField.waitForExistence(timeout: 3),
                      "The extruded body should be listed")
        nameField.press(forDuration: 1.0)
        let rename = app.buttons["Rename"].firstMatch
        XCTAssertTrue(rename.waitForExistence(timeout: 3))
        rename.tap()
        let renameField = app.textFields["ItemName-Extrude"]
        XCTAssertTrue(renameField.waitForExistence(timeout: 3))
        renameField.typeText("MyPart\n") // native Rename selects the original name
        let renamedField = app.descendants(matching: .any)["ItemName-MyPart"].firstMatch
        XCTAssertTrue(renamedField.waitForExistence(timeout: 3),
                      "Submitting the field should rename the body")

        // Delete the body from the row's context menu. Long-press on the
        // row's type icon (pressing the text field would edit text instead).
        let row = app.otherElements["ItemRow-MyPart"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 3))
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.06, dy: 0.5))
            .press(forDuration: 1.0)
        let deleteItem = app.collectionViews.buttons["Delete"]
        XCTAssertTrue(deleteItem.waitForExistence(timeout: 3),
                      "Long-pressing the row should show the context menu")
        deleteItem.tap()
        XCTAssertFalse(app.descendants(matching: .any)["ItemName-MyPart"].firstMatch.waitForExistence(timeout: 2),
                       "Deleting should remove the body row")

        // Undo restores the body (name included).
        app.buttons["UndoButton"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["ItemName-MyPart"].firstMatch.waitForExistence(timeout: 3),
                      "Undo should restore the deleted body")
    }

    /// Items ▸ eye menu: Invert Body Visibility hides the shown box (so Show
    /// Hidden Bodies becomes available), and Show Hidden Bodies brings it back.
    func testInvertAndShowHiddenBodies() throws {
        let app = XCUIApplication()
        app.launchEnvironment["OS3D_FRESH"] = "1"
        app.launchEnvironment["OS3D_RESET_STORE"] = "1"
        app.launchEnvironment["OS3D_DEBUG_SEED"] = "1"
        app.launch()
        XCTAssertTrue(app.buttons["ItemsButton"].waitForExistence(timeout: 10))
        app.buttons["ItemsButton"].tap()

        let menu = app.buttons["ItemsVisibilityMenu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 3))
        menu.tap()
        XCTAssertFalse(app.buttons["Show Hidden Bodies"].isEnabled, "Nothing is hidden yet")
        app.buttons["Invert Body Visibility"].tap()
        XCTAssertFalse(app.staticTexts["Volume"].exists, "The box hid and left the selection")

        menu.tap()
        XCTAssertTrue(app.buttons["Show Hidden Bodies"].isEnabled)
        app.buttons["Show Hidden Bodies"].tap()
        menu.tap()
        XCTAssertFalse(app.buttons["Show Hidden Bodies"].isEnabled, "Everything is shown again")
    }
}
