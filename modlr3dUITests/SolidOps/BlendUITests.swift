//
//  BlendUITests.swift
//  modlr3dUITests
//
//  Phase E tranche 1: drive Chamfer/Fillet end to end — extrude a box, arm the
//  tool, tap an edge, Apply, and verify a healthy feature lands in History.
//

import XCTest

final class BlendUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    private func shot(_ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = name; a.lifetime = .keepAlways; add(a)
    }

    /// The middles of the top face's four edges once `extrudeBox` is done
    /// (normalized): front, right, back and left. On the edges themselves: a
    /// tap farther inside the face takes all four edges, and one off the box
    /// closes the tool.
    private let topEdges: [(CGFloat, CGFloat)] = [
        (0.396, 0.527), (0.667, 0.508), (0.643, 0.426), (0.372, 0.445),
    ]

    /// Extrude a plain rectangle on the ground into a box, then view isometric.
    private func extrudeBox(_ app: XCUIApplication, _ window: XCUIElement, height: String = "2") {
        func p(_ dx: CGFloat, _ dy: CGFloat) -> XCUICoordinate {
            window.coordinate(withNormalizedOffset: CGVector(dx: dx, dy: dy))
        }
        startSketchTool(app, "Rect")
        XCTAssertTrue(app.buttons["ExitSketchButton"].waitForExistence(timeout: 3))
        sleep(2)
        lookAtSketch(app)
        p(0.32, 0.32).press(forDuration: 0.15, thenDragTo: p(0.68, 0.62))
        app.buttons["ExitSketchButton"].tap(); sleep(1)
        p(0.45, 0.45).tap()   // arm extrude on the region
        XCTAssertTrue(app.staticTexts["Extrude"].waitForExistence(timeout: 5))
        typeExtrudeHeight(app, height); sleep(1)
        isometricView(app)
    }

    func testChamferAnEdgeRecordsHealthyFeature() throws {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        app.launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(app.buttons["SketchGroup"].waitForExistence(timeout: 10))

        extrudeBox(app, window)
        shot("01-box")

        // Arm Chamfer from the Modify group.
        tapPaletteTool(app, group: "Modify", id: "ChamferButton")
        XCTAssertTrue(app.buttons["BlendApply"].waitForExistence(timeout: 3),
                      "the blend bar should appear")
        shot("02-chamfer-armed")

        // Tap the body to pick the nearest edge; Apply enables once an edge is in.
        func p(_ dx: CGFloat, _ dy: CGFloat) -> XCUICoordinate {
            window.coordinate(withNormalizedOffset: CGVector(dx: dx, dy: dy))
        }
        let apply = app.buttons["BlendApply"]
        for pt in topEdges {
            p(pt.0, pt.1).tap()
            sleep(1)
            if apply.isEnabled { break }
        }
        XCTAssertTrue(apply.isEnabled, "tapping the body should select an edge and enable Apply")
        shot("03-edge-selected")

        apply.tap(); sleep(2)
        shot("04-after-chamfer")

        // History has a healthy Chamfer feature (no error badge).
        app.buttons["HistoryButton"].firstMatch.tap(); sleep(1)
        XCTAssertTrue(app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'HistoryRow-Chamfer'"))
            .firstMatch.waitForExistence(timeout: 3),
            "a Chamfer feature should be recorded")
        let errors = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'HistoryError-'"))
        NSLog("M3D_BUG chamfer errorBadges=\(errors.count)")
        XCTAssertEqual(errors.count, 0, "the chamfer must evaluate cleanly")
        XCTAssertTrue(app.buttons["UndoButton"].isEnabled)
    }

    func testFilletAnEdgeRecordsHealthyFeature() throws {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        app.launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(app.buttons["SketchGroup"].waitForExistence(timeout: 10))

        extrudeBox(app, window)

        tapPaletteTool(app, group: "Modify", id: "FilletButton")
        XCTAssertTrue(app.buttons["BlendApply"].waitForExistence(timeout: 3),
                      "the blend bar should appear for fillet")

        func p(_ dx: CGFloat, _ dy: CGFloat) -> XCUICoordinate {
            window.coordinate(withNormalizedOffset: CGVector(dx: dx, dy: dy))
        }
        let apply = app.buttons["BlendApply"]
        for pt in topEdges {
            p(pt.0, pt.1).tap()
            sleep(1)
            if apply.isEnabled { break }
        }
        XCTAssertTrue(apply.isEnabled, "tapping the body should select an edge")
        apply.tap(); sleep(2)
        shot("fillet-after")

        app.buttons["HistoryButton"].firstMatch.tap(); sleep(1)
        XCTAssertTrue(app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'HistoryRow-Fillet'"))
            .firstMatch.waitForExistence(timeout: 3),
            "a Fillet feature should be recorded")
        let errors = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'HistoryError-'"))
        NSLog("M3D_BUG fillet errorBadges=\(errors.count)")
        XCTAssertEqual(errors.count, 0, "the fillet must evaluate cleanly")
    }

    func testChamferTwoEdgesInOneFeature() throws {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        app.launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(app.buttons["SketchGroup"].waitForExistence(timeout: 10))

        extrudeBox(app, window)

        tapPaletteTool(app, group: "Modify", id: "ChamferButton")
        XCTAssertTrue(app.buttons["BlendApply"].waitForExistence(timeout: 3))

        func p(_ dx: CGFloat, _ dy: CGFloat) -> XCUICoordinate {
            window.coordinate(withNormalizedOffset: CGVector(dx: dx, dy: dy))
        }
        // Tap around the box until two DISTINCT edges are in (the bar text is
        // the deterministic readout; a repeat tap on the same edge toggles it
        // off, so the loop just keeps going).
        let two = app.staticTexts["2 edges selected"]
        for pt in topEdges {
            p(pt.0, pt.1).tap()
            sleep(1)
            if two.exists { break }
        }
        XCTAssertTrue(two.exists, "two distinct edges should be selected")
        shot("two-edges-selected")

        app.buttons["BlendApply"].tap(); sleep(2)
        shot("two-edges-chamfered")

        // One Chamfer feature covering BOTH edges, evaluated cleanly.
        app.buttons["HistoryButton"].firstMatch.tap(); sleep(1)
        XCTAssertTrue(app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'HistoryRow-Chamfer'"))
            .firstMatch.waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts
            .matching(NSPredicate(format: "label CONTAINS '2 edges'"))
            .firstMatch.exists, "the history subtitle shows the edge count")
        let errors = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'HistoryError-'"))
        XCTAssertEqual(errors.count, 0, "the two-edge chamfer must evaluate cleanly")
    }

    func testDragPastTheMaximumGoesBackToTheStartingSize() throws {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        app.launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(app.buttons["SketchGroup"].waitForExistence(timeout: 10))

        // 8 mm high: room for a drag that stays well below the maximum, and
        // for one that ends far past it.
        extrudeBox(app, window, height: "8")

        tapPaletteTool(app, group: "Modify", id: "ChamferButton")
        XCTAssertTrue(app.buttons["BlendApply"].waitForExistence(timeout: 3))

        func p(_ dx: CGFloat, _ dy: CGFloat) -> XCUICoordinate {
            window.coordinate(withNormalizedOffset: CGVector(dx: dx, dy: dy))
        }
        // Pick one edge → the drag arrow appears on it.
        p(0.396, 0.472).tap(); sleep(1)
        XCTAssertTrue(app.staticTexts["1 edge selected"].waitForExistence(timeout: 3))
        // The size field lives in the tool options popover: open it to read
        // the value, then close it so the arrow can be dragged.
        let options = app.buttons["ToolOptionsButton"].firstMatch
        let field = app.textFields["BlendValueField"]
        func readSize() -> String {
            options.tap()
            _ = field.waitForExistence(timeout: 3)
            let value = (field.value as? String) ?? ""
            options.tap()
            _ = field.waitForNonExistence(timeout: 3)
            return value
        }
        let initial = readSize()
        XCTAssertTrue(app.pullArrowHandle.waitForExistence(timeout: 3),
                      "the size arrow rides the picked edge")
        shot("past-armed")

        // First a drag that stays below the maximum: the arrow does move the
        // size, so an unchanged size below means it went back.
        let grab = app.pullArrowHandle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        grab.press(forDuration: 0.3, thenDragTo: grab.withOffset(CGVector(dx: 12, dy: 24)),
                   withVelocity: XCUIGestureVelocity(60), thenHoldForDuration: 0.5)
        sleep(1)
        let before = readSize()
        XCTAssertNotEqual(before, initial, "a drag below the maximum changes the size")

        // Let go past the maximum, slowly and in a flick: the red arrow goes
        // back to where the drag started, however fast the drag was.
        for (speed, name) in [(60, "slow"), (1500, "fast")] {
            let handle = app.pullArrowHandle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            handle.press(forDuration: 0.3, thenDragTo: handle.withOffset(CGVector(dx: 90, dy: 180)),
                         withVelocity: XCUIGestureVelocity(CGFloat(speed)), thenHoldForDuration: 0.5)
            sleep(1)
            shot("past-\(name)")
            XCTAssertEqual(readSize(), before, "a \(name) drag past the maximum keeps the starting size")
            XCTAssertEqual(app.pullArrowHandle.value as? String, "valid")
            XCTAssertTrue(app.buttons["BlendApply"].isEnabled)
        }
    }

    func testDragArrowScrubsBlendSize() throws {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        app.launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(app.buttons["SketchGroup"].waitForExistence(timeout: 10))

        // Thick enough that the drag below stays well inside what the edge can
        // take: let go past that and the size goes back to where it started.
        extrudeBox(app, window, height: "8")

        tapPaletteTool(app, group: "Modify", id: "ChamferButton")
        XCTAssertTrue(app.buttons["BlendApply"].waitForExistence(timeout: 3))

        func p(_ dx: CGFloat, _ dy: CGFloat) -> XCUICoordinate {
            window.coordinate(withNormalizedOffset: CGVector(dx: dx, dy: dy))
        }
        // Pick one edge → the drag arrow appears on it.
        p(0.396, 0.472).tap(); sleep(1)
        XCTAssertTrue(app.staticTexts["1 edge selected"].waitForExistence(timeout: 3))
        // The size field lives in the tool options popover: open it to read
        // the value, then close it so the arrow can be dragged.
        let options = app.buttons["ToolOptionsButton"].firstMatch
        let field = app.textFields["BlendValueField"]
        func readSize() -> String {
            options.tap()
            _ = field.waitForExistence(timeout: 3)
            let value = (field.value as? String) ?? ""
            options.tap()
            _ = field.waitForNonExistence(timeout: 3)
            return value
        }
        let before = readSize()
        XCTAssertTrue(app.pullArrowHandle.waitForExistence(timeout: 3),
                      "the size arrow rides the picked edge")
        shot("drag-armed")

        // Drag the arrow toward the body interior (the way it points) to grow.
        // A SHORT drag, measured from the handle itself: a few mm at this zoom.
        let handleCenter = app.pullArrowHandle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        dragPullArrow(app, to: handleCenter.withOffset(CGVector(dx: 12, dy: 24)), duration: 0.3)
        sleep(1)
        let after = readSize()
        NSLog("M3D_BUG blendDrag before=\(before) after=\(after)")
        XCTAssertNotEqual(before, after, "dragging the arrow must scrub the size")
        XCTAssertGreaterThan(Double(after.replacingOccurrences(of: ",", with: ".")) ?? 0, 0,
                             "the dragged size stays positive")
        shot("after-drag")

        // The scrubbed size commits like any other.
        let apply = app.buttons["BlendApply"]
        XCTAssertTrue(apply.isEnabled, "a valid dragged size keeps Apply enabled")
        apply.tap(); sleep(2)
        app.buttons["HistoryButton"].firstMatch.tap(); sleep(1)
        XCTAssertTrue(app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'HistoryRow-Chamfer'"))
            .firstMatch.waitForExistence(timeout: 3))
        XCTAssertEqual(app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'HistoryError-'")).count, 0)
    }
}
