//
//  GridSizeUITests.swift
//  openshape3dUITests
//
//  The grid size is on screen at all times, an extrude drag moves in whole
//  steps of it (the reference app), and its menu picks the unit and locks the grid.
//  Runs in dark mode so the screenshots also show the sketch dimensions'
//  white ink on the dark canvas.
//

import XCTest

final class GridSizeUITests: XCTestCase {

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

    /// "5 mm" → 5.
    private func millimetres(_ label: String) -> Double? {
        Double(label.split(separator: " ").first.map(String.init)?
            .replacingOccurrences(of: ",", with: "") ?? "")
    }

    func testExtrudeDragSnapsToTheGridSize() throws {
        let app = XCUIApplication()
        app.launchEnvironment["OS3D_FRESH"] = "1"
        app.launchEnvironment["OS3D_RESET_STORE"] = "1"
        app.launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(app.buttons["SketchGroup"].waitForExistence(timeout: 10))
        func p(_ dx: CGFloat, _ dy: CGFloat) -> XCUICoordinate {
            window.coordinate(withNormalizedOffset: CGVector(dx: dx, dy: dy))
        }

        let grid = app.buttons["GridSizeButton"]
        XCTAssertTrue(grid.waitForExistence(timeout: 5), "the grid size is always on screen")

        startSketchTool(app, "Rect")
        XCTAssertTrue(app.staticTexts["Choose a sketch plane"].waitForExistence(timeout: 3))
        p(0.80, 0.78).tap()
        XCTAssertTrue(app.staticTexts["Sketching on ground plane"].waitForExistence(timeout: 3))
        sleep(2)
        lookAtSketch(app)
        let sketchGrid = try XCTUnwrap(millimetres((grid.value as? String) ?? ""))
        p(0.32, 0.32).press(forDuration: 0.15, thenDragTo: p(0.68, 0.62))
        sleep(1)
        shot("01-dark-sketch-dimensions")
        // The drawn sides are whole steps of the grid on screen.
        let sides = app.buttons.matching(identifier: "DimensionLabel").allElementsBoundByIndex
            .compactMap { millimetres($0.label) }
        XCTAssertFalse(sides.isEmpty, "the rectangle shows its dimensions")
        for side in sides {
            let steps = side / sketchGrid
            XCTAssertEqual(steps, steps.rounded(), accuracy: 1e-6,
                           "\(side) mm is a whole number of \(sketchGrid) mm grid steps")
        }
        app.buttons["Exit Sketching"].tap(); sleep(1)
        p(0.45, 0.45).tap()
        XCTAssertTrue(app.staticTexts["Extrude"].waitForExistence(timeout: 5))

        let value = (grid.value as? String) ?? ""
        let step = try XCTUnwrap(millimetres(value), "grid size reads \(value)")
        XCTAssertGreaterThan(step, 0)

        // Start clear of the arrow's value pill, which sits mid-region.
        p(0.62, 0.56).press(forDuration: 0.15, thenDragTo: p(0.62, 0.39))
        sleep(1)
        shot("02-extrude-dragged")
        let field = app.textFields["Distance"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        let distanceText = (field.value as? String) ?? ""
        let distance = try XCTUnwrap(Double(distanceText.replacingOccurrences(of: ",", with: "")),
                                     "distance reads \(distanceText)")
        XCTAssertNotEqual(distance, 0, "the drag moved the extrude")
        let steps = distance / step
        XCTAssertEqual(steps, steps.rounded(), accuracy: 1e-6,
                       "\(distance) is a whole number of \(step) mm grid steps")

        // The menu: unit and lock.
        grid.tap()
        XCTAssertTrue(app.buttons["GridLockToggle"].waitForExistence(timeout: 3)
                      || app.switches["GridLockToggle"].exists)
        shot("03-grid-menu")
        let lock = app.switches["GridLockToggle"].exists
            ? app.switches["GridLockToggle"] : app.buttons["GridLockToggle"]
        lock.tap()
        sleep(1)
        XCTAssertTrue(((grid.value as? String) ?? "").hasSuffix("locked"),
                      "locking shows on the button")
        shot("04-grid-locked")
    }
}
