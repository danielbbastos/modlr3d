//
//  ConstructionPlaneUITests.swift
//  modlr3dUITests
//
//  Reference ▸ Plane (spec §6.1): the column arms one construction, the bar
//  says what to tap next, Apply enables once the picks define a plane, and
//  the committed plane appears in Items.
//

import XCTest

final class ConstructionPlaneUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    private func appWithCylinder() -> (XCUIApplication, XCUIElement) {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        app.launchEnvironment["M3D_DEBUG_SEED_CYLINDER"] = "1"
        app.launch()
        XCTAssertTrue(app.buttons["ConstructGroup"].waitForExistence(timeout: 10))
        return (app, app.windows.firstMatch)
    }

    private func armPlane(_ app: XCUIApplication, _ construction: String) {
        tapPaletteTool(app, group: "Construct", id: "PlaneButton")
        let entry = app.buttons["PlaneConstruction-" + construction]
        XCTAssertTrue(entry.waitForExistence(timeout: 3), "The Plane menu lists its constructions")
        entry.tap()
    }

    /// The tapped one lists its constructions, another tap (or one on empty
    /// canvas) folds them.
    func testPlaneAndAxisExpandInPlace() throws {
        let (app, window) = appWithCylinder()
        let offset = app.buttons["PlaneConstruction-offset"], twoPoints = app.buttons["AxisConstruction-twoPoints"]
        let plane = app.buttons["PlaneButton"], axis = app.buttons["AxisButton"]

        tapPaletteTool(app, group: "Construct", id: "PlaneButton")
        XCTAssertTrue(offset.waitForExistence(timeout: 3))
        XCTAssertTrue(plane.isHittable && axis.isHittable)

        axis.tap()
        XCTAssertTrue(twoPoints.waitForExistence(timeout: 3))
        XCTAssertFalse(offset.exists)
        axis.tap()
        XCTAssertTrue(twoPoints.waitForNonExistence(timeout: 3))
        XCTAssertTrue(plane.exists)

        plane.tap()
        XCTAssertTrue(offset.waitForExistence(timeout: 3))
        let empty = window.coordinate(withNormalizedOffset: CGVector(dx: 0.80, dy: 0.80))
        empty.tap()
        XCTAssertTrue(offset.waitForNonExistence(timeout: 3))
        XCTAssertTrue(plane.exists, "the first tap outside goes back to Plane and Axis")
        empty.tap()
        XCTAssertTrue(plane.waitForNonExistence(timeout: 3))
    }

    /// In landscape too the main rail stays, and the open column is centred
    /// beside it with the constructions under Plane and Axis.
    func testReferenceColumnIsCentredBesideTheRailInLandscape() throws {
        let (app, _) = appWithCylinder()
        XCUIDevice.shared.orientation = .landscapeLeft
        let offset = app.buttons["PlaneConstruction-offset"]
        let last = app.buttons["PlaneConstruction-parallelToFaceAtPoint"]
        let plane = app.buttons["PlaneButton"], axis = app.buttons["AxisButton"]
        let sketch = app.buttons["SketchGroup"], measure = app.buttons["MeasureButton"]

        tapPaletteTool(app, group: "Construct", id: "PlaneButton")
        XCTAssertTrue(offset.waitForExistence(timeout: 3))
        XCTAssertTrue(sketch.isHittable && measure.isHittable, "the main rail stays")
        XCTAssertEqual(offset.frame.midX, plane.frame.midX, accuracy: 1)
        XCTAssertGreaterThan(offset.frame.minY, axis.frame.maxY)
        let railMiddle = (sketch.frame.minY + measure.frame.maxY) / 2
        XCTAssertEqual((plane.frame.minY + last.frame.maxY) / 2, railMiddle, accuracy: 2)

        plane.tap()
        XCTAssertTrue(offset.waitForNonExistence(timeout: 3))
        XCTAssertEqual((plane.frame.minY + axis.frame.maxY) / 2, railMiddle, accuracy: 2)
    }

    func testOffsetPlaneFromTheCapCommitsToItems() throws {
        let (app, window) = appWithCylinder()

        armPlane(app, "offset")
        XCTAssertTrue(app.staticTexts["Tap a flat face or plane"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["PlaneApply"].isEnabled)
        // The distance lives in the tool options popover.
        app.buttons["ToolOptionsButton"].firstMatch.tap()
        XCTAssertTrue(app.textFields["PlaneOffsetField"].waitForExistence(timeout: 3),
                      "Offset shows its distance")
        app.buttons["ToolOptionsButton"].firstMatch.tap()

        // The flat top cap.
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.33)).tap()
        XCTAssertTrue(app.staticTexts["Drag the arrow, or type a distance"].waitForExistence(timeout: 3),
                      "With its face picked the bar asks for the distance")
        XCTAssertTrue(app.descendants(matching: .any)["PullArrowHandle"].exists,
                      "The offset is driven by the pull arrow")
        XCTAssertTrue(app.buttons["PlaneApply"].isEnabled)
        app.buttons["PlaneApply"].tap()
        XCTAssertFalse(app.buttons["PlaneApply"].exists, "Apply disarms the tool")

        app.buttons["ItemsButton"].tap()
        XCTAssertTrue(app.staticTexts["Planes"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.textFields["ItemName-Plane 1"].exists || app.staticTexts["Plane 1"].exists,
                      "The committed plane should appear in Items")
    }

    func testThreePointsCountsItsPicksAndSwitchingResets() throws {
        let (app, window) = appWithCylinder()

        armPlane(app, "threePoints")
        XCTAssertTrue(app.staticTexts["Tap a point (1 of 3)"].waitForExistence(timeout: 3))
        // The bare ground: a spot on the body would only show its snap points.
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.20, dy: 0.72)).tap()
        XCTAssertTrue(app.staticTexts["Tap a point (2 of 3)"].waitForExistence(timeout: 3))
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.26, dy: 0.84)).tap()
        XCTAssertTrue(app.staticTexts["Tap a point (3 of 3)"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["PlaneClear"].exists)
        XCTAssertFalse(app.buttons["PlaneApply"].isEnabled)

        // Another construction from the bar's menu starts its picks over.
        app.buttons["ToolOptionsButton"].firstMatch.tap()
        app.buttons["PlaneConstructionMenu"].tap()
        app.buttons["Plane Parallel to Face at Point"].tap()
        if app.buttons["PlaneConstructionMenu"].exists {
            app.buttons["ToolOptionsButton"].firstMatch.tap()
        }
        XCTAssertTrue(app.staticTexts["Tap a flat face or plane (1 of 2)"].waitForExistence(timeout: 3))

        app.buttons["PlaneCancel"].tap()
        XCTAssertFalse(app.buttons["PlaneApply"].exists)
    }
}
