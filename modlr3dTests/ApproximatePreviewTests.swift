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
}
