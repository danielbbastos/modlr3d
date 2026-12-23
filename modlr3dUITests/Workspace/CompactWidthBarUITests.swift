//
//  CompactWidthBarUITests.swift
//  modlr3dUITests
//
//  iPhone-width regression guard for the bottom contextual bars.
//
//  The bars used to lay out as a single fixed HStack sized for iPad. At iPhone
//  width SwiftUI compressed each label to its minimum and wrapped it one
//  character per line: "Extrude", "Offset Plane" and "Cancel" each became a
//  vertical stack of letters, the Extrude button rendered as an unlabelled blue
//  pill, and the bar ate ~40% of the screen — pushing the tool palette's last
//  entries off. See marketing/bugs/iphone-extrude-bar-broken.png.
//
//  The assertions here are geometric on purpose. A per-character-wrapped button
//  still reports the full `label` string to XCUITest, so comparing labels alone
//  cannot catch the bug; what actually distinguishes a healthy text button is
//  that it is wider than it is tall.
//
//  These tests are meaningful only where the horizontal size class is compact,
//  so they skip themselves on iPad rather than failing there.
//

import XCTest

final class CompactWidthBarUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    /// Launches straight into the seeded document, matching the bug repro.
    private func launchSeeded() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        app.launchEnvironment["M3D_DEBUG_SEED"] = "1"
        app.launchEnvironment["M3D_AUTO_OPEN"] = "1"
        app.launch()
        return app
    }

    /// iPad lays these bars out as one row by design; only compact width is
    /// under test. 500pt is comfortably above every iPhone portrait width and
    /// below every iPad one.
    private func skipUnlessCompact(_ app: XCUIApplication) throws {
        let width = app.windows.firstMatch.frame.width
        try XCTSkipUnless(width > 0 && width < 500,
                          "Compact-width layout test; window is \(width)pt wide")
    }

    /// A healthy text control is a horizontal pill. When the label wraps one
    /// character per line it becomes narrow and very tall, which is exactly the
    /// shape this asserts against. Pass `hittable: false` for a button in the
    /// navigation bar's row: the bar hands it its taps, but XCTest still
    /// reports it as covered, so press it instead.
    private func assertReadsHorizontally(_ element: XCUIElement,
                                         minimumWidth: CGFloat,
                                         _ what: String,
                                         hittable: Bool = true,
                                         file: StaticString = #filePath,
                                         line: UInt = #line) {
        XCTAssertTrue(element.waitForExistence(timeout: 5),
                      "\(what) should exist", file: file, line: line)
        if hittable {
            XCTAssertTrue(element.isHittable,
                          "\(what) should be hittable, not clipped or covered",
                          file: file, line: line)
        }
        let frame = element.frame
        XCTAssertGreaterThan(frame.width, frame.height,
                             "\(what) is taller than it is wide — its label is wrapping vertically",
                             file: file, line: line)
        XCTAssertGreaterThan(frame.width, minimumWidth,
                             "\(what) is only \(frame.width)pt wide — its label is truncated",
                             file: file, line: line)
    }

    /// QA-29 at compact width: a line against the (left) palette opens its
    /// keypad clear of the palette, on screen, with the commit key reachable.
    func testEdgeKeypadIsUsableAtCompactWidth() throws {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        app.launch()
        try skipUnlessCompact(app)
        let window = app.windows.firstMatch
        func p(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
            window.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
        }
        XCTAssertTrue(app.buttons["SketchGroup"].waitForExistence(timeout: 10))
        startSketchTool(app, "Line")
        XCTAssertTrue(app.buttons["ExitSketchButton"].waitForExistence(timeout: 3))
        sleep(2)
        let palette = app.buttons["Line"].firstMatch
        XCTAssertTrue(palette.waitForExistence(timeout: 3))

        // A line starting just right of the palette.
        p(0.30, 0.45).press(forDuration: 0.15, thenDragTo: p(0.62, 0.45))
        // A completed line keeps its readout selected — no selection tap.
        let label = app.buttons["DimensionLabel"].firstMatch
        XCTAssertTrue(label.waitForExistence(timeout: 3), "A completed line should show its length label")
        sleep(1)
        XCTAssertGreaterThanOrEqual(label.frame.minX, palette.frame.maxX,
                                    "The length badge must not sit under the palette at compact width")
        label.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let keypad = app.otherElements["NumericKeypad"].firstMatch
        XCTAssertTrue(keypad.waitForExistence(timeout: 3), "The badge tap should open the keypad")
        XCTAssertGreaterThanOrEqual(keypad.frame.minX, palette.frame.maxX,
                                    "The keypad must stay clear of the palette at compact width")
        XCTAssertLessThanOrEqual(keypad.frame.maxX, window.frame.maxX)
        XCTAssertLessThanOrEqual(keypad.frame.maxY, window.frame.maxY)
        let commit = app.buttons["KeypadCommit"].firstMatch
        XCTAssertTrue(commit.isHittable, "The commit key must be reachable at compact width")
        commit.tap()
    }

    /// The extrude bar: the worst of the two reported cases.
    func testExtrudeBarIsUsableAtCompactWidth() throws {
        let app = launchSeeded()
        try skipUnlessCompact(app)

        // Tap the seeded box's top face to arm extrude.
        let window = app.windows.firstMatch
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.27)).tap()
        XCTAssertTrue(app.staticTexts["Extrude"].waitForExistence(timeout: 5),
                      "Tapping the top face should arm the extrude bar")

        // The top tool pill's Apply and Cancel must read horizontally.
        assertReadsHorizontally(app.buttons["ToolApplyButton"], minimumWidth: 44, "Apply button")
        assertReadsHorizontally(app.buttons["ToolCancelButton"], minimumWidth: 44, "Cancel button")

        // The Modify submenu never scrolls: rows that do not fit move into
        // More, so Cancel selection and Delete stay reachable.
        XCTAssertTrue(app.buttons["CancelSelectionButton"].isHittable)
        let delete = app.buttons.containing(.staticText, identifier: "Delete").firstMatch
        XCTAssertTrue(delete.waitForExistence(timeout: 3))
        XCTAssertTrue(delete.isHittable, "Delete must stay reachable while extruding")

        // …and the pill must not swallow the viewport: it hangs from the top.
        let pillBottom = app.buttons["ToolApplyButton"].frame.maxY
        let screenHeight = window.frame.height
        XCTAssertLessThan(pillBottom, screenHeight * 0.4,
                          "The tool pill reaches \(pillBottom)pt down a \(screenHeight)pt screen — too tall")
    }

    /// Landscape is the tightest case: on every iPhone but the Max/Plus the
    /// width stays compact while the height drops to ~390pt, so the bar, the
    /// info strip and the tool palette are all competing for it.
    ///
    /// Unlike the tests above this one runs everywhere — reading horizontally
    /// and staying reachable are requirements in both size classes, so there is
    /// nothing to skip.
    func testExtrudeBarIsUsableInLandscape() throws {
        let app = launchSeeded()
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }

        let window = app.windows.firstMatch
        let topFace = window.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.30))
        topFace.tap()
        XCTAssertTrue(app.staticTexts["Extrude"].waitForExistence(timeout: 5),
                      "Tapping the top face should arm the extrude bar in landscape")

        // On iPad the pill is in the navigation bar's row; both buttons are
        // pressed at the end of the test.
        let apply = app.buttons["ToolApplyButton"]
        let cancel = app.buttons["ToolCancelButton"]
        assertReadsHorizontally(apply, minimumWidth: 44, "Apply button", hittable: false)
        assertReadsHorizontally(cancel, minimumWidth: 44, "Cancel button", hittable: false)

        // In ~390pt the Modify submenu cannot show every tool: the rest move
        // into More (no scrolling), and the lit Extrude row stays on the rail.
        XCTAssertTrue(app.buttons["CancelSelectionButton"].isHittable)
        XCTAssertTrue(app.buttons["ExtrudeButton"].isHittable)
        if app.buttons["RailMoreButton"].exists {
            app.buttons["RailMoreButton"].tap()
            XCTAssertTrue(app.buttons["IntersectButton"].firstMatch.waitForExistence(timeout: 3)
                          || app.buttons["Intersect"].firstMatch.waitForExistence(timeout: 3),
                          "The overflowing tools sit in the More column")
            app.buttons["RailMoreButton"].tap()
        }
        let delete = app.buttons["DeleteButton"]
        XCTAssertTrue(delete.waitForExistence(timeout: 3))
        XCTAssertTrue(delete.isHittable, "Delete must stay reachable in landscape")

        // The pill hangs from the top and leaves the model visible.
        let pillBottom = apply.frame.maxY
        let screenHeight = window.frame.height
        XCTAssertLessThan(pillBottom, screenHeight * 0.5,
                          "The pill reaches \(pillBottom)pt down a \(screenHeight)pt landscape screen")

        // Both buttons take a tap: each closes the tool.
        cancel.tap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 3), "Cancel must be reachable in landscape")
        sleep(1)
        topFace.tap()
        XCTAssertTrue(apply.waitForExistence(timeout: 5))
        apply.tap()
        XCTAssertTrue(apply.waitForNonExistence(timeout: 5), "Apply must be reachable in landscape")
    }

    /// The primitive dimension bar, which showed "B/o/x" stacked vertically.
    func testPrimitiveDimensionBarIsUsableAtCompactWidth() throws {
        let app = launchSeeded()
        try skipUnlessCompact(app)

        let title = app.staticTexts["Box"]
        XCTAssertTrue(title.waitForExistence(timeout: 10),
                      "The seeded box should open with its dimension bar showing")
        XCTAssertGreaterThan(title.frame.width, title.frame.height,
                             "The 'Box' title is wrapping one character per line")

        assertReadsHorizontally(app.buttons["PrimitiveDone"], minimumWidth: 44, "Done button")

        // The dimension fields live in the tool options popover.
        app.buttons["ToolOptionsButton"].firstMatch.tap()
        XCTAssertTrue(app.textFields["PrimitiveField-0"].waitForExistence(timeout: 3))
        let fields = app.textFields
        XCTAssertEqual(fields.count, 3, "A box should offer width/depth/height fields")
        for index in 0..<3 {
            XCTAssertTrue(fields.element(boundBy: index).isHittable,
                          "Dimension field \(index) is not hittable")
        }
    }
}
