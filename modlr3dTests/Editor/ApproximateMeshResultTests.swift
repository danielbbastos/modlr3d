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
            in: mesh, triangles: triangles, planarNormal: smooth ? nil : normal, sourceEdges: body.edges))
        var low = SIMD3<Float>(repeating: .infinity), high = SIMD3<Float>(repeating: -.infinity)
        for p in loop.positions { low = simd_min(low, p); high = simd_max(high, p) }
        let pad = EditorViewModel.approxSlabPad(extent: simd_length(high - low))
        let slab = ApproximatePreview.prism(loop, distance: distance, pad: pad, carves: distance < 0)
        return ApproximateResult.Request(
            source: body, slab: slab, isAdditive: distance > 0, value: Double(distance), cache: cache,
            planarCut: smooth ? nil : .init(loop: loop, distance: distance),
            slabEdges: ApproximatePreview.prismEdges(loop, distance: distance, pad: pad, carves: distance < 0),
            sourceEdges: loop.sourceEdges, pad: pad)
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

    // MARK: Real edges (tangent lines)

    /// 40 x 30 x 20 block (base on y = 0) with a r = 5 round on the vertical
    /// edge at x = 20, z = 15: tangent lines at x = 20, z = 10 and at
    /// x = 15, z = 15, both running from the bottom to the top face.
    private func filletedBlock() throws -> Body {
        var brep = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 40, depth: 30, height: 20), placement: .identity))
        brep = try XCTUnwrap(OCCTKernel.fillet(brep, at: [SIMD3(20, 10, 15)], radius: 5, tolerance: 0.5))
        return try XCTUnwrap(STEPKit.body(from: brep, name: "Block", revision: 1))
    }

    private func segmentPairs(_ edges: FeatureEdgeSet) -> [(SIMD3<Float>, SIMD3<Float>)] {
        stride(from: 0, to: edges.segments.count - 1, by: 2).map { (edges.segments[$0], edges.segments[$0 + 1]) }
    }

    private func distance(_ p: SIMD3<Float>, _ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
        let d = b - a
        let len2 = simd_length_squared(d)
        guard len2 > 1e-12 else { return simd_distance(p, a) }
        let t = min(max(simd_dot(p - a, d) / len2, 0), 1)
        return simd_distance(p, a + d * t)
    }

    /// The fraction of samples along `a`-`b` that some output segment running
    /// the same way passes within `within`.
    private func coverage(of a: SIMD3<Float>, _ b: SIMD3<Float>, by edges: FeatureEdgeSet,
                          within: Float = 0.05) -> Double {
        let segments = segmentPairs(edges)
        let dir = simd_normalize(b - a)
        let samples = 40
        var hit = 0
        for k in 0..<samples {
            let p = a + (b - a) * ((Float(k) + 0.5) / Float(samples))
            if segments.contains(where: { s in
                let len = simd_distance(s.0, s.1)
                return len > 1e-6 && abs(simd_dot((s.1 - s.0) / len, dir)) > 0.99 && distance(p, s.0, s.1) < within
            }) { hit += 1 }
        }
        return Double(hit) / Double(samples)
    }

    /// No two segments draw the same stretch twice (a segment's midpoint
    /// never lies inside another one running the same way).
    private func assertNoDoubledLines(_ edges: FeatureEdgeSet, file: StaticString = #filePath, line: UInt = #line) {
        let segments = segmentPairs(edges)
        for (i, s) in segments.enumerated() {
            let len = simd_distance(s.0, s.1)
            guard len > 1e-3 else { continue }
            let dir = (s.1 - s.0) / len
            let m = (s.0 + s.1) / 2
            for (j, o) in segments.enumerated() where j != i {
                let olen = simd_distance(o.0, o.1)
                guard olen > 1e-3, abs(simd_dot((o.1 - o.0) / olen, dir)) > 0.99 else { continue }
                // Abutting ends are fine: the midpoint must lie well inside.
                let along = simd_dot(m - o.0, (o.1 - o.0) / olen)
                if along > 0.02, along < olen - 0.02, distance(m, o.0, o.1) < 0.02 {
                    XCTFail("\(s.0) -> \(s.1) doubled by \(o.0) -> \(o.1)", file: file, line: line)
                    return
                }
            }
        }
    }

    /// The top face (which the round runs into) pulled up 2 mm: the round's
    /// tangent lines still draw on the body, and a wall seam continues each
    /// of them up to the moved top; the old top rim on the flush walls goes.
    func testGrowingAFaceKeepsTangentLinesAndContinuesThem() throws {
        let body = try filletedBlock()
        let top = try request(for: body, faceNear: SIMD3(0, 20, 0), normal: SIMD3(0, 1, 0),
                              smooth: false, distance: 2, cache: .init())
        let output = try XCTUnwrap(ApproximateResult.compute(top))
        for (x, z) in [(Float(20), Float(10)), (15, 15)] {
            XCTAssertGreaterThan(coverage(of: SIMD3(x, 0.5, z), SIMD3(x, 19.5, z), by: output.edges), 0.95,
                                 "tangent line at \(x), \(z) on the body")
            XCTAssertGreaterThan(coverage(of: SIMD3(x, 20.2, z), SIMD3(x, 21.8, z), by: output.edges), 0.95,
                                 "tangent seam at \(x), \(z) along the grown part")
        }
        XCTAssertLessThan(coverage(of: SIMD3(-15, 20, 15), SIMD3(5, 20, 15), by: output.edges), 0.05,
                          "the old top rim on a flush wall is gone")
        XCTAssertGreaterThan(coverage(of: SIMD3(-15, 22, 15), SIMD3(5, 22, 15), by: output.edges), 0.95)
        assertNoDoubledLines(output.edges)
    }

    /// The top face pushed down 2 mm: the tangent lines draw up to the new
    /// top and not along the removed stretch above it.
    func testCarvingAFaceTrimsTangentLinesToTheResult() throws {
        let body = try filletedBlock()
        let top = try request(for: body, faceNear: SIMD3(0, 20, 0), normal: SIMD3(0, 1, 0),
                              smooth: false, distance: -2, cache: .init())
        let output = try XCTUnwrap(ApproximateResult.compute(top))
        for (x, z) in [(Float(20), Float(10)), (15, 15)] {
            XCTAssertGreaterThan(coverage(of: SIMD3(x, 0.5, z), SIMD3(x, 17.5, z), by: output.edges), 0.95,
                                 "tangent line at \(x), \(z) on the body")
            XCTAssertEqual(coverage(of: SIMD3(x, 18.5, z), SIMD3(x, 19.9, z), by: output.edges), 0,
                           "removed stretch at \(x), \(z)")
        }
        assertNoDoubledLines(output.edges)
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

    // MARK: Blends along a round rim

    private func loftSection(_ r: Double, _ z: Double) -> LoftSectionInput {
        let loop = (0..<64).map { k -> SIMD2<Double> in
            let a = Double(k) / 64 * 2 * Double.pi
            return r * SIMD2(cos(a), sin(a))
        }
        return LoftSectionInput(profile: Profile(loop: loop, kind: .circle(center: .zero, radius: r), sourceEntityIDs: []),
                                holes: [], plane: SketchPlane(origin: SIMD3(0, 0, z), xAxis: SIMD3(1, 0, 0),
                                                              yAxis: SIMD3(0, 1, 0)))
    }

    /// A body to blend: its solid, its mesh body and its top rim.
    private struct RimCase {
        var name: String
        var solid: BRepHandle
        var body: Body
        var top: SIMD3<Float>
        var up: SIMD3<Float>
    }

    /// An open loft through circles `(r, z)`, meshed as the Loft tool
    /// meshes it (`ApproximateLoft.euclidMesh` with the solid attached).
    private func loftCase(_ items: [(Double, Double)]) throws -> RimCase {
        guard case let .exact(solid, _, layout) = LoftSolidKit.build(
            design: LoftDesign(sections: []), sections: items.map { loftSection($0.0, $0.1) }) else {
            throw XCTSkip("no exact loft")
        }
        var body = Body(id: BodyID(), name: "Loft", transform: .identity, primitive: nil,
                        euclidMesh: ApproximateLoft.euclidMesh(layout), revision: 1)
        body.brep = solid
        return RimCase(name: "loft", solid: solid, body: body,
                       top: SIMD3(0, 0, Float(items[items.count - 1].1)), up: SIMD3(0, 0, 1))
    }

    private func cylinderCase() throws -> RimCase {
        let solid = try XCTUnwrap(OCCTKernel.primitiveShape(.cylinder(radius: 40, height: 50), placement: .identity))
        return RimCase(name: "cylinder", solid: solid,
                       body: try XCTUnwrap(STEPKit.body(from: solid, name: "Cylinder", revision: 2)),
                       top: SIMD3(0, 50, 0), up: SIMD3(0, 1, 0))
    }

    private func rim(_ c: RimCase) -> [SelectableEdge] {
        EdgeTopology.selectableEdges(from: c.body.render).filter {
            abs(simd_dot($0.midpoint - c.top, c.up)) < 1e-3 && ($0.kernelEdge != nil || $0.isConvex)
        }
    }

    /// The drag preview's request for a blend of `edges`, as the editor
    /// builds it; nil when the preview gives up.
    private func blendRequest(_ c: RimCase, _ edges: [SelectableEdge], kind: BlendKind,
                              size: Float) -> ApproximateResult.Request? {
        let blend = ApproximatePreview.blendEdges(from: edges)
        let pad = EditorViewModel.approxSlabPad(extent: blend.map { simd_length($0.end - $0.start) }.max() ?? 0)
        guard let parts = ApproximatePreview.blendWedges(blend, kind: kind, size: size, pad: pad),
              !parts.isEmpty else { return nil }
        return ApproximateResult.Request(
            source: c.body, slab: ApproximatePreview.merged(parts), isAdditive: false, value: Double(size),
            cache: .init(), slabEdges: ApproximatePreview.blendTangentEdges(blend, kind: kind, size: size),
            pad: pad, slabParts: parts)
    }

    private func exactBlend(_ solid: BRepHandle, _ edges: [SelectableEdge], kind: BlendKind,
                            size: Double) -> BRepHandle? {
        let points = edges.map { SIMD3<Double>($0.midpoint) }
        return kind == .chamfer
            ? OCCTKernel.chamfer(solid, at: points, distance: size, tolerance: 0.5)
            : OCCTKernel.fillet(solid, at: points, radius: size, tolerance: 0.5)
    }

    /// The source mesh is a polygon, not a circle: scale the exact removed
    /// volume by how much of the solid the mesh holds.
    private func assertRemovedVolume(_ c: RimCase, _ edges: [SelectableEdge], kind: BlendKind, size: Float,
                                     tolerance: Double = 0.1, file: StaticString = #filePath, line: UInt = #line) throws {
        let label = "\(c.name) \(kind) \(size)"
        let request = try XCTUnwrap(blendRequest(c, edges, kind: kind, size: size), label, file: file, line: line)
        let output = try XCTUnwrap(ApproximateResult.compute(request), label, file: file, line: line)
        let source = volume(c.body.render)
        let approx = source - volume(output.mesh)
        let blended = try XCTUnwrap(exactBlend(c.solid, edges, kind: kind, size: Double(size)), label,
                                    file: file, line: line)
        let whole = OCCTKernel.volume(c.solid)
        let exact = (whole - OCCTKernel.volume(blended)) * source / whole
        XCTAssertGreaterThan(approx, 0, label, file: file, line: line)
        XCTAssertEqual(approx, exact, accuracy: exact * tolerance, label, file: file, line: line)
    }

    /// The approximate blend of a round rim removes what the exact one does:
    /// one wedge round the rim, not a prism per facet that overlap and add
    /// volume back.
    func testARoundRimBlendRemovesWhatTheExactOneDoes() throws {
        for c in [try loftCase([(37, 0), (40, 50)]), try cylinderCase()] {
            let edges = rim(c)
            XCTAssertGreaterThan(edges.count, 16, c.name)
            for kind in [BlendKind.chamfer, .fillet] {
                for size: Float in [3, 15] {
                    try assertRemovedVolume(c, edges, kind: kind, size: size)
                }
            }
        }
    }

    /// No result edge runs across the blend from one tangent line to the
    /// other: the facets of the rim are one wedge.
    func testARoundRimBlendHasNoRadialEdges() throws {
        let c = try cylinderCase()
        for kind in [BlendKind.chamfer, .fillet] {
            let request = try XCTUnwrap(blendRequest(c, rim(c), kind: kind, size: 3))
            let output = try XCTUnwrap(ApproximateResult.compute(request))
            let s = output.edges.segments
            for k in stride(from: 0, to: s.count - 1, by: 2) {
                let a = s[k], b = s[k + 1]
                let ra = simd_length(SIMD2(a.x, a.z)), rb = simd_length(SIMD2(b.x, b.z))
                let mid = (a + b) / 2, rm = simd_length(SIMD2(mid.x, mid.z))
                let inBlend = rm > 37.05 && rm < 39.95 && mid.y > 47.05 && mid.y < 49.95
                XCTAssertFalse(inBlend && abs(ra - rb) > 0.5 * simd_distance(a, b),
                               "\(kind): radial edge \(a) – \(b)")
            }
        }
    }

    /// The rim of an hourglass loft flares out below it, outside the
    /// tangent plane the wedge's section assumes: the cut still reaches it,
    /// leaving no fin standing in the removed zone.
    func testAFlaringRimLeavesNoFin() throws {
        let c = try loftCase([(30, 0), (10, 25), (24, 50)])
        let edges = rim(c)
        for kind in [BlendKind.chamfer, .fillet] {
            for size: Float in [3, 8] {
                let label = "\(kind) \(size)"
                let request = try XCTUnwrap(blendRequest(c, edges, kind: kind, size: size), label)
                let output = try XCTUnwrap(ApproximateResult.compute(request), label)
                let blended = try XCTUnwrap(exactBlend(c.solid, edges, kind: kind, size: Double(size)), label)
                // Every result point near the rim lies on the exact blended
                // solid, within the mesh's own faceting.
                let near = Array(Set(output.mesh.positions.filter { $0.z > 50 - 2 * size }.map(SIMD3<Double>.init)))
                let step = max(1, near.count / 200)
                var worst = 0.0
                for p in stride(from: 0, to: near.count, by: step).map({ near[$0] }) {
                    guard let ball = OCCTKernel.primitiveShape(.sphere(radius: 1e-4), placement: Transform3D(translation: p)),
                          let d = OCCTKernel.minimumDistance(ball, blended) else { continue }
                    worst = max(worst, d)
                }
                XCTAssertLessThan(worst, 0.1 * Double(size) + 0.1, label)
            }
        }
    }

    /// That rim is sharp, so its fillet turns far past 90°: its facets must
    /// still be too shallow to be drawn as lines round the fillet, and
    /// nothing too short to see is left to draw as a stray stroke.
    func testASharpRimFilletShowsOnlyItsTwoEdges() throws {
        let c = try loftCase([(30, 0), (10, 25), (24, 50)])
        let edges = rim(c)
        for size: Float in [1, 2, 3] {
            let request = try XCTUnwrap(blendRequest(c, edges, kind: .fillet, size: size))
            let output = try XCTUnwrap(ApproximateResult.compute(request))
            let tangents = ApproximatePreview.blendTangentEdges(
                ApproximatePreview.blendEdges(from: edges), kind: .fillet, size: size).segments
            let wall = try XCTUnwrap(tangents.map(\.z).min())
            let s = output.edges.segments
            let inside = stride(from: 0, to: s.count - 1, by: 2).filter {
                let z = (s[$0].z + s[$0 + 1].z) / 2
                return z > wall + 0.1 * size && z < 50 - 0.05 * size
            }
            XCTAssertEqual(inside.count, 0, "\(size) mm")
            let lower = s.map(\.z).filter { $0 > 1 && $0 < 49 }
            let low = try XCTUnwrap(lower.min()), high = try XCTUnwrap(lower.max())
            XCTAssertLessThan(high - low, 0.02 * size + 0.02, "\(size) mm: one lower edge")
            for k in stride(from: 0, to: s.count - 1, by: 2) {
                XCTAssertGreaterThan(simd_distance(s[k], s[k + 1]), 1e-3, "\(size) mm")
            }
        }
    }

    /// Box edges meeting at a corner do not chain (they turn 90°): their
    /// wedges overlap there and are cut one after another.
    func testBoxTopEdgesMeetingAtCorners() throws {
        let solid = try XCTUnwrap(OCCTKernel.primitiveShape(.box(width: 40, depth: 30, height: 20), placement: .identity))
        let c = RimCase(name: "box", solid: solid, body: try XCTUnwrap(STEPKit.body(from: solid, name: "Box", revision: 3)),
                        top: SIMD3(0, 20, 0), up: SIMD3(0, 1, 0))
        let top = rim(c)
        XCTAssertEqual(top.count, 4)
        let two = top.filter { $0.midpoint.x > 1 || $0.midpoint.z > 1 }
        XCTAssertEqual(two.count, 2)
        for edges in [two, top] {
            XCTAssertEqual(ApproximatePreview.blendChains(ApproximatePreview.blendEdges(from: edges)).count, edges.count)
            for kind in [BlendKind.chamfer, .fillet] {
                try assertRemovedVolume(c, edges, kind: kind, size: 3)
            }
        }
    }

    /// A blend too big for the rim's curve gives no preview at all rather
    /// than a wedge folded through itself.
    func testAnOversizeRimBlendGivesNoPreview() throws {
        let c = try cylinderCase()
        let blend = ApproximatePreview.blendEdges(from: rim(c))
        XCTAssertNil(ApproximatePreview.blendWedges(blend, kind: .chamfer, size: 45, pad: 0.05))
        XCTAssertEqual(ApproximatePreview.blendWedge(blend, kind: .fillet, size: 45, pad: 0.05).triangleCount, 0)
        XCTAssertNil(blendRequest(c, rim(c), kind: .chamfer, size: 45))
    }

    /// The 72-facet rim of a Loft tool mesh, as the drag recomputes it.
    func testARoundRimBlendIsQuick() throws {
        let c = try loftCase([(37, 0), (40, 50)])
        let edges = rim(c)
        XCTAssertEqual(edges.count, 72)
        var times: [Double] = []
        for _ in 0..<5 {
            let request = try XCTUnwrap(blendRequest(c, edges, kind: .chamfer, size: 3))
            _ = request.cache.mesh(for: c.body)
            let t0 = Date()
            XCTAssertNotNil(ApproximateResult.compute(request))
            times.append(Date().timeIntervalSince(t0) * 1000)
        }
        let median = times.sorted()[times.count / 2]
        print("BLEND_RIM_MEDIAN_MS \(Int(median))")
        XCTAssertLessThan(median, 1000)
    }
}
