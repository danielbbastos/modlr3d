//
//  FacePushPullLocalityTests.swift
//  modlr3dTests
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
@testable import modlr3d

final class FacePushPullLocalityTests: XCTestCase {

    private static let plate = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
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
                // face).
                let added = OCCTKernel.volume(handle) - before
                // A face with a round along an edge carries it (the end cap:
                // +20 %, the slot wall under the boss: +30 %); pulling the
                // wrong, larger face is off by multiples.
                if added < 0.97 * area * 0.5 || added > 1.35 * area * 0.5 {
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

    /// The plate's material between x −1…4.5 (the rim strip) in a 1 mm
    /// slab at z 20…21: the strip's full cross-section, its rounded bottom
    /// edge included, times 1 mm.
    private func stripSection(_ brep: BRepHandle) throws -> Double {
        var place = Transform3D.identity
        place.translation = SIMD3(1.75, -1, 20.5)
        let slab = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 5.5, depth: 1, height: 4), placement: place))
        let common = try XCTUnwrap(OCCTKernel.boolean(brep, slab, op: 2))
        return OCCTKernel.volume(common)
    }

    /// The plate's bottom edges are rounded at 0.6 mm. Moving the strip's end
    /// cap also lengthens (push) or shortens (pull) the notch wall beside it,
    /// and that wall's rounded bottom edge follows: r² (1 − π/4) per mm.
    private let wallRound = 0.36 * (1 - Double.pi / 4)

    /// The end cap of the rim strip has a round along its bottom edge. Pushed
    /// 3 mm in, the round goes with it: the whole strip end moves back, so
    /// 3 × its cross-section comes off (plus the wall round above), and the
    /// round is rebuilt at the new end. Before, only the cap's own outline was cut and the round
    /// below it stayed standing as a sliver.
    func testPushingTheEndCapTakesItsRoundAlong() throws {
        let body = try plateBody()
        let brep = try XCTUnwrap(body.brep)
        let cap = try XCTUnwrap(planarFaces(of: body).first { face in
            face.normal.z < -0.99
                && abs(KernelOps.faceCentroidPoint(face).z - 17) < 0.01
                && KernelOps.faceCentroidPoint(face).x < 4.5
        }, "the rim strip's end cap at z = 17")
        let section = try stripSection(brep)
        let capArea = MeasureKit.faceArea(body.render, triangles: cap.triangles)
        XCTAssertGreaterThan(section, capArea * 1.02, "the round adds to the section")

        let before = OCCTKernel.volume(brep)
        let pushed = try OCCTKernel.pushPullResult(
            brep, face: cap, render: body.render, distance: -3).get()
        XCTAssertTrue(OCCTKernel.healthReport(for: pushed).isValid)
        XCTAssertEqual(before - OCCTKernel.volume(pushed), 3 * (section + wallRound),
                       accuracy: 1e-3 * section)
        XCTAssertEqual(OCCTKernel.faceTypeCounts(pushed).cylindrical,
                       OCCTKernel.faceTypeCounts(brep).cylindrical, "the round is rebuilt")
    }

    /// Pulled 2 mm out, the strip grows by its full section — no notch where
    /// the round used to end.
    func testPullingTheEndCapTakesItsRoundAlong() throws {
        let body = try plateBody()
        let brep = try XCTUnwrap(body.brep)
        let cap = try XCTUnwrap(planarFaces(of: body).first { face in
            face.normal.z < -0.99
                && abs(KernelOps.faceCentroidPoint(face).z - 17) < 0.01
                && KernelOps.faceCentroidPoint(face).x < 4.5
        })
        let section = try stripSection(brep)
        let before = OCCTKernel.volume(brep)
        let pulled = try OCCTKernel.pushPullResult(
            brep, face: cap, render: body.render, distance: 2).get()
        XCTAssertTrue(OCCTKernel.healthReport(for: pulled).isValid)
        XCTAssertEqual(OCCTKernel.volume(pulled) - before, 2 * (section + wallRound),
                       accuracy: 1e-3 * section)
    }

    /// Push and pull the same end cap back and forth, switch to the other
    /// end's cap, then come back: every step carries the round, so the strip
    /// changes by its full section (plus the wall round) each time. Coming
    /// back used to fail — the pick point sat on the edge where the round
    /// meets the cap, the round won the nearest-face tie, the kernel refused
    /// ("not planar") and the mesh path left the round behind.
    func testRepeatedPushPullKeepsCarryingTheRound() throws {
        var body = try plateBody()
        let perMM = try stripSection(XCTUnwrap(body.brep)) + wallRound
        var capZ = [17.0, 42.0]          // the two strip end caps
        let normals: [Float] = [-1, 1]   // their outward normal z
        let steps: [(cap: Int, d: Double)] = [
            (0, -3), (0, 3), (0, -2), (0, 2), (0, -3), (1, -2), (1, 2), (0, 3), (0, -1)]
        for (i, step) in steps.enumerated() {
            let brep = try XCTUnwrap(body.brep)
            let cap = try XCTUnwrap(planarFaces(of: body).filter { face in
                face.normal.z * normals[step.cap] > 0.9999
                    && abs(KernelOps.faceCentroidPoint(face).z - capZ[step.cap]) < 0.01
                    && KernelOps.faceCentroidPoint(face).x < 4.5
            }.max { $0.triangles.count < $1.triangles.count },
            "step \(i): cap \(step.cap) at z \(capZ[step.cap])")
            let before = OCCTKernel.volume(brep)
            let moved = try OCCTKernel.pushPullResult(
                brep, face: cap, render: body.render, distance: step.d).get()
            XCTAssertEqual((OCCTKernel.volume(moved) - before) / step.d, perMM,
                           accuracy: 1e-3 * perMM, "step \(i)")
            XCTAssertEqual(OCCTKernel.faceTypeCounts(moved).cylindrical,
                           OCCTKernel.faceTypeCounts(brep).cylindrical, "step \(i)")
            var next = Body(id: body.id, name: "plate", transform: .identity, primitive: nil,
                            euclidMesh: Euclid.Mesh([]), revision: UInt64(i + 2))
            XCTAssertTrue(next.adoptBRep(moved))
            body = next
            capZ[step.cap] += step.d * Double(normals[step.cap])
        }
    }

    /// A block whose right wall leans in (the far face is not square to the
    /// top), rounded 1 mm along the top-right edge.
    private func leaningBlock(height: Double) throws -> BRepHandle {
        let top = 10 - 2 * height / 5          // the wall loses 2 mm per 5 mm up
        let block = try XCTUnwrap(OCCTKernel.extrudeShape(
            outerLoop: [SIMD2(0, 0), SIMD2(10, 0), SIMD2(top, height), SIMD2(0, height)],
            holes: [], zMin: 0, zMax: 10, origin: .zero,
            xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0), normal: SIMD3(0, 0, 1)))
        switch OCCTKernel.filletResult(
            block, at: [SIMD3(top, height, 5)], radius: 1,
            tolerance: OCCTKernel.matchTolerance(for: block)) {
        case let .success(h): return h
        case let .failure(e): XCTFail("fillet h=\(height): \(e)"); throw e
        }
    }

    /// The far face leans: the round is not carried (a push would leave part
    /// of the leaning wall standing past the moved face, with no single edge
    /// to round again). The plain push/pull applies — the top's own prism,
    /// the round left where it was.
    func testARoundOnALeaningWallIsNotCarried() throws {
        let rounded = try leaningBlock(height: 5)
        let body = try XCTUnwrap(STEPKit.body(from: rounded, name: "block", revision: 1))
        let topFace = try XCTUnwrap(planarFaces(of: body)
            .filter { $0.normal.y > 0.9999 && abs(KernelOps.faceCentroidPoint($0).y - 5) < 0.01 }
            .max { $0.triangles.count < $1.triangles.count })
        let area = MeasureKit.faceArea(body.render, triangles: topFace.triangles)
        let pulled = try OCCTKernel.pushPullResult(
            rounded, face: topFace, render: body.render, distance: 2).get()
        XCTAssertTrue(OCCTKernel.healthReport(for: pulled).isValid)
        XCTAssertEqual(OCCTKernel.volume(pulled) - OCCTKernel.volume(rounded), 2 * area,
                       accuracy: 0.02 * area)
    }

    /// Report: a rectangle sketched on top of an imported part, extruded with
    /// Auto, merged through the MESH (the part has no history), so the part
    /// lost its B-rep — the end cap then picked as a "curved face" running
    /// across the round and could not be pushed. The merge is exact now.
    func testAnExtrudeMergedIntoAnImportedPartKeepsItExact() throws {
        let plate = try plateBody()
        let top = SketchPlane(origin: SIMD3(0, 2.5, 0), xAxis: SIMD3(1, 0, 0),
                              yAxis: SIMD3(0, 0, -1))   // normal +Y
        let rect = Profile(loop: [SIMD2(1, -40), SIMD2(4, -40), SIMD2(4, -20), SIMD2(1, -20)],
                           kind: .polygonal, sourceEntityIDs: [])
        guard case let .cut(merged) = ExtrudeCutKit.cut(
            plate, outer: rect, holes: [], extras: [], plane: top,
            distance: 1, symmetric: false, kind: .union)
        else { return XCTFail("the union stays on the kernel") }
        let brep = try XCTUnwrap(merged.brep, "the merged part keeps its B-rep")
        XCTAssertEqual(OCCTKernel.volume(brep), OCCTKernel.volume(try XCTUnwrap(plate.brep)) + 60,
                       accuracy: 1e-3)
        XCTAssertNotNil(merged.render.kernelEdgeSegments, "its real edges still bound its faces")

        // The end cap still picks flat, and pushes with its round.
        let cap = try XCTUnwrap(planarFaces(of: merged).first { face in
            face.normal.z < -0.99
                && abs(KernelOps.faceCentroidPoint(face).z - 17) < 0.01
                && KernelOps.faceCentroidPoint(face).x < 4.5
        })
        let smooth = try XCTUnwrap(FaceTopology.smoothRegion(
            in: merged.render, seedTriangle: try XCTUnwrap(cap.triangles.first)))
        XCTAssertFalse(smooth.isCurved, "the cap is not a curved region")
        // The box starts at z 20, past the 3 mm the cap moves: the strip's
        // section there is the plate's own.
        let section = try stripSection(try XCTUnwrap(plate.brep))
        let pushed = try OCCTKernel.pushPullResult(
            brep, face: cap, render: merged.render, distance: -3).get()
        XCTAssertEqual(OCCTKernel.volume(brep) - OCCTKernel.volume(pushed), 3 * (section + wallRound),
                       accuracy: 1e-3 * section)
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

    /// Replay of a push whose face prism cannot be built (here a degenerate,
    /// zero-area outline) still rebuilds — with the half-space cut a design
    /// saved before the prism push was made with — instead of failing and
    /// taking every later feature down with it.
    func testReplayFallsBackToTheHalfSpaceCutWhenNoPrismBuilds() {
        let block = steppedBlock()
        let degenerate = PlanarFace(triangles: [], normal: SIMD3(0, 0, 1), origin: SIMD3(0, 0, 10),
                                    basisX: SIMD3(1, 0, 0), basisY: SIMD3(0, 1, 0),
                                    outline: [SIMD2(0, 0), SIMD2(5, 0), SIMD2(10, 0)], holes: [])
        let pushed = KernelOps.pushPullPlanarFace(mesh: block, face: degenerate, distance: -2)
        XCTAssertFalse(pushed.polygons.isEmpty, "the feature still builds")
        // The half-space at z = 8: 20 × 10 × 8.
        XCTAssertEqual(abs(pushed.signedVolume), 1600, accuracy: 1e-3)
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
