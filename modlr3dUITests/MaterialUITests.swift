//
//  MaterialUITests.swift
//  modlr3dUITests
//
//  Plan §B15: the Visualization panel's material editor on the seeded
//  selected box — apply Steel from the library (undoable SetMaterialCommand),
//  then Undo restores the default material (verified through the editor's
//  metallic readout). Plus a Ground Shadow toggle smoke test in the Views menu.
//

import XCTest

final class MaterialUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    private func launchSeeded() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        app.launchEnvironment["M3D_DEBUG_SEED"] = "1"
        app.launch()
        return app
    }

    /// Opens the Visualization panel (the seeded box is selected) and
    /// scrolls its material editor's metallic readout into view.
    private func openMaterialEditor(_ app: XCUIApplication) -> XCUIElement {
        let panel = app.descendants(matching: .any)["VisualizationPanel"]
        if !panel.exists {
            let visualize = app.buttons["VisualizeButton"]
            XCTAssertTrue(visualize.waitForExistence(timeout: 10))
            visualize.tap()
            XCTAssertTrue(panel.waitForExistence(timeout: 5))
        }
        let metallicValue = app.staticTexts["MaterialMetallicValue"]
        XCTAssertTrue(metallicValue.waitForExistence(timeout: 3),
                      "The panel should show the material editor for the selection")
        for _ in 0..<8 where !metallicValue.isHittable { panel.swipeUp(velocity: .slow) }
        return metallicValue
    }

    func testSteelPresetAppliesAndUndoRestoresDefault() throws {
        let app = launchSeeded()

        // The seeded box carries the default material: metallic 0%.
        let metallicValue = openMaterialEditor(app)
        XCTAssertEqual(metallicValue.label, "0%",
                       "Seeded box should open on the default material")

        // Steel from the library: one undoable SetMaterialCommand, and the
        // editor follows the body's new material (metallic 100%).
        let search = app.textFields["MaterialSearch"]
        let panel = app.descendants(matching: .any)["VisualizationPanel"]
        for _ in 0..<8 where !search.isHittable { panel.swipeDown(velocity: .slow) }
        search.tap()
        // Return dismisses the keyboard, which would otherwise cover Undo.
        search.typeText("steel\n")
        let steel = app.buttons["Material_Steel"]
        XCTAssertTrue(steel.waitForExistence(timeout: 3))
        steel.tap()
        XCTAssertTrue(app.buttons["UsedMaterial_Steel"].waitForExistence(timeout: 3))
        XCTAssertEqual(openMaterialEditor(app).label, "100%",
                       "The applied Steel material should show in the editor")

        // Undo restores the default material (selection is untouched).
        let undo = app.buttons["UndoButton"]
        XCTAssertTrue(undo.isEnabled)
        undo.tap()
        XCTAssertEqual(openMaterialEditor(app).label, "0%",
                       "Undo should restore the default material")
    }

    func testGroundShadowToggleSmoke() throws {
        let app = launchSeeded()
        let window = app.windows.firstMatch

        let viewsButton = app.buttons["ViewsMenu"]
        XCTAssertTrue(viewsButton.waitForExistence(timeout: 10))
        sleep(1) // camera fit settles

        // Views → Ground Shadow on (menu Toggles can surface as buttons or
        // switches — match either, like SectionDisplayUITests).
        viewsButton.tap()
        let groundShadow = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'Ground Shadow'")).firstMatch
        XCTAssertTrue(groundShadow.waitForExistence(timeout: 3),
                      "The Views menu should offer the Ground Shadow toggle")
        groundShadow.tap()

        // The app stays interactive with shadows on: the menu reopens and
        // the toggle is still there to switch back off.
        viewsButton.tap()
        XCTAssertTrue(groundShadow.waitForExistence(timeout: 3))
        groundShadow.tap()

        // Close-out sanity: the viewport still responds (deselect tap).
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.85)).tap()
        XCTAssertTrue(viewsButton.isHittable)
    }
}
