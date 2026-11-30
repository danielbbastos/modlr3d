//
//  FacePullPreviewTests.swift
//  openshape3dTests
//
//  The push/pull drag preview built without mesh booleans
//  (`FacePullPreview`), and the per-mesh memo behind face and edge picking.
//  Pure values: no session, no container.
//

import XCTest
import simd
import Euclid
@testable import openshape3d

final class FacePullPreviewTests: XCTestCase {

    private func profile(_ loop: [SIMD2<Double>]) -> Profile {
        Profile(loop: loop, kind: .polygonal, sourceEntityIDs: [])
    }

    private let rect: [SIMD2<Double>] = [[-20, -10], [20, -10], [20, 10], [-20, 10]]
    private func circle(_ c: SIMD2<Double>, _ r: Double, _ n: Int = 32) -> [SIMD2<Double>] {
        (0..<n).map { i in
            let a = Double(i) / Double(n) * 2 * .pi
            return c + SIMD2(cos(a), sin(a)) * r
        }
    }

    /// Ground-plane sketch frame raised to `y` (normal +Y).
    private func plane(y: Double) -> SketchPlane {
        SketchPlane(origin: [0, y, 0], xAxis: [1, 0, 0], yAxis: [0, 0, -1])
    }

    /// 40×10×20 block with a Ø8 through hole, standing on the ground.
    private func block() -> (mesh: Euclid.Mesh, holes: [Profile]) {
        let holes = [profile(circle([0, 0], 4))]
        let mesh = KernelOps.extrude(profile: profile(rect), holes: holes, in: plane(y: 0), distance: 10)
        return (mesh, holes)
    }

    private func volume(_ mesh: Euclid.Mesh) -> Double { KernelOps.volume(of: mesh) }

    /// The top (+Y) face of `mesh` as the app picks it: `planarFace` on the
    /// render mesh, its outline and holes in the face's own frame.
    private func topFace(of mesh: Euclid.Mesh) throws -> (plane: SketchPlane, outline: Profile, holes: [Profile]) {
        let render = EuclidBridge.renderMesh(from: mesh)
        var best: (t: Int, y: Float)?
        for t in 0..<render.triangleCount {
            let a = render.positions[Int(render.indices[t * 3])]
            let b = render.positions[Int(render.indices[t * 3 + 1])]
            let c = render.positions[Int(render.indices[t * 3 + 2])]
            let n = simd_normalize(simd_cross(b - a, c - a))
            if simd_dot(n, SIMD3(0, 1, 0)) > 0.999, a.y > (best?.y ?? -.infinity) { best = (t, a.y) }
        }
        let seed = try XCTUnwrap(best?.t)
        let face = try XCTUnwrap(FaceTopology.planarFace(in: render, seedTriangle: seed))
        return (SketchPlane(origin: face.origin, xAxis: face.basisX, yAxis: face.basisY),
                profile(face.outline), face.holes.map(profile))
    }

    func testPullMatchesTheBoolean() throws {
        let (body, _) = block()
        let top = try topFace(of: body)
        XCTAssertEqual(top.holes.count, 1)
        let pulled = try XCTUnwrap(FacePullPreview.pulled(
            body, profile: top.outline, holes: top.holes, in: top.plane, distance: 7))
        let prism = KernelOps.extrude(profile: top.outline, holes: top.holes, in: top.plane, distance: 7)
        let boolean = body.union(prism)
        XCTAssertEqual(volume(pulled), volume(boolean), accuracy: volume(boolean) * 1e-6)
        XCTAssertEqual(pulled.bounds.max.y, 17, accuracy: 1e-9)
        // Not `isWatertight`: the walls follow the face's simplified outline
        // while the moved face keeps the boolean's extra rim vertices
        // (T-junctions), as the old unfinalised preview did. The volume
        // matching the boolean is the closedness check.
    }

    func testPullIsRefusedWhenTheBodyStandsInTheWay() throws {
        // A slab hangs over the block at 13–15 mm: a 5 mm pull runs into it.
        let (block, _) = block()
        let slab = KernelOps.extrude(profile: profile([[-5, -5], [5, -5], [5, 5], [-5, 5]]),
                                     in: plane(y: 13), distance: 2)
        let body = Euclid.Mesh(block.polygons + slab.polygons)
        let top = try topFace(of: block)
        XCTAssertNil(FacePullPreview.pulled(
            body, profile: top.outline, holes: top.holes, in: top.plane, distance: 5))
        // A 2 mm pull stops short of it.
        XCTAssertNotNil(FacePullPreview.pulled(
            body, profile: top.outline, holes: top.holes, in: top.plane, distance: 2))
    }

    func testPushCapsTheSectionHolesIncluded() throws {
        let (body, _) = block()
        let pushed = try XCTUnwrap(FacePullPreview.pushed(
            body, planeOrigin: [0, 6, 0], outward: [0, 1, 0]))
        let area = 40.0 * 20 - KernelOps.volume(of: KernelOps.extrude(
            profile: profile(circle([0, 0], 4)), in: plane(y: 0), distance: 1))
        XCTAssertEqual(volume(pushed), area * 6, accuracy: area * 6 * 1e-6)
        XCTAssertEqual(pushed.bounds.max.y, 6, accuracy: 1e-9)
        XCTAssertTrue(pushed.isWatertight)
    }

    func testDerivedTablesFollowTheMesh() {
        var mesh = EuclidBridge.renderMesh(from: block().mesh)
        let before = EdgeTopology.selectableEdges(from: mesh)
        XCTAssertFalse(before.isEmpty)
        // A copy shares the memo; changing its positions must not serve the
        // old table.
        mesh.positions = mesh.positions.map { $0 * 2 }
        let after = EdgeTopology.selectableEdges(from: mesh)
        XCTAssertEqual(after.count, before.count)
        let longest = { (edges: [SelectableEdge]) in
            edges.map { simd_distance($0.start, $0.end) }.max() ?? 0
        }
        XCTAssertEqual(longest(after), longest(before) * 2, accuracy: 1e-4)
    }
}
