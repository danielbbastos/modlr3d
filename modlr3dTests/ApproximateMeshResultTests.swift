//
//  ApproximateMeshResultTests.swift
//  modlr3dTests
//
//  The mesh result of an approximate drag preview (`ApproximateResult`): the
//  slab cut from a body that has holes keeps them, and what the job costs.
//

import XCTest
import simd
import Euclid
@testable import modlr3d

final class ApproximateMeshResultTests: XCTestCase {

    /// 40 x 30 x 20 block (y up, centred in x and z) with four vertical
    /// Ø6 through-holes and, optionally, a r = 5 round on one vertical edge.
    private func part(rounded: Bool) throws -> Body {
        var brep = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 40, depth: 30, height: 20), placement: .identity))
        for (x, z) in [(-10.0, -8.0), (10.0, -8.0), (-10.0, 8.0), (10.0, 8.0)] {
            var at = Transform3D()
            at.translation = SIMD3(x, -2, z)
            let pin = try XCTUnwrap(OCCTKernel.primitiveShape(.cylinder(radius: 3, height: 24), placement: at))
            brep = try XCTUnwrap(OCCTKernel.boolean(brep, pin, op: 1))
        }
        if rounded {
            brep = try XCTUnwrap(OCCTKernel.fillet(brep, at: [SIMD3(20, 10, 15)], radius: 5, tolerance: 0.5))
        }
        return try XCTUnwrap(STEPKit.body(from: brep, name: "Part", revision: 1))
    }

    private func volume(_ mesh: RenderMesh) -> Double {
        var total = 0.0
        for t in 0..<mesh.triangleCount {
            let a = SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3])])
            let b = SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3 + 1])])
            let c = SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3 + 2])])
            total += simd_dot(a, simd_cross(b, c)) / 6
        }
        return abs(total)
    }

    private func bounds(_ mesh: RenderMesh) -> (min: SIMD3<Float>, max: SIMD3<Float>) {
        (mesh.positions.reduce(SIMD3<Float>(repeating: .infinity), simd_min),
         mesh.positions.reduce(SIMD3<Float>(repeating: -.infinity), simd_max))
    }

    /// The offset-face slab for the face under `seed`, pushed `distance` mm.
    private func request(for body: Body, faceNear point: SIMD3<Float>, normal: SIMD3<Float>,
                         smooth: Bool, distance: Float, cache: ApproximateResult.SourceCache) throws
        -> ApproximateResult.Request {
        let mesh = body.render
        var seed: Int?
        var best = Float.infinity
        for t in 0..<mesh.triangleCount {
            let c = (mesh.positions[Int(mesh.indices[t * 3])] + mesh.positions[Int(mesh.indices[t * 3 + 1])]
                     + mesh.positions[Int(mesh.indices[t * 3 + 2])]) / 3
            let n = mesh.normals[Int(mesh.indices[t * 3])]
            let d = simd_distance(c, point)
            if d < best, smooth || simd_dot(n, normal) > 0.99 { best = d; seed = t }
        }
        let triangles: [Int]
        if smooth {
            triangles = try XCTUnwrap(FaceTopology.smoothRegion(in: mesh, seedTriangle: try XCTUnwrap(seed))).triangles
        } else {
            triangles = try XCTUnwrap(FaceTopology.planarFace(in: mesh, seedTriangle: try XCTUnwrap(seed))).triangles
        }
        let loop = try XCTUnwrap(ApproximatePreview.faceLoop(
            in: mesh, triangles: triangles, planarNormal: smooth ? nil : normal))
        var low = SIMD3<Float>(repeating: .infinity), high = SIMD3<Float>(repeating: -.infinity)
        for p in loop.positions { low = simd_min(low, p); high = simd_max(high, p) }
        let pad = EditorViewModel.approxSlabPad(extent: simd_length(high - low))
        let slab = ApproximatePreview.prism(loop, distance: distance, pad: pad, carves: distance < 0)
        return ApproximateResult.Request(
            source: body, slab: slab, isAdditive: distance > 0, value: Double(distance), cache: cache,
            planarCut: smooth ? nil : .init(loop: loop, distance: distance))
    }

    /// The cut crosses all four through-holes: the result keeps them (the
    /// removed volume is the slice of the solid, not of the whole block) and
    /// shrinks by exactly the 2 mm.
    func testCutThroughHolesKeepsThemAndIsClosed() throws {
        let body = try part(rounded: false)
        let top = try request(for: body, faceNear: SIMD3(0, 20, 0), normal: SIMD3(0, 1, 0),
                              smooth: false, distance: -2, cache: .init())
        let output = try XCTUnwrap(ApproximateResult.compute(top))
        XCTAssertGreaterThan(output.mesh.triangleCount, 0)
        XCTAssertGreaterThan(output.edges.segmentCount, 0)
        let old = bounds(body.render), new = bounds(output.mesh)
        XCTAssertEqual((old.max - old.min).y - (new.max - new.min).y, 2, accuracy: 0.05)
        // 2 mm of a block with four Ø6 holes through it, the hole polygons
        // as the source mesh has them.
        let holeArea = (40.0 * 30 * 20 - volume(body.render)) / 20 / 4
        let expected = volume(body.render) - 2 * (40.0 * 30 - 4 * holeArea)
        XCTAssertEqual(volume(output.mesh), expected, accuracy: expected * 0.01)
    }

    func testAdditiveSlabFuses() throws {
        let body = try part(rounded: false)
        let cache = ApproximateResult.SourceCache()
        let grow = try request(for: body, faceNear: SIMD3(0, 20, 0), normal: SIMD3(0, 1, 0),
                               smooth: false, distance: 2, cache: cache)
        let output = try XCTUnwrap(ApproximateResult.compute(grow))
        let old = bounds(body.render), new = bounds(output.mesh)
        XCTAssertEqual((new.max - new.min).y - (old.max - old.min).y, 2, accuracy: 0.05)
    }

    // MARK: Edges of the result

    /// The top face of the holes part is cut 2 mm down: every feature edge
    /// that lies in the new top is on its outline or a hole's rim, none
    /// crosses the flat face (coplanar CSG pieces must not draw).
    func testNoFeatureEdgeCrossesAFlatFace() throws {
        let body = try part(rounded: false)
        let top = try request(for: body, faceNear: SIMD3(0, 20, 0), normal: SIMD3(0, 1, 0),
                              smooth: false, distance: -2, cache: .init())
        let output = try XCTUnwrap(ApproximateResult.compute(top))
        let holes = [(-10.0, -8.0), (10.0, -8.0), (-10.0, 8.0), (10.0, 8.0)]
        let segments = output.edges.segments
        var inTop = 0
        for i in stride(from: 0, to: segments.count - 1, by: 2) {
            let a = SIMD3<Double>(segments[i]), b = SIMD3<Double>(segments[i + 1])
            guard abs(a.y - 18) < 1e-3, abs(b.y - 18) < 1e-3 else { continue }
            inTop += 1
            func onOutline(_ p: SIMD3<Double>) -> Bool { abs(abs(p.x) - 20) < 1e-3 || abs(abs(p.z) - 15) < 1e-3 }
            if onOutline(a), onOutline(b), (abs(a.x - b.x) < 1e-3 && abs(abs(a.x) - 20) < 1e-3
                                              || abs(a.z - b.z) < 1e-3 && abs(abs(a.z) - 15) < 1e-3) { continue }
            let mid = (a + b) / 2
            let onRim = holes.contains { hx, hz in
                abs(hypot(a.x - hx, a.z - hz) - 3) < 0.05 && abs(hypot(b.x - hx, b.z - hz) - 3) < 0.05
                    && hypot(mid.x - hx, mid.z - hz) > 2.7
            }
            XCTAssertTrue(onRim, "stray edge \(a) -> \(b) inside the flat top")
        }
        XCTAssertGreaterThan(inTop, 8, "the outline and the rims still draw")
    }

    // MARK: Planar cut

    /// 40 x 30 x 20 block (base on y = 0) with a r = 5 round on the bottom
    /// edge at +X: tangent to the bottom face, which it leaves 35 wide.
    private func roundedBottomBlock() throws -> Body {
        var brep = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 40, depth: 30, height: 20), placement: .identity))
        brep = try XCTUnwrap(OCCTKernel.fillet(brep, at: [SIMD3(20, 0, 0)], radius: 5, tolerance: 0.5))
        return try XCTUnwrap(STEPKit.body(from: brep, name: "Block", revision: 1))
    }

    /// Pushing the bottom face up 2 mm trims the round's sliver too: the
    /// prism over the face's outline would leave a fin at x > 15.
    func testPlanarCutTrimsATangentRoundToTheMovedPlane() throws {
        let body = try roundedBottomBlock()
        let bottom = try request(for: body, faceNear: SIMD3(-5, 0, 0), normal: SIMD3(0, -1, 0),
                                 smooth: false, distance: -2, cache: .init())
        XCTAssertNotNil(bottom.planarCut)
        let output = try XCTUnwrap(ApproximateResult.compute(bottom))
        let old = bounds(body.render), new = bounds(output.mesh)
        XCTAssertEqual(new.min.y, old.min.y + 2, accuracy: 1e-3)
        XCTAssertEqual(new.max.y, old.max.y, accuracy: 1e-3)
        // 30 wide; the width at height y is 35 + sqrt(25 - (5 - y)^2).
        var removed = 0.0
        let steps = 20000
        for k in 0..<steps {
            let y = (Double(k) + 0.5) / Double(steps) * 2
            removed += (35 + (25 - (5 - y) * (5 - y)).squareRoot()) * 30 * 2 / Double(steps)
        }
        let expected = volume(body.render) - removed
        XCTAssertEqual(volume(output.mesh), expected, accuracy: expected * 0.01)
    }

    /// The main block's bottom (y = 2) is pushed up 3 mm. A lip on its side
    /// (y 3...6, outside the face's outline) is trimmed with it, but a foot
    /// that stands apart from the block is kept: removing everything beyond
    /// the plane would take the foot's lower half too (volume 18650, not 19150).
    func testPlanarCutTrimsAttachedLipAndKeepsABossNotConnectedToTheFace() {
        let main = Euclid.Mesh.cube(center: Vector(0, 11, 0), size: Vector(40, 18, 30))
        let lip = Euclid.Mesh.cube(center: Vector(22.5, 4.5, 0), size: Vector(5, 3, 30))
        let foot = Euclid.Mesh.cube(center: Vector(40, 5, 0), size: Vector(10, 10, 10))
        let source = Euclid.Mesh(main.union(lip).polygons + foot.polygons)
        let corners: [SIMD3<Double>] = [SIMD3(-20, 2, -15), SIMD3(20, 2, -15), SIMD3(20, 2, 15), SIMD3(-20, 2, 15)]
        let cut = ApproximateResult.PlanarCut(
            normal: SIMD3(0, -1, 0), faceW: -2, movedW: -5,
            footprint: [[corners[0], corners[1], corners[2]], [corners[0], corners[2], corners[3]]])
        guard let result = ApproximateResult.planarCutResult(source, cut)?.makeWatertight() else {
            return XCTFail("the planar cut found nothing")
        }
        let render = EuclidBridge.renderMesh(from: result)
        XCTAssertEqual(bounds(render).min.y, 0, accuracy: 1e-4)
        // Block 40 x 15 x 30, lip 5 x 1 x 30 left above the plane, whole foot.
        XCTAssertEqual(volume(render), 40 * 15 * 30 + 5 * 1 * 30 + 1000, accuracy: 1)
    }

    /// A face with nothing outside its outline in the slab is the prism's job.
    func testPlanarCutDefersToThePrismWhenNothingLeavesTheOutline() {
        let main = Euclid.Mesh.cube(center: Vector(0, 11, 0), size: Vector(40, 18, 30))
        let corners: [SIMD3<Double>] = [SIMD3(-20, 2, -15), SIMD3(20, 2, -15), SIMD3(20, 2, 15), SIMD3(-20, 2, 15)]
        let cut = ApproximateResult.PlanarCut(
            normal: SIMD3(0, -1, 0), faceW: -2, movedW: -5,
            footprint: [[corners[0], corners[1], corners[2]], [corners[0], corners[2], corners[3]]])
        XCTAssertNil(ApproximateResult.planarCutResult(main, cut))
    }

    #if DEBUG
    func testMeshResultJobTimingOnHolesPart() throws {
        let body = try part(rounded: true)
        let cache = ApproximateResult.SourceCache()
        let cases: [(String, SIMD3<Float>, SIMD3<Float>, Bool)] = [
            ("round", SIMD3(20 - 5 + 5 * 0.7071, 10, 15 - 5 + 5 * 0.7071), SIMD3(0.7071, 0, 0.7071), true),
            ("flat top (crosses four holes)", SIMD3(0, 20, 0), SIMD3(0, 1, 0), false),
        ]
        for (name, point, normal, smooth) in cases {
            let job = try request(for: body, faceNear: point, normal: normal, smooth: smooth,
                                  distance: -2, cache: cache)
            _ = ApproximateResult.compute(job)   // warms the source cache
            var times: [Double] = []
            var triangles = 0
            for _ in 0..<10 {
                let start = Date()
                let output = try XCTUnwrap(ApproximateResult.compute(job), name)
                times.append(Date().timeIntervalSince(start))
                triangles = output.mesh.triangleCount
            }
            let median = times.sorted()[times.count / 2]
            let line = "\(name): source \(body.render.triangleCount) tris, result \(triangles) tris, median \(Int(median * 1000)) ms"
            let note = XCTAttachment(string: line)
            note.lifetime = .keepAlways
            add(note)
            // Only catches pathologies: simulator and device differ widely.
            XCTAssertLessThan(median, 3.0, line)
        }
    }

    /// The planar cut's path (a tangent round leaves a fin): slower than the
    /// prism, so it is timed on its own.
    func testPlanarCutJobTimingOnRoundedBlock() throws {
        let body = try roundedBottomBlock()
        let cache = ApproximateResult.SourceCache()
        let job = try request(for: body, faceNear: SIMD3(-5, 0, 0), normal: SIMD3(0, -1, 0),
                              smooth: false, distance: -2, cache: cache)
        _ = ApproximateResult.compute(job)
        var times: [Double] = []
        for _ in 0..<10 {
            let start = Date()
            _ = try XCTUnwrap(ApproximateResult.compute(job))
            times.append(Date().timeIntervalSince(start))
        }
        let median = times.sorted()[times.count / 2]
        let line = "rounded block planar cut: source \(body.render.triangleCount) tris, median \(Int(median * 1000)) ms"
        let note = XCTAttachment(string: line)
        note.lifetime = .keepAlways
        add(note)
        XCTAssertLessThan(median, 3.0, line)
    }
    #endif
}
