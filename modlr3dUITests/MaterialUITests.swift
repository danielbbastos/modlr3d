//
//  MaterialUITests.swift
//  modlr3dUITests
//
//  Plan §B15: the Visualization panel's material editor on the seeded
//  selected box — apply Steel from the library (undoable SetMaterialCommand),
//  then Undo restores the default material (verified through the editor's
//  metallic readout). Plus a Ground Shadow toggle smoke test in the View &
//  Appearance panel.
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

        // View & Appearance ▸ Appearance ▸ Ground Shadow on.
        let groundShadow = app.switches["Ground Shadow"]
        openGroundShadow(app, viewsButton, groundShadow)
        let before = groundShadow.value as? String
        groundShadow.switches.firstMatch.tap()
        XCTAssertNotEqual(groundShadow.value as? String, before, "the toggle should switch")
        viewsButton.tap() // close the panel
        XCTAssertTrue(groundShadow.waitForNonExistence(timeout: 3))

        // The app stays interactive with shadows on: the panel reopens and
        // the toggle is still there to switch back off.
        openGroundShadow(app, viewsButton, groundShadow)
        groundShadow.switches.firstMatch.tap()
        XCTAssertEqual(groundShadow.value as? String, before, "the toggle should switch back")
        viewsButton.tap()

        // Close-out sanity: the viewport still responds (deselect tap).
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.85)).tap()
        XCTAssertTrue(viewsButton.isHittable)
    }

    /// Opens View & Appearance on its Appearance tab and scrolls the Ground
    /// Shadow switch into view.
    private func openGroundShadow(_ app: XCUIApplication, _ viewsButton: XCUIElement, _ toggle: XCUIElement) {
        viewsButton.tap()
        let tabs = app.segmentedControls["ViewPopoverTabs"]
        XCTAssertTrue(tabs.waitForExistence(timeout: 3))
        tabs.buttons["Appearance"].tap()
        // The list loads rows lazily: scroll until the switch is on screen.
        let list = app.collectionViews.firstMatch
        XCTAssertTrue(list.waitForExistence(timeout: 3))
        for _ in 0..<8 where !(toggle.exists && toggle.isHittable) { list.swipeUp(velocity: .slow) }
        XCTAssertTrue(toggle.isHittable, "The Appearance tab should offer the Ground Shadow toggle")
    }
}
