//
//  ApproximateShellTests.swift
//  modlr3dTests
//

import XCTest
import simd
import Euclid
@testable import modlr3d

final class ApproximateShellTests: XCTestCase {

    override func tearDown() {
        #if DEBUG
        ApproximateShell.Debug.reset()
        #endif
        super.tearDown()
    }

    // MARK: Helpers

    /// Axis-aligned box, each face an n×n grid with its own flat-shaded
    /// vertices. Faces in order -x, +x, -y, +y, -z, +z.
    private func gridBox(_ lo: SIMD3<Float>, _ hi: SIMD3<Float>, n: Int = 1)
        -> (mesh: RenderMesh, faces: [[Int]], normals: [SIMD3<Float>]) {
        let s = hi - lo
        let specs: [(SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)] = [
            (lo, [0, 0, s.z], [0, s.y, 0]),
            ([hi.x, lo.y, lo.z], [0, s.y, 0], [0, 0, s.z]),
            (lo, [s.x, 0, 0], [0, 0, s.z]),
            ([lo.x, hi.y, lo.z], [0, 0, s.z], [s.x, 0, 0]),
            (lo, [0, s.y, 0], [s.x, 0, 0]),
            ([lo.x, lo.y, hi.z], [s.x, 0, 0], [0, s.y, 0]),
        ]
        var positions: [SIMD3<Float>] = [], normals: [SIMD3<Float>] = [], indices: [UInt32] = []
        var faces: [[Int]] = [], faceNormals: [SIMD3<Float>] = []
        for (o, u, v) in specs {
            let nrm = simd_normalize(simd_cross(u, v))
            faceNormals.append(nrm)
            let start = UInt32(positions.count)
            for j in 0...n {
                for i in 0...n {
                    positions.append(o + u * (Float(i) / Float(n)) + v * (Float(j) / Float(n)))
                    normals.append(nrm)
                }
            }
            var tris: [Int] = []
            for j in 0..<n {
                for i in 0..<n {
                    let p00 = start + UInt32(j * (n + 1) + i), p10 = p00 + 1
                    let p01 = p00 + UInt32(n + 1), p11 = p01 + 1
                    tris.append(indices.count / 3)
                    indices.append(contentsOf: [p00, p10, p11])
                    tris.append(indices.count / 3)
                    indices.append(contentsOf: [p00, p11, p01])
                }
            }
            faces.append(tris)
        }
        return (RenderMesh(positions: positions, normals: normals, indices: indices), faces, faceNormals)
    }

    private func planarFace(_ triangles: [Int], _ normal: SIMD3<Float>) -> PlanarFace {
        PlanarFace(triangles: triangles, normal: normal, origin: .zero, basisX: [1, 0, 0], basisY: [0, 1, 0],
                   outline: [], holes: [])
    }

    private func cubeEdges() -> FeatureEdgeSet {
        let c: [SIMD3<Float>] = (0..<8).map { i in
            SIMD3<Float>(i & 1 == 0 ? 0 : 20, i & 2 == 0 ? 0 : 20, i & 4 == 0 ? 0 : 20)
        }
        var seg: [SIMD3<Float>] = []
        for i in 0..<8 {
            for bit in [1, 2, 4] where i & bit == 0 { seg.append(contentsOf: [c[i], c[i | bit]]) }
        }
        return FeatureEdgeSet(segments: seg)
    }

    private func renderMesh(_ handle: BRepHandle) -> RenderMesh {
        let raw = OCCTKernel.renderMesh(from: handle)
        return RenderMesh(positions: raw.positions, normals: raw.normals, indices: raw.indices)
    }

    /// Triangles lying in the plane `axis = value` with outward normal `normal`.
    private func face(in mesh: RenderMesh, axis: Int, value: Float, normal: SIMD3<Float>) -> PlanarFace {
        var tris: [Int] = []
        for t in 0..<mesh.triangleCount {
            let p = (0..<3).map { mesh.positions[Int(mesh.indices[t * 3 + $0])] }
            guard p.allSatisfy({ abs($0[axis] - value) < 1e-4 }) else { continue }
            if simd_dot(simd_cross(p[1] - p[0], p[2] - p[0]), normal) > 0 { tris.append(t) }
        }
        return planarFace(tris, normal)
    }

    private func signedVolume(_ mesh: RenderMesh) -> Double {
        var total = 0.0
        for t in 0..<mesh.triangleCount {
            let p0 = SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3])])
            let p1 = SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3 + 1])])
            let p2 = SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3 + 2])])
            total += simd_dot(p0, simd_cross(p1, p2)) / 6
        }
        return total
    }

    /// Every directed welded edge is matched by its reverse.
    private func assertWatertight(_ mesh: RenderMesh, file: StaticString = #filePath, line: UInt = #line) {
        struct K: Hashable { let x, y, z: Int64 }
        func key(_ p: SIMD3<Float>) -> K {
            K(x: MeshQuantize.key64(p.x, inverseQuantum: 1e4), y: MeshQuantize.key64(p.y, inverseQuantum: 1e4),
              z: MeshQuantize.key64(p.z, inverseQuantum: 1e4))
        }
        var ids = [K: Int]()
        let w = mesh.positions.map { p -> Int in
            let k = key(p)
            if let i = ids[k] { return i }
            ids[k] = ids.count
            return ids.count - 1
        }
        var count = [SIMD2<Int>: Int]()
        var degenerate = 0
        for t in 0..<mesh.triangleCount {
            let v = (0..<3).map { w[Int(mesh.indices[t * 3 + $0])] }
            if v[0] == v[1] || v[1] == v[2] || v[0] == v[2] { degenerate += 1; continue }
            for k in 0..<3 { count[SIMD2(v[k], v[(k + 1) % 3]), default: 0] += 1 }
        }
        XCTAssertEqual(degenerate, 0, "degenerate triangles", file: file, line: line)
        var unmatched = 0
        for (e, n) in count where count[SIMD2(e.y, e.x), default: 0] != n { unmatched += 1 }
        XCTAssertEqual(unmatched, 0, "unmatched directed edges", file: file, line: line)
    }

    private func shellVolume(_ plan: ApproximateShell.Plan, _ t: Float,
                             file: StaticString = #filePath, line: UInt = #line) throws -> Double {
        let result = try XCTUnwrap(ApproximateShell.build(plan, thickness: t), file: file, line: line)
        assertWatertight(result.mesh, file: file, line: line)
        return signedVolume(result.mesh)
    }

    /// Area a 90° arc of radius 1 in `segmentsPerQuarter` chords loses.
    private var quarterArcDeficit: Double {
        let k = Double(ApproximateShell.segmentsPerQuarter)
        return .pi / 4 - k * 0.5 * sin(.pi / 2 / k)
    }

    /// Rounded volume lies below `exact` by the edge strips' known chord
    /// deficit plus at most each corner's 1/8 sphere (an inscribed patch).
    private func assertRounded(_ v: Double, exact: Double, edgeLength: Double, corners: Int,
                               file: StaticString = #filePath, line: UInt = #line) {
        let upper = exact - edgeLength * quarterArcDeficit
        let lower = upper - Double(corners) * Double.pi / 6
        XCTAssertLessThanOrEqual(v, upper + 1e-2, file: file, line: line)
        XCTAssertGreaterThanOrEqual(v, lower - 1e-2, file: file, line: line)
    }

    // MARK: Cube

    func testCubeOpenTop() throws {
        let box = gridBox([0, 0, 0], [20, 20, 20])
        let top = planarFace(box.faces[3], box.normals[3])
        let mitre = try XCTUnwrap(ApproximateShell.plan(mesh: box.mesh, edges: nil, openFaces: [top], roundOutside: false))
        XCTAssertFalse(mitre.roundsOutside)
        XCTAssertEqual(try shellVolume(mitre, 2), 8000 - 16 * 16 * 18, accuracy: 1e-2)
        XCTAssertEqual(try shellVolume(mitre, -1), 22 * 22 * 21 - 8000, accuracy: 1e-2)

        let round = try XCTUnwrap(ApproximateShell.plan(mesh: box.mesh, edges: nil, openFaces: [top], roundOutside: true))
        XCTAssertTrue(round.roundsOutside)
        XCTAssertEqual(try shellVolume(round, 2), 3392, accuracy: 1e-2, "inward stays mitred")
        let v = try shellVolume(round, -1)
        assertRounded(v, exact: 2000 + 40 * .pi + 2 * .pi / 3, edgeLength: 8 * 20, corners: 4)
    }

    func testCubeClosed() throws {
        let box = gridBox([0, 0, 0], [20, 20, 20])
        let mitre = try XCTUnwrap(ApproximateShell.plan(mesh: box.mesh, edges: nil, openFaces: [], roundOutside: false))
        XCTAssertEqual(try shellVolume(mitre, 2), 8000 - 4096, accuracy: 1e-2)
        XCTAssertEqual(try shellVolume(mitre, -1), 2648, accuracy: 1e-2)
        let round = try XCTUnwrap(ApproximateShell.plan(mesh: box.mesh, edges: nil, openFaces: [], roundOutside: true))
        XCTAssertTrue(round.roundsOutside)
        assertRounded(try shellVolume(round, -1), exact: 2400 + 60 * .pi + 4 * .pi / 3, edgeLength: 12 * 20, corners: 8)
    }

    func testCubeSubdividedClosedRounded() throws {
        // Vertices along the edges (two surfaces, shared arcs) and inside faces.
        let box = gridBox([0, 0, 0], [20, 20, 20], n: 4)
        let round = try XCTUnwrap(ApproximateShell.plan(mesh: box.mesh, edges: nil, openFaces: [], roundOutside: true))
        XCTAssertTrue(round.roundsOutside)
        assertRounded(try shellVolume(round, -1), exact: 2400 + 60 * .pi + 4 * .pi / 3, edgeLength: 12 * 20, corners: 8)
        XCTAssertEqual(try shellVolume(round, 2), 3904, accuracy: 1e-2)
    }

    func testCubeTwoAdjacentOpenFaces() throws {
        let box = gridBox([0, 0, 0], [20, 20, 20])
        let open = [planarFace(box.faces[3], box.normals[3]), planarFace(box.faces[5], box.normals[5])]
        let mitre = try XCTUnwrap(ApproximateShell.plan(mesh: box.mesh, edges: nil, openFaces: open, roundOutside: false))
        // Cavity x∈[2,18], y∈[2,20], z∈[2,20].
        XCTAssertEqual(try shellVolume(mitre, 2), 8000 - 16 * 18 * 18, accuracy: 1e-2)
        // Grown box x∈[-1,21], y∈[-1,20], z∈[-1,20].
        XCTAssertEqual(try shellVolume(mitre, -1), 22 * 21 * 21 - 8000, accuracy: 1e-2)
        let round = try XCTUnwrap(ApproximateShell.plan(mesh: box.mesh, edges: nil, openFaces: open, roundOutside: true))
        XCTAssertTrue(round.roundsOutside)
        // Four walls, five wall/wall edges, two three-wall corners.
        assertRounded(try shellVolume(round, -1), exact: 1600 + 25 * .pi + .pi / 3, edgeLength: 5 * 20, corners: 2)
    }

    // MARK: L-prism

    func testLPrismMitresAtReentrantEdge() throws {
        let a = try XCTUnwrap(OCCTKernel.primitiveShape(.box(width: 20, depth: 10, height: 10), placement: .identity))
        let b = try XCTUnwrap(OCCTKernel.primitiveShape(.box(width: 10, depth: 10, height: 10),
                                                        placement: Transform3D(translation: [-5, 10, 0])))
        let l = try XCTUnwrap(OCCTKernel.boolean(a, b, op: OCCTKernel.booleanOp(.union)))
        let mesh = renderMesh(l)
        XCTAssertEqual(signedVolume(mesh), 3000, accuracy: 1e-2)
        let mitre = try XCTUnwrap(ApproximateShell.plan(mesh: mesh, edges: nil, openFaces: [], roundOutside: false))
        // Profile shrinks to 18×8 + 8×10 = 224, height 8.
        XCTAssertEqual(try shellVolume(mitre, 1), 3000 - 224 * 8, accuracy: 1e-2)
        // Profile grows to 22×12 + 12×10 = 384, height 12.
        XCTAssertEqual(try shellVolume(mitre, -1), 384 * 12 - 3000, accuracy: 1e-2)

        let round = try XCTUnwrap(ApproximateShell.plan(mesh: mesh, edges: nil, openFaces: [], roundOutside: true))
        XCTAssertFalse(round.roundsOutside, "a concave edge falls back to mitres")
        XCTAssertEqual(try shellVolume(round, -1), 1608, accuracy: 1e-2)
    }

    // MARK: Cylinder

    func testCylinderOpenCapWallRadius() throws {
        let cyl = try XCTUnwrap(OCCTKernel.primitiveShape(.cylinder(radius: 5, height: 10), placement: .identity))
        let mesh = renderMesh(cyl)
        let box = mesh.localAABB
        let axis = SIMD2<Float>((box.min.x + box.max.x) / 2, (box.min.z + box.max.z) / 2)
        let top = face(in: mesh, axis: 1, value: box.max.y, normal: [0, 1, 0])
        XCTAssertFalse(top.triangles.isEmpty)
        let plan = try XCTUnwrap(ApproximateShell.plan(mesh: mesh, edges: nil, openFaces: [top], roundOutside: false))
        let t: Float = 1
        let result = try XCTUnwrap(ApproximateShell.build(plan, thickness: t))
        assertWatertight(result.mesh)
        var inner = 0
        for p in result.mesh.positions where p.y > box.min.y + t + 1e-3 {
            let r = simd_length(SIMD2(p.x, p.z) - axis)
            if abs(r - (5 - t)) < 1e-3 {
                inner += 1
            } else {
                XCTAssertEqual(r, 5, accuracy: 1e-3, "a wall vertex is on the outer or the inner radius")
            }
        }
        XCTAssertGreaterThan(inner, 8)
        XCTAssertGreaterThan(signedVolume(result.mesh), 0)
    }

    // MARK: Filleted bowl

    func testFilletedBowlHasNoSpikes() throws {
        let cyl = try XCTUnwrap(OCCTKernel.primitiveShape(.cylinder(radius: 91.83, height: 85), placement: .identity))
        let cylBounds = renderMesh(cyl).localAABB
        let bowl = try OCCTKernel.filletResult(
            cyl, at: [SIMD3(91.83, Double(cylBounds.min.y), 0)],
            radius: 57, tolerance: OCCTKernel.matchTolerance(for: cyl)).get()
        let mesh = renderMesh(bowl)
        let bounds = mesh.localAABB
        let yMin = bounds.min.y
        let yMax = bounds.max.y
        let axis = SIMD2<Float>((bounds.min.x + bounds.max.x) / 2, (bounds.min.z + bounds.max.z) / 2)
        let top = face(in: mesh, axis: 1, value: yMax, normal: [0, 1, 0])
        XCTAssertFalse(top.triangles.isEmpty)

        for (label, open) in [("closed", [PlanarFace]()), ("openTop", [top])] {
            let plan = try XCTUnwrap(ApproximateShell.plan(mesh: mesh, edges: nil, openFaces: open,
                                                           roundOutside: false), label)
            let maxOff = plan.inward.off.map { simd_length($0) }.max() ?? 0
            XCTAssertLessThanOrEqual(maxOff, 1.5, "\(label): max inward offset length \(maxOff)")

            for t: Float in [2, 10] {
                let built = try XCTUnwrap(ApproximateShell.build(plan, thickness: t), "\(label) t=\(t)")
                var maxOvershoot: Float = 0
                for p in built.mesh.positions {
                    maxOvershoot = max(
                        maxOvershoot,
                        bounds.min.x - p.x, p.x - bounds.max.x,
                        bounds.min.y - p.y, p.y - bounds.max.y,
                        bounds.min.z - p.z, p.z - bounds.max.z
                    )
                }
                XCTAssertLessThanOrEqual(maxOvershoot, 0.01,
                                         "\(label) t=\(t): vertex left source bounds by \(maxOvershoot) mm")

                if open.isEmpty {
                    var checked = 0
                    var maxFilletErr = 0.0
                    for i in plan.inward.base.indices where simd_length(plan.inward.off[i]) > 0.5 {
                        let base = plan.inward.base[i]
                        let r0 = hypot(Double(base.x - axis.x), Double(base.z - axis.y))
                        let h0 = Double(base.y - yMin)
                        guard r0 > 34.83 + 1.0, h0 < 57.0 - 1.0,
                              abs(hypot(r0 - 34.83, h0 - 57.0) - 57.0) < 0.05 else { continue }
                        let p = built.mesh.positions[i]
                        let r = hypot(Double(p.x - axis.x), Double(p.z - axis.y))
                        let h = Double(p.y - yMin)
                        let distFromCenter = hypot(r - 34.83, h - 57.0)
                        let err = abs((57.0 - distFromCenter) - Double(t))
                        maxFilletErr = max(maxFilletErr, err)
                        checked += 1
                    }
                    XCTAssertGreaterThan(checked, 20, "\(label) t=\(t): expected fillet vertices")
                    XCTAssertLessThanOrEqual(maxFilletErr, 0.01,
                                             "\(label) t=\(t): fillet distance error \(maxFilletErr) mm")
                }
            }
        }
    }

    // MARK: Hole

    func testOpenFaceWithThroughHole() throws {
        let block = try XCTUnwrap(OCCTKernel.primitiveShape(.box(width: 20, depth: 20, height: 10), placement: .identity))
        let drill = try XCTUnwrap(OCCTKernel.primitiveShape(.box(width: 6, depth: 6, height: 30),
                                                            placement: Transform3D(translation: [0, -10, 0])))
        let holed = try XCTUnwrap(OCCTKernel.boolean(block, drill, op: OCCTKernel.booleanOp(.subtract)))
        let mesh = renderMesh(holed)
        XCTAssertEqual(signedVolume(mesh), 3640, accuracy: 1e-2)
        let top = face(in: mesh, axis: 1, value: 10, normal: [0, 1, 0])
        let plan = try XCTUnwrap(ApproximateShell.plan(mesh: mesh, edges: nil, openFaces: [top], roundOutside: false))
        // Cavity: (18² − 8²) × 9.
        XCTAssertEqual(try shellVolume(plan, 1), 3640 - 260 * 9, accuracy: 1e-2)
        // Grown: (22² − 4²) × 11 (top stays).
        XCTAssertEqual(try shellVolume(plan, -1), (484 - 16) * 11 - 3640, accuracy: 1e-2)
    }

    // MARK: Edges

    func testCubeEdgesCountAndPositions() throws {
        let box = gridBox([0, 0, 0], [20, 20, 20])
        let top = planarFace(box.faces[3], box.normals[3])
        let plan = try XCTUnwrap(ApproximateShell.plan(mesh: box.mesh, edges: cubeEdges(), openFaces: [top],
                                                       roundOutside: false))
        let edges = try XCTUnwrap(ApproximateShell.build(plan, thickness: 2)).edges
        XCTAssertEqual(edges.segmentCount, 24, "12 originals + 8 wall/wall copies + 4 rim edges")
        func has(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Bool {
            stride(from: 0, to: edges.segments.count, by: 2).contains { i in
                let p = edges.segments[i], q = edges.segments[i + 1]
                return (simd_distance(p, a) < 1e-4 && simd_distance(q, b) < 1e-4)
                    || (simd_distance(p, b) < 1e-4 && simd_distance(q, a) < 1e-4)
            }
        }
        XCTAssertTrue(has([0, 0, 0], [20, 0, 0]), "original kept")
        XCTAssertTrue(has([0, 20, 0], [20, 20, 0]), "original rim kept")
        XCTAssertTrue(has([2, 2, 2], [18, 2, 2]), "floor edge moved")
        XCTAssertTrue(has([2, 2, 2], [2, 20, 2]), "vertical edge moved to the rim")
        XCTAssertTrue(has([2, 20, 2], [18, 20, 2]), "rim inner loop")

        let round = try XCTUnwrap(ApproximateShell.plan(mesh: box.mesh, edges: cubeEdges(), openFaces: [top],
                                                        roundOutside: true))
        let r = try XCTUnwrap(ApproximateShell.build(round, thickness: -1)).edges
        let k = ApproximateShell.segmentsPerQuarter
        // 12 originals, two tangent lines per wall/wall edge, one grown rim line, four cut arcs.
        XCTAssertEqual(r.segmentCount, 12 + 8 * 2 + 4 + 4 * k)
        XCTAssertTrue(stride(from: 0, to: r.segments.count, by: 2).contains { i in
            simd_distance(r.segments[i], [0, -1, 0]) < 1e-4 || simd_distance(r.segments[i + 1], [0, -1, 0]) < 1e-4
        }, "tangent line of the bottom edge")
    }

    // MARK: Plan reuse

    func testPlanReusedAcrossThicknessesAndZero() throws {
        #if DEBUG
        ApproximateShell.Debug.reset()
        #endif
        let box = gridBox([0, 0, 0], [20, 20, 20])
        let top = planarFace(box.faces[3], box.normals[3])
        let plan = try XCTUnwrap(ApproximateShell.plan(mesh: box.mesh, edges: nil, openFaces: [top], roundOutside: false))
        XCTAssertEqual(try shellVolume(plan, 2), 3392, accuracy: 1e-2)
        XCTAssertEqual(try shellVolume(plan, 1), 8000 - 18 * 18 * 19, accuracy: 1e-2)
        XCTAssertNil(ApproximateShell.build(plan, thickness: 0))
        XCTAssertNil(ApproximateShell.build(plan, thickness: .nan))
        XCTAssertEqual(try shellVolume(plan, -0.5), 21 * 21 * 20.5 - 8000, accuracy: 1e-2)
        XCTAssertEqual(try shellVolume(plan, 2), 3392, accuracy: 1e-2)
        #if DEBUG
        XCTAssertEqual(ApproximateShell.Debug.buildCount, 4)
        #endif
    }

    func testRejectsEmptyMesh() {
        XCTAssertNil(ApproximateShell.plan(mesh: RenderMesh(positions: [], normals: [], indices: []), edges: nil,
                                           openFaces: [], roundOutside: false))
    }

    // MARK: Trust limits

    /// 20 mm cube: the cavity's walls meet at the centre at t = 10, open
    /// top or closed; outward on a convex body nothing ever folds.
    func testCubeFoldLimits() throws {
        let box = gridBox([0, 0, 0], [20, 20, 20])
        let top = planarFace(box.faces[3], box.normals[3])
        for open in [[top], []] {
            for round in [false, true] {
                let plan = try XCTUnwrap(ApproximateShell.plan(mesh: box.mesh, edges: nil, openFaces: open,
                                                               roundOutside: round))
                XCTAssertEqual(plan.maxInward, 10, accuracy: 1e-3, "open \(open.count) round \(round)")
                XCTAssertEqual(plan.maxOutward, .infinity, "open \(open.count) round \(round)")
                XCTAssertNotNil(ApproximateShell.build(plan, thickness: 9.9))
                XCTAssertNil(ApproximateShell.build(plan, thickness: 10))
                XCTAssertNil(ApproximateShell.build(plan, thickness: 12))
                XCTAssertNotNil(ApproximateShell.build(plan, thickness: -50))
            }
        }
        // A face subdivided 4 × 4: interior vertices only move along the
        // normal while a corner vertex also slides 1 per mm in-plane, so the
        // 5 mm corner cell turns over at t = 5, before the face closes.
        let fine = gridBox([0, 0, 0], [20, 20, 20], n: 4)
        let plan = try XCTUnwrap(ApproximateShell.plan(mesh: fine.mesh, edges: nil, openFaces: [], roundOutside: false))
        XCTAssertEqual(plan.maxInward, 5, accuracy: 1e-3)
    }

    /// 100 × 100 × 5 plate, closed: the cavity's floor and roof meet at 2.5.
    func testPlateFoldLimit() throws {
        let plate = gridBox([0, 0, 0], [100, 5, 100])
        let plan = try XCTUnwrap(ApproximateShell.plan(mesh: plate.mesh, edges: nil, openFaces: [], roundOutside: false))
        XCTAssertEqual(plan.maxInward, 2.5, accuracy: 1e-3)
        XCTAssertEqual(plan.maxOutward, .infinity)
    }

    /// A wide cylinder (radius 50, height 20) with its top open only moves the
    /// bottom wall upward along Z, so the inward limit is the full height (20),
    /// not half (10); closed, both ends move and the limit stays 10.
    func testOpenTopCurvedSolidUsesFullOpenAxisSpan() throws {
        let cyl = try XCTUnwrap(OCCTKernel.primitiveShape(
            .cylinder(radius: 50, height: 20), placement: .identity))
        let mesh = renderMesh(cyl)
        let box = mesh.localAABB
        let top = face(in: mesh, axis: 2, value: box.max.z, normal: [0, 0, 1])
        let openPlan = try XCTUnwrap(ApproximateShell.plan(
            mesh: mesh, edges: nil, openFaces: [top], roundOutside: false))
        XCTAssertEqual(openPlan.maxInward, 20, accuracy: 1e-2)
        XCTAssertNotNil(ApproximateShell.build(openPlan, thickness: 15))
        let closedPlan = try XCTUnwrap(ApproximateShell.plan(
            mesh: mesh, edges: nil, openFaces: [], roundOutside: false))
        XCTAssertEqual(closedPlan.maxInward, 10, accuracy: 1e-2)
    }

    /// A U section (30 × 20, a 10 wide × 10 deep slot from the top), 10
    /// long: grown outward, the slot's walls close on each other and its
    /// floor narrows as 10 − 2t, folding at 5. Inward the 10 mm prongs and
    /// the 10 mm base fold at 5 too.
    func testConcaveSlotFoldsOutward() throws {
        let section = Profile(loop: [SIMD2(0, 0), SIMD2(30, 0), SIMD2(30, 20), SIMD2(20, 20),
                                     SIMD2(20, 10), SIMD2(10, 10), SIMD2(10, 20), SIMD2(0, 20)],
                              kind: .polygonal, sourceEntityIDs: [])
        let u = try XCTUnwrap(OCCTKernel.extrudeSolid(
            outer: section, holes: [], extras: [], zMin: 0, zMax: 10,
            origin: .zero, xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0), normal: SIMD3(0, 0, 1)))
        let mesh = renderMesh(u)
        let plan = try XCTUnwrap(ApproximateShell.plan(mesh: mesh, edges: nil, openFaces: [], roundOutside: false))
        XCTAssertEqual(plan.maxOutward, 5, accuracy: 1e-3)
        XCTAssertEqual(plan.maxInward, 5, accuracy: 1e-3)
        XCTAssertNotNil(ApproximateShell.build(plan, thickness: -4.9))
        XCTAssertNil(ApproximateShell.build(plan, thickness: -5))
    }

    /// A wall thicker than the body's fillets still previews: only the
    /// fillets' own strips turn over, inside the wall. The flat walls (or
    /// half the smallest extent) bound it instead, and the volume stays
    /// close to the exact shell's.
    func testAWallThickerThanTheFilletsStillPreviews() throws {
        let block = try XCTUnwrap(OCCTKernel.primitiveShape(.box(width: 20, depth: 20, height: 20), placement: .identity))
        let shape = try OCCTKernel.filletResult(
            block, at: [SIMD3(0, 20, 10), SIMD3(0, 20, -10), SIMD3(10, 20, 0), SIMD3(-10, 20, 0)],
            radius: 1, tolerance: OCCTKernel.matchTolerance(for: block)).get()
        let plan = try XCTUnwrap(ApproximateShell.plan(mesh: renderMesh(shape), edges: nil,
                                                       openFaces: [], roundOutside: false))
        XCTAssertGreaterThan(plan.maxInward, 3)
        XCTAssertLessThanOrEqual(plan.maxInward, 10 + 1e-3)
        let approx = try XCTUnwrap(ApproximateShell.build(plan, thickness: 3))
        let exact = OCCTKernel.volume(try OCCTKernel.shellResult(
            shape, openingAt: [], thickness: 3, tolerance: OCCTKernel.matchTolerance(for: shape),
            corner: .sharp).get())
        XCTAssertEqual(signedVolume(approx.mesh), exact, accuracy: exact * 0.05)
    }

    // MARK: Against the exact kernel

    /// The approximation's volume matches the exact shell within 1% at ±1
    /// mm (mitred plans against sharp corners, rounded against round).
    func testApproximationMatchesTheExactShell() throws {
        let cube = try XCTUnwrap(OCCTKernel.primitiveShape(.box(width: 20, depth: 20, height: 20), placement: .identity))
        let a = try XCTUnwrap(OCCTKernel.primitiveShape(.box(width: 20, depth: 10, height: 10), placement: .identity))
        let b = try XCTUnwrap(OCCTKernel.primitiveShape(.box(width: 10, depth: 10, height: 10),
                                                        placement: Transform3D(translation: [-5, 10, 0])))
        let lPrism = try XCTUnwrap(OCCTKernel.boolean(a, b, op: OCCTKernel.booleanOp(.union)))
        let block = try XCTUnwrap(OCCTKernel.primitiveShape(.box(width: 20, depth: 20, height: 20), placement: .identity))
        let filleted = try OCCTKernel.filletResult(
            block, at: [SIMD3(0, 20, 10)], radius: 4, tolerance: OCCTKernel.matchTolerance(for: block)).get()
        for (name, shape) in [("cube", cube), ("L", lPrism), ("filleted", filleted)] {
            let mesh = renderMesh(shape)
            var compared = 0
            for round in [false, true] {
                guard let plan = ApproximateShell.plan(mesh: mesh, edges: nil, openFaces: [], roundOutside: round)
                else { continue }
                for t in [1.0, -1.0] {
                    let corner: ShellCorner = (t < 0 && plan.roundsOutside) ? .round : .sharp
                    guard let approx = ApproximateShell.build(plan, thickness: Float(t)),
                          case let .success(exact) = OCCTKernel.shellResult(
                              shape, openingAt: [], thickness: t,
                              tolerance: OCCTKernel.matchTolerance(for: shape), corner: corner)
                    else { continue }
                    let expected = OCCTKernel.volume(exact)
                    XCTAssertEqual(signedVolume(approx.mesh), expected, accuracy: expected * 0.01,
                                   "\(name) round \(round) t \(t)")
                    compared += 1
                }
            }
            XCTAssertGreaterThan(compared, 0, name)
        }
    }

    // MARK: Timing

    func testDenseMeshTiming() throws {
        let box = gridBox([0, 0, 0], [20, 20, 20], n: 90)
        let top = planarFace(box.faces[3], box.normals[3])
        let clock = ContinuousClock()
        var plan: ApproximateShell.Plan?
        let planTime = clock.measure {
            plan = ApproximateShell.plan(mesh: box.mesh, edges: nil, openFaces: [top], roundOutside: true)
        }
        let p = try XCTUnwrap(plan)
        let runs = 20
        var tris = 0
        let buildTime = clock.measure {
            for i in 0..<runs {
                let t: Float = i.isMultiple(of: 2) ? 1.5 : -1.5
                tris += ApproximateShell.build(p, thickness: t)?.mesh.triangleCount ?? 0
            }
        }
        print("ApproximateShell timing: \(box.mesh.triangleCount) source triangles, plan \(planTime), "
              + "build \(buildTime / runs) per tick (\(tris / runs) output triangles)")
        XCTAssertGreaterThan(tris, 0)
    }

    // MARK: Inward lip clamping

    /// A hemisphere-shaped bowl (y from 0 to 25, radius 25, flat cap at y = 25).
    private func hemisphereBowl() throws -> (shape: BRepHandle, mesh: RenderMesh, top: PlanarFace) {
        // Sphere primitive rests on y = 0 (center at (0, r, 0)).
        let sphere = try XCTUnwrap(OCCTKernel.primitiveShape(
            .sphere(radius: 25), placement: .identity))
        let cutter = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 80, depth: 80, height: 40), placement: Transform3D(translation: [0, 25, 0])))
        let bowl = try XCTUnwrap(OCCTKernel.boolean(sphere, cutter, op: OCCTKernel.booleanOp(.subtract)))
        let mesh = renderMesh(bowl)
        let top = face(in: mesh, axis: 1, value: 25, normal: [0, 1, 0])
        XCTAssertFalse(top.triangles.isEmpty, "hemisphere top cap must exist at y = 25")
        return (bowl, mesh, top)
    }

    func testBowlPreviewNeverRisesAboveOpenFace() throws {
        let (_, mesh, top) = try hemisphereBowl()
        let plan = try XCTUnwrap(ApproximateShell.plan(
            mesh: mesh, edges: nil, openFaces: [top], roundOutside: false))
        for t: Float in [5, 10] {
            let built = try XCTUnwrap(ApproximateShell.build(plan, thickness: t))
            let maxVertexY = built.mesh.positions.map(\.y).max() ?? 0
            let maxEdgeY = built.edges.segments.map(\.y).max() ?? 0
            XCTAssertLessThanOrEqual(maxVertexY, 25.001, "t=\(t) vertex rose above open face: \(maxVertexY)")
            XCTAssertLessThanOrEqual(maxEdgeY, 25.001, "t=\(t) edge point rose above open face: \(maxEdgeY)")
        }
    }

    func testSteppedBodyPreviewKeepsMaterialAboveOpenFace() throws {
        let base = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 20, depth: 20, height: 10), placement: .identity))
        let step = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 10, depth: 20, height: 10),
            placement: Transform3D(translation: [-5, 10, 0])))
        let stepped = try XCTUnwrap(OCCTKernel.boolean(base, step, op: OCCTKernel.booleanOp(.union)))
        let mesh = renderMesh(stepped)
        let lowerTop = face(in: mesh, axis: 1, value: 10, normal: [0, 1, 0])
        let plan = try XCTUnwrap(ApproximateShell.plan(
            mesh: mesh, edges: nil, openFaces: [lowerTop], roundOutside: false))
        let built = try XCTUnwrap(ApproximateShell.build(plan, thickness: 2))
        let maxY = built.mesh.positions.map(\.y).max() ?? 0
        XCTAssertEqual(maxY, 20, accuracy: 1e-3, "step above open face must remain")
    }

    func testMeshFallbackRefusesWhenVertexCrossesOpenPlane() throws {
        let (_, mesh, top) = try hemisphereBowl()
        var polygons: [Euclid.Polygon] = []
        polygons.reserveCapacity(mesh.triangleCount)
        for t in 0..<mesh.triangleCount {
            let i0 = Int(mesh.indices[t * 3])
            let i1 = Int(mesh.indices[t * 3 + 1])
            let i2 = Int(mesh.indices[t * 3 + 2])
            let p0 = mesh.positions[i0], p1 = mesh.positions[i1], p2 = mesh.positions[i2]
            let n0 = mesh.normals[i0], n1 = mesh.normals[i1], n2 = mesh.normals[i2]
            let vs = [
                Euclid.Vertex(Vector(Double(p0.x), Double(p0.y), Double(p0.z)),
                              Vector(Double(n0.x), Double(n0.y), Double(n0.z))),
                Euclid.Vertex(Vector(Double(p1.x), Double(p1.y), Double(p1.z)),
                              Vector(Double(n1.x), Double(n1.y), Double(n1.z))),
                Euclid.Vertex(Vector(Double(p2.x), Double(p2.y), Double(p2.z)),
                              Vector(Double(n2.x), Double(n2.y), Double(n2.z))),
            ]
            if let poly = Euclid.Polygon(vs) { polygons.append(poly) }
        }
        let euclid = Euclid.Mesh(polygons)
        let outline = (0..<32).map { k -> SIMD2<Double> in
            let a = Double(k) / 32 * 2 * Double.pi
            return SIMD2(25 * cos(a), 25 * sin(a))
        }
        let openFace = PlanarFace(
            triangles: top.triangles,
            normal: [0, 1, 0],
            origin: SIMD3(0, 25, 0),
            basisX: SIMD3(1, 0, 0),
            basisY: SIMD3(0, 0, 1),
            outline: outline,
            holes: []
        )
        let result = KernelOps.shell(mesh: euclid, thickness: 10, openFaces: [openFace])
        XCTAssertTrue(result.polygons.isEmpty, "mesh fallback must return empty when vertex crosses open plane")
    }
}
