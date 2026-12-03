//
//  OffsetThroughSharpReplayTests.swift
//  openshape3dTests
//
//  An Offset Face that takes a round through zero (OCCTBridge's
//  OS3DOffsetChainThroughSharp) reports no face history, so the faces after
//  it are named again by geometry. A feature recorded AFTER it, on a face
//  next to the moved chain, must still find that face on replay, and after
//  the offset is edited, whether the edit stays on the through-sharp path or
//  takes the ordinary BRepOffset one (review on PR #37).
//
//  Box 10 × 10 × 10 (x ±5, y 0…10, z ±5) → round the top-front edge R2 →
//  offset the round by d (its chain is top, round, front) → pull the right
//  face (+X) out 1.
//

import XCTest
import simd
@testable import openshape3d

final class OffsetThroughSharpReplayTests: XCTestCase {

    private final class RevisionSource {
        private var value: UInt64 = 0
        func next() -> UInt64 { value += 1; return value }
    }

    override func setUpWithError() throws {
        try XCTSkipUnless(OCCTKernel.useOCCTAsSourceOfTruth, "offset face is B-rep only")
    }

    private let boxFeature = FeatureID()
    private let roundFeature = FeatureID()
    private let offsetFeature = FeatureID()
    private let rightPull = FeatureID()
    private let boxID = BodyID()
    private var boxRef: BodyRef { BodyRef(producer: boxFeature, bodyID: boxID) }

    private func evaluate(_ nodes: [FeatureNode]) -> EvalResult {
        FeatureGraph(nodes: nodes).evaluate(
            sketches: [], planes: [], naming: SignatureNaming(),
            nextRevision: RevisionSource().next)
    }

    private func boxNode() -> FeatureNode {
        FeatureNode(id: boxFeature, name: "Box",
                    kind: .primitive(spec: .box(width: 10, depth: 10, height: 10),
                                     placement: .identity),
                    outputBodyIDs: [boxID])
    }

    private func roundNode() throws -> FeatureNode {
        let box = try XCTUnwrap(evaluate([boxNode()]).bodies.first)
        let edge = try XCTUnwrap(EdgeTopology.selectableEdges(from: box.render).first {
            $0.isConvex && abs($0.direction.x) > 0.99
                && simd_length($0.midpoint - SIMD3<Float>(0, 10, 5)) < 0.01
        }, "the top-front edge")
        return FeatureNode(id: roundFeature, name: "Fillet",
                           kind: .fillet(body: boxRef,
                                         edges: [EdgeRef(body: boxRef,
                                                         signature: EdgeTopology.signature(of: edge))],
                                         radius: Expr(value: 2)),
                           outputBodyIDs: [])
    }

    /// The face of the body after `nodes` that `match` picks, as a FaceRef.
    private func faceRef(after nodes: [FeatureNode],
                         where match: (FaceSignature) -> Bool) throws -> FaceRef {
        let table = try XCTUnwrap(evaluate(nodes).faceTables[boxID])
        let entry = try XCTUnwrap(table.entries.first { match($0.signature) })
        return FaceRef(body: boxRef, creator: boxFeature, role: entry.role,
                       signature: entry.signature, elementName: entry.elementName)
    }

    private func offsetNode(_ round: FaceRef, by d: Double) -> FeatureNode {
        FeatureNode(id: offsetFeature, name: "Offset Face",
                    kind: .offsetFace(body: boxRef, faces: [round], distance: Expr(value: d)),
                    outputBodyIDs: [boxID])
    }

    /// Refs minted on the design as first built (offset −3, through sharp);
    /// then the offset is set to `d`.
    private func design(offsetBy d: Double) throws -> [FeatureNode] {
        let base = [boxNode(), try roundNode()]
        let round = try faceRef(after: base) {
            if case .cylindrical = $0.kind { return true } else { return false }
        }
        let withOffset = base + [offsetNode(round, by: -3)]
        let right = try faceRef(after: withOffset) {
            if case .planar = $0.kind { return $0.normal.x > 0.99 } else { return false }
        }
        return base + [
            offsetNode(round, by: d),
            FeatureNode(id: rightPull, name: "Push/Pull",
                        kind: .pushPull(face: right, distance: Expr(value: 1), mode: .planarAxial),
                        outputBodyIDs: [boxID]),
        ]
    }

    private func volume(_ result: EvalResult) throws -> Double {
        let body = try XCTUnwrap(result.bodies.first { $0.id == boxID })
        return OCCTKernel.volume(try XCTUnwrap(body.brep, "the design stays analytic"))
    }

    /// Through sharp: the top drops to 7 and the front to z 2, no round;
    /// the right face then pulls out 1 → 11 × 7 × 7.
    func testAPullAfterAThroughSharpOffsetRebuildsOnReload() throws {
        let nodes = try design(offsetBy: -3)
        let first = evaluate(nodes)
        XCTAssertTrue(first.errors.isEmpty, "every feature rebuilds: \(first.errors)")
        XCTAssertEqual(try volume(first), 11 * 7 * 7, accuracy: 1e-3)
        let reloaded = evaluate(nodes)
        XCTAssertTrue(reloaded.errors.isEmpty, "reload: \(reloaded.errors)")
        XCTAssertEqual(try volume(reloaded), try volume(first), accuracy: 1e-9)
    }

    /// Edited to another through-sharp value, and to one BRepOffset takes
    /// (−1: the round stays, R1): the later pull still finds the right face.
    func testThePullFollowsAnEditOfTheOffset() throws {
        let deeper = evaluate(try design(offsetBy: -2.5))
        XCTAssertTrue(deeper.errors.isEmpty, "−2.5: \(deeper.errors)")
        XCTAssertEqual(try volume(deeper), 11 * 7.5 * 7.5, accuracy: 1e-3)

        let shallow = evaluate(try design(offsetBy: -1))
        XCTAssertTrue(shallow.errors.isEmpty, "−1: \(shallow.errors)")
        XCTAssertEqual(try volume(shallow), 11 * 9 * 9 - (1 - .pi / 4) * 1 * 11, accuracy: 1e-3)
    }
}
