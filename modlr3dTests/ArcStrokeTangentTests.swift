//
//  ArcStrokeTangentTests.swift
//  modlr3dTests
//
//  Free arc strokes: one frozen start tangent, the end under the pen, and a
//  radius that changes continuously as the pen sweeps round.
//

import XCTest
import simd
@testable import modlr3d

final class ArcStrokeTangentTests: XCTestCase {

    func testInitialTangentUsesFirstSampleBeyondMinDistance() throws {
        let samples: [SIMD2<Double>] = [
            SIMD2(0, 0), SIMD2(0.1, 0), SIMD2(0.3, 0.01), SIMD2(1, 0.05), SIMD2(2, 1),
        ]
        let t = try XCTUnwrap(LineArcConstruction.initialStrokeTangent(samples: samples, minDistance: 0.5))
        let expected = simd_normalize(SIMD2<Double>(1, 0.05))
        XCTAssertEqual(t.x, expected.x, accuracy: 1e-12)
        XCTAssertEqual(t.y, expected.y, accuracy: 1e-12)
    }

    func testInitialTangentNilUntilStrokeTravelsFarEnough() {
        let samples: [SIMD2<Double>] = [SIMD2(0, 0), SIMD2(0.1, 0.1), SIMD2(0.2, 0.2)]
        XCTAssertNil(LineArcConstruction.initialStrokeTangent(samples: samples, minDistance: 0.5))
        XCTAssertNil(LineArcConstruction.initialStrokeTangent(samples: [], minDistance: 0.5))
    }

    /// Pen positions round a circle tangent to +X at the origin: every arc
    /// has the same radius (no jumps), ends exactly at the pen, and its sweep
    /// grows continuously from minor to major.
    func testPenAlongCircleGivesContinuousRadiusAndEndUnderPen() throws {
        let start = SIMD2<Double>(0, 0)
        let tangent = SIMD2<Double>(1, 0)
        let center = SIMD2<Double>(0, 5)
        var previousSweep = 0.0
        for degrees in stride(from: 10.0, through: 350.0, by: 5.0) {
            let theta = degrees * .pi / 180
            let pen = center + 5 * SIMD2(sin(theta), -cos(theta))
            let entity = try XCTUnwrap(LineArcConstruction.tangentArc(
                id: UUID(), from: start, tangent: tangent, to: pen))
            guard case let .arc(_, c, r, sa, ea) = entity else { return XCTFail("Expected arc at \(degrees)°") }
            XCTAssertEqual(r, 5, accuracy: 1e-9)
            XCTAssertEqual(simd_length(c - center), 0, accuracy: 1e-9)
            let a = SketchEntity.arcPoint(center: c, radius: r, angle: sa)
            let b = SketchEntity.arcPoint(center: c, radius: r, angle: ea)
            XCTAssertEqual(simd_length(a - start), 0, accuracy: 1e-9)
            XCTAssertEqual(simd_length(b - pen), 0, accuracy: 1e-9, "Arc end must sit under the pen")
            let sweep = SketchEntity.arcSweep(startAngle: sa, endAngle: ea)
            XCTAssertEqual(sweep, theta, accuracy: 1e-9)
            XCTAssertGreaterThan(sweep, previousSweep)
            previousSweep = sweep
        }
    }

    /// A slightly wobbly pen path: the radius moves in small steps only.
    func testWobblyPenPathHasNoRadiusJumps() throws {
        let tangent = SIMD2<Double>(1, 0)
        var previous: Double?
        for i in 10...170 {
            let theta = Double(i) * 2 * .pi / 180
            let radius = 8 + 0.02 * sin(Double(i))
            let pen = SIMD2<Double>(0, 8) + radius * SIMD2(sin(theta), -cos(theta))
            guard case let .arc(_, _, r, _, _)? = LineArcConstruction.tangentArc(
                id: UUID(), from: .zero, tangent: tangent, to: pen) else { continue }
            if let previous { XCTAssertLessThan(abs(r - previous), 0.5) }
            previous = r
        }
        XCTAssertNotNil(previous)
    }
}
