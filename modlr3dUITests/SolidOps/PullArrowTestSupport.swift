//
//  PullArrowTestSupport.swift
//  modlr3dUITests
//
//  Face push/pull is driven ONLY by the floating pull-arrow handle now
//  (dragging the face itself orbits). These helpers grab that handle by its
//  accessibility identifier so tests stay robust to the camera angle.
//

import XCTest

extension XCUIApplication {
    /// The extrude / push-pull arrow handle overlay (`arrow.up.and.down`).
    var pullArrowHandle: XCUIElement {
        descendants(matching: .any).matching(identifier: "PullArrowHandle").firstMatch
    }
}

extension XCTestCase {
    /// Grab the pull-arrow handle and drag it to `end` to push/pull the selected
    /// face. Only the arrow moves a face, so this replaces face-center drags.
    func dragPullArrow(_ app: XCUIApplication, to end: XCUICoordinate,
                       duration: TimeInterval = 0.15) {
        let handle = app.pullArrowHandle
        XCTAssertTrue(handle.waitForExistence(timeout: 5), "pull-arrow handle should be visible")
        handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: duration, thenDragTo: end)
    }

    // MARK: - Sketch camera

    /// Square the camera up to the active sketch plane.
    ///
    /// Sketch entry now aligns automatically (direct reference verification,
    /// 2026-09-07). Keep this helper for tests that orbit during sketch editing:
    /// normalized screen coordinates require a predictable drawing view.
    ///
    /// The Look at Sketch button only exists while the camera is off-axis, so
    /// its absence means we are already head-on and there is nothing to do.
    func lookAtSketch(_ app: XCUIApplication, settle: UInt32 = 2) {
        let button = app.buttons["LookAtSketch"]
        if button.waitForExistence(timeout: 3), button.isHittable {
            button.tap()
        }
        sleep(settle) // camera flight
    }

    // MARK: - Context-sensitive palette
    //
    // Tools now live in flyout groups (Sketch/Modify/Transform/Construct in body
    // mode; Constrain/Symbol while sketching) and sketch tools are hidden outside
    // a sketch. These helpers open the owning group first if the tool isn't
    // already directly reachable, so tests don't care whether a tool is top-level
    // or behind a flyout.

    /// Tap a palette tool found by its visible label (Line/Rect/Circle/Union/…),
    /// opening `group` first if it isn't directly hittable.
    func tapPaletteTool(_ app: XCUIApplication, group: String, label: String) {
        // Line/Arc share one button whose caption follows the mode (Auto/Line/
        // Arc): find it by id. Tapping it arms the tool and opens its mode
        // column beside the rail (tapping it again toggles that column; it
        // never disarms, so use the "l" hotkey for that).
        if label == "Line" {
            let line = app.buttons.matching(identifier: "Line").firstMatch
            revealRailItem(app, line, group: group)
            line.tap()
            return
        }
        // Rectangle has a fixed id too: the rail draws its caption outside
        // the button, so there is no "Rectangle" text inside it to match.
        if label == "Rect" {
            let rect = app.buttons.matching(identifier: "Rect").firstMatch
            revealRailItem(app, rect, group: group)
            rect.tap()
            // The tool opens on Center; the tests drag corner to corner.
            chooseSketchMode(app, rail: "Rect", cell: "RectangleType-diagonal")
            sleep(1) // the column closes before the first canvas point
            return
        }
        let query = app.buttons.containing(.staticText, identifier: label)
        revealRailItem(app, query.firstMatch, group: group)
        query.firstMatch.tap()
    }

    /// Zoom to Fit, from the View tab of the View & Appearance panel; the
    /// panel is closed again afterwards.
    func fitView(_ app: XCUIApplication) {
        let views = app.buttons["ViewsMenu"]
        XCTAssertTrue(views.waitForExistence(timeout: 5))
        views.tap()
        let tabs = app.segmentedControls["ViewPopoverTabs"]
        XCTAssertTrue(tabs.waitForExistence(timeout: 3))
        tabs.buttons["View"].tap()
        // Zoom to Fit sits below the standard views: scroll the panel's list.
        let fit = app.buttons["FitViewButton"]
        let list = app.collectionViews.firstMatch
        for _ in 0..<6 where !(fit.exists && fit.isHittable) { list.swipeUp(velocity: .slow) }
        XCTAssertTrue(fit.isHittable, "Zoom to Fit should be in the View tab")
        fit.tap()
        views.tap()
        _ = fit.waitForNonExistence(timeout: 3)
    }

    /// Isometric, from the View & Appearance panel; the panel is closed again
    /// afterwards. It stays open after a pick, and the next tap outside it
    /// only closes it.
    func isometricView(_ app: XCUIApplication) {
        let views = app.buttons["ViewsMenu"]
        views.tap()
        let isometric = app.buttons["Isometric"].firstMatch
        XCTAssertTrue(isometric.waitForExistence(timeout: 3))
        isometric.tap()
        views.tap()
        XCTAssertTrue(isometric.waitForNonExistence(timeout: 3), "the panel should close")
        sleep(2) // camera flight
    }

    /// Tap a palette tool found by its accessibility id (TranslateButton,
    /// DimensionButton, …), opening `group` first if needed.
    func tapPaletteTool(_ app: XCUIApplication, group: String, id: String) {
        let btn = app.buttons[id]
        revealRailItem(app, btn, group: group)
        btn.tap()
    }

    /// Make a rail row reachable: if it isn't hittable, open its flyout group
    /// (when one exists) or the rail's More column (rows that don't fit on
    /// short screens live behind `RailMoreButton`).
    func revealRailItem(_ app: XCUIApplication, _ item: XCUIElement, group: String? = nil) {
        if item.exists && item.isHittable { return }
        if let group, app.buttons[group + "Group"].exists {
            app.buttons[group + "Group"].tap()
            _ = item.waitForExistence(timeout: 2)
            if item.isHittable { return }
        }
        let more = app.buttons["RailMoreButton"]
        if more.exists && more.isHittable {
            more.tap()
            _ = item.waitForExistence(timeout: 2)
        }
    }

    /// Tap a rail row by accessibility id (ConstructionButton, MakeSymbolButton,
    /// SketchMirrorButton, Offset, …), going through More when it is folded away.
    func tapRailItem(_ app: XCUIApplication, id: String) {
        let btn = app.buttons[id].firstMatch
        revealRailItem(app, btn)
        btn.tap()
    }

    /// Pick a mode from the column beside the rail (Line/Arc, Spline,
    /// Rectangle). `rail` is the rail row id ("Line", "Spline", "Rect");
    /// `cell` e.g. "LineArcMode-line", "SplineType-control", "RectangleType-center".
    /// Arming a tool opens its column; if it is closed, tapping the armed row opens it.
    func chooseSketchMode(_ app: XCUIApplication, rail: String, cell: String) {
        let entry = app.buttons[cell]
        if !entry.waitForExistence(timeout: 1) {
            let row = app.buttons.matching(identifier: rail).firstMatch
            revealRailItem(app, row)
            row.tap()
        }
        XCTAssertTrue(entry.waitForExistence(timeout: 3), "\(cell) should be in the mode column")
        entry.tap()
    }

    /// Select a whole body by finger: press-and-hold, then drag a small
    /// crossing marquee (right to left) over the point.
    func selectBody(_ app: XCUIApplication, at point: XCUICoordinate) {
        let start = point.withOffset(CGVector(dx: 12, dy: 12))
        let end = point.withOffset(CGVector(dx: -12, dy: -12))
        start.press(forDuration: 0.7, thenDragTo: end)
        sleep(1)
    }

    /// Apply a sketch constraint from the Constraints panel
    /// (`SketchConstraintRail`). Common kinds are panel rows
    /// ("ConstraintRail-<kind raw value>"); the rest live in its "More" menu
    /// ("Constraint_<Title>"). Compact windows fold everything into
    /// "ConstraintRailMenu".
    func applyRailConstraint(_ app: XCUIApplication, kind: String, title: String) {
        let row = app.buttons["ConstraintRail-" + kind]
        if row.waitForExistence(timeout: 2) && row.isHittable {
            XCTAssertTrue(row.isEnabled, "\(title) should be enabled for this selection")
            row.tap()
            return
        }
        let more = app.buttons["ConstraintRailMore"]
        if more.exists && more.isHittable { more.tap() } else { app.buttons["ConstraintRailMenu"].tap() }
        let item = app.buttons["Constraint_" + title.replacingOccurrences(of: " ", with: "")]
        XCTAssertTrue(item.waitForExistence(timeout: 3), "\(title) should be present")
        XCTAssertTrue(item.isEnabled, "\(title) should be enabled for this selection")
        item.tap()
    }

    /// Start a sketch by choosing a draw tool from the body-mode Sketch flyout.
    func startSketchTool(_ app: XCUIApplication, _ label: String) {
        // Body mode: the Sketch button enters a sketch on the grid plane
        // straight away with Line/Arc armed; then arm the tool on the
        // sketch rail.
        // Already sketching: just arm the tool (re-tapping SketchGroup would
        // not be a fresh start, and Line may need re-arming after another tool).
        let alreadySketching = app.buttons["ExitSketchButton"].exists
        let sketch = app.buttons["SketchGroup"]
        if !alreadySketching, sketch.exists, sketch.isHittable {
            sketch.tap()
            _ = app.buttons["ExitSketchButton"].waitForExistence(timeout: 3)
            if label == "Line" { return } // Line/Arc is armed on entry
        }
        tapPaletteTool(app, group: "Sketch", label: label)
    }

    /// Exit Sketch arms Extrude on the closed shape just drawn, and the Move
    /// gizmo on open lines. An empty tap first drops either. `point` (normalized)
    /// must be clear of every sketch and body.
    func dropSketchSelection(_ app: XCUIApplication, at point: CGVector = CGVector(dx: 0.70, dy: 0.70)) {
        sleep(1) // the sketch chrome leaves
        app.windows.firstMatch.coordinate(withNormalizedOffset: point).tap()
        sleep(1)
    }

    /// Open the armed tool's settings window (Distance, Symmetric, Result…)
    /// if it isn't open yet.
    func openToolOptions(_ app: XCUIApplication) {
        let title = app.staticTexts["ToolOptionsWindowTitle"]
        if title.exists { return }
        let button = app.buttons["ToolOptionsButton"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 5), "the armed tool should offer its settings")
        button.tap()
        XCTAssertTrue(title.waitForExistence(timeout: 3), "the tool settings should open")
    }

    /// Tapping a profile arms Extrude at ZERO height (arrow only, no default
    /// pull) — type a height into the Distance field of the tool settings;
    /// submitting commits the tool, which closes once the body is built.
    func typeExtrudeHeight(_ app: XCUIApplication, _ value: String = "2") {
        openToolOptions(app)
        let field = app.textFields["Distance"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 3),
                      "Extrude Distance field should be visible")
        replaceText(field, with: value)   // onSubmit commits the extrude
        XCTAssertTrue(app.buttons["ToolApplyButton"].waitForNonExistence(timeout: 10),
                      "submitting the height should commit the extrude")
    }

    /// Replace a text field's whole contents and submit.
    ///
    /// The rename tests used to do `tap()` + `doubleTap()` + `typeText`,
    /// relying on the double tap to select the existing word so the typed text
    /// replaced it. On this simulator (iOS 26.2) the double tap no longer
    /// selects, so the text was APPENDED — the body really was renamed, just
    /// to "ExtrudeMyPart" instead of "MyPart", and the assertion on the new
    /// name failed while the app was behaving correctly.
    ///
    /// It also matters for the NUMERIC fields, which arrive pre-filled: the
    /// extrude Distance field and the arrow pill both hold the current value,
    /// so typing without clearing produced "0-3" (evaluates to -3 — right by
    /// luck) or "-30" (30 mm into a 4 mm box — refused, no command).
    ///
    /// So: caret to the end, backspace it empty, type, then VERIFY what landed
    /// and retry once. The verify is not belt-and-braces — it fires in real
    /// runs, and without it a mistyped value reaches the tool as a silently
    /// different number.
    func replaceText(_ field: XCUIElement, with text: String, submit: Bool = true) {
        // Numeric fields now open the on-canvas number pad instead of the
        // system keyboard, so there is nothing to type INTO. Drive the pad when
        // it appears; the typing path below still serves the text fields
        // (names, search) that legitimately want a keyboard.
        let app = XCUIApplication()
        field.tap()
        let padDelete = app.buttons["KeypadDelete"]
        if padDelete.waitForExistence(timeout: 2) {
            for _ in 0..<24 where !((field.value as? String) ?? "").isEmpty {
                padDelete.tap()
            }
            for character in text {
                // The pad has no "-" key: sign is the ± toggle. On an empty
                // field ± yields "-", so a leading minus works positionally.
                let key = character == "-" ? "±" : String(character)
                app.buttons["Keypad-\(key)"].tap()
            }
            XCTAssertEqual(field.value as? String, text,
                           "the pad should hold exactly what was entered")
            if submit { app.buttons["KeypadCommit"].tap() }
            return
        }

        func attempt() {
            // Put the caret at the END, then backspace. Tapping the field's
            // trailing edge lands the caret after the last character, which is
            // what makes plain backspaces reliable — `field.tap()` hits the
            // centre, and at caret position 0 backspaces delete nothing. That
            // is how "-3" typed into a field already holding "0" came out as
            // "-30": 30 mm into a 4 mm box, refused, no command, and a failure
            // ten lines later blaming the commit.
            //
            // The two tidier-looking options are both wrong here:
            //  • ⌘A is the app's own Select All hotkey (CommandRegistry
            //    "edit.selectAll"), so sending it fires that command and leaves
            //    the app non-idle — XCTest then waits 60s for animations on
            //    EVERY field edit, which took the suite from 41 to 78 minutes.
            //  • `XCUIKeyboardKey.forwardDelete` is not interpreted by iOS text
            //    input; it gets typed in as an invisible character, so the field
            //    ends up holding "2\u{F728}…" and compares unequal to "2".
            field.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
            let existing = ((field.value as? String) ?? "").count + 2
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: existing))
            field.typeText(text)
        }
        attempt()
        if (field.value as? String) != text {
            NSLog("M3D_BUG field held '\((field.value as? String) ?? "<nil>")' "
                  + "after typing '\(text)'; retrying")
            attempt()
        }
        XCTAssertEqual(field.value as? String, text,
                       "the field should hold exactly what was typed before submitting")
        if submit { field.typeText("\n") }
    }
}
