//
//  AppSettings.swift
//  modlr3d
//
//  App-wide preferences (Phase F, spec §17): display units, theme, interface
//  side, anti-aliasing. The DOCUMENT always stores millimetres — `DisplayUnit`
//  converts at the view layer only, so switching units never touches geometry.
//

import Foundation
import SwiftUI

// MARK: - Display units

/// User preference for showing/typing lengths. Conversion is view-layer only.
nonisolated enum DisplayUnit: String, CaseIterable, Codable, Sendable {
    case millimeters = "mm"
    case centimeters = "cm"
    case meters = "m"
    case inches = "in"
    case feet = "ft"

    var symbol: String { rawValue }

    /// Multiply a millimetre value by this to get the display value.
    var factorFromMM: Double {
        switch self {
        case .millimeters: return 1
        case .centimeters: return 0.1
        case .meters: return 0.001
        case .inches: return 1 / 25.4
        case .feet: return 1 / 304.8
        }
    }

    /// Sensible decimals for a length readout in this unit.
    var lengthDecimals: Int {
        switch self {
        case .millimeters, .centimeters: return 2
        case .meters, .inches, .feet: return 3
        }
    }

    /// Inches and feet: the grid counts in inches rather than millimetres.
    var isImperial: Bool { self == .inches || self == .feet }

    func display(fromMM value: Double) -> Double { value * factorFromMM }
    func mm(fromDisplay value: Double) -> Double { value / factorFromMM }

    /// "12.70 mm", "0.500 in" — a length readout.
    func lengthString(fromMM value: Double) -> String {
        String(format: "%.\(lengthDecimals)f %@", display(fromMM: value), symbol)
    }

    /// Compact length for labels/pills: trims trailing zeros ("12.7 mm").
    /// Native canvas labels keep every decimal of a dense value and group
    /// thousands — "123,456.7891 mm", "164,058.8074 mm", "R 50,000 mm"
    /// (paired 2026-09-13). `%g` used to cap this at six significant digits,
    /// so the same value read "123457 mm" here.
    func compactLengthString(fromMM value: Double) -> String {
        let v = display(fromMM: value)
        // Native on-canvas imperial dimensions use quote marks rather than
        // the input suffixes shown in the unit picker. Keep those input tokens
        // unchanged, and retain the fourth decimal used by decimal feet.
        let imperial = self == .inches || self == .feet
        // Paired native millimetre input 0.869/2 retains 0.4345 on canvas.
        let decimals = imperial || self == .millimeters ? 4 : 3
        let text = Self.groupedNumber(v, maxFractionDigits: decimals)
        if self == .inches { return text + "\"" }
        if self == .feet { return text + "'" }
        return "\(text) \(symbol)"
    }

    /// "40.00 mm", "1.500\"": exactly `decimals` places (a drawing dimension
    /// set to a precision), grouped like the canvas.
    func fixedLengthString(fromMM value: Double, decimals: Int) -> String {
        let text = Self.groupedNumber(display(fromMM: value), maxFractionDigits: decimals, minFractionDigits: decimals)
        if self == .inches { return text + "\"" }
        if self == .feet { return text + "'" }
        return "\(text) \(symbol)"
    }

    /// Schoolbook rounding to `maxFractionDigits`, trailing zeros trimmed,
    /// thousands grouped with a comma whatever the locale (the canvas is
    /// read against native's, which groups the same way).
    static func groupedNumber(_ value: Double, maxFractionDigits: Int, minFractionDigits: Int = 0) -> String {
        let scale = pow(10.0, Double(maxFractionDigits))
        var rounded = (value * scale).rounded() / scale
        if rounded == 0 { rounded = 0 } // never "-0"
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        formatter.groupingSeparator = ","
        formatter.decimalSeparator = "."
        formatter.maximumFractionDigits = maxFractionDigits
        formatter.minimumFractionDigits = minFractionDigits
        return formatter.string(from: NSNumber(value: rounded)) ?? String(rounded)
    }

    /// "161.29 cm²" — an area readout (factor squared).
    func areaString(fromMM2 value: Double) -> String {
        let f = factorFromMM
        return String(format: "%.\(lengthDecimals)f %@²", value * f * f, symbol)
    }

    /// "16.387 cm³" — a volume readout (factor cubed).
    func volumeString(fromMM3 value: Double) -> String {
        let f = factorFromMM
        return String(format: "%.\(lengthDecimals)f %@³", value * f * f * f, symbol)
    }

    /// A view-layer binding that shows and edits a millimetre value in this
    /// unit (get converts out, set converts back).
    func binding(_ mm: Binding<Double>) -> Binding<Double> {
        Binding(
            get: { self.display(fromMM: mm.wrappedValue) },
            set: { mm.wrappedValue = self.mm(fromDisplay: $0) }
        )
    }
}

/// Settings ▸ Navigation Presets: what a mouse drag with a non-primary
/// button (or a modifier) does, matching the CAD tool the user's hands know.
/// A primary-button drag on empty space orbits in every preset.
nonisolated enum NavigationPreset: String, CaseIterable, Codable, Sendable {
    case modlr, solidworks, fusion, onshape

    enum Button: Sendable { case secondary, middle }
    enum Action: String, Sendable { case orbit, pan }

    var title: String {
        switch self {
        case .modlr: return L("Modlr")
        case .solidworks: return L("SOLIDWORKS")
        case .fusion: return L("Fusion")
        case .onshape: return L("Onshape")
        }
    }

    /// One line for the settings footer.
    var summary: String {
        switch self {
        case .modlr: return L("Right or middle drag pans.")
        case .solidworks: return L("Middle drag orbits; Control + middle drag pans.")
        case .fusion: return L("Middle drag pans; Shift + middle drag orbits.")
        case .onshape: return L("Right drag orbits; middle drag or Control + right drag pans.")
        }
    }

    func action(for button: Button, shift: Bool, control: Bool) -> Action {
        switch (self, button) {
        case (.modlr, _): return .pan
        case (.solidworks, .middle): return control ? .pan : .orbit
        case (.solidworks, .secondary): return .pan
        case (.fusion, .middle): return shift ? .orbit : .pan
        case (.fusion, .secondary): return .pan
        case (.onshape, .secondary): return control ? .pan : .orbit
        case (.onshape, .middle): return .pan
        }
    }
}

/// Settings ▸ Tessellation Quality: how finely curved B-rep faces are
/// meshed for display. Read once at launch (face matching tolerances derive
/// from it), so a change applies the next time the app launches.
nonisolated enum TessellationQuality: String, CaseIterable, Codable, Sendable {
    case low, medium, high, veryHigh

    var title: String {
        switch self {
        case .low: return L("Low")
        case .medium: return L("Medium")
        case .high: return L("High (Default)")
        case .veryHigh: return L("Very High")
        }
    }

    /// (angular radians, linear mm) for OCCT's incremental mesher.
    var deflection: (angular: Double, linear: Double) {
        switch self {
        case .low: return (0.2, 0.25)
        case .medium: return (0.12, 0.15)
        case .high: return (0.08, 0.1)
        case .veryHigh: return (0.04, 0.05)
        }
    }

    static let defaultsKey = "mdlr.tessellationQuality"

    /// The value this launch uses: read once, straight from UserDefaults so
    /// the kernel (nonisolated) can take it without touching AppSettings.
    static let launch: TessellationQuality =
        UserDefaults.standard.string(forKey: defaultsKey).flatMap(TessellationQuality.init) ?? .high
}

/// View ▸ Foot & Inch Format (feet/inch units only).
nonisolated enum FootInchFormat: String, CaseIterable, Codable, Sendable {
    case decimal, architectural
    var title: String {
        self == .architectural ? L("Architectural (e.g. 1' - 4 1/2\")") : L("Decimal (e.g. 1.375')")
    }
}

/// View ▸ Degree Format.
nonisolated enum DegreeFormat: String, CaseIterable, Codable, Sendable {
    case decimal, fractional
    var title: String {
        self == .fractional ? L("Fractional (e.g. 27°15')") : L("Decimal (e.g. 27.25°)")
    }

    func string(_ degrees: Double) -> String {
        switch self {
        case .decimal:
            return DisplayUnit.groupedNumber(degrees, maxFractionDigits: 2) + "°"
        case .fractional:
            let sign = degrees < 0 ? "-" : ""
            var whole = floor(abs(degrees))
            var minutes = ((abs(degrees) - whole) * 60).rounded()
            if minutes >= 60 { whole += 1; minutes = 0 }
            return minutes == 0 ? "\(sign)\(Int(whole))°" : "\(sign)\(Int(whole))°\(Int(minutes))'"
        }
    }
}

extension DisplayUnit {
    /// Architectural feet-inch text to the nearest 1/16": 1' - 4 1/2".
    /// Inches unit drops the feet part: 16 1/2".
    nonisolated func architecturalString(fromMM value: Double) -> String {
        let sixteenths = (abs(value) / 25.4 * 16).rounded()
        let sign = value < 0 ? "-" : ""
        var inches = Int(sixteenths) / 16
        var fraction = Int(sixteenths) % 16
        var denominator = 16
        while fraction > 0, fraction % 2 == 0 { fraction /= 2; denominator /= 2 }
        let fractionText = fraction == 0 ? "" : " \(fraction)/\(denominator)"
        if self == .feet {
            let feet = inches / 12
            inches %= 12
            return "\(sign)\(feet)' - \(inches)\(fractionText)\""
        }
        return "\(sign)\(inches)\(fractionText)\""
    }
}

nonisolated enum CircularAnnotations: String, CaseIterable, Codable, Sendable {
    case radiusAndDiameter, alwaysRadius
    var title: String {
        self == .alwaysRadius ? L("Always Radius") : L("Radius and Diameter")
    }
}

/// Which selected sketch entity stays in place when a new relationship is
/// solved. This is a solve-time preference, not a persisted geometry Lock;
/// existing sketch constraints retain priority.
nonisolated enum AnchoredSketchEntity: String, CaseIterable, Codable, Sendable {
    case firstSelected, lastSelected

    var title: String {
        switch self {
        case .firstSelected: L("First Selected")
        case .lastSelected: L("Last Selected")
        }
    }
}

/// Settings ▸ Interface ▸ Selection Extension (spec §8.1, a macOS
/// setting): which click adds to the selection.
nonisolated enum SelectionExtension: String, CaseIterable, Codable, Sendable {
    /// A click selects one item; Shift-click adds or removes (default).
    case shiftClick
    /// Every click adds or removes; Shift-click selects just the one item.
    case click

    var title: String {
        switch self {
        case .shiftClick: L("Shift-Click Adds")
        case .click: L("Click Adds")
        }
    }

    /// Whether a click with Shift held (`shift`) extends the selection.
    func extends(shift: Bool) -> Bool { self == .click ? !shift : shift }
}

/// Settings ▸ Interface ▸ Finger Taps Select. The hands have separate jobs: the
/// finger navigates (one tap on a solid does nothing, a double-tap sketches
/// on the face) and the Pencil selects. Without a Pencil that would leave no
/// way to select by touch, so Automatic turns finger selection off only once
/// an Apple Pencil has touched the canvas.
nonisolated enum FingerTapSelection: String, CaseIterable, Codable, Sendable {
    case automatic, on, off

    var title: String {
        switch self {
        case .automatic: "Automatic"
        case .on: "On"
        case .off: "Off"
        }
    }

    /// Whether a single finger tap selects, given whether a Pencil was seen.
    func selects(pencilSeen: Bool) -> Bool {
        switch self {
        case .automatic: !pencilSeen
        case .on: true
        case .off: false
        }
    }
}

/// Settings ▸ General ▸ Start With: what the app shows at launch.
nonisolated enum StartWith: String, CaseIterable, Codable, Sendable {
    case gallery, lastDesign, newDesign

    var title: String {
        switch self {
        case .gallery: L("Designs Gallery")
        case .lastDesign: L("Last Opened Design")
        case .newDesign: L("New Design")
        }
    }

    enum Launch: Equatable { case stay, open, create }

    /// What to do at launch. The welcome screen (first run) and automation
    /// hooks win; a missing last design falls back to the gallery.
    func launch(hasLastDesign: Bool, welcomeShowing: Bool, hookActive: Bool) -> Launch {
        guard !welcomeShowing, !hookActive else { return .stay }
        switch self {
        case .gallery: return .stay
        case .lastDesign: return hasLastDesign ? .open : .stay
        case .newDesign: return .create
        }
    }
}

// MARK: - Theme

nonisolated enum AppTheme: String, CaseIterable, Codable, Sendable {
    case system, light, dark

    var title: String { rawValue.capitalized }

    /// nil = follow the system.
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

// MARK: - Settings store

/// Singleton preference store, UserDefaults-backed. Views read it through
/// `@Observable` tracking so a change re-renders everything that shows units,
/// flips the palette, or re-themes the window.
@Observable
final class AppSettings {
    /// Numeric fields on a desktop start with the real keyboard, focused,
    /// and never raise the on-screen keypad: on the Mac (Catalyst) a click
    /// on the extrude distance opened the ten-key and typed digits went
    /// nowhere (Release smoke test, 2026-09-14). iPad keeps the keypad, with
    /// its keyboard key handing over to the system keyboard.
    nonisolated static let prefersSystemKeyboard: Bool = {
        #if targetEnvironment(macCatalyst)
        return true
        #else
        return false
        #endif
    }()

    static let shared: AppSettings = {
        let settings = AppSettings()
        CommandRegistry.customization = settings.shortcuts
        return settings
    }()

    private enum Key {
        static let unit = "mdlr.displayUnit"
        static let circularAnnotations = "mdlr.circularAnnotations"
        static let theme = "mdlr.theme"
        static let paletteOnRight = "mdlr.paletteOnRight"
        static let modifyToolOptionsLocation = "mdlr.modifyToolOptionsLocation"
        static let antiAliasing = "mdlr.antiAliasing"
        static let singleKeyAction = "mdlr.singleKeyAction"
        static let alwaysShowDimensions = "mdlr.alwaysShowDimensions"
        static let alwaysShowConstraints = "mdlr.alwaysShowConstraints"
        static let anchoredSketchEntity = "mdlr.anchoredSketchEntity"
        static let snapToGrid = "mdlr.snapToGrid"
        static let snapToSketchGuidelines = "mdlr.snapToSketchGuidelines"
        static let snapToSketchGuidepoints = "mdlr.snapToSketchGuidepoints"
        static let snapToFaceGuidepoints = "mdlr.snapToFaceGuidepoints"
        static let snapToDistantEdges = "mdlr.snapToDistantEdges"
        static let toolPreviewOpacity = "mdlr.toolPreviewOpacity"
        static let showSnapHints = "mdlr.showSnapHints"
        static let flatSketchView = "mdlr.flatSketchView"
        static let sketchHidesFront = "mdlr.sketchHidesFront"
        static let measureDeltas = "mdlr.measureDeltas"
        static let hasSeenWelcome = "mdlr.hasSeenWelcome"
        static let footInchFormat = "mdlr.footInchFormat"
        static let degreeFormat = "mdlr.degreeFormat"
        static let reverseZoom = "mdlr.reverseZoom"
        static let navigationPreset = "mdlr.navigationPreset"
        static let showTouches = "mdlr.tutorialShowTouches"
        static let showKeyPresses = "mdlr.tutorialShowKeyPresses"
        static let selectionExtension = "mdlr.selectionExtension"
        static let fingerTapSelection = "mdlr.fingerTapSelection"
        static let applePencilSeen = "mdlr.applePencilSeen"
        static let drawWithApplePencilOnly = "mdlr.drawWithApplePencilOnly"
        static let menuButtonLabels = "mdlr.menuButtonLabels"
        static let startWith = "mdlr.startWith"
        static let lastOpenedDesign = "mdlr.lastOpenedDesign"
        static let defaultSplineType = "mdlr.defaultSplineType"
        static let spaceMouse = "mdlr.spaceMouse"
        static let shortcuts = "mdlr.keyboardShortcuts"
        static let drawingTitleTemplate = "mdlr.drawingTitleTemplate"
    }

    /// Settings ▸ Keyboard Shortcuts: the changes from the default keys.
    /// The app's own settings (not a test's) drive the live catalog.
    var shortcuts: ShortcutCustomization {
        didSet {
            defaults.set(try? JSONEncoder().encode(shortcuts), forKey: Key.shortcuts)
            if self === AppSettings.shared { CommandRegistry.customization = shortcuts }
        }
    }

    /// Drawing ▸ Title Block ▸ Save as Default: what every new drawing's
    /// title block starts as (layout, company fields, own fields, logo).
    var drawingTitleTemplate: DrawingTitleTemplate? {
        didSet {
            defaults.set(drawingTitleTemplate.flatMap { try? JSONEncoder().encode($0) }, forKey: Key.drawingTitleTemplate)
        }
    }

    /// Settings ▸ SpaceMouse (spec §7.5), stored as one JSON value.
    var spaceMouse: SpaceMouseSettings {
        didSet { defaults.set(try? JSONEncoder().encode(spaceMouse), forKey: Key.spaceMouse) }
    }

    /// Interface ▸ Selection Extension.
    var selectionExtension: SelectionExtension {
        didSet { defaults.set(selectionExtension.rawValue, forKey: Key.selectionExtension) }
    }
    /// Interface ▸ Finger Taps Select.
    var fingerTapSelection: FingerTapSelection {
        didSet { defaults.set(fingerTapSelection.rawValue, forKey: Key.fingerTapSelection) }
    }
    /// An Apple Pencil has touched the canvas on this device (ever), which
    /// puts Automatic finger selection off.
    var applePencilSeen: Bool {
        didSet { if applePencilSeen != oldValue { defaults.set(applePencilSeen, forKey: Key.applePencilSeen) } }
    }
    /// Whether a single finger tap selects right now.
    var fingerTapsSelect: Bool { fingerTapSelection.selects(pencilSeen: applePencilSeen) }
    /// Apple Pencil ▸ Draw with Apple Pencil Only: direct finger drags
    /// navigate instead of drawing or grabbing handles even before a Pencil
    /// has been seen on this device.
    var drawWithApplePencilOnly: Bool {
        didSet { defaults.set(drawWithApplePencilOnly, forKey: Key.drawWithApplePencilOnly) }
    }
    /// Interface ▸ Menu Button Labels: names under the toolbar's icons.
    var menuButtonLabels: Bool {
        didSet { defaults.set(menuButtonLabels, forKey: Key.menuButtonLabels) }
    }
    /// General ▸ Start With.
    var startWith: StartWith {
        didSet { defaults.set(startWith.rawValue, forKey: Key.startWith) }
    }
    /// The design opened most recently (a project's creation date, which is
    /// stable and unique enough to find it again), for Start With ▸ Last
    /// Opened Design.
    var lastOpenedDesign: Date? {
        didSet { defaults.set(lastOpenedDesign, forKey: Key.lastOpenedDesign) }
    }
    /// Sketching ▸ Default Spline Type: what the Spline tool starts in.
    var defaultSplineType: SplineType {
        didSet { defaults.set(defaultSplineType.rawValue, forKey: Key.defaultSplineType) }
    }

    /// The welcome screen has been dismissed once. Stored as soon as it is
    /// shown, so an app killed mid-welcome does not nag on the next launch.
    var hasSeenWelcome: Bool {
        didSet { defaults.set(hasSeenWelcome, forKey: Key.hasSeenWelcome) }
    }

    var circularAnnotations: CircularAnnotations {
        didSet { defaults.set(circularAnnotations.rawValue, forKey: Key.circularAnnotations) }
    }
    var unit: DisplayUnit {
        didSet { defaults.set(unit.rawValue, forKey: Key.unit) }
    }
    /// View ▸ Foot & Inch Format; only read for feet and inches.
    var footInchFormat: FootInchFormat {
        didSet { defaults.set(footInchFormat.rawValue, forKey: Key.footInchFormat) }
    }
    /// View ▸ Degree Format.
    var degreeFormat: DegreeFormat {
        didSet { defaults.set(degreeFormat.rawValue, forKey: Key.degreeFormat) }
    }
    /// Settings ▸ Zoom: Reverse scroll direction (mouse wheel).
    var reverseZoom: Bool {
        didSet { defaults.set(reverseZoom, forKey: Key.reverseZoom) }
    }
    /// Settings ▸ View Navigation: Navigation Presets.
    var navigationPreset: NavigationPreset {
        didSet { defaults.set(navigationPreset.rawValue, forKey: Key.navigationPreset) }
    }
    /// Settings ▸ Tessellation Quality; applies at the next launch.
    /// Display Modes ▸ Tool Preview Opacity: how solid a tool's preview
    /// body draws while editing (0.1…1).
    var toolPreviewOpacity: Double {
        didSet { defaults.set(toolPreviewOpacity, forKey: Key.toolPreviewOpacity) }
    }
    static let defaultToolPreviewOpacity = 0.55

    var tessellationQuality: TessellationQuality {
        didSet { defaults.set(tessellationQuality.rawValue, forKey: TessellationQuality.defaultsKey) }
    }
    /// Settings ▸ Tutorial Mode: show touches / clicks, and key presses.
    var showTouches: Bool {
        didSet { defaults.set(showTouches, forKey: Key.showTouches) }
    }
    var showKeyPresses: Bool {
        didSet { defaults.set(showKeyPresses, forKey: Key.showKeyPresses) }
    }
    var theme: AppTheme {
        didSet { defaults.set(theme.rawValue, forKey: Key.theme) }
    }
    /// The "interface side": tool palette on the right for left-handed
    /// use (panels stay put; only the palette flips).
    var paletteOnRight: Bool {
        didSet { defaults.set(paletteOnRight, forKey: Key.paletteOnRight) }
    }
    /// Where the Extrude-family tools' options button sits.
    var modifyToolOptionsLocation: ModifyToolOptionsLocation {
        didSet { defaults.set(modifyToolOptionsLocation.rawValue, forKey: Key.modifyToolOptionsLocation) }
    }
    /// MSAA sample count (1 = off, 2, 4). Pipelines bake the sample count at
    /// startup, so this takes effect on the next launch (the sheet says so).
    var antiAliasing: Int {
        didSet { defaults.set(antiAliasing, forKey: Key.antiAliasing) }
    }
    /// What a BARE letter does on a hardware keyboard (spec §8.4): fire the
    /// hotkey it is bound to, or open Command Search pre-typed with it.
    /// Chorded shortcuts (⌘Z, ⇧⌘I…) are unaffected either way.
    var singleKeyAction: SingleKeyAction {
        didSet { defaults.set(singleKeyAction.rawValue, forKey: Key.singleKeyAction) }
    }

    /// "Constraint & Locked Dimension Visibility": when on, a
    /// sketch's dimensions stay on canvas after you leave the sketch, and every
    /// visible sketch shows its own — not just the one being edited. Off, they
    /// follow the selection, which is the default.
    var alwaysShowDimensions: Bool {
        didSet { defaults.set(alwaysShowDimensions, forKey: Key.alwaysShowDimensions) }
    }
    /// The same, for constraint glyphs.
    var alwaysShowConstraints: Bool {
        didSet { defaults.set(alwaysShowConstraints, forKey: Key.alwaysShowConstraints) }
    }
    var anchoredSketchEntity: AnchoredSketchEntity {
        didSet { defaults.set(anchoredSketchEntity.rawValue, forKey: Key.anchoredSketchEntity) }
    }

    var snapToGrid: Bool {
        didSet { defaults.set(snapToGrid, forKey: Key.snapToGrid) }
    }
    var snapToSketchGuidelines: Bool {
        didSet { defaults.set(snapToSketchGuidelines, forKey: Key.snapToSketchGuidelines) }
    }
    var snapToSketchGuidepoints: Bool {
        didSet { defaults.set(snapToSketchGuidepoints, forKey: Key.snapToSketchGuidepoints) }
    }
    var snapToFaceGuidepoints: Bool {
        didSet { defaults.set(snapToFaceGuidepoints, forKey: Key.snapToFaceGuidepoints) }
    }
    var snapToDistantEdges: Bool {
        didSet { defaults.set(snapToDistantEdges, forKey: Key.snapToDistantEdges) }
    }
    var showSnapHints: Bool {
        didSet { defaults.set(showSnapHints, forKey: Key.showSnapHints) }
    }
    /// Sketching looks at the plane in a flat (orthographic) view, so the
    /// sketch and the model around it read as a 2D drawing, not a 3D scene.
    var flatSketchView: Bool {
        didSet { defaults.set(flatSketchView, forKey: Key.flatSketchView) }
    }
    /// Sketching cuts away the model on the camera's side of the sketch
    /// plane (like a section view), so nothing in front hides the drawing.
    /// Off by default: the whole model stays drawn when a
    /// double-tap opens a sketch on a face.
    /// Also governs the cut of a double-clicked face's plane view.
    var sketchHidesFront: Bool {
        didSet { defaults.set(sketchHidesFront, forKey: Key.sketchHidesFront) }
    }
    /// Measure ▸ Include X, Y, Z Deltas: every distance also lists its
    /// components along the world axes.
    var measureDeltas: Bool {
        didSet { defaults.set(measureDeltas, forKey: Key.measureDeltas) }
    }

    var snapOptions: SnapOptions {
        SnapOptions(grid: snapToGrid, sketchGuidepoints: snapToSketchGuidepoints,
                    faceGuidepoints: snapToFaceGuidepoints, distantEdges: snapToDistantEdges)
    }

    /// The sample count pipelines were actually built with this launch.
    static func launchSampleCount(defaults: UserDefaults = .standard) -> Int {
        let stored = defaults.integer(forKey: Key.antiAliasing)
        return [1, 2, 4].contains(stored) ? stored : 4
    }

    /// A stored Bool, or nil when the key was never set. Launch arguments
    /// (`-mdlr.snapToGrid NO`, the UI tests' override route) reach the
    /// argument domain as strings, which `object(forKey:) as? Bool` would
    /// silently drop back to the default — read those the way `bool(forKey:)`
    /// does. Unlike `bool(forKey:)`, unset stays distinguishable from false.
    private static func storedBool(_ defaults: UserDefaults, _ key: String) -> Bool? {
        switch defaults.object(forKey: key) {
        case let number as NSNumber: return number.boolValue
        case let text as NSString: return text.boolValue
        default: return nil
        }
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        circularAnnotations = defaults.string(forKey: Key.circularAnnotations)
            .flatMap(CircularAnnotations.init) ?? .radiusAndDiameter
        snapToGrid = Self.storedBool(defaults, Key.snapToGrid) ?? true
        snapToSketchGuidelines = Self.storedBool(defaults, Key.snapToSketchGuidelines) ?? true
        snapToSketchGuidepoints = Self.storedBool(defaults, Key.snapToSketchGuidepoints) ?? true
        snapToFaceGuidepoints = Self.storedBool(defaults, Key.snapToFaceGuidepoints) ?? true
        snapToDistantEdges = Self.storedBool(defaults, Key.snapToDistantEdges) ?? true
        showSnapHints = Self.storedBool(defaults, Key.showSnapHints) ?? true
        flatSketchView = Self.storedBool(defaults, Key.flatSketchView) ?? true
        sketchHidesFront = Self.storedBool(defaults, Key.sketchHidesFront) ?? false
        measureDeltas = Self.storedBool(defaults, Key.measureDeltas) ?? false
        hasSeenWelcome = Self.storedBool(defaults, Key.hasSeenWelcome) ?? false
        unit = defaults.string(forKey: Key.unit).flatMap(DisplayUnit.init) ?? .millimeters
        footInchFormat = defaults.string(forKey: Key.footInchFormat).flatMap(FootInchFormat.init) ?? .decimal
        degreeFormat = defaults.string(forKey: Key.degreeFormat).flatMap(DegreeFormat.init) ?? .decimal
        reverseZoom = Self.storedBool(defaults, Key.reverseZoom) ?? false
        navigationPreset = defaults.string(forKey: Key.navigationPreset).flatMap(NavigationPreset.init) ?? .modlr
        toolPreviewOpacity = (defaults.object(forKey: Key.toolPreviewOpacity) as? Double)
            .map { min(max($0, 0.1), 1) } ?? Self.defaultToolPreviewOpacity
        tessellationQuality = defaults.string(forKey: TessellationQuality.defaultsKey)
            .flatMap(TessellationQuality.init) ?? .high
        showTouches = Self.storedBool(defaults, Key.showTouches) ?? false
        showKeyPresses = Self.storedBool(defaults, Key.showKeyPresses) ?? false
        theme = defaults.string(forKey: Key.theme).flatMap(AppTheme.init) ?? .system
        paletteOnRight = defaults.bool(forKey: Key.paletteOnRight)
        modifyToolOptionsLocation = defaults.string(forKey: Key.modifyToolOptionsLocation)
            .flatMap(ModifyToolOptionsLocation.init) ?? .default
        antiAliasing = Self.launchSampleCount(defaults: defaults)
        singleKeyAction = defaults.string(forKey: Key.singleKeyAction)
            .flatMap(SingleKeyAction.init) ?? .hotkeys
        // Both default OFF: "Always Show Constraints" and "Always Show
        // Dimensions" ship off, and annotations follow the current selection. Off is NOT
        // hidden here either — individual annotations follow selected geometry.
        // `object(forKey:)` so an explicit choice survives a
        // relaunch (`bool(forKey:)` cannot tell false from unset).
        alwaysShowDimensions =
            defaults.object(forKey: Key.alwaysShowDimensions) as? Bool ?? false
        // Constraints default OFF: a canvas of ⌖ ∥ ⊥ ◎ badges over every visible
        // sketch while you are modelling is noise.
        // Off still shows annotations referring to selected geometry.
        alwaysShowConstraints =
            defaults.object(forKey: Key.alwaysShowConstraints) as? Bool ?? false
        anchoredSketchEntity = defaults.string(forKey: Key.anchoredSketchEntity)
            .flatMap(AnchoredSketchEntity.init) ?? .firstSelected
        selectionExtension = defaults.string(forKey: Key.selectionExtension)
            .flatMap(SelectionExtension.init) ?? .shiftClick
        fingerTapSelection = defaults.string(forKey: Key.fingerTapSelection)
            .flatMap(FingerTapSelection.init) ?? .automatic
        applePencilSeen = defaults.bool(forKey: Key.applePencilSeen)
        drawWithApplePencilOnly = Self.storedBool(defaults, Key.drawWithApplePencilOnly) ?? false
        menuButtonLabels = Self.storedBool(defaults, Key.menuButtonLabels) ?? false
        startWith = defaults.string(forKey: Key.startWith).flatMap(StartWith.init) ?? .gallery
        lastOpenedDesign = defaults.object(forKey: Key.lastOpenedDesign) as? Date
        defaultSplineType = defaults.string(forKey: Key.defaultSplineType).flatMap(SplineType.init) ?? .fit
        shortcuts = defaults.data(forKey: Key.shortcuts)
            .flatMap { try? JSONDecoder().decode(ShortcutCustomization.self, from: $0) } ?? ShortcutCustomization()
        spaceMouse = defaults.data(forKey: Key.spaceMouse)
            .flatMap { try? JSONDecoder().decode(SpaceMouseSettings.self, from: $0) } ?? SpaceMouseSettings()
        drawingTitleTemplate = defaults.data(forKey: Key.drawingTitleTemplate)
            .flatMap { try? JSONDecoder().decode(DrawingTitleTemplate.self, from: $0) }
    }

    // Under `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, this class is
    // implicitly `@MainActor`, and (SE-0371) a global-actor-isolated `deinit`
    // is isolated to that actor. Deallocating an isolated-`deinit` `@Observable`
    // then routes through `swift_task_deinitOnExecutorImpl`, which double-frees
    // in the current toolchain — deterministically crashing any test that lets
    // an `AppSettings` instance go out of scope (malloc "pointer being freed
    // was not allocated"). There's no teardown work to do here, so opt the
    // deinit out of actor isolation to skip the executor hop entirely.
    nonisolated deinit {}

    #if DEBUG
    /// Reset every stored preference back to its shipped default without
    /// replacing the singleton (test-host hygiene).
    func resetToDefaults() {
        circularAnnotations = .radiusAndDiameter
        snapToGrid = true
        snapToSketchGuidelines = true
        snapToSketchGuidepoints = true
        snapToFaceGuidepoints = true
        snapToDistantEdges = true
        showSnapHints = true
        flatSketchView = true
        sketchHidesFront = false
        measureDeltas = false
        hasSeenWelcome = false
        unit = .millimeters
        footInchFormat = .decimal
        degreeFormat = .decimal
        reverseZoom = false
        navigationPreset = .modlr
        toolPreviewOpacity = Self.defaultToolPreviewOpacity
        tessellationQuality = .high
        showTouches = false
        showKeyPresses = false
        theme = .system
        paletteOnRight = false
        antiAliasing = 4
        singleKeyAction = .hotkeys
        alwaysShowDimensions = false
        alwaysShowConstraints = false
        anchoredSketchEntity = .firstSelected
        selectionExtension = .shiftClick
        fingerTapSelection = .automatic
        applePencilSeen = false
        drawWithApplePencilOnly = false
        menuButtonLabels = false
        startWith = .gallery
        lastOpenedDesign = nil
        defaultSplineType = .fit
        shortcuts = ShortcutCustomization()
        spaceMouse = SpaceMouseSettings()
        drawingTitleTemplate = nil
    }
    #endif
}
