import XCTest
import simd
@testable import modlr3d

/// Automatic Line/Arc switching must work at any zoom: its distances scale
/// with the screen, with no millimetre floor.
final class LineArcThresholdTests: XCTestCase {
    func testThresholdsScaleWithZoomOnly() {
        let fine = EditorViewModel.lineArcThresholds(worldPerPoint: 0.005)
        XCTAssertEqual(fine.minChord, 0.12, accuracy: 1e-12)
        XCTAssertEqual(fine.minBow, 0.06, accuracy: 1e-12)
        XCTAssertEqual(fine.minLeg, 0.04, accuracy: 1e-12)
        XCTAssertEqual(fine.minTangent, 0.03, accuracy: 1e-12)
        let coarse = EditorViewModel.lineArcThresholds(worldPerPoint: 1)
        XCTAssertEqual(coarse.minChord, 24, accuracy: 1e-12)
    }

    /// A ~1 mm bowed stroke drawn zoomed in on a 0.05 mm grid reads as an
    /// arc (it never did with the old 2 mm chord floor).
    func testSubMillimetreBowedStrokeIsCurvedWhenZoomedIn() {
        let t = EditorViewModel.lineArcThresholds(worldPerPoint: 0.005)
        let samples: [SIMD2<Double>] = (0...20).map { i in
            let a = Double.pi * Double(i) / 20
            return SIMD2(0.5 - 0.5 * cos(a), 0.3 * sin(a))
        }
        XCTAssertNotNil(LineArcConstruction.detectCurvedStroke(
            samples: samples, minChord: t.minChord, minBowDistance: t.minBow))
        XCTAssertNotNil(LineArcConstruction.initialStrokeTangent(
            samples: samples, minDistance: t.minTangent))
    }

    /// A small pen-down hook (under the 8pt leg floor) before a real arc must
    /// not read as a shake and block the arc for the rest of the stroke.
    func testSmallPenDownHookDoesNotBlockArc() {
        let t = EditorViewModel.lineArcThresholds(worldPerPoint: 0.01)
        // A 0.5 mm half circle: a tenth of its chord (0.05) is under the 8pt
        // floor (0.08), and the 0.06 hook sits between the two.
        var samples: [SIMD2<Double>] = [SIMD2(0, 0), SIMD2(0.06, 0), SIMD2(0, 0)]
        samples += (1...24).map { i in
            let a = Double.pi * Double(i) / 24
            return SIMD2(0.25 - 0.25 * cos(a), 0.25 * sin(a))
        }
        // Without the floor the hook reads as a shake and blocks the arc.
        XCTAssertNil(LineArcConstruction.detectCurvedStroke(
            samples: samples, minChord: t.minChord, minBowDistance: t.minBow))
        XCTAssertNotNil(LineArcConstruction.detectCurvedStroke(
            samples: samples, minChord: t.minChord, minBowDistance: t.minBow,
            minLegLength: t.minLeg))
    }
}
