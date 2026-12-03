//
//  ViewMenuFormatTests.swift
//  openshape3dTests
//
//  View menu (spec §7.3–7.4): Degree Format, architectural Foot & Inch
//  Format, the grid spacing Lock Grid Size freezes, and the grid planes.
//

import XCTest
import simd
@testable import openshape3d

final class ViewMenuFormatTests: XCTestCase {

    func testDegreeFormats() {
        XCTAssertEqual(DegreeFormat.decimal.string(27.25), "27.25°")
        XCTAssertEqual(DegreeFormat.fractional.string(27.25), "27°15'")
        XCTAssertEqual(DegreeFormat.fractional.string(90), "90°")
        XCTAssertEqual(DegreeFormat.fractional.string(44.9999), "45°", "59.99' rounds up into the next degree")
        XCTAssertEqual(DegreeFormat.fractional.string(-30.5), "-30°30'")
    }

    func testArchitecturalFeetAndInches() {
        // 1' 4 1/2" = 16.5" = 419.1 mm
        XCTAssertEqual(DisplayUnit.feet.architecturalString(fromMM: 419.1), "1' - 4 1/2\"")
        XCTAssertEqual(DisplayUnit.inches.architecturalString(fromMM: 419.1), "16 1/2\"")
        XCTAssertEqual(DisplayUnit.feet.architecturalString(fromMM: 304.8), "1' - 0\"")
        // Nearest 1/16", reduced: 3/16 stays, 4/16 → 1/4.
        XCTAssertEqual(DisplayUnit.inches.architecturalString(fromMM: 25.4 * 3 / 16), "0 3/16\"")
        XCTAssertEqual(DisplayUnit.inches.architecturalString(fromMM: 25.4 / 4), "0 1/4\"")
    }

    func testGridSpacingFollowsZoomInRoundSteps() {
        var camera = TurntableCamera()
        camera.distance = 12
        let near = camera.gridMinorSpacing()
        camera.distance = 1200
        let far = camera.gridMinorSpacing()
        XCTAssertEqual(far / near, 100, accuracy: 1e-9, "100× farther → 100× coarser")
        for spacing in [near, far] {
            let mantissa = spacing / pow(10, floor(log10(spacing)))
            XCTAssertTrue(abs(mantissa - 1) < 1e-9 || abs(mantissa - 5) < 1e-9,
                          "\(spacing) is 1 or 5 × a power of ten")
        }
    }

    func testGridScaleUsesTheOneFiveSeries() {
        // ≥ 50 cells per view height, rounded DOWN to 1 or 5 × 10ⁿ — never 7.
        XCTAssertEqual(GridScale.spacing(viewHeightMM: 500), 10, accuracy: 1e-12)
        XCTAssertEqual(GridScale.spacing(viewHeightMM: 250), 5, accuracy: 1e-12)
        XCTAssertEqual(GridScale.spacing(viewHeightMM: 106), 1, accuracy: 1e-12,
                       "the reference app: a view ~100 mm tall shows a 1 mm grid")
        XCTAssertEqual(GridScale.spacing(viewHeightMM: 25), 0.5, accuracy: 1e-12)
        XCTAssertEqual(GridScale.spacing(viewHeightMM: 20), 0.1, accuracy: 1e-12)
        XCTAssertEqual(GridScale.spacing(viewHeightMM: 2.5), 0.05, accuracy: 1e-12)
        XCTAssertEqual(GridScale.spacing(viewHeightMM: 1e-6), 0.001, accuracy: 1e-12, "floor")
        // Imperial counts in inches: 1" = 25.4 mm.
        XCTAssertEqual(GridScale.spacing(viewHeightMM: 1270, imperial: true), 25.4, accuracy: 1e-9)
        XCTAssertEqual(GridScale.spacing(viewHeightMM: 635, imperial: true), 12.7, accuracy: 1e-9)
    }

    func testGridScaleSnapsToWholeSteps() {
        XCTAssertEqual(GridScale.snap(7.4, step: 1), 7)
        XCTAssertEqual(GridScale.snap(7.6, step: 5), 10)
        XCTAssertEqual(GridScale.snap(0.27, step: 0.1), 0.3, "cleaned, not 0.30000000000000004")
        XCTAssertEqual(GridScale.snap(-3.2, step: 0.5), -3)
        XCTAssertEqual(GridScale.snap(2.5, step: 0), 2.5, "a zero step leaves the value")
    }

    func testGridSizeMenuOffersRoundSizesAroundTheCurrentOne() {
        func close(_ a: [Double], _ b: [Double]) -> Bool {
            a.count == b.count && zip(a, b).allSatisfy { abs($0 - $1) <= 1e-9 * max(1, $1) }
        }
        XCTAssertTrue(close(GridSizeButton.nearbySizes(1, imperial: false), [0.1, 0.5, 1, 5, 10]))
        XCTAssertTrue(close(GridSizeButton.nearbySizes(0.001, imperial: false), [0.001, 0.005, 0.01]))
        XCTAssertTrue(close(GridSizeButton.nearbySizes(25.4, imperial: true),
                            [0.1, 0.5, 1, 5, 10].map { $0 * 25.4 }))
        XCTAssertEqual(GridSizeButton.label(5, unit: .millimeters), "5 mm")
        XCTAssertEqual(GridSizeButton.label(25.4, unit: .feet), "1\"")
    }

    func testGridPositionPlanes() {
        typealias Grid = EditorViewModel.GridPosition
        XCTAssertEqual(abs(simd_dot(Grid.zx.plane.normal, SIMD3(0, 1, 0))), 1, accuracy: 1e-12)
        XCTAssertEqual(abs(simd_dot(Grid.xy.plane.normal, SIMD3(0, 0, 1))), 1, accuracy: 1e-12)
        XCTAssertEqual(abs(simd_dot(Grid.yz.plane.normal, SIMD3(1, 0, 0))), 1, accuracy: 1e-12)
    }
}
