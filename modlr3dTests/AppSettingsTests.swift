//
//  AppSettingsTests.swift
//  modlr3dTests
//
//  Phase F tranche 1: display units + the settings store. The document is
//  always millimetres — DisplayUnit converts at the view layer only, so the
//  round-trips here are what keep geometry stable across unit switches.
//

import XCTest
@testable import modlr3d

final class AppSettingsTests: XCTestCase {

    @MainActor
    func testCircularAnnotationPreferencePersistsWithCompatibleDefault() throws {
        let suite = "CircularAnnotationsTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.circularAnnotations, .radiusAndDiameter)
        settings.circularAnnotations = .alwaysRadius
        XCTAssertEqual(AppSettings(defaults: defaults).circularAnnotations, .alwaysRadius)
        settings.circularAnnotations = .radiusAndDiameter
        XCTAssertEqual(AppSettings(defaults: defaults).circularAnnotations, .radiusAndDiameter)
    }

    @MainActor
    func testDistantEdgesAndToolPreviewOpacityPersist() throws {
        let suite = "SnapPreviewTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        XCTAssertTrue(settings.snapToDistantEdges, "on by default, as in the reference app")
        XCTAssertTrue(settings.snapOptions.distantEdges)
        XCTAssertEqual(settings.toolPreviewOpacity, AppSettings.defaultToolPreviewOpacity)

        settings.snapToDistantEdges = false
        settings.toolPreviewOpacity = 0.8
        let reloaded = AppSettings(defaults: defaults)
        XCTAssertFalse(reloaded.snapToDistantEdges)
        XCTAssertFalse(reloaded.snapOptions.distantEdges)
        XCTAssertEqual(reloaded.toolPreviewOpacity, 0.8, accuracy: 1e-9)

        defaults.set(7.0, forKey: "mdlr.toolPreviewOpacity")
        XCTAssertEqual(AppSettings(defaults: defaults).toolPreviewOpacity, 1, "out-of-range values clamp")
    }

    @MainActor
    func testInterfaceAndStartupSettingsPersist() throws {
        let suite = "InterfaceSettingsTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.selectionExtension, .shiftClick)
        XCTAssertFalse(settings.menuButtonLabels)
        XCTAssertEqual(settings.startWith, .gallery)
        XCTAssertNil(settings.lastOpenedDesign)
        XCTAssertEqual(settings.defaultSplineType, .fit)

        let opened = Date(timeIntervalSince1970: 1_791_000_000)
        settings.selectionExtension = .click
        settings.menuButtonLabels = true
        settings.startWith = .lastDesign
        settings.lastOpenedDesign = opened
        settings.defaultSplineType = .control
        let reloaded = AppSettings(defaults: defaults)
        XCTAssertEqual(reloaded.selectionExtension, .click)
        XCTAssertTrue(reloaded.menuButtonLabels)
        XCTAssertEqual(reloaded.startWith, .lastDesign)
        XCTAssertEqual(reloaded.lastOpenedDesign, opened)
        XCTAssertEqual(reloaded.defaultSplineType, .control)

        defaults.set("sideways", forKey: "mdlr.startWith")
        XCTAssertEqual(AppSettings(defaults: defaults).startWith, .gallery, "an unknown value falls back")
    }

    func testSelectionExtension() {
        XCTAssertFalse(SelectionExtension.shiftClick.extends(shift: false))
        XCTAssertTrue(SelectionExtension.shiftClick.extends(shift: true))
        XCTAssertTrue(SelectionExtension.click.extends(shift: false), "every click adds")
        XCTAssertFalse(SelectionExtension.click.extends(shift: true), "Shift picks just the one")
    }

    func testStartWith() {
        XCTAssertEqual(StartWith.gallery.launch(hasLastDesign: true, welcomeShowing: false, hookActive: false), .stay)
        XCTAssertEqual(StartWith.lastDesign.launch(hasLastDesign: true, welcomeShowing: false, hookActive: false), .open)
        XCTAssertEqual(StartWith.lastDesign.launch(hasLastDesign: false, welcomeShowing: false, hookActive: false), .stay,
                       "a deleted last design leaves you in the gallery")
        XCTAssertEqual(StartWith.newDesign.launch(hasLastDesign: false, welcomeShowing: false, hookActive: false), .create)
        XCTAssertEqual(StartWith.newDesign.launch(hasLastDesign: true, welcomeShowing: true, hookActive: false), .stay,
                       "the first-run welcome comes first")
        XCTAssertEqual(StartWith.lastDesign.launch(hasLastDesign: true, welcomeShowing: false, hookActive: true), .stay,
                       "automation hooks decide on their own")
    }

    // MARK: DisplayUnit conversion

    func testConversionFactors() {
        XCTAssertEqual(DisplayUnit.millimeters.display(fromMM: 25.4), 25.4)
        XCTAssertEqual(DisplayUnit.centimeters.display(fromMM: 25.4), 2.54, accuracy: 1e-12)
        XCTAssertEqual(DisplayUnit.meters.display(fromMM: 1500), 1.5, accuracy: 1e-12)
        XCTAssertEqual(DisplayUnit.inches.display(fromMM: 25.4), 1.0, accuracy: 1e-12)
        XCTAssertEqual(DisplayUnit.feet.display(fromMM: 304.8), 1.0, accuracy: 1e-12)
    }

    func testRoundTripThroughEveryUnit() {
        for unit in DisplayUnit.allCases {
            let mm = 123.456
            XCTAssertEqual(unit.mm(fromDisplay: unit.display(fromMM: mm)), mm,
                           accuracy: 1e-9, "\(unit) must round-trip")
        }
    }

    // MARK: Formatting

    func testLengthStrings() {
        XCTAssertEqual(DisplayUnit.millimeters.lengthString(fromMM: 12.7), "12.70 mm")
        XCTAssertEqual(DisplayUnit.inches.lengthString(fromMM: 12.7), "0.500 in")
        XCTAssertEqual(DisplayUnit.centimeters.lengthString(fromMM: 12.7), "1.27 cm")
    }

    func testAreaAndVolumeScaleByPowers() {
        // 1 in² = 645.16 mm²; 1 in³ = 16387.064 mm³.
        XCTAssertEqual(DisplayUnit.inches.areaString(fromMM2: 645.16), "1.000 in²")
        XCTAssertEqual(DisplayUnit.inches.volumeString(fromMM3: 16387.064), "1.000 in³")
        XCTAssertEqual(DisplayUnit.centimeters.volumeString(fromMM3: 1000), "1.00 cm³")
    }

    func testCompactLengthTrimsZeros() {
        XCTAssertEqual(DisplayUnit.millimeters.compactLengthString(fromMM: 12.7), "12.7 mm")
        XCTAssertEqual(DisplayUnit.millimeters.compactLengthString(fromMM: 5), "5 mm")
        XCTAssertEqual(DisplayUnit.millimeters.compactLengthString(fromMM: 0.869 / 2), "0.4345 mm")
        XCTAssertEqual(DisplayUnit.millimeters.compactLengthString(fromMM: 12.34567), "12.3457 mm")
        XCTAssertEqual(DisplayUnit.inches.compactLengthString(fromMM: 25.4), "1\"")
        XCTAssertEqual(DisplayUnit.inches.compactLengthString(fromMM: 1.016), "0.04\"")
        XCTAssertEqual(DisplayUnit.feet.compactLengthString(fromMM: 20.32), "0.0667'")
        XCTAssertEqual(DisplayUnit.feet.compactLengthString(fromMM: 1.016), "0.0033'")
        XCTAssertEqual(DisplayUnit.inches.symbol, "in", "Input suffix stays distinct from annotation")
        XCTAssertEqual(DisplayUnit.feet.symbol, "ft")
    }

    /// Native canvas labels paired 2026-09-13: "123,456.7891 mm",
    /// "164,058.8074 mm", "R 50,000 mm" — every decimal kept, thousands
    /// grouped. `%g` had capped labels at six significant digits.
    func testCompactLengthKeepsDenseValuesAndGroupsThousands() {
        XCTAssertEqual(DisplayUnit.millimeters.compactLengthString(fromMM: 123456.7891), "123,456.7891 mm")
        XCTAssertEqual(DisplayUnit.millimeters.compactLengthString(fromMM: 164058.8074), "164,058.8074 mm")
        XCTAssertEqual(DisplayUnit.millimeters.compactLengthString(fromMM: 50000), "50,000 mm")
        XCTAssertEqual(DisplayUnit.millimeters.compactLengthString(fromMM: 1234.5678), "1,234.5678 mm")
        XCTAssertEqual(DisplayUnit.millimeters.compactLengthString(fromMM: 1234.56785), "1,234.5679 mm")
        XCTAssertEqual(DisplayUnit.centimeters.compactLengthString(fromMM: 12345.6789), "1,234.568 cm")
        XCTAssertEqual(DisplayUnit.inches.compactLengthString(fromMM: 1234.56789 * 25.4), "1,234.5679\"")
        XCTAssertEqual(DisplayUnit.millimeters.compactLengthString(fromMM: -0.00001), "0 mm")
    }

    // MARK: Persistence

    private func freshDefaults() -> UserDefaults {
        let name = "AppSettingsTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    func testDefaultsAreMillimetersSystemLeftPalette4x() {
        let settings = AppSettings(defaults: freshDefaults())
        XCTAssertEqual(settings.unit, .millimeters)
        XCTAssertEqual(settings.theme, .system)
        XCTAssertFalse(settings.paletteOnRight)
        XCTAssertEqual(settings.antiAliasing, 4)
    }

    func testSnappingPreferencesPersistIncludingExplicitOff() {
        let defaults = freshDefaults()
        let first = AppSettings(defaults: defaults)
        XCTAssertEqual(first.snapOptions, SnapOptions())
        XCTAssertTrue(first.showSnapHints)
        XCTAssertTrue(first.snapToSketchGuidelines)
        first.snapToGrid = false
        first.snapToSketchGuidelines = false
        first.snapToSketchGuidepoints = false
        first.snapToFaceGuidepoints = false
        first.showSnapHints = false
        let next = AppSettings(defaults: defaults)
        XCTAssertEqual(next.snapOptions, SnapOptions(grid: false, sketchGuidepoints: false,
                                                    faceGuidepoints: false))
        XCTAssertFalse(next.showSnapHints)
        XCTAssertFalse(next.snapToSketchGuidelines)
        next.snapToGrid = true
        XCTAssertTrue(AppSettings(defaults: defaults).snapToGrid)
    }

    /// UI tests override snapping with launch arguments (`-mdlr.snapToGrid
    /// NO`), which land in the argument domain as strings. Those must read
    /// as booleans, and an unrelated string must not turn a default off.
    func testLaunchArgumentStringsOverrideSnapDefaults() {
        let defaults = freshDefaults()
        defaults.set("NO", forKey: "mdlr.snapToGrid")
        defaults.set("YES", forKey: "mdlr.snapToSketchGuidelines")
        defaults.set("0", forKey: "mdlr.snapToSketchGuidepoints")
        defaults.set("1", forKey: "mdlr.showSnapHints")
        let settings = AppSettings(defaults: defaults)
        XCTAssertFalse(settings.snapToGrid)
        XCTAssertTrue(settings.snapToSketchGuidelines)
        XCTAssertFalse(settings.snapToSketchGuidepoints)
        XCTAssertTrue(settings.showSnapHints)
        XCTAssertTrue(settings.snapToFaceGuidepoints, "unset keeps the default")
        // A real Bool written by the app still round-trips as before.
        settings.snapToGrid = true
        XCTAssertTrue(AppSettings(defaults: defaults).snapToGrid)
    }

    func testSettingsPersistAcrossReload() {
        let defaults = freshDefaults()
        let first = AppSettings(defaults: defaults)
        first.unit = .inches
        first.theme = .dark
        first.paletteOnRight = true
        first.antiAliasing = 2

        let second = AppSettings(defaults: defaults)
        XCTAssertEqual(second.unit, .inches)
        XCTAssertEqual(second.theme, .dark)
        XCTAssertTrue(second.paletteOnRight)
        XCTAssertEqual(second.antiAliasing, 2)
    }

    func testAnchoredSketchEntityPreferencePersistsWithFirstSelectedDefault() {
        let defaults = freshDefaults()
        let first = AppSettings(defaults: defaults)
        XCTAssertEqual(first.anchoredSketchEntity, .firstSelected)
        first.anchoredSketchEntity = .lastSelected
        XCTAssertEqual(AppSettings(defaults: defaults).anchoredSketchEntity, .lastSelected)
        first.anchoredSketchEntity = .firstSelected
        XCTAssertEqual(AppSettings(defaults: defaults).anchoredSketchEntity, .firstSelected)
    }

    func testLaunchSampleCountRejectsInvalidStoredValues() {
        let defaults = freshDefaults()
        defaults.set(3, forKey: "mdlr.antiAliasing")
        XCTAssertEqual(AppSettings.launchSampleCount(defaults: defaults), 4,
                       "an invalid stored MSAA count falls back to 4")
        defaults.set(2, forKey: "mdlr.antiAliasing")
        XCTAssertEqual(AppSettings.launchSampleCount(defaults: defaults), 2)
    }

    // MARK: View-model readouts follow the shared setting

    @MainActor
    func testFormattedLengthFollowsSharedUnit() {
        let saved = AppSettings.shared.unit
        defer { AppSettings.shared.unit = saved }
        AppSettings.shared.unit = .inches
        XCTAssertEqual(EditorViewModel.formattedLength(25.4), "1.000 in")
        AppSettings.shared.unit = .millimeters
        XCTAssertEqual(EditorViewModel.formattedLength(25.4), "25.40 mm")
    }

    #if DEBUG
    @MainActor
    func testResetToDefaultsRestoresMutatedSettings() {
        let defaults = freshDefaults()
        let settings = AppSettings(defaults: defaults)
        settings.unit = .inches
        settings.snapToGrid = false
        settings.alwaysShowConstraints = true
        settings.alwaysShowDimensions = true
        settings.circularAnnotations = .alwaysRadius
        settings.reverseZoom = true
        settings.paletteOnRight = true
        settings.defaultSplineType = .control

        settings.resetToDefaults()

        XCTAssertEqual(settings.unit, .millimeters)
        XCTAssertTrue(settings.snapToGrid)
        XCTAssertFalse(settings.alwaysShowConstraints)
        XCTAssertFalse(settings.alwaysShowDimensions)
        XCTAssertEqual(settings.circularAnnotations, .radiusAndDiameter)
        XCTAssertFalse(settings.reverseZoom)
        XCTAssertFalse(settings.paletteOnRight)
        XCTAssertEqual(settings.defaultSplineType, .fit)

        let reloaded = AppSettings(defaults: defaults)
        XCTAssertEqual(reloaded.unit, .millimeters)
        XCTAssertTrue(reloaded.snapToGrid)
    }
    #endif
}
