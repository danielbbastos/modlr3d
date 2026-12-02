//
//  CarriedRoundReplayTests.swift
//  openshape3dTests
//
//  A push/pull that carries a round along (`OCCTKernel.pushPullResult`)
//  is also what history replay runs. A feature recorded AFTER it must still
//  find what it references when the design is rebuilt — on reload, and
//  after the earlier push/pull is edited.
//
//  Box 10 × 10 × 10 (x ±5, y 0…10, z ±5) → round the top-front edge R2 →
//  pull the front face (+Z) out 2 (the round goes along) → pull the top
//  face (+Y), as it is after that, up 1 (the round goes along again).
//

import XCTest
import simd
@testable import openshape3d

final class CarriedRoundReplayTests: XCTestCase {

    private final class RevisionSource {
        private var value: UInt64 = 0
        func next() -> UInt64 { value += 1; return value }
    }

    private let boxFeature = FeatureID()
    private let roundFeature = FeatureID()
    private let frontPull = FeatureID()
    private let topPull = FeatureID()
    private let boxID = BodyID()
    private let radius = 2.0

    private var roundCorner: Double { radius * radius * (1 - .pi / 4) }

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

    /// The round on the top-front edge (along X at y 10, z 5).
    private func roundNode() throws -> FeatureNode {
        let box = try XCTUnwrap(evaluate([boxNode()]).bodies.first)
        let edge = try XCTUnwrap(EdgeTopology.selectableEdges(from: box.render).first {
            $0.isConvex && abs($0.direction.x) > 0.99
                && simd_length($0.midpoint - SIMD3<Float>(0, 10, 5)) < 0.01
        }, "the top-front edge")
        let ref = EdgeRef(body: BodyRef(producer: boxFeature, bodyID: boxID),
                          signature: EdgeTopology.signature(of: edge))
        return FeatureNode(id: roundFeature, name: "Fillet",
                           kind: .fillet(body: BodyRef(producer: boxFeature, bodyID: boxID),
                                         edges: [ref], radius: Expr(value: radius)),
                           outputBodyIDs: [])
    }

    /// The planar face facing `normal` in the body's face table after
    /// `nodes`, as a FaceRef — what the editor records for a push/pull.
    private func faceRef(after nodes: [FeatureNode], facing normal: SIMD3<Double>) throws -> FaceRef {
        let result = evaluate(nodes)
        let table = try XCTUnwrap(result.faceTables[boxID])
        let entry = try XCTUnwrap(table.entries.filter {
            if case .planar = $0.signature.kind { return true } else { return false }
        }.max { simd_dot($0.signature.normal, normal) < simd_dot($1.signature.normal, normal) })
        return FaceRef(body: BodyRef(producer: boxFeature, bodyID: boxID),
                       creator: boxFeature, role: entry.role, signature: entry.signature,
                       elementName: entry.elementName)
    }

    private func pull(_ id: FeatureID, _ face: FaceRef, by d: Double) -> FeatureNode {
        FeatureNode(id: id, name: "Push/Pull",
                    kind: .pushPull(face: face, distance: Expr(value: d), mode: .planarAxial),
                    outputBodyIDs: [boxID])
    }

    /// Box, round, front pull by `front`, top pull by 1 (refs minted on the
    /// design as first built, with a 2 mm front pull).
    private func design(frontBy front: Double) throws -> [FeatureNode] {
        let base = [boxNode(), try roundNode()]
        let frontRef = try faceRef(after: base, facing: SIMD3(0, 0, 1))
        let withFront = base + [pull(frontPull, frontRef, by: 2)]
        let topRef = try faceRef(after: withFront, facing: SIMD3(0, 1, 0))
        return base + [pull(frontPull, frontRef, by: front), pull(topPull, topRef, by: 1)]
    }

    private func solidVolume(_ result: EvalResult) throws -> Double {
        let body = try XCTUnwrap(result.bodies.first { $0.id == boxID })
        return OCCTKernel.volume(try XCTUnwrap(body.brep, "the design stays analytic"))
    }

    /// Both pulls carry the round, so each adds the block's full section:
    /// 1000 − round + 2 × (10 × 10) + 1 × (10 × 12).
    func testAFeatureAfterACarriedPullRebuildsOnReload() throws {
        let nodes = try design(frontBy: 2)
        let first = evaluate(nodes)
        XCTAssertTrue(first.errors.isEmpty, "every feature rebuilds: \(first.errors)")
        let expected = 1000 - 10 * roundCorner + 200 + 120
        XCTAssertEqual(try solidVolume(first), expected, accuracy: 1e-3)

        // A reload replays the same history from scratch.
        let reloaded = evaluate(nodes)
        XCTAssertTrue(reloaded.errors.isEmpty, "reload: \(reloaded.errors)")
        XCTAssertEqual(try solidVolume(reloaded), try solidVolume(first), accuracy: 1e-9)
        let roundFaces = try XCTUnwrap(reloaded.bodies.first?.brep).map {
            OCCTKernel.faceTypeCounts($0).cylindrical
        }
        XCTAssertEqual(roundFaces, 1, "one round, carried twice")
    }

    /// Editing the earlier pull (2 → 3) moves the top face; the top pull
    /// recorded after it still finds it.
    func testAFeatureAfterACarriedPullSurvivesEditingIt() throws {
        let edited = evaluate(try design(frontBy: 3))
        XCTAssertNil(edited.errors[topPull], "the top pull still resolves its face")
        XCTAssertTrue(edited.errors.isEmpty, "\(edited.errors)")
        let expected = 1000 - 10 * roundCorner + 300 + 130
        XCTAssertEqual(try solidVolume(edited), expected, accuracy: 1e-3)
    }
}
