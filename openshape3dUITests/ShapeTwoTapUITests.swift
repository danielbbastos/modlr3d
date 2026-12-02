//
//  ShapeTwoTapUITests.swift
//  openshape3dUITests
//
//  Circle, Ellipse and Polygon are DRAWN by dragging from the centre. The
//  two-tap placement (#142: centre tap, then radius tap) was removed, as for
//  Rectangle: taps on empty space draw nothing, taps on geometry select it.
//

import XCTest

final class ShapeTwoTapUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    private func launchIntoGroundSketch(tool: String) -> (XCUIApplication, XCUIElement) {
        let app = XCUIApplication()
        app.launchEnvironment["OS3D_FRESH"] = "1"
        app.launchEnvironment["OS3D_RESET_STORE"] = "1"
        app.launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(app.buttons["SketchGroup"].waitForExistence(timeout: 10))
        startSketchTool(app, tool)
        XCTAssertTrue(app.staticTexts["Choose a sketch plane"].waitForExistence(timeout: 3))
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.80, dy: 0.78)).tap()
        XCTAssertTrue(app.staticTexts["Sketching on ground plane"].waitForExistence(timeout: 3))
        sleep(2) // let the head-on camera animation settle
        lookAtSketch(app)
        return (app, window)
    }

    private func point(_ window: XCUIElement, _ dx: CGFloat, _ dy: CGFloat) -> XCUICoordinate {
        window.coordinate(withNormalizedOffset: CGVector(dx: dx, dy: dy))
    }

    /// Undo until it disables; how many steps that took.
    private func undoSteps(_ app: XCUIApplication, limit: Int = 6) -> Int {
        let undo = app.buttons["UndoButton"]
        var steps = 0
        while undo.isEnabled, steps < limit {
            undo.tap()
            usleep(400_000)
            steps += 1
        }
        return steps
    }

    /// Two taps on empty canvas draw nothing with any centre-first tool.
    private func assertTwoTapsDrawNothing(tool: String) {
        let (app, window) = launchIntoGroundSketch(tool: tool)
        let undo = app.buttons["UndoButton"]
        XCTAssertFalse(undo.isEnabled, "a fresh sketch has nothing to undo")
        point(window, 0.50, 0.55).tap()
        usleep(600_000)
        point(window, 0.62, 0.61).tap()
        sleep(1)
        XCTAssertFalse(undo.isEnabled, "\(tool): two taps place no shape")
    }

    func testCircleTapsDrawNothing() throws { assertTwoTapsDrawNothing(tool: "Circle") }
    func testPolygonTapsDrawNothing() throws { assertTwoTapsDrawNothing(tool: "Polygon") }
    func testEllipseTapsDrawNothing() throws { assertTwoTapsDrawNothing(tool: "Ellipse") }

    func testDraggingStillDrawsACircle() throws {
        let (app, window) = launchIntoGroundSketch(tool: "Circle")
        point(window, 0.50, 0.55).press(forDuration: 0.15, thenDragTo: point(window, 0.60, 0.55))
        sleep(1)
        XCTAssertTrue(app.descendants(matching: .any)["CircleCenterControl"].firstMatch.waitForExistence(timeout: 3))
        XCTAssertEqual(undoSteps(app), 1)
    }

    func testATapFollowedByADragElsewhereIsAnOrdinaryDrag() throws {
        let (app, window) = launchIntoGroundSketch(tool: "Circle")
        point(window, 0.30, 0.40).tap()      // a stray first tap
        usleep(600_000)
        // Press far from it and drag: the circle is centred where the drag began.
        point(window, 0.55, 0.60).press(forDuration: 0.15, thenDragTo: point(window, 0.63, 0.60))
        sleep(1)
        let center = app.descendants(matching: .any)["CircleCenterControl"].firstMatch
        XCTAssertTrue(center.waitForExistence(timeout: 3))
        let expected = point(window, 0.55, 0.60).screenPoint
        XCTAssertEqual(center.frame.midX, expected.x, accuracy: 30, "centred on the drag's start, not the stray tap")
        XCTAssertEqual(center.frame.midY, expected.y, accuracy: 30)
        XCTAssertEqual(undoSteps(app), 1)
    }
}
