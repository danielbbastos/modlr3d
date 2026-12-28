//
//  ScaleToolStateTests.swift
//  modlr3dTests
//

import XCTest
import Euclid
import simd
@testable import modlr3d

final class ScaleToolStateTests: XCTestCase {
    func testUniformAndNonUniformFactors() {
        let b1 = BodyID()
        var state = ScaleToolState(target: .bodies([b1]), pivot: SIMD3(0, 0, 0))
        XCTAssertTrue(state.isUniform)
        XCTAssertFalse(state.hasChange)
        XCTAssertFalse(state.canApply)

        state.setFactor(2.0, axis: 1)
        XCTAssertEqual(state.factors, SIMD3(2.0, 2.0, 2.0))
        XCTAssertTrue(state.hasChange)
        XCTAssertTrue(state.canApply)

        state.setMode(.nonUniform)
        state.setFactor(3.0, axis: 0)
        XCTAssertEqual(state.factors, SIMD3(3.0, 2.0, 2.0))
        XCTAssertFalse(state.isUniform)
        XCTAssertTrue(state.canApply)
        XCTAssertEqual(ScaleToolText.instruction(state: state),
                       "Drag an axis arrow to scale, or drag the center to move the pivot")

        state.setMode(.uniform)
        XCTAssertEqual(state.factors, SIMD3(3.0, 3.0, 3.0))
        XCTAssertTrue(state.isUniform)
    }

    func testInvalidFactorSetsOrangeFailureAndBlocksApply() {
        let b1 = BodyID()
        var state = ScaleToolState(target: .bodies([b1]), pivot: .zero)
        state.setFactor(0.0, axis: 1)
        XCTAssertFalse(state.canApply)
        XCTAssertEqual(ScaleToolText.status(state: state)?.isFailure, true)
        XCTAssertEqual(ScaleToolText.status(state: state)?.text, "Scale factor must be greater than 0.001.")

        state.setFactor(1.5, axis: 1)
        XCTAssertTrue(state.canApply)
        XCTAssertNil(state.failureMessage)
    }

    func testCopyAllowsApplyingAtUnitFactor() {
        let b1 = BodyID()
        let state = ScaleToolState(target: .bodies([b1]), pivot: .zero, copy: true)
        XCTAssertFalse(state.hasChange)
        XCTAssertTrue(state.canApply)
    }

    func testPivotOffsetAndReset() {
        let b1 = BodyID()
        var state = ScaleToolState(target: .bodies([b1]), pivot: SIMD3(1, 2, 3))
        XCTAssertFalse(state.isPivotOffset)
        state.pivot = SIMD3(10, 2, 3)
        XCTAssertTrue(state.isPivotOffset)
        state.resetPivot()
        XCTAssertFalse(state.isPivotOffset)
        XCTAssertEqual(state.pivot, SIMD3(1, 2, 3))
    }

    func testDragFactorSnapsNearOneAndClamps() {
        XCTAssertEqual(ScaleToolState.factor(forDragDelta: 0.2, referenceSize: 20, baseFactor: 1.0), 1.0)
        XCTAssertEqual(ScaleToolState.factor(forDragDelta: 10, referenceSize: 20, baseFactor: 1.0), 1.5)
        XCTAssertEqual(ScaleToolState.factor(forDragDelta: -1000, referenceSize: 20, baseFactor: 1.0), 0.01)
        XCTAssertEqual(ScaleToolState.factor(forDragDelta: 100000, referenceSize: 20, baseFactor: 1.0), 1000.0)
    }

    func testArrowBadgeLabel() {
        let formatted = ScaleToolText.formatFactor(1.5)
        XCTAssertEqual(ScaleToolText.arrowBadgeLabel(axisName: "Y", factor: 1.5, mode: .uniform), formatted)
        XCTAssertEqual(ScaleToolText.arrowBadgeLabel(axisName: "X", factor: 1.5, mode: .nonUniform), "X: \(formatted)")
    }

    func testNonUniformOCCTScaleAndMeshScale() {
        let mesh = KernelOps.scale(
            mesh: Mesh.cube(size: 10),
            about: .zero,
            factors: SIMD3(2.0, 1.0, 0.5)
        )
        let b = mesh.bounds
        XCTAssertEqual(b.size.x, 20.0, accuracy: 1e-4)
        XCTAssertEqual(b.size.y, 10.0, accuracy: 1e-4)
        XCTAssertEqual(b.size.z, 5.0, accuracy: 1e-4)

        if let box = OCCTKernel.primitiveShape(.box(width: 10, depth: 10, height: 10), placement: .identity),
           let scaled = OCCTKernel.nonUniformlyScaled(box, about: .zero, factors: SIMD3(2.0, 1.0, 0.5)),
           let scaledBounds = OCCTKernel.bounds(scaled),
           let origBounds = OCCTKernel.bounds(box) {
            let scaledSize = scaledBounds.max - scaledBounds.min
            XCTAssertEqual(scaledSize.x, 20.0, accuracy: 0.05)
            XCTAssertEqual(scaledSize.y, 10.0, accuracy: 0.05)
            XCTAssertEqual(scaledSize.z, 5.0, accuracy: 0.05)
            let origSize = origBounds.max - origBounds.min
            XCTAssertEqual(origSize.x, 10.0, accuracy: 0.05, "Original handle must not be mutated")
        }
    }
}
