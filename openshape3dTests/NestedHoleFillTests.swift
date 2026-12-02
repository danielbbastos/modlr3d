//
//  NestedHoleFillTests.swift
//  openshape3dTests
//
//  Concentric shapes: a region's holes are only the shapes DIRECTLY inside
//  it. A shape nested inside one of those holes is a region of its own, not
//  a second hole — passing it as one made the triangulator emit stray
//  triangles that overlapped other fills (a lighter wedge on screen).
//

import XCTest
import simd
@testable import openshape3d

final class NestedHoleFillTests: XCTestCase {

    private func area(_ triangles: [SIMD3<Float>]) -> Double {
        stride(from: 0, to: triangles.count - 2, by: 3).reduce(0) { sum, i in
            let a = SIMD3<Double>(triangles[i]), b = SIMD3<Double>(triangles[i + 1]),
                c = SIMD3<Double>(triangles[i + 2])
            return sum + simd_length(simd_cross(b - a, c - a)) / 2
        }
    }

    func testConcentricCirclesFillEachRingOnce() throws {
        let sketch = Sketch(plane: .ground, entities: [
            .circle(id: UUID(), center: .zero, radius: 30),
            .circle(id: UUID(), center: .zero, radius: 20),
            .circle(id: UUID(), center: .zero, radius: 10)])
        let profiles = ProfileDetector.detectProfiles(in: sketch)
        XCTAssertEqual(profiles.count, 3)
        let outer = try XCTUnwrap(profiles.max { abs($0.area) < abs($1.area) })
        let holes = ProfileDetector.holes(of: outer, among: profiles)
        XCTAssertEqual(holes.count, 1, "only the middle circle is a hole of the outer ring")

        // Every region's fill, summed, covers the outer disc exactly once.
        var total = 0.0
        for profile in profiles {
            total += area(SketchTessellator.fillTriangles(
                for: profile, holes: ProfileDetector.holes(of: profile, among: profiles), on: .ground))
        }
        XCTAssertEqual(total, abs(outer.area), accuracy: abs(outer.area) * 0.01,
                       "no region is filled twice")
    }
}
