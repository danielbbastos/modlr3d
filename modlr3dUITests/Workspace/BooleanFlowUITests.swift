//
//  BooleanFlowUITests.swift
//  modlr3dUITests
//
//  Boolean flow: create two bodies by sketching rectangles and
//  extruding them, select one, arm Subtract, tap the other, Apply, and verify
//  the operation completes (tool body consumed, result selected).
//

import XCTest

final class BooleanFlowUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    /// Draws a rectangle between two normalized points and extrudes it via
    /// the numeric bar (works in the head-on sketch view).
    private func makeBody(
        in app: XCUIApplication,
        from start: CGVector, to end: CGVector, tapInside: CGVector,
        newBody: Bool = false
    ) {
        let window = app.windows.firstMatch
        startSketchTool(app, "Rect")
        // Plane pickers appear; tap the bare ground to sketch there.
        XCTAssertTrue(app.buttons["ExitSketchButton"].waitForExistence(timeout: 3))
        sleep(2) // camera animation to head-on
        lookAtSketch(app)

        window.coordinate(withNormalizedOffset: start)
            .press(forDuration: 0.15, thenDragTo: window.coordinate(withNormalizedOffset: end))
        app.buttons["ExitSketchButton"].tap()
        // The rectangle just drawn is still selected, so Exit Sketch arms
        // Extrude on it; an empty tap drops that, and the tap inside the
        // profile arms it again.
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
        sleep(1)

        window.coordinate(withNormalizedOffset: tapInside).tap()
        XCTAssertTrue(app.staticTexts["Extrude"].waitForExistence(timeout: 5))
        if newBody {
            // The profile overlaps the body already there, so the extrude
            // offers a boolean: keep them separate, or there is nothing to
            // subtract later.
            let segment = app.buttons["New Body"].firstMatch
            XCTAssertTrue(segment.waitForExistence(timeout: 3))
            segment.tap()
        }
        typeExtrudeHeight(app)
        // The commit dismisses the keyboard + extrude bar, and the tool
        // palette re-centers. A palette tap issued mid-animation uses a stale
        // frame and lands one button off (a group's tap armed Measure).
        // Wait for the bar to leave, then let the palette settle.
        XCTAssertTrue(app.staticTexts["Extrude"].waitForNonExistence(timeout: 5))
        sleep(1)
    }

    func testSubtractFlow() throws {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        app.launch()
        XCTAssertTrue(app.buttons["SketchGroup"].waitForExistence(timeout: 10))

        // Two separate bodies. The camera stays head-on between sketches, so
        // screen coordinates map stably onto the ground plane.
        // The two must OVERLAP: a subtract whose tool never reaches the
        // target is refused with a notice now (bug report a1ee4e4a) instead
        // of silently handing back an unchanged body, so side-by-side boxes
        // would never exercise the CSG at all. The second is dragged
        // right-to-left so the stroke STARTS clear of the first body.
        makeBody(
            in: app,
            from: CGVector(dx: 0.30, dy: 0.42), to: CGVector(dx: 0.45, dy: 0.58),
            tapInside: CGVector(dx: 0.37, dy: 0.5)
        )
        makeBody(
            in: app,
            from: CGVector(dx: 0.58, dy: 0.58), to: CGVector(dx: 0.43, dy: 0.42),
            tapInside: CGVector(dx: 0.52, dy: 0.5),
            newBody: true
        )

        let window = app.windows.firstMatch

        // Select the first body from the Items list: on the canvas a single
        // tap picks its top face (arming Offset Face) and a double-tap reopens
        // the sketch beneath it, while a boolean needs the whole body.
        app.buttons["ItemsButton"].tap()
        let firstBody = app.otherElements["ItemRow-Extrude"].firstMatch
        XCTAssertTrue(firstBody.waitForExistence(timeout: 3))
        firstBody.tap()
        app.buttons["ItemsButton"].tap()
        sleep(1)
        let deleteButton = app.buttons["DeleteButton"]
        XCTAssertTrue(deleteButton.isEnabled, "First body should be selected")
        // Selecting slides the info strip in and the palette re-centers; a
        // palette tap mid-animation lands on a stale frame one button off
        // (a group's tap armed Measure). Let it settle.
        sleep(1)

        // Arm Subtract (in the Modify flyout) and tap the second body.
        app.buttons["ModifyGroup"].tap()
        let subtractButton = app.buttons.matching(NSPredicate(format: "label == %@", "Subtract")).firstMatch
        XCTAssertTrue(subtractButton.waitForExistence(timeout: 2))
        XCTAssertTrue(subtractButton.isEnabled)
        subtractButton.tap()
        let apply = app.buttons["ToolApplyButton"]
        XCTAssertTrue(apply.waitForExistence(timeout: 3))
        XCTAssertFalse(apply.isEnabled, "one body cannot be cut yet")

        window.coordinate(withNormalizedOffset: CGVector(dx: 0.52, dy: 0.5)).tap()

        // Each picked body has its badge, and Apply commits the preview.
        let badges = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "BooleanBadge-"))
        XCTAssertTrue(badges.element(boundBy: 1).waitForExistence(timeout: 5))
        XCTAssertEqual(badges.count, 2)
        expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: apply)
        waitForExpectations(timeout: 15)
        apply.tap()

        // Computation completes and the result stays selected.
        XCTAssertTrue(badges.firstMatch.waitForNonExistence(timeout: 15))
        let selected = NSPredicate(format: "isEnabled == true")
        expectation(for: selected, evaluatedWith: deleteButton)
        waitForExpectations(timeout: 15)
    }
}
