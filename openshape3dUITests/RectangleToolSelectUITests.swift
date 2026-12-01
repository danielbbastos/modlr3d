//
//  RectangleToolSelectUITests.swift
//  openshape3dUITests
//
//  With the Diagonal or Center Rectangle armed, rectangles are DRAWN (a
//  drag); taps no longer place a corner and then the opposite corner. A tap
//  on existing geometry selects it instead, so it can be resized with the
//  tool still armed (the reference app).
//

import XCTest

final class RectangleToolSelectUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    func testTapsSelectGeometryAndNeverPlaceARectangle() throws {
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

        // Two taps on empty canvas: no cross, no second rectangle.
        p(0.20, 0.80).tap(); sleep(1)
        p(0.40, 0.90).tap(); sleep(1)

        // A tap on the existing rectangle's top edge selects it, tool armed:
        // its resize arrow appears.
        p(0.50, 0.304).tap()
        XCTAssertTrue(app.descendants(matching: .any)["SketchRectangleEdgeHandle"]
                        .waitForExistence(timeout: 3),
                      "a tap with the Rectangle tool selects the edge for resizing")

        // Only the first rectangle was ever drawn: one undo empties the stack.
        let undo = app.buttons["UndoButton"]
        XCTAssertTrue(undo.isEnabled)
        undo.tap(); sleep(1)
        XCTAssertFalse(undo.isEnabled, "the two empty taps drew no rectangle")
    }
}
