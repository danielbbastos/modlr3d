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
}
