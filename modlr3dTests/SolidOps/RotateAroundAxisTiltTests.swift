//
//  RotateAroundAxisTiltTests.swift
//  modlr3dTests
//
//  Spec §7 Planar Face Tilt unit tests: edge-hinged box tilt (±30°), offset
//  axis tilt (5 mm above face, ±30°), cylinder rim tilt (25°), large downward
//  tilt boolean cut fallback (60°), |θ| >= 89° refusal, slanted-wall behaviour
//  (exact within range, refusal without mesh fallback when draft fails), and
//  world-to-local body transform handling.
//

import XCTest
import simd
@testable import modlr3d

final class RotateAroundAxisTiltTests: XCTestCase {

    /// Builds a `20 × 20 × 20` box spanning `x ∈ [0, 20], y ∈ [0, 20], z ∈ [0, 20]`.
    private func makeBox20() throws -> Body {
        let brep = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 20, depth: 20, height: 20),
            placement: Transform3D(translation: SIMD3(10, 10, 0))
        ))
        return try XCTUnwrap(STEPKit.body(from: brep, name: "Box20", revision: 1))
    }

    /// Builds a `r = 10, h = 20` cylinder standing on `Z = 0` centered at `(0, 0)`.
    private func makeCylinder10x20() throws -> Body {
        let brep = try XCTUnwrap(OCCTKernel.primitiveShape(
            .cylinder(radius: 10, height: 20),
            placement: .identity
        ))
        return try XCTUnwrap(STEPKit.body(from: brep, name: "Cyl10x20", revision: 1))
    }

    /// Extracts the planar face whose outward normal is `normal` and lies
    /// furthest along it (in body-local coordinates).
    private func planarFace(facing normal: SIMD3<Float>, of body: Body) throws -> PlanarFace {
        let mesh = body.render
        var best: (offset: Float, triangle: Int)?
        for t in 0..<mesh.triangleCount {
            let a = mesh.positions[Int(mesh.indices[3 * t])]
            let b = mesh.positions[Int(mesh.indices[3 * t + 1])]
            let c = mesh.positions[Int(mesh.indices[3 * t + 2])]
            let cross = simd_cross(b - a, c - a)
            let len = simd_length(cross)
            guard len > 1e-6 else { continue }
            let n = cross / len
            guard simd_dot(n, normal) > 0.999 else { continue }
            let offset = simd_dot(a, normal)
            if offset > (best?.offset ?? -.infinity) {
                best = (offset, t)
            }
        }
        let seed = try XCTUnwrap(best?.triangle, "no planar face facing \(normal)")
        return try XCTUnwrap(FaceTopology.planarFace(in: mesh, seedTriangle: seed))
    }

    private func assertExactSolid(
        _ result: RotateAroundAxisBuild.FaceTiltResult,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> BRepHandle {
        switch result {
        case .exact(let handle):
            let health = OCCTKernel.healthReport(for: handle)
            XCTAssertTrue(health.isValid, health.findingsSummary, file: file, line: line)
            return handle
        case .mesh(_, let warning):
            XCTFail("Expected exact solid, got mesh fallback (warning: \(warning ?? "nil"))", file: file, line: line)
            throw XCTSkip("Not an exact solid")
        case .failure(let message):
            XCTFail("Expected exact solid, got failure: \(message)", file: file, line: line)
            throw XCTSkip("Not an exact solid")
        }
    }

    /// Asserts that all 4 vertical walls of the `20×20×20` box kept their original planes.
    private func assertBox20WallsPreserved(
        _ handle: BRepHandle,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let faces = OCCTKernel.faceInfo(handle)
        let expectedWalls: [(normal: SIMD3<Double>, offset: Double)] = [
            (SIMD3(-1, 0, 0), 0),
            (SIMD3(1, 0, 0), 20),
            (SIMD3(0, -1, 0), 0),
            (SIMD3(0, 1, 0), 20),
        ]
        for wall in expectedWalls {
            let match = faces.first { info in
                guard case .planar? = info.signature?.kind else { return false }
                return simd_dot(info.normal, wall.normal) > 0.9999
            }
            XCTAssertNotNil(match, "Missing wall with normal \(wall.normal)", file: file, line: line)
            if let match {
                let offset = simd_dot(match.normal, match.centroid)
                XCTAssertEqual(offset, wall.offset, accuracy: 1e-5,
                               "Wall normal \(wall.normal) plane offset shifted", file: file, line: line)
            }
        }
    }

    // MARK: - §7 Box Edge Tilt (±30°)

    func testBoxEdgeTiltPlus30Degrees() throws {
        let box = try makeBox20()
        let top = try planarFace(facing: SIMD3(0, 0, 1), of: box)

        let result = RotateAroundAxisBuild.tiltFace(
            body: box,
            face: top,
            axisPoint: SIMD3(0, 0, 20),
            axisDirection: SIMD3(0, 1, 0),
            angleDegrees: 30
        )

        let handle = try assertExactSolid(result)
        let counts = OCCTKernel.faceTypeCounts(handle)
        XCTAssertEqual(counts.planar, 6)
        XCTAssertEqual(counts.cylindrical, 0)
        XCTAssertEqual(counts.other, 0)
        assertBox20WallsPreserved(handle)
        XCTAssertEqual(OCCTKernel.volume(handle), 5690.599, accuracy: 0.01)
    }

    func testBoxEdgeTiltMinus30Degrees() throws {
        let box = try makeBox20()
        let top = try planarFace(facing: SIMD3(0, 0, 1), of: box)

        let result = RotateAroundAxisBuild.tiltFace(
            body: box,
            face: top,
            axisPoint: SIMD3(0, 0, 20),
            axisDirection: SIMD3(0, 1, 0),
            angleDegrees: -30
        )

        let handle = try assertExactSolid(result)
        let counts = OCCTKernel.faceTypeCounts(handle)
        XCTAssertEqual(counts.planar, 6)
        XCTAssertEqual(counts.cylindrical, 0)
        XCTAssertEqual(counts.other, 0)
        assertBox20WallsPreserved(handle)
        XCTAssertEqual(OCCTKernel.volume(handle), 10309.401, accuracy: 0.01)
    }

    // MARK: - §7 Offset Axis (5 mm Above Face)

    func testBoxOffsetAxis5mmAboveFacePlusAndMinus30Degrees() throws {
        let box = try makeBox20()
        let top = try planarFace(facing: SIMD3(0, 0, 1), of: box)
        let axisPoint = SIMD3<Double>(0, 0, 25)
        let axisDirection = SIMD3<Double>(0, 1, 0)

        let plusHandle = try assertExactSolid(RotateAroundAxisBuild.tiltFace(
            body: box,
            face: top,
            axisPoint: axisPoint,
            axisDirection: axisDirection,
            angleDegrees: 30
        ))
        XCTAssertEqual(OCCTKernel.faceTypeCounts(plusHandle).planar, 6)
        assertBox20WallsPreserved(plusHandle)
        XCTAssertEqual(OCCTKernel.volume(plusHandle), 5381.198, accuracy: 0.01)

        let minusHandle = try assertExactSolid(RotateAroundAxisBuild.tiltFace(
            body: box,
            face: top,
            axisPoint: axisPoint,
            axisDirection: axisDirection,
            angleDegrees: -30
        ))
        XCTAssertEqual(OCCTKernel.faceTypeCounts(minusHandle).planar, 6)
        assertBox20WallsPreserved(minusHandle)
        XCTAssertEqual(OCCTKernel.volume(minusHandle), 10000.000, accuracy: 0.01)
    }

    // MARK: - §7 Cylinder Rim Tilt

    func testCylinderRimTilt25Degrees() throws {
        let cylinder = try makeCylinder10x20()
        let topCap = try planarFace(facing: SIMD3(0, 0, 1), of: cylinder)

        let result = RotateAroundAxisBuild.tiltFace(
            body: cylinder,
            face: topCap,
            axisPoint: SIMD3(-10, 0, 20),
            axisDirection: SIMD3(0, 1, 0),
            angleDegrees: 25
        )

        let handle = try assertExactSolid(result)
        let counts = OCCTKernel.faceTypeCounts(handle)
        XCTAssertEqual(counts.planar, 2)
        XCTAssertGreaterThanOrEqual(counts.cylindrical, 1)
        XCTAssertEqual(counts.other, 0)
        XCTAssertEqual(OCCTKernel.volume(handle), 4818.237, accuracy: 0.01)
    }

    // MARK: - §7 Large Downward Tilt Boolean Cut Fallback (60°)

    func testBox60DegreesUsesBooleanCutFallback() throws {
        let box = try makeBox20()
        let brep = try XCTUnwrap(box.brep)
        let top = try planarFace(facing: SIMD3(0, 0, 1), of: box)
        let pointOnFace = try XCTUnwrap(OCCTKernel.interiorPoint(of: top.triangles, in: box.render))

        // Confirm draftResult itself fails once the far wall vanishes.
        let hinge = RotateAroundAxisBuild.tiltHinge(
            axisPoint: SIMD3(0, 0, 20),
            axisDirection: SIMD3(0, 1, 0),
            faceOrigin: top.origin,
            faceNormal: SIMD3(0, 0, 1),
            angleDegrees: 60
        )
        if case .success = OCCTKernel.draftResult(
            brep,
            facesAt: [pointOnFace],
            degrees: 60,
            neutralOrigin: hinge.origin,
            neutralNormal: hinge.normal,
            tolerance: OCCTKernel.matchTolerance(for: brep)
        ) {
            XCTFail("Expected draftResult to fail at 60° when the far wall vanishes")
        }

        let result = RotateAroundAxisBuild.tiltFace(
            body: box,
            face: top,
            axisPoint: SIMD3(0, 0, 20),
            axisDirection: SIMD3(0, 1, 0),
            angleDegrees: 60
        )

        let handle = try assertExactSolid(result)
        let counts = OCCTKernel.faceTypeCounts(handle)
        XCTAssertEqual(counts.planar, 5)
        XCTAssertEqual(counts.other, 0)
        XCTAssertEqual(OCCTKernel.volume(handle), 2309.401, accuracy: 0.01)
    }

    // MARK: - §7 Angle Limit Refusal (|θ| >= 89°)

    func testRefusesAnglesAtOrPast89Degrees() throws {
        let box = try makeBox20()
        let top = try planarFace(facing: SIMD3(0, 0, 1), of: box)
        let expectedMessage = L("That angle would turn the face past its walls. Use a smaller angle.")

        for angle in [89.0, -89.0, 90.0, -90.0, 135.0] {
            let result = RotateAroundAxisBuild.tiltFace(
                body: box,
                face: top,
                axisPoint: SIMD3(0, 0, 20),
                axisDirection: SIMD3(0, 1, 0),
                angleDegrees: angle
            )
            guard case .failure(let message) = result else {
                XCTFail("Expected refusal at \(angle)°")
                continue
            }
            XCTAssertEqual(message, expectedMessage, "Unexpected refusal message at \(angle)°")
        }
    }

    // MARK: - §7 Slanted Walls

    func testSlantedWallsExactSucceedsInRangeAndRefusesWithoutMeshFallbackOnFailure() throws {
        let box = try makeBox20()
        let boxBrep = try XCTUnwrap(box.brep)
        let wallPoints = [
            SIMD3<Double>(0, 10, 10),
            SIMD3<Double>(20, 10, 10),
            SIMD3<Double>(10, 0, 10),
            SIMD3<Double>(10, 20, 10),
        ]
        let frustumBrep = try OCCTKernel.draftResult(
            boxBrep,
            facesAt: wallPoints,
            degrees: 10,
            neutralOrigin: .zero,
            neutralNormal: SIMD3(0, 0, 1),
            tolerance: OCCTKernel.matchTolerance(for: boxBrep)
        ).get()
        var frustum = try XCTUnwrap(STEPKit.body(from: frustumBrep, name: "Frustum", revision: 1))
        let top = try planarFace(facing: SIMD3(0, 0, 1), of: frustum)

        XCTAssertFalse(
            RotateAroundAxisBuild.allNeighbourWallsPerpendicular(
                to: top,
                in: frustum.render,
                brep: frustum.brep
            ),
            "Slanted frustum walls must not be treated as perpendicular"
        )

        let topMinX = 20.0 * tan(10.0 * .pi / 180.0)
        // Within range: exact draft succeeds on slanted walls.
        let inRange = RotateAroundAxisBuild.tiltFace(
            body: frustum,
            face: top,
            axisPoint: SIMD3(topMinX, 0, 20),
            axisDirection: SIMD3(0, 1, 0),
            angleDegrees: 15
        )
        let inRangeHandle = try assertExactSolid(inRange)
        XCTAssertEqual(OCCTKernel.faceTypeCounts(inRangeHandle).planar, 6)

        // Past the walls: draft fails, and must refuse rather than using boolean cut or mesh fallback.
        let outOfRange = RotateAroundAxisBuild.tiltFace(
            body: frustum,
            face: top,
            axisPoint: SIMD3(topMinX, 0, 20),
            axisDirection: SIMD3(0, 1, 0),
            angleDegrees: 75
        )
        guard case .failure = outOfRange else {
            return XCTFail("Expected refusal when draft fails on slanted walls; got \(outOfRange)")
        }

        // Mesh-only slanted frustum must also refuse (KernelOps.draftFace is invalid on slanted walls).
        frustum.brep = nil
        let meshOnlyResult = RotateAroundAxisBuild.tiltFace(
            body: frustum,
            face: top,
            axisPoint: SIMD3(topMinX, 0, 20),
            axisDirection: SIMD3(0, 1, 0),
            angleDegrees: 15
        )
        guard case .failure = meshOnlyResult else {
            return XCTFail("Expected refusal for mesh-only slanted walls; got \(meshOnlyResult)")
        }
    }

    // MARK: - Helpers & Body Transform

    func testIsTiltTiltHingeAndPerpendicularChecks() throws {
        XCTAssertTrue(RotateAroundAxisBuild.isTilt(
            axisDirection: SIMD3(0, 1, 0),
            faceNormal: SIMD3(0, 0, 1)
        ))
        XCTAssertFalse(RotateAroundAxisBuild.isTilt(
            axisDirection: SIMD3(0, 0, 1),
            faceNormal: SIMD3(0, 0, 1)
        ))
        XCTAssertFalse(RotateAroundAxisBuild.isTilt(
            axisDirection: simd_normalize(SIMD3(0, 1, 0.01)),
            faceNormal: SIMD3(0, 0, 1)
        ))

        let onFaceHinge = RotateAroundAxisBuild.tiltHinge(
            axisPoint: SIMD3(0, 0, 20),
            axisDirection: SIMD3(0, 1, 0),
            faceOrigin: SIMD3(10, 10, 20),
            faceNormal: SIMD3(0, 0, 1),
            angleDegrees: 30
        )
        XCTAssertEqual(onFaceHinge.origin.x, 0, accuracy: 1e-9)
        XCTAssertEqual(onFaceHinge.origin.y, 0, accuracy: 1e-9)
        XCTAssertEqual(onFaceHinge.origin.z, 20, accuracy: 1e-9)
        XCTAssertEqual(simd_length(onFaceHinge.normal - SIMD3(1, 0, 0)), 0, accuracy: 1e-9)

        let box = try makeBox20()
        let boxTop = try planarFace(facing: SIMD3(0, 0, 1), of: box)
        XCTAssertTrue(RotateAroundAxisBuild.allNeighbourWallsPerpendicular(
            to: boxTop, in: box.render, brep: box.brep
        ))

        let cyl = try makeCylinder10x20()
        let cylTop = try planarFace(facing: SIMD3(0, 0, 1), of: cyl)
        XCTAssertTrue(RotateAroundAxisBuild.allNeighbourWallsPerpendicular(
            to: cylTop, in: cyl.render, brep: cyl.brep
        ))
    }

    func testWorldAxisTransformsIntoBodyLocalSpace() throws {
        var box = try makeBox20()
        // Rotate local box +90° around Z and translate by (50, 10, -5).
        // Local (0, 0, 20) -> world (50, 10, 15); local +Y -> world -X.
        box.transform = Transform3D(
            translation: SIMD3(50, 10, -5),
            rotation: simd_quatd(angle: .pi / 2, axis: SIMD3(0, 0, 1)),
            scale: 1
        )
        let top = try planarFace(facing: SIMD3(0, 0, 1), of: box)
        let worldAxisPoint = box.transform.applying(to: SIMD3(0, 0, 20))
        let worldAxisDir = box.transform.rotation.act(SIMD3(0, 1, 0))

        let handle = try assertExactSolid(RotateAroundAxisBuild.tiltFace(
            body: box,
            face: top,
            axisPoint: worldAxisPoint,
            axisDirection: worldAxisDir,
            angleDegrees: 30
        ))
        XCTAssertEqual(OCCTKernel.volume(handle), 5690.599, accuracy: 0.01)
    }
}
