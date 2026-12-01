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

    /// Tool armed: tap a corner → it shows selected (orange); a drag that
    /// starts on it resizes the rectangle instead of drawing a new one. The
    /// same for a picked edge.
    func testPickedCornerAndEdgeDragInsteadOfDrawing() throws {
        let app = XCUIApplication()
        app.launchEnvironment["OS3D_FRESH"] = "1"
        app.launchEnvironment["OS3D_RESET_STORE"] = "1"
        app.launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(app.buttons["SketchGroup"].waitForExistence(timeout: 10))
        func p(_ dx: CGFloat, _ dy: CGFloat) -> XCUICoordinate {
            window.coordinate(withNormalizedOffset: CGVector(dx: dx, dy: dy))
        }
        func at(_ point: CGPoint) -> XCUICoordinate {
            window.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: point.x - window.frame.minX, dy: point.y - window.frame.minY))
        }

        startSketchTool(app, "Rect")
        XCTAssertTrue(app.staticTexts["Choose a sketch plane"].waitForExistence(timeout: 3))
        p(0.80, 0.78).tap()
        XCTAssertTrue(app.staticTexts["Sketching on ground plane"].waitForExistence(timeout: 3))
        sleep(2)
        lookAtSketch(app)
        p(0.32, 0.32).press(forDuration: 0.15, thenDragTo: p(0.68, 0.62))
        sleep(1)

        // The top-right corner marker of the drawn rectangle.
        let markers = app.descendants(matching: .any).matching(identifier: "SketchPointMarker")
            .allElementsBoundByIndex.map { CGPoint(x: $0.frame.midX, y: $0.frame.midY) }
        let corner = try XCTUnwrap(markers.max { ($0.x - $0.y) < ($1.x - $1.y) })

        at(corner).tap()
        let selected = app.descendants(matching: .any)["SelectedRectangleCorner"]
        XCTAssertTrue(selected.waitForExistence(timeout: 3), "the tapped corner shows as selected")

        // Drag the selected corner up and right: it resizes, no new rectangle.
        at(corner).press(forDuration: 0.2, thenDragTo: at(CGPoint(x: corner.x + 80, y: corner.y - 80)))
        sleep(1)
        XCTAssertTrue(selected.exists, "the corner stays selected after its drag")
        XCTAssertGreaterThan(selected.frame.midX, corner.x + 40, "the corner moved with the drag")
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "RectangleCenterControl").count, 1,
                       "the drag edited the rectangle; it drew no second one")

        // Pick the left edge, then drag it outward: the edge arrow is up and
        // the rectangle widens, still one rectangle.
        let left = CGPoint(x: window.frame.minX + window.frame.width * 0.30 + 2,
                           y: window.frame.minY + window.frame.height * 0.50)
        at(left).tap()
        let handle = app.descendants(matching: .any)["SketchRectangleEdgeHandle"]
        XCTAssertTrue(handle.waitForExistence(timeout: 3), "the tapped edge is selected for resizing")
        let handleBefore = handle.frame.midX
        at(left).press(forDuration: 0.2, thenDragTo: at(CGPoint(x: left.x - 60, y: left.y)))
        sleep(1)
        XCTAssertLessThan(handle.frame.midX, handleBefore - 30, "the picked edge moved out with the drag")
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "RectangleCenterControl").count, 1,
                       "the edge drag edited the rectangle; it drew no second one")
    }
}
