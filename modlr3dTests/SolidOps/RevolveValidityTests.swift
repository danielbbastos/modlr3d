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
}
