//
//  ConstructionAxisFitTests.swift
//  modlr3dTests
//
//  Axis of Cylinder/Cone fitted from surface samples: cones of any
//  steepness and cylinders, whole or partial, centred on the samples'
//  extent; spheres, tori and flat faces have no axis.
//

import XCTest
import simd
@testable import modlr3d

final class ConstructionAxisFitTests: XCTestCase {

    private let apex = SIMD3<Double>(3, -2, 5)
    private let axis = simd_normalize(SIMD3<Double>(1, 2, -0.5))

    private func basis(_ a: SIMD3<Double>) -> (SIMD3<Double>, SIMD3<Double>) {
        let helper = abs(a.x) < 0.9 ? SIMD3<Double>(1, 0, 0) : SIMD3<Double>(0, 1, 0)
        let u = simd_normalize(simd_cross(a, helper))
        return (u, simd_cross(a, u))
    }

    /// Points and outward normals on a cone of `semiAngle` (radians) about
    /// `axis` from `apex`, heights `h0…h1`, angles `0…sweep`.
    private func coneSamples(semiAngle: Double, h0: Double, h1: Double, sweep: Double = 2 * .pi)
        -> (points: [SIMD3<Double>], normals: [SIMD3<Double>]) {
        let (u, v) = basis(axis)
        var points: [SIMD3<Double>] = [], normals: [SIMD3<Double>] = []
        for i in 0..<24 {
            let theta = sweep * Double(i) / 24
            let radial = u * cos(theta) + v * sin(theta)
            for j in 0...4 {
                let h = h0 + (h1 - h0) * Double(j) / 4
                points.append(apex + axis * h + radial * (h * tan(semiAngle)))
                normals.append(radial * cos(semiAngle) - axis * sin(semiAngle))
            }
        }
        return (points, normals)
    }

    private func assertOnKnownAxis(_ fitted: ConstructionAxis?, midHeight: Double,
                                   file: StaticString = #filePath, line: UInt = #line) throws {
        let fitted = try XCTUnwrap(fitted, file: file, line: line)
        XCTAssertGreaterThan(abs(simd_dot(fitted.direction, axis)), 1 - 1e-6, "direction", file: file, line: line)
        let expected = apex + axis * midHeight
        XCTAssertLessThan(simd_length(fitted.origin - expected), 1e-5,
                          "centred on the extent, not the apex: \(fitted.origin) vs \(expected)",
                          file: file, line: line)
    }

    func testConesOfEverySteepness() throws {
        for degrees in [3.0, 10, 30, 45, 60, 80] {
            let s = coneSamples(semiAngle: degrees * .pi / 180, h0: 4, h1: 12)
            try assertOnKnownAxis(ConstructionAxisKit.axisOfRevolution(points: s.points, normals: s.normals),
                                  midHeight: 8)
        }
    }

    func testAPartialConeStillFits() throws {
        let s = coneSamples(semiAngle: 0.6, h0: 2, h1: 6, sweep: .pi / 2)
        try assertOnKnownAxis(ConstructionAxisKit.axisOfRevolution(points: s.points, normals: s.normals),
                              midHeight: 4)
    }

    func testACylinderAndAPartialOne() throws {
        let (u, v) = basis(axis)
        for sweep in [2 * Double.pi, .pi / 2] {
            var points: [SIMD3<Double>] = [], normals: [SIMD3<Double>] = []
            for i in 0..<16 {
                let theta = sweep * Double(i) / 16
                let radial = u * cos(theta) + v * sin(theta)
                for h in [1.0, 5.0, 9.0] {
                    points.append(apex + axis * h + radial * 7)
                    normals.append(radial)
                }
            }
            let fitted = try XCTUnwrap(ConstructionAxisKit.axisOfRevolution(points: points, normals: normals))
            XCTAssertGreaterThan(abs(simd_dot(fitted.direction, axis)), 1 - 1e-6)
            XCTAssertLessThan(simd_length(fitted.origin - (apex + axis * 5)), 1e-5)
            for p in points { XCTAssertEqual(fitted.distance(to: p), 7, accuracy: 1e-6) }
        }
    }

    func testSphereTorusAndFlatAreRejected() {
        let centre = SIMD3<Double>(1, 2, 3)
        var sphere: (p: [SIMD3<Double>], n: [SIMD3<Double>]) = ([], [])
        for i in 0..<12 {
            for j in 1..<8 {
                let theta = Double(i) / 12 * 2 * .pi, phi = Double(j) / 8 * .pi
                let n = SIMD3(sin(phi) * cos(theta), cos(phi), sin(phi) * sin(theta))
                sphere.p.append(centre + n * 5)
                sphere.n.append(n)
            }
        }
        XCTAssertNil(ConstructionAxisKit.axisOfRevolution(points: sphere.p, normals: sphere.n), "sphere")

        var torus: (p: [SIMD3<Double>], n: [SIMD3<Double>]) = ([], [])
        for i in 0..<16 {
            for j in 0..<8 {
                let theta = Double(i) / 16 * 2 * .pi, phi = Double(j) / 8 * 2 * .pi
                let radial = SIMD3(cos(theta), 0, sin(theta))
                let n = radial * cos(phi) + SIMD3(0, 1, 0) * sin(phi)
                torus.p.append(centre + radial * 10 + n * 2)
                torus.n.append(n)
            }
        }
        XCTAssertNil(ConstructionAxisKit.axisOfRevolution(points: torus.p, normals: torus.n), "torus")

        let flat = (0..<12).map { SIMD3<Double>(Double($0 % 4), 0, Double($0 / 4)) }
        XCTAssertNil(ConstructionAxisKit.axisOfRevolution(
            points: flat, normals: Array(repeating: SIMD3(0, 1, 0), count: flat.count)), "flat")
    }

    func testSymmetricEigenSortsAndSolves() throws {
        let m = simd_double3x3(rows: [SIMD3(4, 1, 2), SIMD3(1, 3, 0.5), SIMD3(2, 0.5, 1)])
        let eigen = try XCTUnwrap(ConstructionAxisKit.symmetricEigen(m))
        XCTAssertLessThanOrEqual(eigen.values.x, eigen.values.y)
        XCTAssertLessThanOrEqual(eigen.values.y, eigen.values.z)
        for (value, vector) in [(eigen.values.x, eigen.vectors.0), (eigen.values.y, eigen.vectors.1),
                                (eigen.values.z, eigen.vectors.2)] {
            XCTAssertLessThan(simd_length(m * vector - vector * value), 1e-9)
        }
    }
}
