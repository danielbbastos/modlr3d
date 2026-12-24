//
//  ExtrudeFlowUITests.swift
//  modlr3dUITests
//
//  The core loop end-to-end: sketch a rectangle base, exit sketching,
//  then turn the filled profile into a solid by tapping it (numeric extrude).
//  A drag on the profile orbits; it does not extrude.
//

import XCTest

final class ExtrudeFlowUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    private func drawRectangle(in app: XCUIApplication) {
        let window = app.windows.firstMatch
        XCTAssertTrue(app.buttons["SketchGroup"].waitForExistence(timeout: 10))
        startSketchTool(app, "Rect")
        // Plane pickers appear; tap the bare ground to sketch there.
        XCTAssertTrue(app.buttons["ExitSketchButton"].waitForExistence(timeout: 3))
        sleep(2) // camera animation
        lookAtSketch(app)
        let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.42, dy: 0.42))
        let end = window.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.60))
        start.press(forDuration: 0.15, thenDragTo: end)

        app.buttons["ExitSketchButton"].tap()
        dropSketchSelection(app)
    }

    /// The extruded bodies in the Items panel, which this opens.
    private func listedBodies(in app: XCUIApplication) -> XCUIElementQuery {
        app.buttons["ItemsButton"].tap()
        XCTAssertTrue(app.staticTexts["Bodies"].waitForExistence(timeout: 3))
        return app.otherElements.matching(NSPredicate(format: "identifier BEGINSWITH 'ItemRow-Extrude'"))
    }

    func testTapProfileThenExtrudeButton() throws {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        app.launch()

        drawRectangle(in: app)

        // Tap inside the filled profile → jumps into the Extrude command.
        let window = app.windows.firstMatch
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.53, dy: 0.51)).tap()
        XCTAssertTrue(app.staticTexts["Extrude"].waitForExistence(timeout: 5),
                      "Tapping a filled profile should start extruding")

        // Arming starts at zero height — type one to commit.
        typeExtrudeHeight(app)

        // Commit closes the tool, leaves nothing selected and adds the body.
        XCTAssertFalse(app.staticTexts["Extrude"].exists)
        XCTAssertFalse(app.buttons["DeleteButton"].isEnabled, "A finished tool leaves nothing selected")
        XCTAssertEqual(listedBodies(in: app).count, 1, "The extrude should add one body")
    }

    func testSymmetricToggleCommitsExtrude() throws {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        app.launch()

        drawRectangle(in: app)

        let window = app.windows.firstMatch
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.53, dy: 0.51)).tap()
        XCTAssertTrue(app.staticTexts["Extrude"].waitForExistence(timeout: 5))

        // Symmetric sides: distance is per-side, the solid grows both ways
        // (total depth 2× — asserted at the kernel level in ProfileTests).
        openToolOptions(app)
        let symmetric = app.switches["ExtrudeSymmetricToggle"].firstMatch
        XCTAssertTrue(symmetric.waitForExistence(timeout: 3), "Extrude's settings show the Symmetric toggle")
        XCTAssertEqual(symmetric.value as? String, "0")
        symmetric.switches.firstMatch.tap()
        XCTAssertEqual(symmetric.value as? String, "1")

        typeExtrudeHeight(app)

        // The committed extrude is symmetric, in History as well.
        XCTAssertFalse(app.staticTexts["Extrude"].exists)
        app.buttons["HistoryButton"].firstMatch.tap()
        // Its row reopens it in the Extrude tool, symmetric.
        let line = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'HistoryLine-'")).firstMatch
        XCTAssertTrue(line.waitForExistence(timeout: 4), "History should list the extrude")
        line.tap()
        let recorded = app.switches["ExtrudeSymmetricToggle"].firstMatch
        XCTAssertTrue(recorded.waitForExistence(timeout: 4), "the Extrude tool opens on the step")
        XCTAssertEqual(recorded.value as? String, "1")
        app.buttons["ToolCancelButton"].firstMatch.tap()
        app.buttons["HistoryButton"].firstMatch.tap()

        // Two undoable commands (sketch + extrude).
        let undo = app.buttons["UndoButton"]
        XCTAssertTrue(undo.isEnabled)
        undo.tap() // undo symmetric extrude
        XCTAssertTrue(undo.isEnabled, "Sketch command should remain")
        undo.tap() // undo sketch entity
        XCTAssertFalse(undo.isEnabled)
    }

    func testBooleanBadgeNewBodyKeepsBothBodies() throws {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        app.launch()

        let window = app.windows.firstMatch
        XCTAssertTrue(app.buttons["SketchGroup"].waitForExistence(timeout: 10))

        // Body A.
        startSketchTool(app, "Rect")
        XCTAssertTrue(app.buttons["ExitSketchButton"].waitForExistence(timeout: 3))
        sleep(2) // camera animation
        lookAtSketch(app)
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.30, dy: 0.42))
            .press(forDuration: 0.15, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.58)))
        app.buttons["ExitSketchButton"].tap()
        dropSketchSelection(app)
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.37, dy: 0.50)).tap()
        XCTAssertTrue(app.staticTexts["Extrude"].waitForExistence(timeout: 5))
        typeExtrudeHeight(app)
        XCTAssertFalse(app.staticTexts["Extrude"].exists)

        // Profile B overlaps body A; tap point sits outside A's footprint.
        startSketchTool(app, "Rect")
        XCTAssertTrue(app.buttons["ExitSketchButton"].waitForExistence(timeout: 3))
        sleep(2)
        lookAtSketch(app)
        // Drawn from the far corner: the stroke must START on empty space
        // (a stroke starting on rect A's outline would drag-edit it, A3).
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.60, dy: 0.58))
            .press(forDuration: 0.15, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.40, dy: 0.42)))
        app.buttons["ExitSketchButton"].tap()
        dropSketchSelection(app)
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.50)).tap()
        XCTAssertTrue(app.staticTexts["Extrude"].waitForExistence(timeout: 5))

        // Result → New Body: the overlap must NOT auto-union.
        openToolOptions(app)
        let newBody = app.buttons["ExtrudeResult-New Body"].firstMatch
        XCTAssertTrue(newBody.waitForExistence(timeout: 3), "Extrude's settings show the Result choices")
        newBody.tap()
        XCTAssertTrue(newBody.isSelected)
        typeExtrudeHeight(app)

        // Two bodies now. Select the new one (listed last) and delete it.
        let bodies = listedBodies(in: app)
        XCTAssertEqual(bodies.count, 2, "New Body must not join the two")
        bodies.element(boundBy: 1).tap()
        let deleteButton = app.buttons["DeleteButton"]
        XCTAssertTrue(deleteButton.isEnabled)
        deleteButton.tap()
        XCTAssertTrue(bodies.element(boundBy: 1).waitForNonExistence(timeout: 5))
        XCTAssertEqual(bodies.count, 1)
        app.buttons["ItemsButton"].tap()

        // Body A must survive as a separate body: tapping its own part of the
        // footprint selects it again. (Had the commit auto-unioned, deleting
        // the result would have emptied the scene.)
        sleep(1)
        XCTAssertFalse(deleteButton.isEnabled)
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.50)).tap()
        let predicate = NSPredicate(format: "isEnabled == true")
        expectation(for: predicate, evaluatedWith: deleteButton)
        waitForExpectations(timeout: 5)
    }

    /// A finger drag that starts on a sketch region orbits; it no longer
    /// pulls the region into an extrude (that hijacked orbit drags).
    func testDragOnProfileOrbitsInsteadOfExtruding() throws {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        app.launch()

        drawRectangle(in: app)

        let window = app.windows.firstMatch
        let dragStart = window.coordinate(withNormalizedOffset: CGVector(dx: 0.53, dy: 0.51))
        let dragEnd = window.coordinate(withNormalizedOffset: CGVector(dx: 0.53, dy: 0.30))
        dragStart.press(forDuration: 0.15, thenDragTo: dragEnd)
        sleep(1)

        XCTAssertFalse(app.staticTexts["Extrude"].exists,
                       "Dragging a region must not arm the Extrude tool")
        let undo = app.buttons["UndoButton"]
        XCTAssertTrue(undo.isEnabled)
        undo.tap() // undo the sketch entity — nothing else was recorded
        XCTAssertFalse(undo.isEnabled, "The drag recorded no extrude")
    }
}
