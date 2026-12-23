//
//  NumericFieldSelectUITests.swift
//  modlr3dUITests
//
//  Tapping a number field selects its current value, so the first thing typed
//  replaces it instead of being appended to it — on the app's number pad and
//  on the system keyboard alike.
//

import XCTest

final class NumericFieldSelectUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    /// The extrude Distance field opens the number pad seeded with the current
    /// distance; the first digit replaces it.
    func testPadReplacesTheSeededValue() throws {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        app.launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(app.buttons["SketchGroup"].waitForExistence(timeout: 10))
        func p(_ dx: CGFloat, _ dy: CGFloat) -> XCUICoordinate {
            window.coordinate(withNormalizedOffset: CGVector(dx: dx, dy: dy))
        }

        startSketchTool(app, "Rect")
        XCTAssertTrue(app.buttons["ExitSketchButton"].waitForExistence(timeout: 3))
        sleep(2)
        lookAtSketch(app)
        p(0.32, 0.32).press(forDuration: 0.15, thenDragTo: p(0.68, 0.62))
        app.buttons["ExitSketchButton"].tap(); sleep(1)
        p(0.45, 0.45).tap()
        XCTAssertTrue(app.staticTexts["Extrude"].waitForExistence(timeout: 5))

        openToolOptions(app)
        let field = app.textFields["Distance"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        let seeded = (field.value as? String) ?? ""
        XCTAssertFalse(seeded.isEmpty, "the field shows the current distance")

        field.tap()
        XCTAssertTrue(app.buttons["Keypad-3"].waitForExistence(timeout: 3))
        app.buttons["Keypad-3"].tap()
        app.buttons["Keypad-0"].tap()
        XCTAssertEqual(field.value as? String, "30",
                       "the first digit replaces the seeded \(seeded), later ones append")
    }

    /// A tool-bar field on the system keyboard selects its value on focus.
    func testSystemKeyboardFieldSelectsItsValue() throws {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        app.launchEnvironment["M3D_DEBUG_SEED_CYLINDER"] = "1"
        app.launch()
        XCTAssertTrue(app.buttons["ConstructGroup"].waitForExistence(timeout: 10))

        tapPaletteTool(app, group: "Construct", id: "PlaneButton")
        let entry = app.buttons["PlaneConstruction-offset"]
        XCTAssertTrue(entry.waitForExistence(timeout: 3))
        entry.tap()

        // The offset field lives in the tool options popover.
        app.buttons["ToolOptionsButton"].firstMatch.tap()
        let field = app.textFields["PlaneOffsetField"]
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        let seeded = (field.value as? String) ?? ""
        XCTAssertFalse(seeded.isEmpty, "the field shows the current offset")

        field.tap()
        sleep(1)   // the selection lands one main-queue turn after focus
        field.typeText("7")
        XCTAssertEqual(field.value as? String, "7",
                       "typing replaces the seeded \(seeded) instead of appending")
    }
}
