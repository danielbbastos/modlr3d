//
//  SplineUITests.swift
//  modlr3dUITests
//
//  Sketch ▸ Spline (spec §1.4): each pencil stroke draws one segment and
//  commits it; taps place nothing. A Control Point spline whose last stroke
//  ends on its first point closes into an extrudable profile.
//

import XCTest

final class SplineUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    private func sketchSpline(_ app: XCUIApplication) -> XCUIElement {
        let window = app.windows.firstMatch
        XCTAssertTrue(app.buttons["SketchGroup"].waitForExistence(timeout: 10))
        startSketchTool(app, "Spline")
        XCTAssertTrue(app.staticTexts["Choose a sketch plane"].waitForExistence(timeout: 3))
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.80, dy: 0.78)).tap()
        XCTAssertTrue(app.staticTexts["Sketching on ground plane"].waitForExistence(timeout: 3))
        sleep(2) // camera animation
        lookAtSketch(app)
        return window
    }

    /// One pencil stroke from `a` to `b` (normalized window offsets).
    private func stroke(_ window: XCUIElement, from a: (Double, Double), to b: (Double, Double)) {
        let start = window.coordinate(withNormalizedOffset: CGVector(dx: a.0, dy: a.1))
        let end = window.coordinate(withNormalizedOffset: CGVector(dx: b.0, dy: b.1))
        start.press(forDuration: 0.05, thenDragTo: end)
    }

    func testFitSplineIsDrawnOneSegmentPerStroke() throws {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        app.launch()
        let window = sketchSpline(app)

        XCTAssertTrue(app.staticTexts["Draw a curve segment, then lift the pencil. Draw more connecting segments."].waitForExistence(timeout: 3))
        let undo = app.buttons["UndoButton"]
        XCTAssertFalse(undo.isEnabled)
        // A tap places nothing.
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.50)).tap()
        XCTAssertFalse(undo.isEnabled, "Taps do not place spline points")
        stroke(window, from: (0.35, 0.50), to: (0.45, 0.40))
        XCTAssertTrue(undo.waitForEnabled(timeout: 3), "Each stroke commits a segment")
        stroke(window, from: (0.45, 0.40), to: (0.55, 0.55))
        XCTAssertTrue(app.staticTexts["Draw a curve segment, then lift the pencil. Draw more connecting segments."].waitForExistence(timeout: 3),
                      "The tool stays armed for the next segment")
    }

    func testClosedControlSplineIsAnExtrudableProfile() throws {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        app.launch()
        let window = sketchSpline(app)

        let menu = app.buttons["SplineTypeMenu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 3))
        menu.tap()
        let control = app.buttons["SplineType-control"]
        XCTAssertTrue(control.waitForExistence(timeout: 3))
        control.tap()

        let corners = [(0.38, 0.40), (0.62, 0.40), (0.62, 0.60), (0.38, 0.60)]
        for i in corners.indices {
            // The last stroke ends back on the first point: it closes.
            stroke(window, from: corners[i], to: corners[(i + 1) % corners.count])
        }
        XCTAssertTrue(app.buttons["UndoButton"].waitForEnabled(timeout: 3))

        app.buttons["Exit Sketching"].tap()
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.50)).tap()
        XCTAssertTrue(app.staticTexts["Extrude"].waitForExistence(timeout: 5),
                      "A closed spline bounds a region that extrudes")
    }
}

private extension XCUIElement {
    func waitForEnabled(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if isEnabled { return true }
            usleep(100_000)
        }
        return isEnabled
    }
}
