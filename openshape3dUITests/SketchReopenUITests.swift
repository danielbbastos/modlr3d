//
//  SketchReopenUITests.swift
//  openshape3dUITests
//
//  Double-tapping an existing sketch opens THAT sketch for editing (the reference app);
//  only a double-tap on empty plane starts a new one. Runs in dark mode so
//  the screenshots show the sketch lines in their dark-canvas colour.
//

import XCTest

final class SketchReopenUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = .dark
    }

    override func tearDownWithError() throws {
        XCUIDevice.shared.appearance = .light
    }

    private func shot(_ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = name; a.lifetime = .keepAlways; add(a)
    }

    func testDoubleTapOnSketchRegionReopensThatSketch() throws {
        let app = XCUIApplication()
        app.launchEnvironment["OS3D_FRESH"] = "1"
        app.launchEnvironment["OS3D_RESET_STORE"] = "1"
        app.launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(app.buttons["SketchGroup"].waitForExistence(timeout: 10))
        func p(_ dx: CGFloat, _ dy: CGFloat) -> XCUICoordinate {
            window.coordinate(withNormalizedOffset: CGVector(dx: dx, dy: dy))
        }

        startSketchTool(app, "Rect")
        XCTAssertTrue(app.staticTexts["Choose a sketch plane"].waitForExistence(timeout: 3))
        p(0.80, 0.78).tap()
        XCTAssertTrue(app.staticTexts["Sketching on ground plane"].waitForExistence(timeout: 3))
        sleep(2)
        lookAtSketch(app)
        p(0.32, 0.32).press(forDuration: 0.15, thenDragTo: p(0.68, 0.62))
        sleep(1)
        app.buttons["Exit Sketching"].tap(); sleep(2)
        XCTAssertFalse(app.buttons["Exit Sketching"].exists)
        let undo = app.buttons["UndoButton"]
        XCTAssertTrue(undo.isEnabled)

        // Double-tap inside the filled region.
        p(0.45, 0.45).doubleTap()
        XCTAssertTrue(app.buttons["Exit Sketching"].waitForExistence(timeout: 5),
                      "the double-tap enters sketching")
        sleep(2)
        shot("01-reopened-sketch-dark")
        // The reopened sketch is the one being edited, so tapping its edge
        // selects it (the Move/Rotate chip appears). On a new empty sketch
        // over the same plane the old rectangle could not be selected.
        p(0.50, 0.304).tap()
        XCTAssertTrue(app.buttons["SketchTransformMode"].waitForExistence(timeout: 3),
                      "double-tapping the region reopens that sketch, not a new one")
        shot("02-reopened-edge-selected")
    }
}
