//
//  LineChainUITests.swift
//  modlr3dUITests
//
//  Line drawing is drag-only: each drag draws one segment, a drag that starts
//  on the previous end continues the polyline, and ending on the start closes
//  it. Taps with Line armed place nothing (they only select or clear).
//

import XCTest

final class LineChainUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    private func useDefaultLineSnapSettings(_ app: XCUIApplication) {
        // UI tests share the app's UserDefaults across launches. Pin the line
        // construction defaults so the guide-only case cannot make later
        // topology checks order-dependent.
        app.launchArguments += [
            "-os3d.snapToGrid", "YES",
            "-os3d.snapToSketchGuidelines", "YES",
            "-os3d.snapToSketchGuidepoints", "YES",
            "-os3d.snapToFaceGuidepoints", "YES"
        ]
    }

    private func startGroundLineSketch(_ app: XCUIApplication, _ window: XCUIElement) {
        XCTAssertTrue(app.buttons["SketchGroup"].waitForExistence(timeout: 10))
        startSketchTool(app, "Line")
        XCTAssertTrue(app.staticTexts["Choose a sketch plane"].waitForExistence(timeout: 3))
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.80, dy: 0.78)).tap()
        XCTAssertTrue(app.staticTexts["Sketching on ground plane"].waitForExistence(timeout: 3))
        sleep(2) // let the head-on camera animation settle
        lookAtSketch(app)
    }

    func testDragsChainAPolylineAndCloseThePolygon() throws {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        useDefaultLineSnapSettings(app)
        app.launch()
        let window = app.windows.firstMatch
        startGroundLineSketch(app, window)

        func p(_ dx: CGFloat, _ dy: CGFloat) -> XCUICoordinate {
            window.coordinate(withNormalizedOffset: CGVector(dx: dx, dy: dy))
        }

        // Taps no longer place points: draw each side as a drag starting on
        // the previous side's end, and close the square by ending on A.
        p(0.42, 0.42).press(forDuration: 0.15, thenDragTo: p(0.60, 0.42)) // A→B
        usleep(500_000)
        p(0.60, 0.42).press(forDuration: 0.15, thenDragTo: p(0.60, 0.60)) // B→C
        usleep(500_000)
        p(0.60, 0.60).press(forDuration: 0.15, thenDragTo: p(0.42, 0.60)) // C→D
        usleep(500_000)
        p(0.42, 0.60).press(forDuration: 0.15, thenDragTo: p(0.42, 0.42)) // D→A
        sleep(1)

        // Four drags, four segments: exactly four undo steps.
        let undo = app.buttons["UndoButton"]
        XCTAssertTrue(undo.isEnabled, "Drawing the square should push undoable steps")
        for step in 1...4 {
            XCTAssertTrue(undo.isEnabled, "Closed-square Undo step \(step) should exist")
            undo.tap()
        }
        XCTAssertFalse(undo.isEnabled,
                       "A dragged-and-closed square is exactly four line segments")
    }

    func testTapsWithLineArmedPlaceNothing() throws {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        useDefaultLineSnapSettings(app)
        app.launch()
        let window = app.windows.firstMatch
        startGroundLineSketch(app, window)

        func p(_ dx: CGFloat, _ dy: CGFloat) -> XCUICoordinate {
            window.coordinate(withNormalizedOffset: CGVector(dx: dx, dy: dy))
        }

        // The former tap-chain workflow: three taps used to draw A→B→C.
        // Drawing tools now draw by drag only, so nothing is created.
        p(0.42, 0.42).tap()
        usleep(500_000)
        p(0.60, 0.42).tap()
        usleep(500_000)
        p(0.60, 0.60).tap()
        sleep(1)
        XCTAssertFalse(app.buttons["UndoButton"].isEnabled,
                       "Taps with Line armed must not place points or segments")
    }

    func testGuideOnlyDrawingAfterSettingsDismissal() {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        useDefaultLineSnapSettings(app)
        app.launch()
        let window = app.windows.firstMatch
        startGroundLineSketch(app, window)
        app.buttons["ConstraintRailSettings"].tap()
        func setSwitch(_ id: String, on: Bool) {
            let control = app.switches[id].firstMatch
            let form = app.collectionViews.firstMatch
            XCTAssertTrue(form.waitForExistence(timeout: 5))
            func visible() -> Bool {
                control.exists && control.isHittable
                    && form.frame.insetBy(dx: 0, dy: 20).contains(control.frame)
            }
            for _ in 0..<8 where !visible() {
                form.swipeUp()
            }
            XCTAssertTrue(visible(), "\(id): row \(control.frame), form \(form.frame)")
            if (control.value as? String == "1") != on {
                // Hit the visible thumb; row-center taps need not toggle a
                // SwiftUI Form control even when accessibility says hittable.
                control.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
            }
            XCTAssertEqual(control.value as? String, on ? "1" : "0", id)
        }
        setSwitch("SnapToGridToggle", on: false)
        setSwitch("SnapToSketchGuidelinesToggle", on: true)
        setSwitch("SnapToSketchGuidepointsToggle", on: false)
        setSwitch("SnapToFaceGuidepointsToggle", on: false)
        setSwitch("AutoConstrainToggle", on: false)
        app.buttons["ConstraintSettingsDone"].tap()
        XCTAssertFalse(app.buttons["ConstraintSettingsDone"].exists)
        let a = window.coordinate(withNormalizedOffset: CGVector(dx: 0.36, dy: 0.43))
        let b = window.coordinate(withNormalizedOffset: CGVector(dx: 0.62, dy: 0.432))
        a.press(forDuration: 0.2, thenDragTo: b)
        let undo = app.buttons["UndoButton"]
        XCTAssertTrue(undo.isEnabled, "Guide-only drag must create a real undoable segment")
        XCTAssertFalse(app.buttons.matching(NSPredicate(format:
            "identifier == 'ConstraintGlyph' AND label == 'H'")).firstMatch.exists)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "guide-only-after-settings"; shot.lifetime = .keepAlways; add(shot)
        undo.tap()
        XCTAssertFalse(undo.isEnabled, "One drag must create exactly one history entry")
        app.buttons["RedoButton"].tap()
        XCTAssertTrue(undo.isEnabled)
    }

}
