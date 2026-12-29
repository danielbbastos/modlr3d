//
//  ToolOptionsWindowUITests.swift
//  modlr3dUITests
//
//  The tool settings open in the same floating window from each place their
//  button can be (Settings ▸ Tool Settings Location): whole on screen,
//  clear of the button, and closed by its x or by the button.
//

import XCTest

final class ToolOptionsWindowUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    func testOpensFromTheArrow() { openAndClose(location: "valuePill") }
    func testOpensFromTheRail() { openAndClose(location: "railLabel") }
    func testOpensFromTheTopPill() { openAndClose(location: "topPill") }

    private func openAndClose(location: String) {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        app.launchArguments += ["-mdlr.modifyToolOptionsLocation", location]
        app.launch()
        let window = app.windows.firstMatch

        XCTAssertTrue(app.buttons["SketchGroup"].waitForExistence(timeout: 10))
        startSketchTool(app, "Rect")
        XCTAssertTrue(app.buttons["ExitSketchButton"].waitForExistence(timeout: 3))
        sleep(2) // camera animation
        lookAtSketch(app)
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.34, dy: 0.40))
            .press(forDuration: 0.15, thenDragTo:
                window.coordinate(withNormalizedOffset: CGVector(dx: 0.48, dy: 0.56)))
        app.buttons["ExitSketchButton"].tap()
        sleep(1)
        // Leaving the sketch armed Extrude on the new rectangle: drop that first.
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.70, dy: 0.70)).tap()
        sleep(1)
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.41, dy: 0.48)).tap()
        XCTAssertTrue(app.staticTexts["Extrude"].waitForExistence(timeout: 5))

        let button = app.buttons["ToolOptionsButton"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        button.tap()
        let title = app.staticTexts["ToolOptionsWindowTitle"]
        XCTAssertTrue(title.waitForExistence(timeout: 3))
        XCTAssertEqual(title.label, "Extrude")
        let close = app.buttons["ToolOptionsClose"].firstMatch
        XCTAssertTrue(window.frame.contains(title.frame) && window.frame.contains(close.frame))
        XCTAssertFalse(title.frame.union(close.frame).intersects(button.frame), "clear of its button")
        let apply = app.buttons["ToolApplyButton"].firstMatch
        XCTAssertFalse(title.frame.union(close.frame).intersects(apply.frame), "clear of the top pill")
        XCTAssertTrue(close.isHittable)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "options-" + location
        shot.lifetime = .keepAlways
        add(shot)

        close.tap()
        XCTAssertTrue(title.waitForNonExistence(timeout: 3))
        // Again, near either side: the window took taps beside it, and the
        // canvas under an arrow's button took some and closed the tool.
        for x in [0.5, 0.8, 0.2] {
            let spot = button.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.5))
            spot.tap()
            XCTAssertTrue(title.waitForExistence(timeout: 3))
            spot.tap()
            XCTAssertTrue(title.waitForNonExistence(timeout: 3), "the button closes it too, at \(x)")
            XCTAssertTrue(button.exists, "and the tool stays")
        }
    }
}
