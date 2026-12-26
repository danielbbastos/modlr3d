//
//  TouchParityTests.swift
//  modlr3dTests
//
//  Finger / Pencil touch handling: the cube's finger-vs-Pencil picks, the
//  chamfered cube, the tripod, the grid's normal axis, Field of View as a
//  dolly-zoom, and the Finger Taps Select setting.
//

import XCTest
import simd
@testable import modlr3d

final class TouchParityTests: XCTestCase {
    private let viewport = CGSize(width: 1024, height: 768)

    private func frontCamera() -> TurntableCamera {
        var camera = TurntableCamera()
        camera.azimuth = 0
        camera.elevation = 0
        return camera
    }

    /// From the front, a point on the +Z face near its top edge.
    private func nearTopEdge() -> CGPoint {
        let rect = OrientationCube.rect(in: viewport)
        // u = 0, v ≈ 0.8 of the half extent (cube local), inside the bevel.
        let v = 0.82 / CGFloat(OrientationCube.orthoHalfExtent)
        return CGPoint(x: rect.midX, y: rect.midY - v * rect.height / 2)
    }

    func testPencilOnAnEdgeLooksFortyFiveDegrees() throws {
        let pose = try XCTUnwrap(OrientationCube.hitPose(
            at: nearTopEdge(), camera: frontCamera(), viewSize: viewport))
        XCTAssertEqual(pose.elevation, .pi / 4, accuracy: 1e-3)
        XCTAssertEqual(pose.azimuth, 0, accuracy: 1e-3)
    }

    func testFingerOnAnEdgeTakesTheNearestFace() throws {
        let pose = try XCTUnwrap(OrientationCube.hitPose(
            at: nearTopEdge(), camera: frontCamera(), viewSize: viewport, facesOnly: true))
        XCTAssertEqual(pose.elevation, 0, accuracy: 1e-3)
        XCTAssertEqual(pose.azimuth, 0, accuracy: 1e-3)
    }

    private var cubeInner: Float { OrientationCube.halfExtent * (1 - OrientationCube.bevel) }
    private var cubeRadius: Float { OrientationCube.halfExtent - cubeInner }

    private var cubeVertices: [SIMD3<Float>] {
        OrientationCubeRenderer.roundedFacets().flatMap(\.triangles)
    }

    func testRoundedCubeIsTwentySixPartsWithDistinctUnitNormals() {
        let facets = OrientationCubeRenderer.roundedFacets()
        XCTAssertEqual(facets.count, 26)
        XCTAssertEqual(facets.filter { $0.kind == .face }.count, 6)
        XCTAssertEqual(facets.filter { $0.kind == .edge }.count, 12)
        XCTAssertEqual(facets.filter { $0.kind == .corner }.count, 8)
        for (i, f) in facets.enumerated() {
            XCTAssertEqual(simd_length(f.normal), 1, accuracy: 1e-5)
            XCTAssertGreaterThan(f.triangles.count, 0)
            XCTAssertEqual(f.triangles.count % 3, 0)
            for g in facets[(i + 1)...] {
                XCTAssertGreaterThan(simd_distance(f.normal, g.normal), 1e-3)
            }
        }
    }

    func testRoundedCubeVerticesLieOnTheFillets() {
        let h = OrientationCube.halfExtent, inner = cubeInner, r = cubeRadius
        for p in cubeVertices {
            let c = simd_clamp(p, SIMD3(repeating: -inner), SIMD3(repeating: inner))
            XCTAssertEqual(simd_distance(p, c), r, accuracy: 1e-4)
            XCTAssertLessThanOrEqual(simd_reduce_max(simd_abs(p)), h + 1e-4)
        }
    }

    func testRoundedCubeFacesAreFlatOutToTheHalfExtent() {
        let h = OrientationCube.halfExtent, inner = cubeInner
        for face in OrientationCubeRenderer.roundedFacets() where face.kind == .face {
            let axis = (0..<3).first { abs(face.normal[$0]) > 0.5 }!
            let sign: Float = face.normal[axis] < 0 ? -1 : 1
            for p in face.triangles {
                XCTAssertEqual(p[axis], sign * h, accuracy: 1e-5)
            }
            // The four corners of the flat square at ±inner are all there.
            for du: Float in [-1, 1] {
                for dv: Float in [-1, 1] {
                    var target = SIMD3<Float>.zero
                    target[axis] = sign * h
                    target[(axis + 1) % 3] = du * inner
                    target[(axis + 2) % 3] = dv * inner
                    XCTAssertTrue(face.triangles.contains { simd_distance($0, target) < 1e-4 },
                                  "axis \(axis) sign \(sign)")
                }
            }
        }
    }

    func testRoundedCubeCornersAreRounded() {
        let farthest = cubeVertices.map(simd_length).max() ?? 0
        XCTAssertLessThan(farthest, sqrt(3) * OrientationCube.halfExtent - 0.1)
    }

    func testRoundedCubeTrianglesFaceOutward() {
        var checked = 0
        for facet in OrientationCubeRenderer.roundedFacets() {
            let t = facet.triangles
            for k in stride(from: 0, to: t.count, by: 3) {
                let geometric = simd_cross(t[k + 1] - t[k], t[k + 2] - t[k])
                guard simd_length(geometric) > 1e-8 else { continue }
                XCTAssertGreaterThan(simd_dot(geometric, facet.normal), 0, "\(facet.kind) \(facet.normal)")
                checked += 1
            }
        }
        XCTAssertGreaterThan(checked, 0)
    }

    func testOutlinesLieOnTheRoundedSurface() {
        let inner = cubeInner, r = cubeRadius
        for p in OrientationCubeRenderer.outlineSegments() {
            let c = simd_clamp(p, SIMD3(repeating: -inner), SIMD3(repeating: inner))
            XCTAssertEqual(simd_distance(p, c), r, accuracy: 1e-4)
        }
    }

    func testOutlinesAreFaceSquaresAndCornerArcs() {
        for segments in [1, 6] {
            let lines = OrientationCubeRenderer.outlineSegments(segments: segments)
            XCTAssertEqual(lines.count % 2, 0)
            XCTAssertEqual(lines.count, 2 * (6 * 4 + 8 * 3 * 2 * segments))
        }
    }

    func testTripodLabelsAreXYZ() {
        let labels = OrientationCube.axisLabels(camera: TurntableCamera(), viewSize: viewport)
        XCTAssertEqual(labels.map(\.name), ["X", "Y", "Z"])
    }

    func testGroundGridStandsYUp() throws {
        let plane = SketchPlane.ground
        let axis = try XCTUnwrap(Renderer.gridNormalAxis(
            origin: SIMD3<Float>(plane.origin), xAxis: SIMD3<Float>(plane.xAxis),
            yAxis: SIMD3<Float>(plane.yAxis), length: 10))
        XCTAssertEqual(axis.to.y, 10, accuracy: 1e-4)
        XCTAssertEqual(axis.color, OrientationCubeRenderer.axisColors[1])
    }

    func testAGridOffTheOriginHasNoNormalAxis() {
        XCTAssertNil(Renderer.gridNormalAxis(
            origin: SIMD3(0, 5, 0), xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 0, -1), length: 10))
    }

    func testFieldOfViewKeepsTheFraming() {
        var camera = TurntableCamera()
        let height = camera.distance * tan(camera.fovY / 2)
        camera.setFieldOfView(degrees: 80)
        XCTAssertEqual(camera.distance * tan(camera.fovY / 2), height, accuracy: 1e-3)
        camera.setFieldOfView(degrees: 15)
        XCTAssertEqual(camera.distance * tan(camera.fovY / 2), height, accuracy: 1e-3)
        camera.setFieldOfView(degrees: 0)
        XCTAssertEqual(camera.projection, .orthographic)
        XCTAssertEqual(camera.distance * tan(camera.fovY / 2), height, accuracy: 1e-3)
    }

    func testFingerTapSelection() {
        XCTAssertTrue(FingerTapSelection.automatic.selects(pencilSeen: false))
        XCTAssertFalse(FingerTapSelection.automatic.selects(pencilSeen: true))
        XCTAssertTrue(FingerTapSelection.on.selects(pencilSeen: true))
        XCTAssertFalse(FingerTapSelection.off.selects(pencilSeen: false))
    }

    func testTapKinds() {
        let finger = TapSequencer.Tap(point: .zero, time: 0, byFinger: true, shift: false)
        let pencil = TapSequencer.Tap(point: .zero, time: 0, byFinger: false, shift: false, byPencil: true)
        let mouse = TapSequencer.Tap(point: .zero, time: 0, byFinger: false, shift: false)
        XCTAssertEqual(TapInputKind(finger), .finger)
        XCTAssertEqual(TapInputKind(pencil), .pencil)
        XCTAssertEqual(TapInputKind(mouse), .pointer)
    }
}
