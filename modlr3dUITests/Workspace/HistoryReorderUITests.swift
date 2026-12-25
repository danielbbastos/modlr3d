//
//  HistoryReorderUITests.swift
//  modlr3dUITests
//
//  Phase D tranche 6: drag-to-reorder history steps. Backend (MoveFeatureCommand
//  + graph re-eval + broken-ref surfacing) is unit-covered; this drives the
//  History-panel drag and verifies it commits without error. Also slides the
//  "Built to here" bar over a step and back.
//

import XCTest

final class HistoryReorderUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    /// Sketch a rectangle on the ground between two points and extrude the default.
    private func extrudeRect(_ app: XCUIApplication, _ window: XCUIElement,
                             from a: CGVector, to b: CGVector, tapInside: CGVector,
                             height: String = "2") {
        startSketchTool(app, "Rect")
        XCTAssertTrue(app.buttons["ExitSketchButton"].waitForExistence(timeout: 3))
        sleep(2)
        lookAtSketch(app)
        window.coordinate(withNormalizedOffset: a)
            .press(forDuration: 0.15, thenDragTo: window.coordinate(withNormalizedOffset: b))
        app.buttons["ExitSketchButton"].tap(); sleep(1)
        window.coordinate(withNormalizedOffset: tapInside).tap()
        XCTAssertTrue(app.staticTexts["Extrude"].waitForExistence(timeout: 5))
        typeExtrudeHeight(app, height); sleep(1)
    }

    func testDragReorderTwoExtrudes() throws {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        app.launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(app.buttons["SketchGroup"].waitForExistence(timeout: 10))

        // Two independent extrudes → two history rows (both "Extrude").
        // DIFFERENT heights on purpose: both features are named "Extrude", so
        // `HistoryRow-<name>` is identical for the two rows and cannot tell you
        // which one is on top. The row line's label, which ends in its value, can.
        extrudeRect(app, window,
                    from: CGVector(dx: 0.30, dy: 0.40), to: CGVector(dx: 0.44, dy: 0.56),
                    tapInside: CGVector(dx: 0.37, dy: 0.48), height: "2")
        extrudeRect(app, window,
                    from: CGVector(dx: 0.56, dy: 0.40), to: CGVector(dx: 0.70, dy: 0.56),
                    tapInside: CGVector(dx: 0.63, dy: 0.48), height: "3")

        app.buttons["HistoryButton"].firstMatch.tap(); sleep(1)
        let rows = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'HistoryRow-'"))
        XCTAssertEqual(rows.count, 2, "two extrudes → two history rows")
        let att0 = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        att0.name = "before-reorder"; att0.lifetime = .keepAlways; add(att0)

        // Drag the second row onto the first to reorder — and WAIT for the
        // order to actually change. A synthesized press-and-drag onto a
        // SwiftUI reorderable list does not always take; when it did not, the
        // Undo below undid the previous EXTRUDE instead of the reorder, and the
        // test failed at the very end with "1 row" and no clue why. (This was
        // the long-serial-run flake.) One retry, then a failure that says what
        // actually went wrong.
        // The top row's line reads its value ("Extrude, Base, 2 mm").
        func topDistance() -> String { line(0).label }
        let topBefore = topDistance()
        func reorderLanded() -> Bool {
            let deadline = Date().addingTimeInterval(6)
            while Date() < deadline {
                if topDistance() != topBefore { return true }
                usleep(300_000)
            }
            return false
        }
        // The whole row drags: it has no long-press menu any more (its items
        // are in the selected row's ⋯), so a press always lifts the drag.
        func line(_ index: Int) -> XCUIElement {
            rows.element(boundBy: index).descendants(matching: .any)
                .matching(NSPredicate(format: "identifier BEGINSWITH 'HistoryLine-'"))
                .firstMatch
        }
        XCTAssertTrue(line(1).waitForExistence(timeout: 3), "each row has its line")
        line(1).press(forDuration: 0.8, thenDragTo: line(0))
        if !reorderLanded() {
            line(1).press(forDuration: 1.2, thenDragTo: line(0))
            XCTAssertTrue(reorderLanded(),
                          "the drag never reordered the rows — the top row is still "
                          + "\(topBefore), so the Undo below would undo the extrude instead")
        }
        let att1 = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        att1.name = "after-reorder"; att1.lifetime = .keepAlways; add(att1)

        // The reorder committed and left both features healthy (no broken-ref badge).
        let errBadges = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'HistoryError-'"))
        NSLog("M3D_BUG reorder errorBadges=\(errBadges.count) rows=\(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'HistoryRow-'")).count)")
        XCTAssertEqual(errBadges.count, 0, "reordering two independent extrudes must not break refs")
        XCTAssertTrue(app.buttons["UndoButton"].isEnabled)

        // Undo restores; both extrudes survive the round-trip.
        app.buttons["UndoButton"].tap(); sleep(1)
        XCTAssertEqual(
            app.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier BEGINSWITH 'HistoryRow-'")).count,
            2, "undoing the reorder keeps both features")
    }

    /// The bar slides above the only step, which rolls it back, and down again.
    func testSlidingTheBarRollsBackAndForward() throws {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        app.launchEnvironment["M3D_DEBUG_SEED_FEATURE"] = "1"
        app.launch()
        XCTAssertTrue(app.buttons["HistoryButton"].firstMatch.waitForExistence(timeout: 10))
        app.buttons["HistoryButton"].firstMatch.tap()

        let line = app.descendants(matching: .any)["HistoryLine-Box"].firstMatch
        let grip = app.descendants(matching: .any)["RollbackMarkerGrip"].firstMatch
        XCTAssertTrue(line.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(grip.frame.minY, line.frame.midY)

        func slide(by dy: CGFloat) {
            let start = grip.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: dy)))
        }
        func waitForLine(rolledBack: Bool) {
            let format = rolledBack ? "label CONTAINS 'Rolled back'" : "NOT label CONTAINS 'Rolled back'"
            expectation(for: NSPredicate(format: format), evaluatedWith: line)
            waitForExpectations(timeout: 10)
        }
        slide(by: -80)
        waitForLine(rolledBack: true)
        XCTAssertLessThan(grip.frame.maxY, line.frame.midY, "the bar is above the step")
        XCTAssertTrue(app.buttons["ReturnToLatest"].exists)

        slide(by: 80)
        waitForLine(rolledBack: false)
        XCTAssertGreaterThan(grip.frame.minY, line.frame.midY)
        XCTAssertFalse(app.buttons["ReturnToLatest"].exists, "past the last step is the latest")
    }
}
