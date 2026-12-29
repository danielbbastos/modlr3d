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

    func testNonUniformOCCTScaleAndMeshScale() throws {
        let mesh = KernelOps.scale(
            mesh: Mesh.cube(size: 10),
            about: .zero,
            factors: SIMD3(2.0, 1.0, 0.5)
        )
        let b = mesh.bounds
        XCTAssertEqual(b.size.x, 20.0, accuracy: 1e-4)
        XCTAssertEqual(b.size.y, 10.0, accuracy: 1e-4)
        XCTAssertEqual(b.size.z, 5.0, accuracy: 1e-4)

        let box = try XCTUnwrap(
            OCCTKernel.primitiveShape(.box(width: 10, depth: 10, height: 10), placement: .identity)
        )
        let scaled = try XCTUnwrap(
            OCCTKernel.nonUniformlyScaled(box, about: .zero, factors: SIMD3(2.0, 1.0, 0.5))
        )
        let scaledBounds = try XCTUnwrap(OCCTKernel.bounds(scaled))
        let origBounds = try XCTUnwrap(OCCTKernel.bounds(box))
        let scaledSize = scaledBounds.max - scaledBounds.min
        XCTAssertEqual(scaledSize.x, 20.0, accuracy: 0.05)
        XCTAssertEqual(scaledSize.y, 10.0, accuracy: 0.05)
        XCTAssertEqual(scaledSize.z, 5.0, accuracy: 0.05)
        let origSize = origBounds.max - origBounds.min
        XCTAssertEqual(origSize.x, 10.0, accuracy: 0.05, "Original handle must not be mutated")
        XCTAssertTrue(
            KernelOps.scale(mesh: Mesh.cube(size: 10), about: .zero, factors: SIMD3(0, 1, 1)).polygons.isEmpty,
            "Invalid scale factor must return an empty mesh"
        )
    }

    func testFeatureGraphScaleReplay() throws {
        let bodyID = BodyID()
        let boxNode = FeatureNode(
            name: "Box",
            kind: .primitive(spec: .box(width: 10, depth: 10, height: 10), placement: .identity),
            outputBodyIDs: [bodyID]
        )
        let scaleNode = FeatureNode(
            name: "Scale",
            kind: .scale(
                body: BodyRef(producer: boxNode.id, bodyID: bodyID),
                factors: PointWrapper(SIMD3(2.0, 1.0, 0.5)),
                pivot: PointWrapper(.zero)
            ),
            outputBodyIDs: [bodyID]
        )
        let graph = FeatureGraph(nodes: [boxNode, scaleNode])

        var nextRev: UInt64 = 1
        let result = graph.evaluate(sketches: [], planes: [], naming: SignatureNaming(), nextRevision: {
            defer { nextRev += 1 }
            return nextRev
        })
        XCTAssertTrue(result.errors.isEmpty, "Unexpected replay errors: \(result.errors)")
        let scaledBody = try XCTUnwrap(result.bodies.first { $0.id == bodyID })
        XCTAssertNotNil(scaledBody.brep)
        XCTAssertGreaterThan(scaledBody.edges.segmentCount, 0)
        let b = try XCTUnwrap(OCCTKernel.bounds(try XCTUnwrap(scaledBody.brep)))
        let size = b.max - b.min
        XCTAssertEqual(size.x, 20.0, accuracy: 0.05)
        XCTAssertEqual(size.y, 10.0, accuracy: 0.05)
        XCTAssertEqual(size.z, 5.0, accuracy: 0.05)
    }

    func testFeatureKindScaleCodableRoundTrip() throws {
        let bodyRef = BodyRef(producer: FeatureID(), bodyID: BodyID())
        let original = FeatureKind.scale(
            body: bodyRef,
            factors: PointWrapper(SIMD3(2.0, 0.5, 3.0)),
            pivot: PointWrapper(SIMD3(1.0, -2.0, 4.5))
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(FeatureKind.self, from: data)
        guard case let .scale(ref, factors, pivot) = decoded else {
            return XCTFail("Expected decoded FeatureKind.scale")
        }
        XCTAssertEqual(ref, bodyRef)
        XCTAssertEqual(factors.point, SIMD3(2.0, 0.5, 3.0))
        XCTAssertEqual(pivot.point, SIMD3(1.0, -2.0, 4.5))
    }

    func testEvalScaleWithOffsetPivotPreservesBodyID() throws {
        let bodyID = BodyID()
        let boxNode = FeatureNode(
            name: "Box",
            kind: .primitive(spec: .box(width: 10, depth: 10, height: 10), placement: .identity),
            outputBodyIDs: [bodyID]
        )
        let scaleNode = FeatureNode(
            name: "Scale",
            kind: .scale(
                body: BodyRef(producer: boxNode.id, bodyID: bodyID),
                factors: PointWrapper(SIMD3(2.0, 1.0, 1.0)),
                pivot: PointWrapper(SIMD3(5.0, 0.0, 0.0))
            ),
            outputBodyIDs: [bodyID]
        )
        let graph = FeatureGraph(nodes: [boxNode, scaleNode])
        var nextRev: UInt64 = 1
        let result = graph.evaluate(sketches: [], planes: [], naming: SignatureNaming(), nextRevision: {
            defer { nextRev += 1 }
            return nextRev
        })
        XCTAssertTrue(result.errors.isEmpty, "Unexpected errors: \(result.errors)")
        let scaledBody = try XCTUnwrap(result.bodies.first { $0.id == bodyID })
        XCTAssertNotNil(scaledBody.brep)
        XCTAssertGreaterThan(scaledBody.edges.segmentCount, 0)
        let placed = try XCTUnwrap(OCCTKernel.transformed(try XCTUnwrap(scaledBody.brep), by: scaledBody.transform))
        let b = try XCTUnwrap(OCCTKernel.bounds(placed))
        XCTAssertEqual(b.min.x, -15.0, accuracy: 0.05)
        XCTAssertEqual(b.max.x, 5.0, accuracy: 0.05)
    }

    func testProjectMergeKitRemapsScalePivot() throws {
        let bodyID = BodyID()
        let boxNode = FeatureNode(
            name: "Box",
            kind: .primitive(spec: .box(width: 10, depth: 10, height: 10), placement: .identity),
            outputBodyIDs: [bodyID]
        )
        let scaleNode = FeatureNode(
            name: "Scale",
            kind: .scale(
                body: BodyRef(producer: boxNode.id, bodyID: bodyID),
                factors: PointWrapper(SIMD3(2.0, 3.0, 4.0)),
                pivot: PointWrapper(SIMD3(1.0, 2.0, 3.0))
            ),
            outputBodyIDs: [bodyID]
        )
        var guest = DesignDocument()
        guest.features = FeatureGraph(nodes: [boxNode, scaleNode])
        let merged = ProjectMergeKit.insert(guest, into: DesignDocument(), translation: SIMD3(10, 20, 30))
        let remappedScale = try XCTUnwrap(merged.document.features.nodes.first {
            if case .scale = $0.kind { return true }
            return false
        })
        guard case let .scale(ref, factors, pivot) = remappedScale.kind else {
            return XCTFail("Expected remapped FeatureKind.scale")
        }
        XCTAssertNotEqual(ref.bodyID, bodyID)
        XCTAssertNotEqual(ref.producer, boxNode.id)
        XCTAssertEqual(factors.point, SIMD3(2.0, 3.0, 4.0))
        XCTAssertEqual(pivot.point, SIMD3(11.0, 22.0, 33.0))
    }

    func testArrowFollowsTheDragThatScales() {
        let rest = 20.0
        XCTAssertEqual(ScaleToolState.arrowOffset(factor: 1, restOffset: rest), rest)
        // The arrow moves by the very distance dragged.
        for delta in [-8.0, 5, 30] {
            let factor = ScaleToolState.factor(forDragDelta: delta, referenceSize: rest, baseFactor: 1)
            XCTAssertEqual(ScaleToolState.arrowOffset(factor: factor, restOffset: rest), rest + delta, accuracy: 0.11)
        }
        // It never reaches the pivot dot.
        XCTAssertGreaterThan(ScaleToolState.arrowOffset(factor: 0.01, restOffset: rest), 5)
    }
}
