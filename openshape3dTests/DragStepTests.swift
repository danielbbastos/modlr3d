//
//  DragStepTests.swift
//  openshape3dTests
//
//  The drag step rule: 3D tool drags step by the power of ten at or below
//  the grid size (10 → 10, 5 → 1, 1 → 1, 0.5 → 0.1, 0.1 → 0.1), landing on
//  absolute multiples of the step; rotation steps a fixed 5°; the grid
//  ladder is 1-5-10 per decade, clamped to 0.001 mm … 1 000 000 mm.
//

import XCTest
@testable import openshape3d

final class DragStepTests: XCTestCase {

    private func step(_ g: Double, imperial: Bool = false) -> Double {
        GridScale.toolStep(gridSpacingMM: g, imperial: imperial)
    }

    func testOneGridsStepByThemselves() {
        for g in [1000.0, 100, 10, 1, 0.1, 0.01, 0.001] {
            XCTAssertEqual(step(g), g, accuracy: g * 1e-9, "grid \(g)")
        }
    }

    func testFiveGridsStepByTheirDecade() {
        XCTAssertEqual(step(500), 100, accuracy: 1e-9)
        XCTAssertEqual(step(50), 10, accuracy: 1e-9)
        XCTAssertEqual(step(5), 1, accuracy: 1e-9)
        XCTAssertEqual(step(0.5), 0.1, accuracy: 1e-12)
        XCTAssertEqual(step(0.05), 0.01, accuracy: 1e-12)
    }

    func testImperialStepsInInches() {
        XCTAssertEqual(step(0.5 * 25.4, imperial: true), 0.1 * 25.4, accuracy: 1e-9)
        XCTAssertEqual(step(1 * 25.4, imperial: true), 25.4, accuracy: 1e-9)
    }

    func testDragLandsOnAbsoluteMultiples() {
        // A face at 3.37 mm dragged on a 0.1 grid goes 3.4, 3.5 — not 3.47.
        let s = step(0.1)
        XCTAssertEqual(GridScale.snap(3.37 + 0.04, step: s), 3.4)
        XCTAssertEqual(GridScale.snap(3.37 + 0.13, step: s), 3.5)
        XCTAssertEqual(GridScale.snap(-2.62, step: step(0.5)), -2.6)
    }

    func testRotationStepsFiveDegrees() {
        XCTAssertEqual(GridScale.rotationStepDegrees, 5)
        XCTAssertEqual(GridScale.snap(13, step: GridScale.rotationStepDegrees), 15)
        XCTAssertEqual(GridScale.snap(92, step: GridScale.rotationStepDegrees), 90)
    }

    func testGridLadderIsOneFiveTenAndClamped() {
        let allowed: Set<Double> = [1, 5]
        for h in stride(from: -6.0, through: 9.0, by: 0.13) {
            let g = GridScale.spacing(viewHeightMM: pow(10, h))
            XCTAssertGreaterThanOrEqual(g, 0.001 * (1 - 1e-9))
            XCTAssertLessThanOrEqual(g, 1e6 * (1 + 1e-9))
            let mantissa = (g / pow(10, floor(log10(g) + 1e-9)) * 1e6).rounded() / 1e6
            XCTAssertTrue(allowed.contains(mantissa), "grid \(g)")
        }
        XCTAssertEqual(GridScale.spacing(viewHeightMM: 1e-6), 0.001, accuracy: 1e-12)
        XCTAssertEqual(GridScale.spacing(viewHeightMM: 1e12), 1e6, accuracy: 1e-6)
    }

    func testRotationIsContinuousWithGridSnappingOff() {
        XCTAssertEqual(GridScale.snapRotation(13, snapToGrid: true), 15)
        XCTAssertEqual(GridScale.snapRotation(13, snapToGrid: false), 13)
        XCTAssertEqual(GridScale.snapRotation(-92.4, snapToGrid: false), -92.4)
    }
}
