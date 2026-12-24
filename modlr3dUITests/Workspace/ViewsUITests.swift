//
//  ViewsUITests.swift
//  modlr3dUITests
//
//  A7: the Views popover — snap to a standard view, then confirm the app is
//  still fully interactive by drawing a rectangle in sketch mode.
//

import XCTest

final class ViewsUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    func testFrontViewThenSketchStillWorks() throws {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_AUTO_OPEN"] = "1"
        app.launch()

        let window = app.windows.firstMatch

        // Open the Views popover and snap to Front.
        let viewsButton = app.buttons["ViewsMenu"]
        XCTAssertTrue(viewsButton.waitForExistence(timeout: 10))
        viewsButton.tap()
        let front = app.buttons["Front"]
        XCTAssertTrue(front.waitForExistence(timeout: 3))
        front.tap()

        // Let the camera flight settle; the app must remain interactive.
        sleep(1)

        // Draw a rectangle: arm Rect, drag. The Front view defined the sketch
        // plane (XY, spec §2.3), so there is no plane to pick.
        XCTAssertTrue(app.buttons["SketchGroup"].waitForExistence(timeout: 5))
        startSketchTool(app, "Rect")

        XCTAssertTrue(app.buttons["ExitSketchButton"].waitForExistence(timeout: 3),
                      "Sketch mode should start on the Front view's plane")
        XCTAssertFalse(app.staticTexts["Choose a sketch plane"].exists)
        lookAtSketch(app)

        // Let the head-on camera animation settle.
        sleep(2)
        let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.45))
        let end = window.coordinate(withNormalizedOffset: CGVector(dx: 0.68, dy: 0.62))
        start.press(forDuration: 0.15, thenDragTo: end)

        let undo = app.buttons["UndoButton"]
        XCTAssertTrue(undo.isEnabled,
                      "Drawing a rectangle after a standard-view snap should still commit")

        app.buttons["ExitSketchButton"].firstMatch.tap()
    }

    /// View & Appearance ▸ View: dragging Field of View to 0 reads
    /// Orthographic, and Nearest Ortho View runs from the same tab.
    func testFieldOfViewReachesOrthographic() throws {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        app.launchEnvironment["M3D_DEBUG_SEED"] = "1"
        app.launch()
        openViewPanel(app, tab: "View")
        viewPanelRow(app, app.buttons["NearestOrthoView"]).tap()

        let slider = viewPanelRow(app, app.sliders["FieldOfViewSlider"])
        let value = app.staticTexts["FieldOfViewValue"]
        XCTAssertTrue(value.waitForExistence(timeout: 3))
        XCTAssertEqual(value.label, "40°", "Starts at the default perspective")
        slider.adjust(toNormalizedSliderPosition: 0)
        expectation(for: NSPredicate(format: "label == 'Orthographic'"), evaluatedWith: value)
        waitForExpectations(timeout: 3)
    }
}
