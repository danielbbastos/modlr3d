//
//  RotateAroundAxisTwistTests.swift
//  modlr3dTests
//
//  Pure-value kernel tests verifying exact ruled walls when twisting planar
//  faces about an axis crossing the face plane (box and cylinder table from
//  the Rotate Around Axis spec, plus hole cuts, face order, and default pivot).
//

import XCTest
import simd
@testable import modlr3d

final class RotateAroundAxisTwistTests: XCTestCase {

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

    private func topFace(of body: Body) throws -> PlanarFace {
        let mesh = body.render
        let normal = SIMD3<Float>(0, 0, 1)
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
        let seed = try XCTUnwrap(best?.triangle, "no top planar face")
        return try XCTUnwrap(FaceTopology.planarFace(in: mesh, seedTriangle: seed))
    }

    private func expectedTwistedVolume(_ v0: Double, degrees: Double) -> Double {
        let rad = degrees * .pi / 180.0
        return v0 * (1.0 - (1.0 - cos(rad)) / 3.0)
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

    func testCubeTopTwistedAboutVerticalEdge45_120_170() throws {
        let body = try makeBox20()
        let face = try topFace(of: body)
        let originalFaceCount = OCCTKernel.faceInfo(try XCTUnwrap(body.brep)).count
        let v0 = 20.0 * 20.0 * 20.0

        let cases: [(angle: Double, volume: Double)] = [
            (45, 7218.951),
            (120, 4000.000),
            (170, 2707.179),
        ]

        for entry in cases {
            let result = RotateAroundAxisBuild.rotateFace(
                body: body,
                face: face,
                axisPoint: SIMD3(0, 0, 0),
                axisDirection: SIMD3(0, 0, 1),
                angleDegrees: entry.angle
            )
            let handle = try assertExactSolid(result)
            XCTAssertEqual(
                OCCTKernel.faceInfo(handle).count,
                originalFaceCount,
                "Face count/order must be preserved at \(entry.angle)°"
            )
            let volume = OCCTKernel.volume(handle)
            XCTAssertEqual(volume, entry.volume, accuracy: 0.5, "Volume mismatch at \(entry.angle)°")
            XCTAssertEqual(
                volume,
                expectedTwistedVolume(v0, degrees: entry.angle),
                accuracy: 0.5,
                "Formula mismatch at \(entry.angle)°"
            )
        }
    }

    func testCylinderCapTurnedAboutRimLine65_110() throws {
        let body = try makeCylinder10x20()
        let face = try topFace(of: body)
        let originalFaceCount = OCCTKernel.faceInfo(try XCTUnwrap(body.brep)).count
        let v0 = Double.pi * 10.0 * 10.0 * 20.0

        let cases: [(angle: Double, volume: Double)] = [
            (65, 5073.920),
            (110, 3472.465),
        ]

        for entry in cases {
            let result = RotateAroundAxisBuild.rotateFace(
                body: body,
                face: face,
                axisPoint: SIMD3(10, 0, 0),
                axisDirection: SIMD3(0, 0, 1),
                angleDegrees: entry.angle
            )
            let handle = try assertExactSolid(result)
            XCTAssertEqual(
                OCCTKernel.faceInfo(handle).count,
                originalFaceCount,
                "Face count must be preserved for cylinder at \(entry.angle)°"
            )
            let volume = OCCTKernel.volume(handle)
            XCTAssertEqual(volume, entry.volume, accuracy: 1.0, "Cylinder volume mismatch at \(entry.angle)°")
            XCTAssertEqual(
                volume,
                expectedTwistedVolume(v0, degrees: entry.angle),
                accuracy: 1.0,
                "Cylinder formula mismatch at \(entry.angle)°"
            )
        }
    }

    func testHoleCutThroughTwistedCubeRemainsValidExactSolid() throws {
        let body = try makeBox20()
        let face = try topFace(of: body)
        let twisted = try assertExactSolid(RotateAroundAxisBuild.rotateFace(
            body: body,
            face: face,
            axisPoint: SIMD3(0, 0, 0),
            axisDirection: SIMD3(0, 0, 1),
            angleDegrees: 45
        ))

        let cutter = try XCTUnwrap(OCCTKernel.primitiveShape(
            .cylinder(radius: 3, height: 40),
            placement: Transform3D(translation: SIMD3(10, 10, -10))
        ))
        let cut = try OCCTKernel.booleanResult(
            twisted,
            cutter,
            op: OCCTKernel.booleanOp(.subtract)
        ).get().handle
        let health = OCCTKernel.healthReport(for: cut)
        XCTAssertTrue(health.isValid, health.findingsSummary)
        XCTAssertLessThan(OCCTKernel.volume(cut), OCCTKernel.volume(twisted) - 100)
    }

    func testDefaultPivotMatchesFaceCentroid() throws {
        let body = try makeBox20()
        let brep = try XCTUnwrap(body.brep)
        let face = try topFace(of: body)
        let centroid = KernelOps.faceCentroidPoint(face)

        let withDefault = try OCCTKernel.faceDeformResult(
            brep,
            face: face,
            deform: .rotate(angle: 30 * .pi / 180, axis: SIMD3(0, 0, 1))
        ).get()
        let withExplicit = try OCCTKernel.faceDeformResult(
            brep,
            face: face,
            deform: .rotate(angle: 30 * .pi / 180, axis: SIMD3(0, 0, 1)),
            pivot: centroid
        ).get()

        XCTAssertEqual(
            OCCTKernel.volume(withDefault),
            OCCTKernel.volume(withExplicit),
            accuracy: 1e-3
        )
    }
}
