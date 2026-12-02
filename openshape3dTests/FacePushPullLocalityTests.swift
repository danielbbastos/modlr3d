//
//  FacePushPullLocalityTests.swift
//  openshape3dTests
//
//  Pulling one small face of a body moves THAT face only. Report: on the
//  armrest lid's base plate, pulling the 6 mm² end cap of the chamfered rim
//  strip by 0.5 mm reshaped the whole strip. The pick goes the way the
//  editor's commit goes (`analyticFaceOperation`): a render triangle seeds
//  `FaceTopology.planarFace`, and `OCCTKernel.pushPullResult` finds the
//  kernel face from a point on it.
//

import XCTest
import simd
import Euclid
@testable import openshape3d

final class FacePushPullLocalityTests: XCTestCase {

    private static let plate = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/STEP/armrest-base-plate.step")

    private func plateBody() throws -> Body {
        let handle = try XCTUnwrap(OCCTKernel.readSTEP(from: Self.plate).first)
        return try XCTUnwrap(STEPKit.body(from: handle, name: "plate", revision: 1))
    }

    /// Every planar face of the render mesh, one seed triangle each.
    private func planarFaces(of body: Body) -> [PlanarFace] {
        let mesh = body.render
        var seen = Set<Int>()
        var faces: [PlanarFace] = []
        for t in 0..<mesh.triangleCount where !seen.contains(t) {
            guard let face = FaceTopology.planarFace(in: mesh, seedTriangle: t) else {
                seen.insert(t)
                continue
            }
            seen.formUnion(face.triangles)
            faces.append(face)
        }
        return faces
    }

    /// A pull adds exactly the face's own prism — area × distance — for every
    /// planar face of the plate, the small end caps included.
    func testPullingAnyPlateFaceAddsOnlyItsOwnPrism() throws {
        let body = try plateBody()
        let brep = try XCTUnwrap(body.brep)
        let before = OCCTKernel.volume(brep)
        var failures: [String] = []
        for face in planarFaces(of: body) {
            let area = MeasureKit.faceArea(body.render, triangles: face.triangles)
            guard area > 1 else { continue }
            let n = face.normal
            switch OCCTKernel.pushPullResult(brep, face: face, render: body.render,
                                             distance: 0.5) {
            case let .success(handle):
                // The render area is the tessellated one (≈1 % over the exact
                // face); pulling the wrong, larger face is off by multiples.
                let added = OCCTKernel.volume(handle) - before
                if abs(added - area * 0.5) > 0.03 * area * 0.5 {
                    failures.append(String(format:
                        "n=(%.2f,%.2f,%.2f) area %.3f: added %.3f, expected %.3f",
                        n.x, n.y, n.z, area, added, area * 0.5))
                }
            case let .failure(error):
                // Facets of a curved face flood-fill as tiny "planar" faces;
                // the kernel rightly refuses them (cylindrical push/pull).
                if "\(error)".contains("not planar") { continue }
                failures.append(String(format: "n=(%.2f,%.2f,%.2f) area %.3f: %@",
                                       n.x, n.y, n.z, area, "\(error)"))
            }
        }
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
    }

    // MARK: Mesh path (mesh-only bodies, the drag preview, history replay)

    private func rect(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double) -> Profile {
        Profile(loop: [SIMD2(x0, y0), SIMD2(x1, y0), SIMD2(x1, y1), SIMD2(x0, y1)],
                kind: .polygonal, sourceEntityIDs: [])
    }

    private func xyPlane(z: Double) -> SketchPlane {
        SketchPlane(origin: SIMD3(0, 0, z), xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0))
    }

    /// A 20 × 10 × 10 block with a 10 × 10 × 10 step on its right half:
    /// 3000 mm³. The lower top face is z = 10, x 0…10.
    private func steppedBlock() -> Euclid.Mesh {
        let base = KernelOps.extrude(profile: rect(0, 0, 20, 10), in: xyPlane(z: 0), distance: 10)
        let step = KernelOps.extrude(profile: rect(10, 0, 20, 10), in: xyPlane(z: 10), distance: 10)
        return base.union(step).makeWatertight()
    }

    private func topFace(x0: Double, x1: Double, z: Double) -> PlanarFace {
        PlanarFace(triangles: [], normal: SIMD3(0, 0, 1), origin: SIMD3(0, 0, z),
                   basisX: SIMD3(1, 0, 0), basisY: SIMD3(0, 1, 0),
                   outline: rect(x0, 0, x1, 10).loop, holes: [])
    }

    /// Pushing the lower face 2 mm down removes its own 200 mm³ — the step
    /// beside it stays. The old half-space cut at z = 8 also sliced the step
    /// off, leaving 1600 mm³.
    func testPushingAFaceBesideAStepLeavesTheStep() {
        let block = steppedBlock()
        XCTAssertEqual(abs(block.signedVolume), 3000, accuracy: 1e-6)
        let pushed = KernelOps.pushPullPlanarFace(
            mesh: block, face: topFace(x0: 0, x1: 10, z: 10), distance: -2)
        XCTAssertEqual(abs(pushed.signedVolume), 2800, accuracy: 1e-3)
        XCTAssertEqual(pushed.bounds.max.z, 20, accuracy: 1e-6, "the step keeps its height")
    }

    /// A push deeper than the body under the face: the half-space cut at
    /// z = −2 removes nothing, so the prism is subtracted, and it takes just
    /// the 10 × 10 × 10 column under the face.
    func testPushingAFaceThroughTheBodyRemovesOnlyItsColumn() {
        let block = steppedBlock()
        let pushed = KernelOps.pushPullPlanarFace(
            mesh: block, face: topFace(x0: 0, x1: 10, z: 10), distance: -12)
        XCTAssertEqual(abs(pushed.signedVolume), 2000, accuracy: 1e-3)
        XCTAssertEqual(pushed.bounds.min.x, 10, accuracy: 1e-6)
        XCTAssertEqual(pushed.bounds.max.z, 20, accuracy: 1e-6)
    }

    /// The step's own top has nothing past it, so it still takes the
    /// coincident-wall-safe half-space cut — and the same volume.
    func testPushingTheHighestFaceStillTruncates() {
        let block = steppedBlock()
        let pushed = KernelOps.pushPullPlanarFace(
            mesh: block, face: topFace(x0: 10, x1: 20, z: 20), distance: -4)
        XCTAssertEqual(abs(pushed.signedVolume), 2600, accuracy: 1e-3)
        XCTAssertEqual(pushed.bounds.max.z, 16, accuracy: 1e-6)
    }
}
