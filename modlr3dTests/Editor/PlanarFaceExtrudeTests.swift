import XCTest
import Euclid
import simd
@testable import modlr3d

final class PlanarFaceExtrudeTests: XCTestCase {

    private func ellipseLoop(rx: Double, ry: Double, count: Int = 48) -> [SIMD2<Double>] {
        (0..<count).map { i in
            let a = Double(i) / Double(count) * 2.0 * Double.pi
            return SIMD2(cos(a) * rx, sin(a) * ry)
        }
    }

    func testFilletedEllipticalFaceExtrudesSmoothAnalyticWallAndBooleansCleanly() throws {
        let loop = ellipseLoop(rx: 10, ry: 6)
        let conic = OCCTKernel.ConicSpec(
            center: .zero, radiusX: 10, radiusY: 6, rotation: 0
        )
        let base = try XCTUnwrap(OCCTKernel.extrudeShape(
            outerLoop: loop,
            outerConic: conic,
            holes: [],
            zMin: 0,
            zMax: 10,
            origin: .zero,
            xAxis: SIMD3(1, 0, 0),
            yAxis: SIMD3(0, 0, 1),
            normal: SIMD3(0, 1, 0)
        ))

        let topEdges = OCCTKernel.edgeMidpoints(base).filter { abs($0.value.y - 10.0) < 0.05 }
        XCTAssertFalse(topEdges.isEmpty)
        let filleted = try OCCTKernel.filletResult(
            base, edgeIndices: Array(topEdges.keys), radius: 1.0
        ).get()
        let beforeVolume = OCCTKernel.volume(filleted)

        // Top planar face after R1 fillet is at y = 10, centered at (0, 10, 0).
        let topPoint = SIMD3<Double>(0, 10, 0)
        let topNormal = SIMD3<Double>(0, 1, 0)
        let tol = OCCTKernel.matchTolerance(for: filleted)

        // Pull +5
        let pullZ = OCCTKernel.extrudeZRange(distance: 5, symmetric: false, cut: false)
        let pullPrism = try XCTUnwrap(OCCTKernel.extrudePlanarFace(
            filleted,
            at: topPoint,
            tolerance: tol,
            normal: topNormal,
            zMin: pullZ.zMin,
            zMax: pullZ.zMax
        ))
        let pullCounts = OCCTKernel.faceTypeCounts(pullPrism)
        let pullTotalFaces = pullCounts.planar + pullCounts.cylindrical + pullCounts.other
        XCTAssertEqual(pullCounts.planar, 2, "expected only top and bottom planar caps")
        XCTAssertLessThanOrEqual(pullTotalFaces, 4, "expected smooth analytic wall, not faceted strips")
        XCTAssertTrue(OCCTKernel.healthReport(for: pullPrism).isValid)

        let pullPrismVol = OCCTKernel.volume(pullPrism)
        let faceArea = pullPrismVol / 5.0
        // Inner parallel curve of an (a=10, b=6) ellipse at r=1 has Steiner
        // area Area(E) - L(E)*1 + pi*1^2 (~140.58 mm^2), slightly less than pi*9*5.
        XCTAssertEqual(faceArea, 140.583, accuracy: 0.05)

        let unioned = try OCCTKernel.booleanResult(
            filleted, pullPrism, op: OCCTKernel.booleanOp(.union)
        ).get()
        XCTAssertTrue(OCCTKernel.healthReport(for: unioned.handle).isValid)
        XCTAssertEqual(OCCTKernel.volume(unioned.handle), beforeVolume + pullPrismVol, accuracy: 0.25)

        // Cut -3
        let cutZ = OCCTKernel.extrudeZRange(distance: -3, symmetric: false, cut: true)
        let cutPrism = try XCTUnwrap(OCCTKernel.extrudePlanarFace(
            filleted,
            at: topPoint,
            tolerance: tol,
            normal: topNormal,
            zMin: cutZ.zMin,
            zMax: cutZ.zMax
        ))
        let cutCounts = OCCTKernel.faceTypeCounts(cutPrism)
        let cutTotalFaces = cutCounts.planar + cutCounts.cylindrical + cutCounts.other
        XCTAssertEqual(cutCounts.planar, 2)
        XCTAssertLessThanOrEqual(cutTotalFaces, 4)
        XCTAssertTrue(OCCTKernel.healthReport(for: cutPrism).isValid)
        XCTAssertEqual(
            OCCTKernel.volume(cutPrism),
            faceArea * (3.0 + OCCTKernel.cutStartOvershoot),
            accuracy: 0.25
        )

        let subtracted = try OCCTKernel.booleanResult(
            filleted, cutPrism, op: OCCTKernel.booleanOp(.subtract)
        ).get()
        XCTAssertTrue(OCCTKernel.healthReport(for: subtracted.handle).isValid)
        XCTAssertEqual(OCCTKernel.volume(subtracted.handle), beforeVolume - faceArea * 3.0, accuracy: 0.25)
    }

    @MainActor
    func testFacePrismPreviewUsesAnalyticFaceExtrudeWhenSamplePointProvided() throws {
        let loop = ellipseLoop(rx: 10, ry: 6)
        let conic = OCCTKernel.ConicSpec(
            center: .zero, radiusX: 10, radiusY: 6, rotation: 0
        )
        let base = try XCTUnwrap(OCCTKernel.extrudeShape(
            outerLoop: loop, outerConic: conic, holes: [],
            zMin: 0, zMax: 10,
            origin: .zero, xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 0, 1), normal: SIMD3(0, 1, 0)
        ))
        let topEdges = OCCTKernel.edgeMidpoints(base).filter { abs($0.value.y - 10.0) < 0.05 }
        let filleted = try OCCTKernel.filletResult(base, edgeIndices: Array(topEdges.keys), radius: 1.0).get()
        var body = Body(name: "Ellipse", euclidMesh: Euclid.Mesh([]), revision: 1)
        XCTAssertTrue(body.adoptBRep(filleted))

        let plane = SketchPlane(origin: SIMD3(0, 10, 0), xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 0, 1))
        let innerLoop = ellipseLoop(rx: 9, ry: 5)
        let inputs = EditorViewModel.FacePreviewInputs(
            source: body,
            distance: 5,
            isOffsetFace: false,
            op: .prism(
                outer: innerLoop,
                conic: nil,
                segments: [],
                holes: [],
                plane: plane,
                zMin: 0,
                zMax: 5,
                booleanOp: OCCTKernel.booleanOp(.union),
                faceSamplePoint: SIMD3(0, 10, 0)
            ),
            isPrism: true,
            skipValidation: false
        )
        let preview = try EditorViewModel.buildFacePreview(
            inputs, id: body.id, revision: 2, forCommit: true
        ).get()
        let previewBrep = try XCTUnwrap(preview.brep)
        let counts = OCCTKernel.faceTypeCounts(previewBrep)
        let total = counts.planar + counts.cylindrical + counts.other
        XCTAssertLessThan(total, 12, "preview should keep smooth analytic walls instead of 48+ faceted strips")
    }
}
