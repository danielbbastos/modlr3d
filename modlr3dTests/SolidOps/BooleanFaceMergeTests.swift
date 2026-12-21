//
//  BooleanFaceMergeTests.swift
//  modlr3dTests
//
//  Merging same-domain faces after a boolean (ShapeUpgrade_UnifySameDomain)
//  can break a valid result, and it rewrites edges of the shape it is given
//  in place, edges the result shares with the operands, the stored bodies.
//  A reported lever case in drawing order: the window cut after the Ø13
//  boss came out with an unorientable boss face, and the Ø6 bore through the
//  boss after it left the part itself invalid, healed to a 12.9 mm tolerance,
//  with every later cut removing nothing (2026-09-17). The boolean now merges
//  a copy and keeps the unmerged result when the merge breaks it. Pure values
//  over OCCTKernel on the committed captures (Fixtures/Captures/
//  coincident-boss-arc-window-cut, boss-bore-face-merge).
//

import XCTest
import simd
@testable import modlr3d

final class BooleanFaceMergeTests: XCTestCase {

    private static let bundle = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/Captures/coincident-boss-arc-window-cut", isDirectory: true)

    override func tearDown() {
        OCCTBridge.debugSetBooleanUnmergedFallbackEnabled(true)
        OCCTBridge.debugResetBooleanRunParallelToAuto()
        OCCTBridge.debugSetBooleanUseOBB(false)  // the default
        OCCTBridge.debugSetBooleanValidCacheEnabled(true)
        super.tearDown()
    }

    private static let boreBundle = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/Captures/boss-bore-face-merge", isDirectory: true)

    private func load(_ bundle: URL, _ file: String) throws -> BRepHandle {
        let blob = try Data(contentsOf: bundle.appendingPathComponent(file))
        return BRepHandle(try XCTUnwrap(OCCTBridge.rawShape(fromSerialized: blob)))
    }

    private func operands() throws -> (arm: BRepHandle, window: BRepHandle) {
        (try load(Self.bundle, "a.brep"), try load(Self.bundle, "b.brep"))
    }

    func testTheWindowCutAfterTheBossBuildsExactly() throws {
        let (arm, window) = try operands()
        let cut = try OCCTKernel.booleanResult(arm, window, op: 1).get().handle
        let health = OCCTKernel.healthReport(for: cut)
        XCTAssertTrue(health.isValid, health.findingsSummary)
        XCTAssertLessThan(health.toleranceMax, 1e-3)
        XCTAssertEqual(OCCTKernel.volume(cut), 3545.524, accuracy: 0.01)
    }

    /// The loosened body took later cuts as no-ops. This one removes exactly
    /// what it overlaps.
    func testTheCutBodyTakesTheNextCut() throws {
        let (arm, window) = try operands()
        let cut = try OCCTKernel.booleanResult(arm, window, op: 1).get().handle
        let bar = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 2, depth: 2, height: 200),
            placement: Transform3D(translation: SIMD3(0, -100, 4.5))))
        let overlap = OCCTKernel.volume(try OCCTKernel.booleanResult(cut, bar, op: 2).get().handle)
        XCTAssertGreaterThan(overlap, 1, "the bar must cross the body for this to test anything")
        let after = OCCTKernel.volume(try OCCTKernel.booleanResult(cut, bar, op: 1).get().handle)
        XCTAssertEqual(OCCTKernel.volume(cut) - after, overlap, accuracy: 1e-3)
    }

    /// The bore cut must leave the body it cuts untouched: the merge used to
    /// rewrite edges the result shares with it, and the stored part went
    /// invalid.
    func testTheBoreCutLeavesItsTargetBodyValid() throws {
        let part = try load(Self.boreBundle, "a.brep")
        let bore = try load(Self.boreBundle, "b.brep")
        XCTAssertTrue(OCCTKernel.healthReport(for: part).isValid)
        let cut = try OCCTKernel.booleanResult(part, bore, op: 1).get().handle
        XCTAssertTrue(OCCTKernel.healthReport(for: part).isValid, "the target body was changed by the cut")
        let health = OCCTKernel.healthReport(for: cut)
        XCTAssertTrue(health.isValid, health.findingsSummary)
        XCTAssertLessThan(health.toleranceMax, 1e-3)
        XCTAssertEqual(OCCTKernel.volume(cut), 3291.055, accuracy: 0.01)
        // And the same cut again on the same body gives the same result.
        let again = try OCCTKernel.booleanResult(part, bore, op: 1).get().handle
        XCTAssertEqual(OCCTKernel.volume(again), OCCTKernel.volume(cut), accuracy: 1e-6)
    }

    /// Behind the fallback, either the result is refused if ShapeFix would
    /// have to loosen its tolerance, or (with MitCAD's ShapeUpgrade/BOPAlgo
    /// fixes) it merges cleanly into a valid tight-tolerance solid.
    func testWithoutTheFallbackTheLoosenedHealIsStillRefused() throws {
        OCCTBridge.debugSetBooleanUnmergedFallbackEnabled(false)
        let (arm, window) = try operands()
        switch OCCTKernel.booleanResult(arm, window, op: 1) {
        case let .failure(error):
            XCTAssertTrue(error.message.contains("loosening its tolerance"), error.message)
        case let .success(outcome):
            let health = OCCTKernel.healthReport(for: outcome.handle)
            XCTAssertTrue(health.isValid, health.findingsSummary)
            XCTAssertLessThan(health.toleranceMax, 1e-3)
            XCTAssertEqual(OCCTKernel.volume(outcome.handle), 3545.524, accuracy: 0.01)
        }
    }

    func testEnsureValidRefusesLoosenedHealAfterSkippedPreviewValidation() throws {
        OCCTBridge.debugSetBooleanUnmergedFallbackEnabled(false)
        let (arm, window) = try operands()
        let previewResult = OCCTKernel.withPreviewValidationSkipped {
            OCCTKernel.booleanResult(arm, window, op: 1)
        }
        guard case let .success(outcome) = previewResult else {
            return XCTFail("preview boolean unexpectedly failed before ensureValid: \(previewResult)")
        }
        XCTAssertFalse(OCCTKernel.isKnownValid(outcome.handle))
        switch OCCTKernel.ensureValid(outcome.handle) {
        case let .failure(error):
            guard case .invalidResult = error else {
                return XCTFail("expected invalidResult, got \(error)")
            }
            XCTAssertTrue(error.message.contains("loosening its tolerance"), error.message)
        case let .success(promoted):
            let health = OCCTKernel.healthReport(for: promoted)
            XCTAssertTrue(health.isValid, health.findingsSummary)
            XCTAssertLessThan(health.toleranceMax, 1e-3)
            XCTAssertEqual(OCCTKernel.volume(promoted), 3545.524, accuracy: 0.01)
        }
    }

    /// The unmerged result carries the builder's ancestry: every R6.5
    /// face of the result descends from an operand's R6.5 face.
    func testTheUnmergedBossFacesKeepTheirAncestry() throws {
        let (arm, window) = try operands()
        let (outcome, ancestry) = try OCCTKernel.booleanResultWithAncestry(arm, window, op: 1).get()
        func bossFaces(_ h: BRepHandle) -> Set<Int> {
            Set(OCCTKernel.faceInfo(h).filter {
                if case let .cylindrical(radius)? = $0.signature?.kind { return abs(radius - 6.5) < 1e-6 }
                return false
            }.map(\.index))
        }
        let sources = [bossFaces(arm), bossFaces(window)]
        let resultBoss = bossFaces(outcome.handle)
        XCTAssertFalse(resultBoss.isEmpty)
        for face in resultBoss {
            let rows = ancestry.ancestors(ofResultFace: face).filter { $0.inputKind == .face }
            XCTAssertTrue(rows.contains { sources[$0.inputOrdinal].contains($0.inputSubshape) },
                          "result face \(face) has no R6.5 ancestor: \(rows)")
        }
    }

    /// Parallel mode and OBB filtering are speed options only: a fuse and a
    /// cut come out the same with both off as with both on.
    func testParallelAndOBBDoNotChangeBooleanResults() throws {
        let box = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 10, depth: 10, height: 10), placement: Transform3D(translation: SIMD3(0, 0, 0))))
        let cylinder = try XCTUnwrap(OCCTKernel.primitiveShape(
            .cylinder(radius: 2, height: 20), placement: Transform3D(translation: SIMD3(1, -5, 1))))
        func volumes(_ on: Bool) throws -> [Double] {
            OCCTBridge.debugSetBooleanRunParallel(on)
            OCCTBridge.debugSetBooleanUseOBB(on)
            return try [0, 1].map { OCCTKernel.volume(try OCCTKernel.booleanResult(box, cylinder, op: $0).get().handle) }
        }
        let off = try volumes(false), on = try volumes(true)
        XCTAssertGreaterThan(off[0], off[1])
        for (a, b) in zip(off, on) { XCTAssertEqual(a, b, accuracy: 1e-6) }
    }

    // MARK: - Known-valid operand caching

    func testKnownValidCacheStillRefusesInvalidOpenBox() throws {
        let box = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 10, depth: 10, height: 10), placement: .identity))
        let invalid = BRepHandle(try XCTUnwrap(OCCTBridge.debugInvalidOpenBox(withSize: 5)))
        XCTAssertFalse(OCCTKernel.healthReport(for: invalid).isValid)

        OCCTBridge.debugSetBooleanValidCacheEnabled(false)
        guard case let .failure(offTargetErr) = OCCTKernel.booleanResult(invalid, box, op: 0),
              case let .failure(offToolErr) = OCCTKernel.booleanResult(box, invalid, op: 0) else {
            return XCTFail("invalid open box must be refused with valid cache disabled")
        }

        OCCTBridge.debugSetBooleanValidCacheEnabled(true)
        for _ in 0..<2 {
            guard case let .failure(targetErr) = OCCTKernel.booleanResult(invalid, box, op: 0) else {
                return XCTFail("invalid target must be refused even with valid cache enabled")
            }
            XCTAssertEqual(targetErr.message, offTargetErr.message)

            guard case let .failure(toolErr) = OCCTKernel.booleanResult(box, invalid, op: 0) else {
                return XCTFail("invalid tool must be refused even with valid cache enabled")
            }
            XCTAssertEqual(toolErr.message, offToolErr.message)
        }
        XCTAssertFalse(OCCTKernel.healthReport(for: invalid).isValid)
    }

    func testKnownValidCacheMatchesCacheOffAndReducesValidateInputs() throws {
        let part = try load(Self.boreBundle, "a.brep")
        let bore = try load(Self.boreBundle, "b.brep")
        // Prime both operands once and tessellate `part` so we verify a
        // tessellated shape stays cached and valid.
        let prime = try OCCTKernel.booleanResultWithAncestry(part, bore, op: 1).get().outcome.handle
        _ = OCCTBridge.renderMesh(
            from: part.shape,
            angularDeflection: OCCTKernel.renderAngularDeflection,
            linearDeflection: OCCTKernel.renderLinearDeflection)
        _ = OCCTBridge.renderMesh(
            from: prime.shape,
            angularDeflection: OCCTKernel.renderAngularDeflection,
            linearDeflection: OCCTKernel.renderLinearDeflection)

        let bar = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 2, depth: 2, height: 200),
            placement: Transform3D(translation: SIMD3(0, -100, 0))))
        // Prime `bar` too.
        _ = try OCCTKernel.booleanResultWithAncestry(prime, bar, op: 1).get()

        defer { OCCTBridge.debugSetBooleanValidCacheEnabled(true) }
        func runRepeated(cacheEnabled: Bool) throws -> (validations: Int, volumes: [Double], valid: Bool) {
            OCCTBridge.debugSetBooleanValidCacheEnabled(cacheEnabled)
            OCCTBridge.debugResetBooleanPhaseTimings()
            var vols: [Double] = []
            var allValid = true
            for _ in 0..<5 {
                let res1 = try OCCTKernel.booleanResultWithAncestry(part, bore, op: 1).get().outcome.handle
                let res2 = try OCCTKernel.booleanResultWithAncestry(res1, bar, op: 1).get().outcome.handle
                vols.append(OCCTKernel.volume(res1))
                vols.append(OCCTKernel.volume(res2))
                allValid = allValid && OCCTKernel.healthReport(for: res1).isValid
                    && OCCTKernel.healthReport(for: res2).isValid
            }
            let validations = OCCTBridge.debugBooleanInputValidationCount
            return (validations, vols, allValid)
        }

        let off = try runRepeated(cacheEnabled: false)
        let on = try runRepeated(cacheEnabled: true)
        XCTAssertTrue(off.valid)
        XCTAssertTrue(on.valid)
        for (a, b) in zip(off.volumes, on.volumes) {
            XCTAssertEqual(a, b, accuracy: 1e-6)
        }
        XCTAssertEqual(off.validations, 20)
        XCTAssertEqual(on.validations, 0)
    }

    // MARK: - Multi-tool OCCT boolean

    private func sequentialBoolean(_ a: BRepHandle, _ tools: [BRepHandle], op: Int) throws -> BRepHandle {
        var acc = a
        for tool in tools {
            acc = try OCCTKernel.booleanResultWithAncestry(acc, tool, op: op).get().outcome.handle
        }
        return acc
    }

    func testMultiToolDisjointCylindersUnionAndSubtract() throws {
        let block = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 20, depth: 20, height: 10), placement: .identity))
        let spots: [(Double, Double)] = [(-5, -5), (5, -5), (-5, 5), (5, 5)]
        let unionTools = try spots.map { x, z in
            try XCTUnwrap(OCCTKernel.primitiveShape(
                .cylinder(radius: 1.5, height: 5),
                placement: Transform3D(translation: SIMD3(x, 10, z))))
        }
        let seqUnion = try sequentialBoolean(block, unionTools, op: 0)
        let multiUnion = try OCCTKernel.booleanResultWithAncestry(block, unionTools, op: 0).get()
        XCTAssertTrue(OCCTKernel.healthReport(for: multiUnion.outcome.handle).isValid)
        XCTAssertEqual(OCCTKernel.volume(multiUnion.outcome.handle),
                       OCCTKernel.volume(seqUnion), accuracy: 0.01)

        let faceCount = OCCTKernel.faceInfo(multiUnion.outcome.handle).count
        let ordinals = Set((1...faceCount).flatMap {
            multiUnion.ancestry.ancestors(ofResultFace: $0).map(\.inputOrdinal)
        })
        XCTAssertEqual(ordinals, Set([0, 1, 2, 3, 4]))

        let cutTools = try spots.map { x, z in
            try XCTUnwrap(OCCTKernel.primitiveShape(
                .cylinder(radius: 1.5, height: 10),
                placement: Transform3D(translation: SIMD3(x, 0, z))))
        }
        let seqCut = try sequentialBoolean(block, cutTools, op: 1)
        let multiCut = try OCCTKernel.booleanResultWithAncestry(block, cutTools, op: 1).get()
        XCTAssertTrue(OCCTKernel.healthReport(for: multiCut.outcome.handle).isValid)
        XCTAssertEqual(OCCTKernel.volume(multiCut.outcome.handle),
                       OCCTKernel.volume(seqCut), accuracy: 0.01)
    }

    func testMultiToolOverlappingToolsUnionAndSubtract() throws {
        let block = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 20, depth: 20, height: 10), placement: .identity))
        let c1 = try XCTUnwrap(OCCTKernel.primitiveShape(
            .cylinder(radius: 3, height: 10),
            placement: Transform3D(translation: SIMD3(-1.5, 5, 0))))
        let c2 = try XCTUnwrap(OCCTKernel.primitiveShape(
            .cylinder(radius: 3, height: 10),
            placement: Transform3D(translation: SIMD3(1.5, 5, 0))))
        let tools = [c1, c2]

        for op in [0, 1] {
            let seq = try sequentialBoolean(block, tools, op: op)
            let multi = try OCCTKernel.booleanResultWithAncestry(block, tools, op: op).get().outcome.handle
            XCTAssertTrue(OCCTKernel.healthReport(for: multi).isValid)
            XCTAssertEqual(OCCTKernel.volume(multi), OCCTKernel.volume(seq), accuracy: 0.01)
        }
    }

    func testMultiToolCoplanarTouchingToolsUnionAndSubtract() throws {
        let block = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 20, depth: 20, height: 10), placement: .identity))
        let b1 = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 4, depth: 4, height: 6),
            placement: Transform3D(translation: SIMD3(-2, 5, 0))))
        let b2 = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 4, depth: 4, height: 6),
            placement: Transform3D(translation: SIMD3(2, 5, 0))))
        let tools = [b1, b2]

        for op in [0, 1] {
            let seq = try sequentialBoolean(block, tools, op: op)
            let multi = try OCCTKernel.booleanResultWithAncestry(block, tools, op: op).get().outcome.handle
            XCTAssertTrue(OCCTKernel.healthReport(for: multi).isValid)
            XCTAssertEqual(OCCTKernel.volume(multi), OCCTKernel.volume(seq), accuracy: 0.01)
        }
    }

    func testMultiToolIntersectIsRefused() throws {
        let block = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 10, depth: 10, height: 10), placement: .identity))
        let c1 = try XCTUnwrap(OCCTKernel.primitiveShape(
            .cylinder(radius: 2, height: 12),
            placement: Transform3D(translation: SIMD3(-1, 0, 0))))
        let c2 = try XCTUnwrap(OCCTKernel.primitiveShape(
            .cylinder(radius: 2, height: 12),
            placement: Transform3D(translation: SIMD3(1, 0, 0))))
        if case .success = OCCTKernel.booleanResultWithAncestry(block, [c1, c2], op: 2) {
            XCTFail("multi-tool intersect must be refused")
        }
    }
}
