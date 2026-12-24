//
//  RebuildResponsivenessUITests.swift
//  modlr3dUITests
//
//  Step 6b-2: verifies the UI stays responsive while a detached rebuild is
//  warming off the main actor. Launches with a seeded feature and a 5.0 s debug
//  delay inside `DocumentSession.warmRebuild`, triggers a detached rebuild from
//  the History panel (`HistorySuppress-Box`), and asserts `ViewsMenu` opens
//  immediately instead of blocking behind the warm.
//

import XCTest

final class RebuildResponsivenessUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    func testMenuRespondsWhileDetachedRebuildWarms() throws {
        let app = XCUIApplication()
        app.launchEnvironment["M3D_FRESH"] = "1"
        app.launchEnvironment["M3D_RESET_STORE"] = "1"
        app.launchEnvironment["M3D_DEBUG_SEED_FEATURE"] = "1"
        app.launchEnvironment["M3D_DEBUG_REBUILD_WARM_DELAY_MS"] = "5000"
        app.launch()

        XCTAssertTrue(app.buttons["HistoryButton"].firstMatch.waitForExistence(timeout: 10))

        // Open History and tap Skip -> triggers a .detached rebuild
        // that sleeps 5.0 s in warmRebuild off the main actor.
        app.buttons["HistoryButton"].firstMatch.tap()
        // Skip is on the selected row.
        let line = app.descendants(matching: .any).matching(identifier: "HistoryLine-Box").firstMatch
        XCTAssertTrue(line.waitForExistence(timeout: 5))
        line.tap()
        let suppress = app.buttons["HistorySuppress-Box"].firstMatch
        XCTAssertTrue(suppress.waitForExistence(timeout: 5))

        suppress.tap()
        app.buttons["ViewsMenu"].firstMatch.tap()
        let isometric = app.buttons["Isometric"].firstMatch
        XCTAssertTrue(isometric.waitForExistence(timeout: 4.0),
                      "Views menu must open while detached rebuild warms off-main")
    }
}
