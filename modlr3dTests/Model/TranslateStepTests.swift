//
//  TranslateStepTests.swift
//  modlr3dTests
//
//  Pure FeatureGraph tests for FeatureKind.translate(design:) and evalTranslate:
//  move/copy placement, B-rep & kernel name preservation, error atomicity,
//  incremental EvalCache replay, Codable round-tripping, and legacy .transform.
//

import XCTest
import simd
@testable import modlr3d

final class TranslateStepTests: XCTestCase {

    private final class RevisionSource {
        private var value: UInt64 = 0
        func next() -> UInt64 { value += 1; return value }
    }

    private func evaluate(
        _ graph: FeatureGraph,
        sketches: [Sketch] = [],
        revisions: RevisionSource = RevisionSource()
    ) -> EvalResult {
        graph.evaluate(
            sketches: sketches,
            planes: [],
            naming: SignatureNaming(),
            nextRevision: revisions.next)
    }

    private func evaluateCached(
        _ graph: FeatureGraph,
        cache: inout EvalCache,
        revisions: RevisionSource
    ) -> EvalResult {
        graph.evaluate(
            sketches: [],
            planes: [],
            naming: SignatureNaming(),
            nextRevision: revisions.next,
            cache: &cache)
    }

    // MARK: 1. Move keeps IDs, shifts translation, preserves rotation & scale

    func testMoveKeepsBodyIDsTranslatesPlacementAndPreservesRotationAndScale() throws {
        let boxFeature = FeatureID(), rotFeature = FeatureID(), moveFeature = FeatureID()
        let bodyA = BodyID(), bodyB = BodyID()
        let boxBFeature = FeatureID()

        let rotation = simd_normalize(simd_quatd(angle: .pi / 3, axis: SIMD3(0, 1, 0)))
        var scaleRotate = Transform3D.identity
        scaleRotate.rotation = rotation
        scaleRotate.scale = 2.5
        scaleRotate.translation = SIMD3(1, 2, 3)

        let graph = FeatureGraph(nodes: [
            FeatureNode(
                id: boxFeature, name: "BoxA",
                kind: .primitive(spec: .box(width: 4, depth: 4, height: 4), placement: .identity),
                outputBodyIDs: [bodyA]),
            FeatureNode(
                id: rotFeature, name: "PoseA",
                kind: .transform(body: BodyRef(producer: boxFeature, bodyID: bodyA), delta: scaleRotate),
                outputBodyIDs: [BodyID()]),
            FeatureNode(
                id: boxBFeature, name: "BoxB",
                kind: .primitive(spec: .box(width: 2, depth: 2, height: 2), placement: .identity),
                outputBodyIDs: [bodyB]),
            FeatureNode(
                id: moveFeature, name: "Translate",
                kind: .translate(design: TranslateDesign(
                    bodies: [
                        BodyRef(producer: rotFeature, bodyID: bodyA),
                        BodyRef(producer: boxBFeature, bodyID: bodyB),
                    ],
                    start: SIMD3(10, 0, -5),
                    end: SIMD3(25, -4, 7),
                    copy: false)),
                outputBodyIDs: []),
        ])

        let result = evaluate(graph)
        XCTAssertTrue(result.errors.isEmpty, "\(result.errors)")
        XCTAssertEqual(result.bodies.map(\.id), [bodyA, bodyB])

        let movedA = try XCTUnwrap(result.bodies.first { $0.id == bodyA })
        let movedB = try XCTUnwrap(result.bodies.first { $0.id == bodyB })

        let expectedDelta = SIMD3<Double>(15, -4, 12)
        XCTAssertEqual(movedA.transform.translation, scaleRotate.translation + expectedDelta)
        XCTAssertEqual(movedA.transform.rotation.vector, rotation.vector)
        XCTAssertEqual(movedA.transform.scale, 2.5, accuracy: 1e-12)

        XCTAssertEqual(movedB.transform.translation, expectedDelta)
        XCTAssertEqual(movedB.transform.scale, 1.0, accuracy: 1e-12)
    }

    // MARK: 2. Copy leaves originals untouched and emits copies in design.bodies order

    func testCopyLeavesOriginalsUntouchedAndEmitsCopiesInOrder() throws {
        let f1 = FeatureID(), f2 = FeatureID(), fCopy = FeatureID()
        let src1 = BodyID(), src2 = BodyID()
        let out1 = BodyID(), out2 = BodyID()

        let graph = FeatureGraph(nodes: [
            FeatureNode(
                id: f1, name: "First",
                kind: .primitive(spec: .box(width: 2, depth: 2, height: 2), placement: .identity),
                outputBodyIDs: [src1]),
            FeatureNode(
                id: f2, name: "Second",
                kind: .primitive(spec: .box(width: 6, depth: 6, height: 6), placement: .identity),
                outputBodyIDs: [src2]),
            FeatureNode(
                id: fCopy, name: "Translate Copy",
                kind: .translate(design: TranslateDesign(
                    bodies: [
                        BodyRef(producer: f2, bodyID: src2),
                        BodyRef(producer: f1, bodyID: src1),
                    ],
                    start: SIMD3(0, 0, 0),
                    end: SIMD3(10, 20, 30),
                    copy: true)),
                outputBodyIDs: [out1, out2]),
        ])

        let result = evaluate(graph)
        XCTAssertTrue(result.errors.isEmpty, "\(result.errors)")
        XCTAssertEqual(result.bodies.map(\.id), [src1, src2, out1, out2])

        let orig1 = try XCTUnwrap(result.bodies.first { $0.id == src1 })
        let orig2 = try XCTUnwrap(result.bodies.first { $0.id == src2 })
        let copyForSrc2 = try XCTUnwrap(result.bodies.first { $0.id == out1 })
        let copyForSrc1 = try XCTUnwrap(result.bodies.first { $0.id == out2 })

        XCTAssertEqual(orig1.transform.translation, .zero)
        XCTAssertEqual(orig2.transform.translation, .zero)
        XCTAssertEqual(copyForSrc2.transform.translation, SIMD3(10, 20, 30))
        XCTAssertEqual(copyForSrc1.transform.translation, SIMD3(10, 20, 30))
        XCTAssertEqual(MeasureKit.volume(of: copyForSrc2), MeasureKit.volume(of: orig2), accuracy: 1e-6)
        XCTAssertEqual(MeasureKit.volume(of: copyForSrc1), MeasureKit.volume(of: orig1), accuracy: 1e-6)
    }

    // MARK: 3. B-rep and kernelNames preserved for move and copy

    func testBrepAndKernelNamesCarriedOverForMoveAndCopy() throws {
        let cylFeature = FeatureID(), moveFeature = FeatureID(), copyFeature = FeatureID()
        let cylID = BodyID(), copyID = BodyID()

        // A curved primitive (cylinder) carries both an OCCT B-rep and kernelNames.
        let baseNode = FeatureNode(
            id: cylFeature, name: "Cylinder",
            kind: .primitive(spec: .cylinder(radius: 5, height: 10), placement: .identity),
            outputBodyIDs: [cylID])

        let baseResult = evaluate(FeatureGraph(nodes: [baseNode]))
        let baseBody = try XCTUnwrap(baseResult.bodies.first { $0.id == cylID })
        XCTAssertNotNil(baseBody.brep)
        let baseNames = try XCTUnwrap(baseResult.kernelNames[cylID])
        XCTAssertFalse(baseNames.isEmpty)

        // Move
        let moveGraph = FeatureGraph(nodes: [
            baseNode,
            FeatureNode(
                id: moveFeature, name: "Move",
                kind: .translate(design: TranslateDesign(
                    bodies: [BodyRef(producer: cylFeature, bodyID: cylID)],
                    start: .zero,
                    end: SIMD3(5, 0, 0),
                    copy: false)),
                outputBodyIDs: []),
        ])
        let moveResult = evaluate(moveGraph)
        XCTAssertTrue(moveResult.errors.isEmpty, "\(moveResult.errors)")
        let movedBody = try XCTUnwrap(moveResult.bodies.first { $0.id == cylID })
        XCTAssertNotNil(movedBody.brep)
        XCTAssertEqual(moveResult.kernelNames[cylID], baseNames)

        // Copy
        let copyGraph = FeatureGraph(nodes: [
            baseNode,
            FeatureNode(
                id: copyFeature, name: "Copy",
                kind: .translate(design: TranslateDesign(
                    bodies: [BodyRef(producer: cylFeature, bodyID: cylID)],
                    start: .zero,
                    end: SIMD3(0, 8, 0),
                    copy: true)),
                outputBodyIDs: [copyID]),
        ])
        let copyResult = evaluate(copyGraph)
        XCTAssertTrue(copyResult.errors.isEmpty, "\(copyResult.errors)")
        let copiedBody = try XCTUnwrap(copyResult.bodies.first { $0.id == copyID })
        XCTAssertNotNil(copiedBody.brep)
        XCTAssertEqual(copyResult.kernelNames[cylID], baseNames)
        XCTAssertEqual(copyResult.kernelNames[copyID], baseNames)
    }

    // MARK: 4. Missing body sets .brokenRef and mutates nothing

    func testMissingBodySetsBrokenRefAndMutatesNothing() throws {
        let boxFeature = FeatureID(), translateFeature = FeatureID()
        let validID = BodyID(), missingID = BodyID()

        let graph = FeatureGraph(nodes: [
            FeatureNode(
                id: boxFeature, name: "Box",
                kind: .primitive(spec: .box(width: 4, depth: 4, height: 4), placement: .identity),
                outputBodyIDs: [validID]),
            FeatureNode(
                id: translateFeature, name: "Translate",
                kind: .translate(design: TranslateDesign(
                    bodies: [
                        BodyRef(producer: boxFeature, bodyID: validID),
                        BodyRef(producer: FeatureID(), bodyID: missingID),
                    ],
                    start: .zero,
                    end: SIMD3(10, 0, 0),
                    copy: false)),
                outputBodyIDs: []),
        ])

        let result = evaluate(graph)
        guard case .brokenRef? = result.errors[translateFeature] else {
            return XCTFail("expected brokenRef error, got \(String(describing: result.errors[translateFeature]))")
        }
        XCTAssertEqual(result.bodies.map(\.id), [validID])
        XCTAssertEqual(result.bodies[0].transform, .identity, "valid body was not moved when sibling failed")
    }

    // MARK: 5. Copy with fewer outputBodyIDs than bodies sets .brokenRef and mutates nothing

    func testCopyWithInsufficientOutputBodyIDsSetsErrorAndMutatesNothing() throws {
        let f1 = FeatureID(), f2 = FeatureID(), fCopy = FeatureID()
        let b1 = BodyID(), b2 = BodyID(), onlyOneOut = BodyID()

        let graph = FeatureGraph(nodes: [
            FeatureNode(
                id: f1, name: "A",
                kind: .primitive(spec: .box(width: 2, depth: 2, height: 2), placement: .identity),
                outputBodyIDs: [b1]),
            FeatureNode(
                id: f2, name: "B",
                kind: .primitive(spec: .box(width: 3, depth: 3, height: 3), placement: .identity),
                outputBodyIDs: [b2]),
            FeatureNode(
                id: fCopy, name: "Copy",
                kind: .translate(design: TranslateDesign(
                    bodies: [
                        BodyRef(producer: f1, bodyID: b1),
                        BodyRef(producer: f2, bodyID: b2),
                    ],
                    start: .zero,
                    end: SIMD3(5, 5, 5),
                    copy: true)),
                outputBodyIDs: [onlyOneOut]),
        ])

        let result = evaluate(graph)
        guard case .brokenRef? = result.errors[fCopy] else {
            return XCTFail("expected brokenRef error, got \(String(describing: result.errors[fCopy]))")
        }
        XCTAssertEqual(result.bodies.map(\.id), [b1, b2])
        XCTAssertEqual(result.bodies[0].transform, .identity)
        XCTAssertEqual(result.bodies[1].transform, .identity)
    }

    // MARK: 6. Incremental replay (EvalCache)

    func testIncrementalReplayReRunsOnUpstreamChangeAndSkipsOnUnrelatedChange() throws {
        let fA = FeatureID(), fB = FeatureID(), fT = FeatureID()
        let bA = BodyID(), bB = BodyID()

        func makeGraph(sizeA: Double, sizeB: Double) -> FeatureGraph {
            FeatureGraph(nodes: [
                FeatureNode(
                    id: fA, name: "A",
                    kind: .primitive(spec: .box(width: sizeA, depth: 4, height: 4), placement: .identity),
                    outputBodyIDs: [bA]),
                FeatureNode(
                    id: fB, name: "B",
                    kind: .primitive(spec: .box(width: sizeB, depth: 4, height: 4), placement: .identity),
                    outputBodyIDs: [bB]),
                FeatureNode(
                    id: fT, name: "Translate",
                    kind: .translate(design: TranslateDesign(
                        bodies: [BodyRef(producer: fA, bodyID: bA)],
                        start: .zero,
                        end: SIMD3(10, 0, 0),
                        copy: false)),
                    outputBodyIDs: []),
            ])
        }

        let revisions = RevisionSource()
        var cache = EvalCache()

        let initial = evaluateCached(makeGraph(sizeA: 4, sizeB: 4), cache: &cache, revisions: revisions)
        XCTAssertEqual(cache.lastRan, 3)
        XCTAssertEqual(cache.lastSkipped, 0)
        let initialRevA = try XCTUnwrap(initial.bodies.first { $0.id == bA }?.meshRevision)

        // Changing unrelated body B: only B runs, translate step is skipped.
        let afterB = evaluateCached(makeGraph(sizeA: 4, sizeB: 8), cache: &cache, revisions: revisions)
        XCTAssertEqual(cache.lastRan, 1, "only unrelated node B re-runs")
        XCTAssertEqual(cache.lastSkipped, 2, "A and Translate hit cache")
        let revAAfterB = try XCTUnwrap(afterB.bodies.first { $0.id == bA }?.meshRevision)
        XCTAssertEqual(revAAfterB, initialRevA)

        // Changing upstream body A: A and Translate both re-run.
        let afterA = evaluateCached(makeGraph(sizeA: 9, sizeB: 8), cache: &cache, revisions: revisions)
        XCTAssertEqual(cache.lastRan, 2, "upstream A and Translate re-run")
        XCTAssertEqual(cache.lastSkipped, 1, "unrelated B hits cache")
        let movedA = try XCTUnwrap(afterA.bodies.first { $0.id == bA })
        XCTAssertGreaterThan(movedA.meshRevision, revAAfterB)
        XCTAssertEqual(movedA.transform.translation, SIMD3(10, 0, 0))
    }

    // MARK: 7. Codable round trip

    func testCodableRoundTripOfTranslateFeatureNode() throws {
        let node = FeatureNode(
            id: FeatureID(),
            name: "Translate Copy",
            kind: .translate(design: TranslateDesign(
                bodies: [BodyRef(producer: FeatureID(), bodyID: BodyID())],
                start: SIMD3(1, 2, 3),
                end: SIMD3(4, 6, 8),
                copy: true)),
            outputBodyIDs: [BodyID()])

        let data = try JSONEncoder().encode(node)
        let decoded = try JSONDecoder().decode(FeatureNode.self, from: data)
        XCTAssertEqual(decoded.id, node.id)
        XCTAssertEqual(decoded.name, node.name)
        XCTAssertEqual(decoded.outputBodyIDs, node.outputBodyIDs)
        guard case let .translate(design) = decoded.kind else {
            return XCTFail("expected .translate kind")
        }
        guard case let .translate(expected) = node.kind else { return }
        XCTAssertEqual(design, expected)
        XCTAssertEqual(design.delta, SIMD3(3, 4, 5))
    }

    // MARK: 8. Saved .transform step still decodes and evaluates the same

    func testLegacyTransformStepDecodesAndEvaluatesSame() throws {
        let boxFeature = FeatureID(), transformFeature = FeatureID()
        let bodyID = BodyID()
        let delta = Transform3D(
            translation: SIMD3(7, -2, 3),
            rotation: simd_normalize(simd_quatd(angle: .pi / 4, axis: SIMD3(0, 0, 1))),
            scale: 1.5)

        let original = FeatureGraph(nodes: [
            FeatureNode(
                id: boxFeature, name: "Box",
                kind: .primitive(spec: .box(width: 4, depth: 4, height: 4), placement: .identity),
                outputBodyIDs: [bodyID]),
            FeatureNode(
                id: transformFeature, name: "Move",
                kind: .transform(body: BodyRef(producer: boxFeature, bodyID: bodyID), delta: delta),
                outputBodyIDs: [BodyID()]),
        ])

        let decoded = try JSONDecoder().decode(FeatureGraph.self, from: JSONEncoder().encode(original))
        let result = evaluate(decoded)
        XCTAssertTrue(result.errors.isEmpty, "\(result.errors)")
        let body = try XCTUnwrap(result.bodies.first { $0.id == bodyID })
        XCTAssertEqual(body.transform.translation, delta.translation)
        XCTAssertEqual(body.transform.rotation.vector, delta.rotation.vector)
        XCTAssertEqual(body.transform.scale, delta.scale, accuracy: 1e-12)
    }
}
