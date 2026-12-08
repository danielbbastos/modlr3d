import XCTest
@testable import modlr3d

/// The Shift+letter constraint hotkeys moved from the sketch rail's Constrain
/// menu to `CommandShortcutsView`; the table must keep the same bindings.
final class ConstraintShortcutTests: XCTestCase {
    func testConstraintShortcutTableMatchesFormerRailMenu() {
        let table = Dictionary(uniqueKeysWithValues: CommandShortcutsView.constraintShortcuts.map { ($0.key, $0.kind) })
        XCTAssertEqual(table.count, 13)
        let expected: [String: SketchConstraintKind] = [
            "c": .coincident, "h": .horizontal, "v": .vertical, "p": .parallel,
            "e": .perpendicular, "q": .equalLength, "r": .equalRadius, "o": .concentric,
            "m": .midpoint, "y": .symmetric, "t": .tangent, "l": .colinear, "k": .fixed,
        ]
        XCTAssertEqual(table, expected)
    }

    func testDimensionKindTitles() {
        XCTAssertEqual(SketchConstraintRail.dimensionKindTitle(.distance), L("Absolute"))
        XCTAssertEqual(SketchConstraintRail.dimensionKindTitle(.horizontal), L("Horizontal"))
        XCTAssertEqual(SketchConstraintRail.dimensionKindTitle(.vertical), L("Vertical"))
    }
}
