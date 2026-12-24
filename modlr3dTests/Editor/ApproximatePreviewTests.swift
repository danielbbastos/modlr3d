//
//  ApproximatePreviewTests.swift
//  modlr3dTests
//

import XCTest
import simd
@testable import modlr3d

final class ApproximatePreviewTests: XCTestCase {

    override func tearDown() {
        #if DEBUG
        ApproximatePreview.Debug.reset()
        #endif
        super.tearDown()
    }

    private func renderMesh(from handle: BRepHandle) -> RenderMesh {
        let raw = OCCTKernel.renderMesh(from: handle)
        return RenderMesh(positions: raw.positions, normals: raw.normals, indices: raw.indices)
    }

    private func signedVolume(of mesh: RenderMesh) -> Double {
        var total: Double = 0
        for t in 0..<mesh.triangleCount {
            let p0 = SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3])])
            let p1 = SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3 + 1])])
            let p2 = SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3 + 2])])
            total += simd_dot(p0, simd_cross(p1, p2)) / 6.0
        }
        return total
    }

    private func triangleCentroid(_ mesh: RenderMesh, _ t: Int) -> SIMD3<Float> {
        let p0 = mesh.positions[Int(mesh.indices[t * 3])]
        let p1 = mesh.positions[Int(mesh.indices[t * 3 + 1])]
        let p2 = mesh.positions[Int(mesh.indices[t * 3 + 2])]
        return (p0 + p1 + p2) / 3
    }

    private func prismCentroid(_ mesh: RenderMesh) -> SIMD3<Float> {
        guard !mesh.positions.isEmpty else { return .zero }
        var sum = SIMD3<Float>.zero
        for p in mesh.positions { sum += p }
        return sum / Float(mesh.positions.count)
    }

    private func aabb(of points: [SIMD3<Float>]) -> (min: SIMD3<Float>, max: SIMD3<Float>) {
        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var hi = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for p in points {
            lo = simd_min(lo, p)
            hi = simd_max(hi, p)
        }
        return (lo, hi)
    }

    func testSquareBoxFaceLoopAndPrismCounts() throws {
        let box = try XCTUnwrap(OCCTKernel.primitiveShape(.box(width: 10, depth: 8, height: 6), placement: .identity))
        let mesh = renderMesh(from: box)
        let topSeed = try XCTUnwrap((0..<mesh.triangleCount).first { t in
            let p0 = mesh.positions[Int(mesh.indices[t * 3])]
            let p1 = mesh.positions[Int(mesh.indices[t * 3 + 1])]
            let p2 = mesh.positions[Int(mesh.indices[t * 3 + 2])]
            let n = simd_normalize(simd_cross(p1 - p0, p2 - p0))
            return n.y > 0.99
        })
        let face = try XCTUnwrap(FaceTopology.planarFace(in: mesh, seedTriangle: topSeed))
        let loop = try XCTUnwrap(ApproximatePreview.faceLoop(
            in: mesh, triangles: face.triangles, planarNormal: face.normal))

        XCTAssertEqual(loop.boundary.count, 4)
        XCTAssertEqual(loop.faceTriangles.count, 2)

        #if DEBUG
        ApproximatePreview.Debug.reset()
        #endif
        let prism = ApproximatePreview.prism(loop, distance: 3)
        // 4 walls (8 tris) + cap (2 tris) + base (2 tris) = 12 tris.
        XCTAssertEqual(prism.triangleCount, 12)
        XCTAssertNil(prism.kernelEdgeSegments)
        #if DEBUG
        XCTAssertEqual(ApproximatePreview.Debug.prismCount, 1)
        #endif
    }

    func testPlateWithThroughHoleIncludesInnerBoundaryLoop() throws {
        let plate = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 20, depth: 20, height: 4), placement: .identity))
        var holePlace = Transform3D.identity
        holePlace.translation = SIMD3(0, -1, 0)
        let hole = try XCTUnwrap(OCCTKernel.primitiveShape(
            .cylinder(radius: 3, height: 8), placement: holePlace))
        let holed = try XCTUnwrap(OCCTKernel.boolean(
            plate, hole, op: OCCTKernel.booleanOp(.subtract)))
        let mesh = renderMesh(from: holed)

        let topSeed = try XCTUnwrap((0..<mesh.triangleCount).first { t in
            let p0 = mesh.positions[Int(mesh.indices[t * 3])]
            let p1 = mesh.positions[Int(mesh.indices[t * 3 + 1])]
            let p2 = mesh.positions[Int(mesh.indices[t * 3 + 2])]
            let n = simd_normalize(simd_cross(p1 - p0, p2 - p0))
            return n.y > 0.99
        })
        let face = try XCTUnwrap(FaceTopology.planarFace(in: mesh, seedTriangle: topSeed))
        XCTAssertFalse(face.holes.isEmpty)

        let loop = try XCTUnwrap(ApproximatePreview.faceLoop(
            in: mesh, triangles: face.triangles, planarNormal: face.normal))
        XCTAssertGreaterThan(loop.boundary.count, 12, "outer loop + inner circular hole loop")

        let prism = ApproximatePreview.prism(loop, distance: 2)
        let expectedTriangles = loop.faceTriangles.count * 2 + loop.boundary.count * 2
        XCTAssertEqual(prism.triangleCount, expectedTriangles)

        let expectedArea = 20.0 * 20.0 - .pi * 9.0
        XCTAssertEqual(signedVolume(of: prism), expectedArea * 2.0, accuracy: 2.0)
    }

    func testCapBoundsAndOrientationForPositiveAndNegativeDistances() throws {
        let box = try XCTUnwrap(OCCTKernel.primitiveShape(.box(width: 10, depth: 6, height: 4), placement: .identity))
        let mesh = renderMesh(from: box)
        let topSeed = try XCTUnwrap((0..<mesh.triangleCount).first { t in
            let p0 = mesh.positions[Int(mesh.indices[t * 3])]
            let p1 = mesh.positions[Int(mesh.indices[t * 3 + 1])]
            let p2 = mesh.positions[Int(mesh.indices[t * 3 + 2])]
            return simd_normalize(simd_cross(p1 - p0, p2 - p0)).y > 0.99
        })
        let face = try XCTUnwrap(FaceTopology.planarFace(in: mesh, seedTriangle: topSeed))
        let loop = try XCTUnwrap(ApproximatePreview.faceLoop(
            in: mesh, triangles: face.triangles, planarNormal: face.normal))
        let faceBounds = aabb(of: loop.positions)
        let area = 10.0 * 6.0

        for d: Float in [3, -3] {
            let prism = ApproximatePreview.prism(loop, distance: d)
            let capTriCount = loop.faceTriangles.count
            let capPositions = Array(prism.positions[0..<(capTriCount * 3)])
            let capBounds = aabb(of: capPositions)
            let shift = face.normal * d

            XCTAssertEqual(capBounds.min.x, faceBounds.min.x + shift.x, accuracy: 1e-4)
            XCTAssertEqual(capBounds.min.y, faceBounds.min.y + shift.y, accuracy: 1e-4)
            XCTAssertEqual(capBounds.min.z, faceBounds.min.z + shift.z, accuracy: 1e-4)
            XCTAssertEqual(capBounds.max.x, faceBounds.max.x + shift.x, accuracy: 1e-4)
            XCTAssertEqual(capBounds.max.y, faceBounds.max.y + shift.y, accuracy: 1e-4)
            XCTAssertEqual(capBounds.max.z, faceBounds.max.z + shift.z, accuracy: 1e-4)

            let centroid = prismCentroid(prism)
            for t in 0..<prism.triangleCount {
                let n = prism.normals[t * 3]
                let tc = triangleCentroid(prism, t)
                XCTAssertGreaterThan(simd_dot(n, tc - centroid), 0, "outward normal for d=\(d)")
            }
            XCTAssertEqual(signedVolume(of: prism), area * Double(abs(d)), accuracy: 1e-2)
        }
    }

    func testCurvedCylinderSideFaceMovesRadially() throws {
        let radius: Float = 5
        let cyl = try XCTUnwrap(OCCTKernel.primitiveShape(
            .cylinder(radius: Double(radius), height: 10), placement: .identity))
        let mesh = renderMesh(from: cyl)
        let sideTriangles = (0..<mesh.triangleCount).filter { t in
            let p0 = mesh.positions[Int(mesh.indices[t * 3])]
            let p1 = mesh.positions[Int(mesh.indices[t * 3 + 1])]
            let p2 = mesh.positions[Int(mesh.indices[t * 3 + 2])]
            let n = simd_normalize(simd_cross(p1 - p0, p2 - p0))
            return abs(n.y) < 0.2
        }
        XCTAssertFalse(sideTriangles.isEmpty)

        let loop = try XCTUnwrap(ApproximatePreview.faceLoop(
            in: mesh, triangles: sideTriangles, planarNormal: nil))
        let d: Float = 2
        let prism = ApproximatePreview.prism(loop, distance: d)
        let capVertexCount = loop.faceTriangles.count * 3
        for i in 0..<capVertexCount {
            let p = prism.positions[i]
            let radial = hypot(p.x, p.z)
            XCTAssertEqual(radial, radius + d, accuracy: 1e-2)
        }
    }

    func testDebugCounterIncrementsPerPrismCall() throws {
        #if DEBUG
        ApproximatePreview.Debug.reset()
        let box = try XCTUnwrap(OCCTKernel.primitiveShape(.box(width: 4, depth: 4, height: 4), placement: .identity))
        let mesh = renderMesh(from: box)
        let face = try XCTUnwrap(FaceTopology.planarFace(in: mesh, seedTriangle: 0))
        let loop = try XCTUnwrap(ApproximatePreview.faceLoop(
            in: mesh, triangles: face.triangles, planarNormal: face.normal))
        _ = ApproximatePreview.prism(loop, distance: 1)
        _ = ApproximatePreview.prism(loop, distance: 2)
        _ = ApproximatePreview.prism(loop, distance: -1)
        XCTAssertEqual(ApproximatePreview.Debug.prismCount, 3)
        #endif
    }

    func testConvexChamferStripCornersAndNormals() throws {
        let edge = SelectableEdge(
            start: SIMD3(-5, 12, 15),
            end: SIMD3(5, 12, 15),
            normalA: SIMD3(0, 1, 0),
            normalB: SIMD3(0, 0, 1),
            isConvex: true
        )
        let blendEdges = ApproximatePreview.blendEdges(from: [edge])
        XCTAssertEqual(blendEdges.count, 1)

        let strip = ApproximatePreview.blendStrip(blendEdges, kind: .chamfer, size: 2)
        XCTAssertEqual(strip.triangleCount, 2)

        let expectedNormal = simd_normalize(SIMD3<Float>(0, 1, 1))
        for p in strip.positions {
            XCTAssertTrue(abs(p.x - (-5)) < 1e-4 || abs(p.x - 5) < 1e-4)
            let onFaceA = abs(p.y - 12) < 1e-4 && abs(p.z - 13) < 1e-4
            let onFaceB = abs(p.y - 10) < 1e-4 && abs(p.z - 15) < 1e-4
            XCTAssertTrue(onFaceA || onFaceB, "unexpected chamfer corner \(p)")
        }
        for n in strip.normals {
            XCTAssertEqual(simd_length(n - expectedNormal), 0, accuracy: 1e-4)
        }
        for t in 0..<strip.triangleCount {
            let p0 = strip.positions[Int(strip.indices[t * 3])]
            let p1 = strip.positions[Int(strip.indices[t * 3 + 1])]
            let p2 = strip.positions[Int(strip.indices[t * 3 + 2])]
            let geo = simd_normalize(simd_cross(p1 - p0, p2 - p0))
            XCTAssertGreaterThan(simd_dot(geo, expectedNormal), 0.99)
        }
    }

    func testConvexFilletStripArcRadiusNormalsAndTangency() throws {
        let edge = SelectableEdge(
            start: SIMD3(-5, 12, 15),
            end: SIMD3(5, 12, 15),
            normalA: SIMD3(0, 1, 0),
            normalB: SIMD3(0, 0, 1),
            isConvex: true
        )
        let blendEdges = ApproximatePreview.blendEdges(from: [edge])
        let radius: Float = 2
        let segments = 6
        let strip = ApproximatePreview.blendStrip(
            blendEdges, kind: .fillet, size: radius, filletSegments: segments)
        XCTAssertEqual(strip.triangleCount, 2 * segments)

        for (p, n) in zip(strip.positions, strip.normals) {
            let radial = hypot(p.y - 10, p.z - 13)
            XCTAssertEqual(radial, radius, accuracy: 1e-4)
            XCTAssertGreaterThanOrEqual(p.y, 10 - 1e-4)
            XCTAssertGreaterThanOrEqual(p.z, 13 - 1e-4)
            let expectedN = simd_normalize(SIMD3<Float>(0, p.y - 10, p.z - 13))
            XCTAssertEqual(simd_length(n - expectedN), 0, accuracy: 1e-4)
        }
        // First arc row tangent to top face (+y), last arc row tangent to front face (+z).
        XCTAssertEqual(strip.positions[0].y, 12, accuracy: 1e-4)
        XCTAssertEqual(strip.positions[0].z, 13, accuracy: 1e-4)
        XCTAssertEqual(simd_length(strip.normals[0] - SIMD3<Float>(0, 1, 0)), 0, accuracy: 1e-4)
        let lastRow = strip.positions.count - 1
        XCTAssertEqual(strip.positions[lastRow].y, 10, accuracy: 1e-4)
        XCTAssertEqual(strip.positions[lastRow].z, 15, accuracy: 1e-4)
        XCTAssertEqual(simd_length(strip.normals[lastRow] - SIMD3<Float>(0, 0, 1)), 0, accuracy: 1e-4)

        for t in 0..<strip.triangleCount {
            let i0 = Int(strip.indices[t * 3])
            let i1 = Int(strip.indices[t * 3 + 1])
            let i2 = Int(strip.indices[t * 3 + 2])
            let geo = simd_normalize(simd_cross(
                strip.positions[i1] - strip.positions[i0],
                strip.positions[i2] - strip.positions[i0]))
            let avgN = simd_normalize(strip.normals[i0] + strip.normals[i1] + strip.normals[i2])
            XCTAssertGreaterThan(simd_dot(geo, avgN), 0.9)
        }
    }

    func testConcaveChamferAndFilletStripsPointIntoOpenSpace() throws {
        let edge = SelectableEdge(
            start: SIMD3(-4, 0, 0),
            end: SIMD3(4, 0, 0),
            normalA: SIMD3(0, 1, 0),
            normalB: SIMD3(0, 0, 1),
            isConvex: false
        )
        let blendEdges = ApproximatePreview.blendEdges(from: [edge])
        XCTAssertEqual(blendEdges.count, 1)

        let openDir = simd_normalize(SIMD3<Float>(0, 1, 1))
        let chamfer = ApproximatePreview.blendStrip(blendEdges, kind: .chamfer, size: 2)
        XCTAssertEqual(chamfer.triangleCount, 2)
        for p in chamfer.positions {
            let onFloor = abs(p.y) < 1e-4 && abs(p.z - 2) < 1e-4
            let onWall = abs(p.y - 2) < 1e-4 && abs(p.z) < 1e-4
            XCTAssertTrue(onFloor || onWall, "unexpected concave chamfer corner \(p)")
        }
        for t in 0..<chamfer.triangleCount {
            let p0 = chamfer.positions[Int(chamfer.indices[t * 3])]
            let p1 = chamfer.positions[Int(chamfer.indices[t * 3 + 1])]
            let p2 = chamfer.positions[Int(chamfer.indices[t * 3 + 2])]
            let geo = simd_normalize(simd_cross(p1 - p0, p2 - p0))
            XCTAssertGreaterThan(simd_dot(geo, openDir), 0.99)
        }

        let fillet = ApproximatePreview.blendStrip(blendEdges, kind: .fillet, size: 2, filletSegments: 6)
        XCTAssertEqual(fillet.triangleCount, 12)
        for (p, n) in zip(fillet.positions, fillet.normals) {
            let radial = hypot(p.y - 2, p.z - 2)
            XCTAssertEqual(radial, 2, accuracy: 1e-4)
            XCTAssertLessThanOrEqual(p.y, 2 + 1e-4)
            XCTAssertLessThanOrEqual(p.z, 2 + 1e-4)
            XCTAssertGreaterThan(simd_dot(n, openDir), 0)
        }
        for t in 0..<fillet.triangleCount {
            let i0 = Int(fillet.indices[t * 3])
            let i1 = Int(fillet.indices[t * 3 + 1])
            let i2 = Int(fillet.indices[t * 3 + 2])
            let geo = simd_normalize(simd_cross(
                fillet.positions[i1] - fillet.positions[i0],
                fillet.positions[i2] - fillet.positions[i0]))
            let avgN = simd_normalize(fillet.normals[i0] + fillet.normals[i1] + fillet.normals[i2])
            XCTAssertGreaterThan(simd_dot(geo, avgN), 0.9)
        }
    }

    func testCurvedCylinderRimChainGeneratesContinuousStrip() throws {
        let cyl = try XCTUnwrap(OCCTKernel.primitiveShape(
            .cylinder(radius: 5, height: 10), placement: .identity))
        let mesh = renderMesh(from: cyl)
        let allEdges = EdgeTopology.selectableEdges(from: mesh)
        let seed = try XCTUnwrap(allEdges.first { $0.midpoint.y > 9 })
        let chain = EdgeTopology.smoothChain(containing: seed, in: allEdges)
        XCTAssertGreaterThan(chain.count, 8)

        let blendEdges = ApproximatePreview.blendEdges(from: chain)
        XCTAssertEqual(blendEdges.count, chain.count)

        let chamfer = ApproximatePreview.blendStrip(blendEdges, kind: .chamfer, size: 1)
        XCTAssertEqual(chamfer.triangleCount, chain.count * 2)
        for p in chamfer.positions {
            XCTAssertLessThanOrEqual(p.y, 10 + 1e-3)
            XCTAssertLessThanOrEqual(hypot(p.x, p.z), 5 + 1e-3)
        }

        let fillet = ApproximatePreview.blendStrip(blendEdges, kind: .fillet, size: 1, filletSegments: 4)
        XCTAssertEqual(fillet.triangleCount, chain.count * 8)
        for p in fillet.positions {
            XCTAssertLessThanOrEqual(p.y, 10 + 1e-3)
            XCTAssertLessThanOrEqual(hypot(p.x, p.z), 5 + 1e-3)
        }
    }

    func testDegenerateBlendEdgesSkippedAndDebugCounterResets() throws {
        let coplanar = SelectableEdge(
            start: SIMD3(0, 0, 0), end: SIMD3(1, 0, 0),
            normalA: SIMD3(0, 1, 0), normalB: SIMD3(0, 1, 0), isConvex: true)
        let zeroLen = SelectableEdge(
            start: SIMD3(1, 1, 1), end: SIMD3(1, 1, 1),
            normalA: SIMD3(0, 1, 0), normalB: SIMD3(0, 0, 1), isConvex: true)
        let antiparallel = SelectableEdge(
            start: SIMD3(0, 0, 0), end: SIMD3(1, 0, 0),
            normalA: SIMD3(0, 1, 0), normalB: SIMD3(0, -1, 0), isConvex: true)
        XCTAssertTrue(ApproximatePreview.blendEdges(from: [coplanar, zeroLen, antiparallel]).isEmpty)

        #if DEBUG
        ApproximatePreview.Debug.reset()
        let valid = ApproximatePreview.blendEdges(from: [SelectableEdge(
            start: SIMD3(0, 0, 0), end: SIMD3(2, 0, 0),
            normalA: SIMD3(0, 1, 0), normalB: SIMD3(0, 0, 1), isConvex: true)])
        let emptySize = ApproximatePreview.blendStrip(valid, kind: .fillet, size: 0)
        XCTAssertEqual(emptySize.triangleCount, 0)
        XCTAssertEqual(ApproximatePreview.Debug.blendStripCount, 0)

        _ = ApproximatePreview.blendStrip(valid, kind: .fillet, size: 0.5)
        _ = ApproximatePreview.blendStrip(valid, kind: .chamfer, size: 0.5)
        XCTAssertEqual(ApproximatePreview.Debug.blendStripCount, 2)
        ApproximatePreview.Debug.reset()
        XCTAssertEqual(ApproximatePreview.Debug.blendStripCount, 0)
        XCTAssertEqual(ApproximatePreview.Debug.prismCount, 0)
        #endif
    }

    // MARK: Closed, outward-wound slabs (the renderer's carve needs both)

    private struct Welded: Hashable { let x, y, z: Int }
    private func weld(_ p: SIMD3<Float>) -> Welded {
        Welded(x: Int((p.x * 1e4).rounded()), y: Int((p.y * 1e4).rounded()), z: Int((p.z * 1e4).rounded()))
    }

    /// Every undirected edge is shared by exactly two triangles, and the two
    /// run in opposite directions (consistent winding).
    private func assertClosedManifold(_ mesh: RenderMesh, _ label: String,
                                      file: StaticString = #filePath, line: UInt = #line) {
        struct Edge: Hashable { let a, b: Welded }
        var directed: [Edge: Int] = [:]
        for t in 0..<mesh.triangleCount {
            let v = (0..<3).map { weld(mesh.positions[Int(mesh.indices[t * 3 + $0])]) }
            for i in 0..<3 {
                directed[Edge(a: v[i], b: v[(i + 1) % 3]), default: 0] += 1
            }
        }
        XCTAssertFalse(directed.isEmpty, label, file: file, line: line)
        for (edge, count) in directed {
            XCTAssertEqual(count, 1, "\(label): directed edge repeated", file: file, line: line)
            XCTAssertEqual(directed[Edge(a: edge.b, b: edge.a)], 1,
                           "\(label): edge not shared by exactly two opposite triangles",
                           file: file, line: line)
        }
    }

    private func topFaceLoop() throws -> ApproximatePreview.FaceLoop {
        let box = try XCTUnwrap(OCCTKernel.primitiveShape(.box(width: 10, depth: 8, height: 6), placement: .identity))
        let mesh = renderMesh(from: box)
        let topSeed = try XCTUnwrap((0..<mesh.triangleCount).first { t in
            let p0 = mesh.positions[Int(mesh.indices[t * 3])]
            let p1 = mesh.positions[Int(mesh.indices[t * 3 + 1])]
            let p2 = mesh.positions[Int(mesh.indices[t * 3 + 2])]
            return simd_normalize(simd_cross(p1 - p0, p2 - p0)).y > 0.99
        })
        let face = try XCTUnwrap(FaceTopology.planarFace(in: mesh, seedTriangle: topSeed))
        return try XCTUnwrap(ApproximatePreview.faceLoop(
            in: mesh, triangles: face.triangles, planarNormal: face.normal))
    }

    func testPrismIsClosedAndOutwardWoundForBothSignsAndPadded() throws {
        let loop = try topFaceLoop()
        for distance: Float in [3, -3] {
            let exact = ApproximatePreview.prism(loop, distance: distance)
            assertClosedManifold(exact, "prism \(distance)")
            XCTAssertEqual(signedVolume(of: exact), 80 * Double(abs(distance)), accuracy: 1e-2)

            for carves in [false, true] {
                let padded = ApproximatePreview.prism(loop, distance: distance, pad: 0.05, carves: carves)
                assertClosedManifold(padded, "padded prism \(distance) carves \(carves)")
                XCTAssertGreaterThan(signedVolume(of: padded), 0)
                // The usual pairing (push in carves, pull out grows) pads the
                // base away from the cap, so the slab only gets bigger.
                if carves == (distance < 0) {
                    XCTAssertGreaterThan(signedVolume(of: padded), signedVolume(of: exact) - 1e-3)
                }
            }
        }
    }

    func testCarvingPrismPadCoversTheFaceAndItsNeighboursStrictly() throws {
        // Box top face at y = 6 (or 3 after centring): a prism pushed into the
        // body must stand outside the face and outside the four side planes.
        let loop = try topFaceLoop()
        let face = aabb(of: loop.positions)
        let pad: Float = 0.05
        let carve = ApproximatePreview.prism(loop, distance: -2, pad: pad, carves: true)
        let box = aabb(of: carve.positions)
        XCTAssertEqual(box.max.y, face.max.y + pad, accuracy: 1e-4, "base above the face")
        XCTAssertEqual(box.min.y, face.max.y - 2, accuracy: 1e-4)
        XCTAssertLessThan(box.min.x, face.min.x - pad * 0.99)
        XCTAssertGreaterThan(box.max.x, face.max.x + pad * 0.99)
        XCTAssertLessThan(box.min.z, face.min.z - pad * 0.99)
        XCTAssertGreaterThan(box.max.z, face.max.z + pad * 0.99)

        // A growing prism sinks its base into the body and keeps its walls.
        let grow = aabb(of: ApproximatePreview.prism(loop, distance: 2, pad: pad).positions)
        XCTAssertEqual(grow.min.y, face.max.y - pad, accuracy: 1e-4)
        XCTAssertEqual(grow.min.x, face.min.x, accuracy: 1e-4)

        // The pad side follows the role, not the distance's sign: a subtract
        // pulled outward still lifts its base off the face, out of the body,
        // and a union pushed inward still sinks it.
        let outwardCut = aabb(of: ApproximatePreview.prism(loop, distance: 2, pad: pad, carves: true).positions)
        XCTAssertEqual(outwardCut.min.y, face.max.y + pad, accuracy: 1e-4)
        let inwardFill = aabb(of: ApproximatePreview.prism(loop, distance: -2, pad: pad).positions)
        XCTAssertEqual(inwardFill.max.y, face.max.y - pad, accuracy: 1e-4)

        // A drag shorter than the pad against the role stays a proper prism.
        for (distance, carves) in [(Float(0.01), true), (Float(-0.01), false)] {
            let tiny = ApproximatePreview.prism(loop, distance: distance, pad: pad, carves: carves)
            assertClosedManifold(tiny, "tiny \(distance) carves \(carves)")
            XCTAssertGreaterThan(signedVolume(of: tiny), 0)
        }
    }

    func testSlabPadFollowsTheFaceSizeAndIsCapped() {
        XCTAssertEqual(EditorViewModel.approxSlabPad(extent: 10), 0.02, accuracy: 1e-6)
        XCTAssertEqual(EditorViewModel.approxSlabPad(extent: 0.01), 1e-4, accuracy: 1e-9)
        XCTAssertEqual(EditorViewModel.approxSlabPad(extent: 10_000), 0.25, accuracy: 1e-6)
        XCTAssertEqual(EditorViewModel.approxSlabPad(extent: .infinity), 0)
    }

    func testBlendWedgeIsClosedAndOutwardWoundConvexAndConcave() throws {
        let convex = SelectableEdge(
            start: SIMD3(-5, 12, 15), end: SIMD3(5, 12, 15),
            normalA: SIMD3(0, 1, 0), normalB: SIMD3(0, 0, 1), isConvex: true)
        let concave = SelectableEdge(
            start: SIMD3(-5, 12, 15), end: SIMD3(5, 12, 15),
            normalA: SIMD3(0, 1, 0), normalB: SIMD3(0, 0, -1), isConvex: false)
        for (label, edge) in [("convex", convex), ("concave", concave)] {
            let frames = ApproximatePreview.blendEdges(from: [edge])
            XCTAssertEqual(frames.count, 1)
            for kind in [BlendKind.chamfer, .fillet] {
                for pad: Float in [0, 0.05, -0.05] {
                    let wedge = ApproximatePreview.blendWedge(frames, kind: kind, size: 2, pad: pad)
                    let name = "\(label) \(kind) pad \(pad)"
                    XCTAssertGreaterThan(wedge.triangleCount, 0, name)
                    assertClosedManifold(wedge, name)
                    XCTAssertGreaterThan(signedVolume(of: wedge), 0, name)
                    XCTAssertEqual(wedge.normals.count, wedge.positions.count)
                    // Shading normals agree with the winding.
                    for t in 0..<wedge.triangleCount {
                        let i0 = Int(wedge.indices[t * 3]), i1 = Int(wedge.indices[t * 3 + 1])
                        let i2 = Int(wedge.indices[t * 3 + 2])
                        let geo = simd_cross(wedge.positions[i1] - wedge.positions[i0],
                                             wedge.positions[i2] - wedge.positions[i0])
                        XCTAssertGreaterThanOrEqual(simd_dot(geo, wedge.normals[i0]), -1e-4, name)
                    }
                }
            }
        }
    }

    /// A round rim's facets chain into one ring: its wedge is one closed
    /// solid, and so are its tangent lines unbroken.
    func testARoundRimWedgeIsOneClosedRing() throws {
        let cylinder = try XCTUnwrap(OCCTKernel.primitiveShape(.cylinder(radius: 40, height: 50), placement: .identity))
        let body = try XCTUnwrap(STEPKit.body(from: cylinder, name: "Cylinder", revision: 1))
        let rim = EdgeTopology.selectableEdges(from: body.render).filter {
            abs($0.midpoint.y - 50) < 1e-3 && ($0.kernelEdge != nil || $0.isConvex)
        }
        let frames = ApproximatePreview.blendEdges(from: rim)
        XCTAssertGreaterThan(frames.count, 16)
        let chains = ApproximatePreview.blendChains(frames)
        XCTAssertEqual(chains.count, 1)
        XCTAssertEqual(chains.first?.closed, true)
        XCTAssertEqual(chains.first?.edges.count, frames.count)
        for kind in [BlendKind.chamfer, .fillet] {
            for pad: Float in [0, 0.05] {
                let parts = try XCTUnwrap(ApproximatePreview.blendWedges(frames, kind: kind, size: 3, pad: pad))
                XCTAssertEqual(parts.count, 1)
                let wedge = try XCTUnwrap(parts.first)
                assertClosedManifold(wedge, "\(kind) pad \(pad)")
                XCTAssertGreaterThan(signedVolume(of: wedge), 0)
            }
            // The tangent lines join end to end: every point is used twice.
            let lines = ApproximatePreview.blendTangentEdges(frames, kind: kind, size: 3).segments
            var uses: [Welded: Int] = [:]
            for p in lines { uses[weld(p), default: 0] += 1 }
            XCTAssertTrue(uses.values.allSatisfy { $0 == 2 }, "\(kind)")
        }
    }

    func testChamferWedgeVolumeAndCarvePadding() throws {
        let edge = SelectableEdge(
            start: SIMD3(-5, 12, 15), end: SIMD3(5, 12, 15),
            normalA: SIMD3(0, 1, 0), normalB: SIMD3(0, 0, 1), isConvex: true)
        let frames = ApproximatePreview.blendEdges(from: [edge])
        // A right triangle with 2 mm legs, 10 mm long.
        let exact = ApproximatePreview.blendWedge(frames, kind: .chamfer, size: 2)
        XCTAssertEqual(signedVolume(of: exact), 20, accuracy: 1e-3)

        // Padded out of the body: the corner and the ends are strictly inside.
        let pad: Float = 0.05
        let carve = aabb(of: ApproximatePreview.blendWedge(frames, kind: .chamfer, size: 2, pad: pad).positions)
        XCTAssertGreaterThanOrEqual(carve.max.y, 12 + pad * 0.99)
        XCTAssertGreaterThanOrEqual(carve.max.z, 15 + pad * 0.99)
        XCTAssertLessThanOrEqual(carve.min.x, -5 - pad * 0.99)
        XCTAssertGreaterThanOrEqual(carve.max.x, 5 + pad * 0.99)
        // Sunk into the body: nothing pokes out of the faces.
        let fill = aabb(of: ApproximatePreview.blendWedge(frames, kind: .chamfer, size: 2, pad: -pad).positions)
        XCTAssertLessThanOrEqual(fill.max.y, 12 + 1e-4)
        XCTAssertLessThanOrEqual(fill.max.z, 15 + 1e-4)
    }

    // MARK: - Result edges

    /// A closed solid from quads with explicit outward normals.
    private func solidMesh(_ quads: [(corners: [SIMD3<Float>], outward: SIMD3<Float>)]) -> (mesh: RenderMesh, quadTriangles: [[Int]]) {
        var positions: [SIMD3<Float>] = [], normals: [SIMD3<Float>] = [], indices: [UInt32] = []
        var quadTriangles: [[Int]] = []
        for quad in quads {
            var tris: [Int] = []
            var c = quad.corners
            if simd_dot(simd_cross(c[1] - c[0], c[2] - c[0]), quad.outward) < 0 { c.reverse() }
            for corner in [[0, 1, 2], [0, 2, 3]] {
                tris.append(indices.count / 3)
                for k in corner {
                    indices.append(UInt32(positions.count))
                    positions.append(c[k])
                    normals.append(quad.outward)
                }
            }
            quadTriangles.append(tris)
        }
        return (RenderMesh(positions: positions, normals: normals, indices: indices), quadTriangles)
    }

    private func segments(_ set: FeatureEdgeSet) -> [(SIMD3<Float>, SIMD3<Float>)] {
        stride(from: 0, to: set.segments.count - 1, by: 2).map { (set.segments[$0], set.segments[$0 + 1]) }
    }

    private func has(_ set: FeatureEdgeSet, _ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Bool {
        segments(set).contains {
            (simd_length($0.0 - a) < 1e-3 && simd_length($0.1 - b) < 1e-3)
                || (simd_length($0.0 - b) < 1e-3 && simd_length($0.1 - a) < 1e-3)
        }
    }

    func testFlushBoxTopLosesItsOldRimAndKeepsSeamsOnlyWhenGrowing() throws {
        let loop = try topFaceLoop()
        XCTAssertEqual(loop.oldRimStays, [false, false, false, false])
        XCTAssertEqual(loop.corners.count, 4)
        XCTAssertTrue(loop.corners.allSatisfy { !$0.inBody }, "a flush carve's seams lie in removed space")
        XCTAssertEqual(ApproximatePreview.vanishingRim(loop).count, 4)

        // Grow: new rim (4) + wall seams (4). Carve: the new rim only.
        let grow = ApproximatePreview.prismEdges(loop, distance: 3)
        XCTAssertEqual(grow.segmentCount, 8)
        let carve = ApproximatePreview.prismEdges(loop, distance: -3, pad: 0.05, carves: true)
        XCTAssertEqual(carve.segmentCount, 4)
        // Every grow segment is the new rim (y + 3) or a seam through it.
        let topY = loop.positions[0].y
        XCTAssertTrue(segments(grow).allSatisfy { $0.0.y > topY + 2.99 || $0.1.y > topY + 2.99 })
        XCTAssertEqual(ApproximatePreview.prismEdges(loop, distance: 0).segmentCount, 0)
    }

    /// A 20 x 10 x 20 block whose top has an inset 6 x 6 face coplanar with the
    /// surrounding ring (an imprinted region).
    private func insetTopBody() -> (mesh: RenderMesh, inset: [Int]) {
        let h: Float = 10
        func v(_ x: Float, _ y: Float, _ z: Float) -> SIMD3<Float> { SIMD3(x, y, z) }
        let o: Float = 10, i: Float = 3
        var quads: [(corners: [SIMD3<Float>], outward: SIMD3<Float>)] = []
        let up = SIMD3<Float>(0, 1, 0)
        // Ring as four trapezoids, then the inset square.
        quads.append(([v(-o, h, -o), v(o, h, -o), v(i, h, -i), v(-i, h, -i)], up))
        quads.append(([v(o, h, -o), v(o, h, o), v(i, h, i), v(i, h, -i)], up))
        quads.append(([v(o, h, o), v(-o, h, o), v(-i, h, i), v(i, h, i)], up))
        quads.append(([v(-o, h, o), v(-o, h, -o), v(-i, h, -i), v(-i, h, i)], up))
        quads.append(([v(-i, h, -i), v(i, h, -i), v(i, h, i), v(-i, h, i)], up))
        quads.append(([v(-o, 0, -o), v(o, 0, -o), v(o, 0, o), v(-o, 0, o)], -up))
        quads.append(([v(-o, 0, -o), v(o, 0, -o), v(o, h, -o), v(-o, h, -o)], SIMD3(0, 0, -1)))
        quads.append(([v(-o, 0, o), v(o, 0, o), v(o, h, o), v(-o, h, o)], SIMD3(0, 0, 1)))
        quads.append(([v(-o, 0, -o), v(-o, 0, o), v(-o, h, o), v(-o, h, -o)], SIMD3(-1, 0, 0)))
        quads.append(([v(o, 0, -o), v(o, 0, o), v(o, h, o), v(o, h, -o)], SIMD3(1, 0, 0)))
        let built = solidMesh(quads)
        return (built.mesh, built.quadTriangles[4])
    }

    func testInsetFaceKeepsItsOldRimAndSeamsForBothGrowAndCarve() throws {
        let (mesh, inset) = insetTopBody()
        let loop = try XCTUnwrap(ApproximatePreview.faceLoop(
            in: mesh, triangles: inset, planarNormal: SIMD3(0, 1, 0)))
        XCTAssertEqual(loop.boundary.count, 4)
        XCTAssertEqual(loop.oldRimStays, [true, true, true, true])
        XCTAssertTrue(loop.corners.allSatisfy(\.inBody))
        XCTAssertTrue(ApproximatePreview.vanishingRim(loop).isEmpty)

        let grow = ApproximatePreview.prismEdges(loop, distance: 2)
        XCTAssertEqual(grow.segmentCount, 12, "new rim + old rim + seams")
        XCTAssertTrue(has(grow, SIMD3(-3, 10, -3), SIMD3(3, 10, -3)))
        XCTAssertTrue(has(grow, SIMD3(-3, 12, -3), SIMD3(3, 12, -3)))
        XCTAssertTrue(has(grow, SIMD3(3, 10, 3), SIMD3(3, 12, 3)))

        let carve = ApproximatePreview.prismEdges(loop, distance: -2)
        XCTAssertEqual(carve.segmentCount, 12, "a pocket keeps its mouth and its corner seams")
        XCTAssertTrue(has(carve, SIMD3(-3, 8, -3), SIMD3(3, 8, -3)))
        XCTAssertTrue(has(carve, SIMD3(-3, 10, 3), SIMD3(-3, 8, 3)))

        // Nothing of the source is filtered away.
        let source = FeatureEdgeSet(segments: [SIMD3(-3, 10, -3), SIMD3(3, 10, -3)])
        XCTAssertNil(ApproximatePreview.removing(ApproximatePreview.vanishingRim(loop), from: source, tolerance: 1e-3))
    }

    func testFloorOfAStepDropsItsRimAgainstTheRisingWall() throws {
        // Profile (x, y): lower deck y = 5 for x in [-10, 0], a block up to y = 10 for x in [0, 10]; z in [-5, 5].
        func v(_ x: Float, _ y: Float, _ z: Float) -> SIMD3<Float> { SIMD3(x, y, z) }
        var quads: [(corners: [SIMD3<Float>], outward: SIMD3<Float>)] = []
        quads.append(([v(-10, 5, -5), v(0, 5, -5), v(0, 5, 5), v(-10, 5, 5)], SIMD3(0, 1, 0)))   // deck (face)
        quads.append(([v(0, 10, -5), v(10, 10, -5), v(10, 10, 5), v(0, 10, 5)], SIMD3(0, 1, 0)))
        quads.append(([v(0, 5, -5), v(0, 10, -5), v(0, 10, 5), v(0, 5, 5)], SIMD3(-1, 0, 0)))    // wall
        quads.append(([v(-10, 0, -5), v(10, 0, -5), v(10, 0, 5), v(-10, 0, 5)], SIMD3(0, -1, 0)))
        quads.append(([v(-10, 0, -5), v(-10, 5, -5), v(-10, 5, 5), v(-10, 0, 5)], SIMD3(-1, 0, 0)))
        quads.append(([v(10, 0, -5), v(10, 10, -5), v(10, 10, 5), v(10, 0, 5)], SIMD3(1, 0, 0)))
        // z = -5 and z = 5 end walls as two rectangles each.
        for (z, n) in [(Float(-5), SIMD3<Float>(0, 0, -1)), (5, SIMD3<Float>(0, 0, 1))] {
            quads.append(([v(-10, 0, z), v(0, 0, z), v(0, 5, z), v(-10, 5, z)], n))
            quads.append(([v(0, 0, z), v(10, 0, z), v(10, 10, z), v(0, 10, z)], n))
        }
        let built = solidMesh(quads)
        let loop = try XCTUnwrap(ApproximatePreview.faceLoop(
            in: built.mesh, triangles: built.quadTriangles[0], planarNormal: SIMD3(0, 1, 0)))
        XCTAssertEqual(loop.oldRimStays, Array(repeating: false, count: loop.boundary.count),
                       "the wall rises from the deck, so the move only trims or extends it")

        // The two corners against the wall see it rise; the open-side ones do not.
        let rising = Set(loop.corners.filter(\.rising).map { loop.positions[Int($0.vertex)].x })
        XCTAssertEqual(rising, [0])
        XCTAssertEqual(loop.corners.filter(\.rising).count, 2)
        // Pushing the deck down carries the wall's corners down with it.
        let carved = ApproximatePreview.prismEdges(loop, distance: -2, pad: 0, carves: true)
        XCTAssertTrue(has(carved, SIMD3(0, 5, -5), SIMD3(0, 3, -5)))
        XCTAssertTrue(has(carved, SIMD3(0, 5, 5), SIMD3(0, 3, 5)))
        XCTAssertFalse(has(carved, SIMD3(-10, 5, -5), SIMD3(-10, 3, -5)), "flush outer corner: removed space")
        // Pulling it up buries those corners in the wall; the open-side seams stay.
        let grown = ApproximatePreview.prismEdges(loop, distance: 2, pad: 0, carves: false)
        XCTAssertFalse(has(grown, SIMD3(0, 5, -5), SIMD3(0, 7, -5)))
        XCTAssertTrue(has(grown, SIMD3(-10, 5, -5), SIMD3(-10, 7, -5)))
    }

    func testRemovingClipsCollinearSourceSegments() throws {
        let source = FeatureEdgeSet(segments: [
            SIMD3(0, 0, 0), SIMD3(10, 0, 0),      // runs past the line: keeps 6..10 and 0..2
            SIMD3(0, 1, 0), SIMD3(10, 1, 0),      // off the line: kept
        ])
        let filtered = ApproximatePreview.removing([(SIMD3(2, 0, 0), SIMD3(6, 0, 0))], from: source, tolerance: 1e-3)
        let result = try XCTUnwrap(filtered)
        XCTAssertEqual(result.segmentCount, 3)
        XCTAssertTrue(has(result, SIMD3(0, 0, 0), SIMD3(2, 0, 0)))
        XCTAssertTrue(has(result, SIMD3(6, 0, 0), SIMD3(10, 0, 0)))
        XCTAssertTrue(has(result, SIMD3(0, 1, 0), SIMD3(10, 1, 0)))
    }

    func testBlendTangentEdgesLieOnBothFacesAndSkipTheSharpEdge() throws {
        let edge = SelectableEdge(
            start: SIMD3(-5, 12, 15), end: SIMD3(5, 12, 15),
            normalA: SIMD3(0, 1, 0), normalB: SIMD3(0, 0, 1), isConvex: true)
        let blendEdges = ApproximatePreview.blendEdges(from: [edge])
        for kind in [BlendKind.chamfer, .fillet] {
            let set = ApproximatePreview.blendTangentEdges(blendEdges, kind: kind, size: 2)
            XCTAssertEqual(set.segmentCount, 2)
            XCTAssertTrue(has(set, SIMD3(-5, 12, 13), SIMD3(5, 12, 13)), "tangent on the top face (\(kind))")
            XCTAssertTrue(has(set, SIMD3(-5, 10, 15), SIMD3(5, 10, 15)), "tangent on the front face (\(kind))")
            XCTAssertFalse(has(set, edge.start, edge.end))
        }
        XCTAssertEqual(ApproximatePreview.blendTangentEdges(blendEdges, kind: .fillet, size: 0).segmentCount, 0)
    }

    func testFaceNextTo45DegreeChamferKeepsThatRim() throws {
        func v(_ x: Float, _ y: Float, _ z: Float) -> SIMD3<Float> { SIMD3(x, y, z) }
        var quads: [(corners: [SIMD3<Float>], outward: SIMD3<Float>)] = []
        quads.append(([v(-5, 10, -5), v(5, 10, -5), v(5, 10, 5), v(-5, 10, 5)], SIMD3(0, 1, 0)))   // face
        let slope = simd_normalize(SIMD3<Float>(1, 1, 0))
        quads.append(([v(5, 10, -5), v(8, 7, -5), v(8, 7, 5), v(5, 10, 5)], slope))
        quads.append(([v(8, 0, -5), v(8, 7, -5), v(8, 7, 5), v(8, 0, 5)], SIMD3(1, 0, 0)))
        quads.append(([v(-5, 0, -5), v(-5, 10, -5), v(-5, 10, 5), v(-5, 0, 5)], SIMD3(-1, 0, 0)))
        quads.append(([v(-5, 0, -5), v(8, 0, -5), v(8, 0, 5), v(-5, 0, 5)], SIMD3(0, -1, 0)))
        for (z, n) in [(Float(-5), SIMD3<Float>(0, 0, -1)), (5, SIMD3<Float>(0, 0, 1))] {
            quads.append(([v(-5, 0, z), v(5, 0, z), v(5, 10, z), v(-5, 10, z)], n))
            quads.append(([v(5, 0, z), v(8, 0, z), v(8, 7, z), v(5, 10, z)], n))
        }
        let built = solidMesh(quads)
        let loop = try XCTUnwrap(ApproximatePreview.faceLoop(
            in: built.mesh, triangles: built.quadTriangles[0], planarNormal: SIMD3(0, 1, 0)))
        XCTAssertEqual(loop.boundary.count, 4)
        XCTAssertEqual(loop.oldRimStays.filter { $0 }.count, 1, "only the chamfer side keeps its rim")
        let kept = loop.boundary.indices.first { loop.oldRimStays[$0] }.map { loop.boundary[$0] }
        let edge = try XCTUnwrap(kept)
        XCTAssertEqual(loop.positions[Int(edge.a)].x, 5, accuracy: 1e-4)
        XCTAssertEqual(loop.positions[Int(edge.b)].x, 5, accuracy: 1e-4)
    }

    #if DEBUG
    func testClassificationOnlyLooksAtTrianglesNearTheFace() throws {
        var (mesh, inset) = insetTopBody()
        let nearCount = mesh.triangleCount
        for i in 0..<5000 {
            let base = UInt32(mesh.positions.count)
            let o = SIMD3<Float>(1000 + Float(i), 0, 0)
            mesh.positions += [o, o + SIMD3(1, 0, 0), o + SIMD3(0, 1, 0)]
            mesh.normals += [SIMD3(0, 0, 1), SIMD3(0, 0, 1), SIMD3(0, 0, 1)]
            mesh.indices += [base, base + 1, base + 2]
        }
        ApproximatePreview.Debug.reset()
        let loop = try XCTUnwrap(ApproximatePreview.faceLoop(
            in: mesh, triangles: inset, planarNormal: SIMD3(0, 1, 0)))
        XCTAssertEqual(loop.oldRimStays, [true, true, true, true])
        XCTAssertGreaterThan(ApproximatePreview.Debug.classifiedCount, 0)
        XCTAssertLessThanOrEqual(ApproximatePreview.Debug.classifiedCount, nearCount)
    }
    #endif
}
