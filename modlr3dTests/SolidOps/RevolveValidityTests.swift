//
//  RevolveValidityTests.swift
//  modlr3dTests
//
//  Pure 2D check that a lifted revolve does not run into itself.
//

import XCTest
import simd
@testable import modlr3d

final class RevolveValidityTests: XCTestCase {

    /// Circle of diameter 100 in (radius, height), 200 points.
    private let circle: [SIMD2<Double>] = (0..<200).map { i in
        let a = Double(i) / 200 * 2 * .pi
        return SIMD2(200, 0) + 50 * SIMD2(cos(a), sin(a))
    }

    private func check(_ outer: [SIMD2<Double>], _ angle: Double, _ elevation: Double,
                       holes: [[SIMD2<Double>]] = []) -> RevolveValidity.Verdict {
        RevolveValidity.check(outer: outer, holes: holes, angleDegrees: angle, elevation: elevation)
    }

    func testCirclePitchAgainstDiameter() {
        XCTAssertEqual(check(circle, 360, 99), .selfOverlap)
        XCTAssertEqual(check(circle, 360, 101), .valid)
        XCTAssertEqual(check(circle, 630, 180), .valid, "pitch 102.9")
        XCTAssertEqual(check(circle, 650, 180), .selfOverlap, "pitch 99.7")
        XCTAssertEqual(check(circle, 515, 110), .selfOverlap)
        XCTAssertEqual(check(circle, 359, 10), .valid, "less than a turn never meets itself")
    }

    func testTouchingCountsAsOverlap() {
        let square = [SIMD2(10.0, 0), SIMD2(20, 0), SIMD2(20, 10), SIMD2(10, 10)]
        XCTAssertEqual(check(square, 360, 10), .selfOverlap)
        XCTAssertEqual(check(square, 360, 10.01), .valid)
    }

    func testSignsDoNotMatter() {
        for (a, e) in [(360.0, 99.0), (-360, 99), (360, -99), (-360, -99)] {
            XCTAssertEqual(check(circle, a, e), .selfOverlap)
        }
        for (a, e) in [(630.0, 180.0), (-630, 180), (630, -180), (-630, -180)] {
            XCTAssertEqual(check(circle, a, e), .valid)
        }
    }

    func testConcaveSectionNestsInItself() {
        // A chevron with vertical thickness 2 and height 12: a copy lifted 5
        // sits in its notch without touching; lifted 2 it touches.
        let chevron = [SIMD2(10.0, 0), SIMD2(20, 10), SIMD2(30, 0), SIMD2(30, 2), SIMD2(20, 12), SIMD2(10, 2)]
        XCTAssertEqual(check(chevron, 720, 10), .valid, "pitch 5, two turns")
        XCTAssertEqual(check(chevron, 360, 2), .selfOverlap, "touching")
        XCTAssertEqual(check(chevron, 360, 1), .selfOverlap)
    }

    func testCopyContainedWithoutBoundaryContact() {
        // A copy lifted into a region with no edge crossings still overlaps:
        // a tall section whose lifted copy is far inside it is impossible for
        // a pure shift, so check the material test with a hole: the copy of
        // a ring lifted by less than its wall still crosses edges.
        let outer = [SIMD2(10.0, 0), SIMD2(50, 0), SIMD2(50, 40), SIMD2(10, 40)]
        let hole = [SIMD2(20.0, 10), SIMD2(40, 10), SIMD2(40, 30), SIMD2(20, 30)]
        XCTAssertEqual(check(outer, 360, 5, holes: [hole]), .selfOverlap)
        XCTAssertEqual(check(outer, 360, 41, holes: [hole]), .valid)
    }

    func testZeroAngleAndTurnLimit() {
        XCTAssertEqual(check(circle, 0, 0), .zeroAngle)
        XCTAssertEqual(check(circle, 0, 50), .zeroAngle)
        XCTAssertEqual(check(circle, .nan, 0), .zeroAngle)
        XCTAssertEqual(check(circle, 400, 0), .tooMuchTurnWithoutElevation)
        XCTAssertEqual(check(circle, -400, 0), .tooMuchTurnWithoutElevation)
        XCTAssertEqual(check(circle, 360, 0), .valid)
        XCTAssertEqual(check(circle, -360, 0), .valid)
    }

    func testTimingFor200PointSection() {
        let clock = ContinuousClock()
        var verdict = RevolveValidity.Verdict.valid
        let time = clock.measure {
            for _ in 0..<20 { verdict = check(circle, 1800, 600) }
        }
        print("RevolveValidity timing: 200-point section, 5 turns, \(time / 20) per check")
        XCTAssertEqual(verdict, .valid)
    }

    // MARK: Plans from real sketch profiles

    private let plane = SketchPlane(origin: .zero, xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0))

    private func plan(_ entities: [SketchEntity]) throws -> ApproximateRevolve.Plan {
        let sketch = Sketch(id: SketchID(), plane: plane, entities: entities)
        let all = ProfileDetector.detectProfiles(in: sketch)
        let outer = try XCTUnwrap(all.max(by: { abs($0.area) < abs($1.area) }))
        return try XCTUnwrap(ApproximateRevolve.plan(
            profile: outer, holes: ProfileDetector.holes(of: outer, among: all), plane: plane,
            axis: RevolveAxis(point: .zero, direction: SIMD2(0, 1))))
    }

    private func height(_ points: [SIMD2<Double>]) -> Double {
        (points.map(\.y).max() ?? 0) - (points.map(\.y).min() ?? 0)
    }

    func testTouchingTheAxisIsRefusedOnlyWithElevation() throws {
        let touching = [SIMD2(0.0, 0), SIMD2(4, 0), SIMD2(4, 4), SIMD2(0, 4)]
        XCTAssertEqual(check(touching, 720, 40), .touchesAxis)
        XCTAssertEqual(check(touching, -90, -5), .touchesAxis)
        XCTAssertEqual(check(touching, 360, 0), .valid, "a flat revolve may touch the axis")
        let p = try plan([.rect(id: UUID(), min: SIMD2(0, -2), max: SIMD2(4, 2))])
        XCTAssertEqual(RevolveValidity.check(p, angleDegrees: 720, elevation: 40), .touchesAxis)
        XCTAssertEqual(RevolveValidity.check(p, angleDegrees: 360, elevation: 0), .valid)
    }

    func testTooManyTurnsIsCheckedBeforeCountingTurns() {
        XCTAssertEqual(check(circle, 36_000, 1e6), .valid)
        XCTAssertEqual(check(circle, 36_001, 1e6), .tooManyTurns)
        XCTAssertEqual(check(circle, -36_001, 1e6), .tooManyTurns)
        // Would trap in Int(...) if counted first.
        XCTAssertEqual(check(circle, 1e300, 10), .tooManyTurns)
        XCTAssertEqual(check(circle, -1e300, -10), .tooManyTurns)
        XCTAssertEqual(check(circle, 1e300, 0), .tooMuchTurnWithoutElevation)
    }

    /// A circle's polyline is inside the true circle by up to the chord
    /// sagitta. A pitch between the polyline's height and the true diameter
    /// clears the polyline but the real coil overlaps: refused on the plan.
    func testSagittaAllowanceRefusesAHairlineOverlap() throws {
        var p = try plan([.circle(id: UUID(), center: SIMD2(10, 0), radius: 2)])
        // Make sure an edge, not a vertex, is at the top: turn the polygon by
        // half a step when a vertex sits there.
        let pts = p.loops[0].points
        if 4 - height(pts) < 1e-9 {
            let step = 2 * Double.pi / Double(pts.count) / 2
            p.loops[0].points = pts.map { q in
                let d = q - SIMD2(10, 0)
                return SIMD2(10, 0) + SIMD2(d.x * cos(step) - d.y * sin(step), d.x * sin(step) + d.y * cos(step))
            }
        }
        let polyHeight = height(p.loops[0].points)
        XCTAssertLessThan(polyHeight, 4 - 1e-4, "the polyline is shorter than the circle")
        XCTAssertTrue(p.loops[0].smooth.allSatisfy { $0 }, "a circle is smooth everywhere")
        let pitch = (polyHeight + 4) / 2
        XCTAssertEqual(check(p.loops[0].points, 360, pitch), .valid, "the bare polyline clears")
        XCTAssertEqual(RevolveValidity.check(p, angleDegrees: 360, elevation: pitch), .selfOverlap)
        XCTAssertEqual(RevolveValidity.check(p, angleDegrees: -720, elevation: -2 * pitch), .selfOverlap)
        // A comfortable pitch still passes.
        XCTAssertEqual(RevolveValidity.check(p, angleDegrees: 720, elevation: 2 * 4.2), .valid)
    }

    func testRectangleLimitsStayExactOnThePlan() throws {
        let p = try plan([.rect(id: UUID(), min: SIMD2(8, -2), max: SIMD2(12, 3))])
        XCTAssertEqual(RevolveValidity.sagittas(p.loops[0]), [0, 0, 0, 0], "corners only")
        XCTAssertEqual(RevolveValidity.check(p, angleDegrees: 360, elevation: 5), .selfOverlap, "touching")
        XCTAssertEqual(RevolveValidity.check(p, angleDegrees: 360, elevation: 5.001), .valid)
        XCTAssertEqual(RevolveValidity.check(p, angleDegrees: -1800, elevation: -25.005), .valid)
        XCTAssertEqual(RevolveValidity.check(p, angleDegrees: -1800, elevation: 24.99), .selfOverlap)
    }

    func testHoledSectionOnThePlan() throws {
        let p = try plan([
            .rect(id: UUID(), min: SIMD2(6, -4), max: SIMD2(14, 4)),
            .circle(id: UUID(), center: SIMD2(10, 0), radius: 2),
        ])
        XCTAssertEqual(p.loops.count, 2)
        for (a, e) in [(720.0, 16.01), (-720, 16.01), (720, -16.01), (-720, -16.01)] {
            XCTAssertEqual(RevolveValidity.check(p, angleDegrees: a, elevation: e), .valid, "\(a) \(e)")
        }
        for (a, e) in [(720.0, 10.0), (-720, 10), (720, -10), (-720, -10)] {
            XCTAssertEqual(RevolveValidity.check(p, angleDegrees: a, elevation: e), .selfOverlap, "\(a) \(e)")
        }
    }

    func testEveryRefusalHasAMessage() {
        XCTAssertNil(RevolveValidity.message(.valid))
        for v: RevolveValidity.Verdict in [.zeroAngle, .selfOverlap, .touchesAxis,
                                          .tooMuchTurnWithoutElevation, .tooManyTurns] {
            XCTAssertFalse(RevolveValidity.message(v)?.isEmpty ?? true, "\(v)")
        }
        XCTAssertEqual(RevolveValidity.message(.zeroAngle), "A revolve needs an angle other than 0°.")
    }

    /// A 100 mm straight top running into rounded corners keeps its true
    /// limit: only the arcs carry an allowance, not the long side.
    func testALongStraightSideBesideARoundedCornerStaysExact() throws {
        let r = 2.0, steps = 12
        var pts = [SIMD2<Double>](), smooth = [Bool]()
        for (corner, start) in [(SIMD2(110.0, 2.0), -90.0), (SIMD2(110, 8), 0), (SIMD2(10, 8), 90), (SIMD2(10, 2), 180)] {
            for i in 0...steps {
                let a = (start + 90 * Double(i) / Double(steps)) * .pi / 180
                pts.append(corner + r * SIMD2(cos(a), sin(a)))
                smooth.append(true)
            }
        }
        let sagittas = RevolveValidity.sagittas(.init(points: pts, smooth: smooth))
        XCTAssertLessThan(try XCTUnwrap(sagittas.max()), 0.01)
        func verdict(_ pitch: Double) -> RevolveValidity.Verdict {
            RevolveValidity.check(outer: pts, holes: [], angleDegrees: 360, elevation: pitch, sagitta: sagittas)
        }
        XCTAssertEqual(verdict(10), .selfOverlap)
        XCTAssertEqual(verdict(10.05), .valid)
    }
}
