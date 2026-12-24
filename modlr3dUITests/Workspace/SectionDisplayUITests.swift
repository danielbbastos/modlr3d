//
//  SectionDisplayUITests.swift
//  modlr3dUITests
//
//  Section View + Display modes (plan §B11/§B12, spec §16): the Views menu
//  switches shaders (the submenu labels the active one) with the model still
//  selectable afterwards, and Section View arms via the plane tiles with
//  Flip/Off badges restoring the full model. Screenshot-free assertions:
//  menu labels, badges, and status pills only.
//

import XCTest

final class SectionDisplayUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    func testXRayDisplayModeTogglesAndBoxStaysSelectable() throws {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        app.launchEnvironment["M3D_DEBUG_SEED"] = "1"
        app.launch()

        let window = app.windows.firstMatch
        let viewsButton = app.buttons["ViewsMenu"]
        XCTAssertTrue(viewsButton.waitForExistence(timeout: 10))
        sleep(1) // camera fit settles

        // Appearance ▸ Display: Shaded → X-Ray. The picker names the shader.
        openViewPanel(app, tab: "Appearance")
        XCTAssertTrue(appearancePicker(app, "Display", showing: "Shaded").waitForExistence(timeout: 3),
                      "Display should name the active shader")
        chooseAppearance(app, "Display", "X-Ray")

        // Hidden Edges sits in the same section.
        openViewPanel(app, tab: "Appearance")
        let hiddenEdges = viewPanelRow(app, app.switches["Hidden Edges"].firstMatch)
        let before = hiddenEdges.value as? String
        hiddenEdges.switches.firstMatch.tap()
        XCTAssertNotEqual(hiddenEdges.value as? String, before, "Hidden Edges should switch")
        closeViewPanel(app)

        // The seeded box must stay tappable in X-Ray: deselect, then tap its
        // top face (same coordinates PlanesUITests uses for this seed).
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.85)).tap()
        sleep(1) // stay clear of the double-tap window
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).tap()
        XCTAssertTrue(
            app.staticTexts["Face selected — drag it to push or pull"]
                .waitForExistence(timeout: 3),
            "Bodies must remain selectable in X-Ray display mode"
        )

        // Back to Shaded for good measure — the label follows.
        app.buttons["ToolCancelButton"].firstMatch.tap() // commit-free exit of face mode
        chooseAppearance(app, "Display", "Shaded")
    }

    func testSectionViaZXTileThenFlipOffAndCancel() throws {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        app.launch()

        let window = app.windows.firstMatch
        let viewsButton = app.buttons["ViewsMenu"]
        XCTAssertTrue(viewsButton.waitForExistence(timeout: 10))

        // Views → Section arms the plane picker.
        openViewPanel(app, tab: "View")
        let sectionButton = app.buttons["Section"]
        viewPanelRow(app, sectionButton).tap()
        XCTAssertTrue(app.staticTexts["Choose a section plane"].waitForExistence(timeout: 3))

        // The ZX (ground) tile center projects here under the default camera
        // (world (1.3, 0, -1.3); same projection math as the plane tests).
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.77, dy: 0.49)).tap()

        // Section active: picker pill gone, Flip/Off badges up.
        let flip = app.buttons["SectionFlip"]
        XCTAssertTrue(flip.waitForExistence(timeout: 3),
                      "Picking the ZX tile should activate the section")
        XCTAssertFalse(app.staticTexts["Choose a section plane"].exists)
        flip.tap() // flip keeps the badges up

        // The View tab now offers Flip while sectioned.
        openViewPanel(app, tab: "View")
        viewPanelRow(app, app.buttons["Flip Section"]).tap()
        closeViewPanel(app)

        // Section Off restores the full model (badges disappear).
        let off = app.buttons["SectionOff"]
        XCTAssertTrue(off.waitForExistence(timeout: 3))
        off.tap()
        XCTAssertFalse(flip.exists, "Section Off should drop the section badges")

        // Cancel path: re-arm the picker and cancel — no section appears.
        openViewPanel(app, tab: "View")
        viewPanelRow(app, sectionButton).tap()
        XCTAssertTrue(app.staticTexts["Choose a section plane"].waitForExistence(timeout: 3))
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertFalse(app.staticTexts["Choose a section plane"].exists)
        XCTAssertFalse(flip.exists)
    }

    /// 2D Section View, Section Only and Edit Section View (spec §16.1):
    /// the toggles report their state, and picking a new plane keeps them.
    func testSectionOnly2DAndEditKeepOptions() throws {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        app.launch()

        let window = app.windows.firstMatch
        let viewsButton = app.buttons["ViewsMenu"]
        XCTAssertTrue(viewsButton.waitForExistence(timeout: 10))
        openViewPanel(app, tab: "View")
        viewPanelRow(app, app.buttons["Section"]).tap()
        XCTAssertTrue(app.staticTexts["Choose a section plane"].waitForExistence(timeout: 3))
        let zxTile = window.coordinate(withNormalizedOffset: CGVector(dx: 0.77, dy: 0.49))
        zxTile.tap()

        let twoD = app.buttons["Section2D"], only = app.buttons["SectionOnly"]
        XCTAssertTrue(twoD.waitForExistence(timeout: 3))
        XCTAssertEqual(twoD.value as? String, "off")
        only.tap()
        XCTAssertEqual(only.value as? String, "on", "Section Only turns on")

        // Edit Section View re-arms the picker without dropping the section.
        app.buttons["SectionEdit"].tap()
        XCTAssertTrue(app.staticTexts["Choose a section plane"].waitForExistence(timeout: 3))
        XCTAssertTrue(only.exists, "the current section stays until a new plane is picked")
        zxTile.tap()
        XCTAssertTrue(app.staticTexts["Choose a section plane"].waitForNonExistence(timeout: 3),
                      "A new plane is picked")
        XCTAssertEqual(only.value as? String, "on", "the new plane keeps Section Only")

        twoD.tap()
        XCTAssertEqual(twoD.value as? String, "on", "2D Section View turns on")
        twoD.tap()
        XCTAssertEqual(twoD.value as? String, "off", "and off again")

        // The View tab mirrors the options.
        openViewPanel(app, tab: "View")
        _ = viewPanelRow(app, app.buttons["Edit Section View"])
        viewPanelRow(app, app.collectionViews.buttons["Section Off"].firstMatch).tap()
        closeViewPanel(app)
        XCTAssertFalse(twoD.waitForExistence(timeout: 1), "Section Off drops the badges")
    }
}
