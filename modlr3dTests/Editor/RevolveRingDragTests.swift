//
//  RevolveRingDragTests.swift
//  modlr3dTests
//
//  Revolve's ring drag as pure maths: the angle about the axis unwrapped
//  tick to tick, a restart from 0 when grabbed at a full turn, overshoot
//  absorbed at the limit, the edge-on screen fallback, and snapping.
//

import XCTest
import simd
@testable import modlr3d

final class RevolveRingDragTests: XCTestCase {

    // Ring about +Y through the origin, radius 10, zero direction +X. A
    // right-handed turn about +Y takes +X toward axis x radial = -Z.
    private let center = SIMD3<Double>(0, 0, 0)
    private let axis = SIMD3<Double>(0, 1, 0)
    private let radial = SIMD3<Double>(1, 0, 0)
    private let radius = 10.0

    private func ringPoint(_ degrees: Double) -> SIMD3<Double> {
        let a = degrees * .pi / 180
        return center + radius * (cos(a) * radial + sin(a) * simd_cross(axis, radial))
    }

    /// A ray from above (or below) the ring plane onto the ring at `degrees`.
    private func ray(_ degrees: Double, below: Bool = false) -> (SIMD3<Double>, SIMD3<Double>) {
        let p = ringPoint(degrees)
        return below ? (p - axis * 30, axis) : (p + axis * 30, -axis)
    }

    private func drag(start: Double, grabAt degrees: Double, snap: Bool = true,
                      below: Bool = false) -> RevolveRingDrag {
        let (o, d) = ray(degrees, below: below)
        return RevolveRingDrag(center: center, axis: axis, radial: radial, radius: radius,
                               startValue: start, grabOrigin: o, grabDirection: d, snapToGrid: snap)
    }

    @discardableResult
    private func move(_ drag: inout RevolveRingDrag, to degrees: Double, below: Bool = false) -> Double {
        let (o, d) = ray(degrees, below: below)
        return drag.update(rayOrigin: o, rayDirection: d, screenAlong: 0)
    }

    func testTurningAcrossPlusMinus180Unwraps() {
        var d = drag(start: 90, grabAt: 90)
        XCTAssertFalse(d.usesScreenFallback)
        XCTAssertEqual(move(&d, to: 170), 170)
        XCTAssertEqual(move(&d, to: 190), 190, "past the atan2 seam")
        XCTAssertEqual(move(&d, to: 250), 250)
        XCTAssertEqual(move(&d, to: 200), 200)
        XCTAssertEqual(move(&d, to: 120), 120)
    }

    func testTurningThroughZeroGoesNegative() {
        var d = drag(start: 20, grabAt: 20)
        XCTAssertEqual(move(&d, to: 0), 0, "zero itself is reported (the tool calls it invalid)")
        XCTAssertEqual(move(&d, to: -30), -30)
        XCTAssertEqual(move(&d, to: -120), -120)
    }

    func testLeavingAFullTurnBackwardRestartsFromZero() {
        var d = drag(start: 360, grabAt: 0)
        XCTAssertEqual(move(&d, to: -2), 360, "until the first whole step it reads as the full turn")
        XCTAssertEqual(move(&d, to: -5), -5)
        XCTAssertEqual(move(&d, to: -10), -10, "not 350")
        XCTAssertEqual(move(&d, to: -65), -65)
    }

    func testLeavingAFullTurnForwardRestartsFromZero() {
        var d = drag(start: 360, grabAt: 0)
        XCTAssertEqual(move(&d, to: 10), 10)
        var n = drag(start: -360, grabAt: 0)
        XCTAssertEqual(move(&n, to: -15), -15)
        var m = drag(start: -360, grabAt: 0)
        XCTAssertEqual(move(&m, to: 20), 20)
    }

    func testOvershootIsAbsorbedAndTurningBackRespondsAtOnce() {
        var d = drag(start: 300, grabAt: 300)
        XCTAssertEqual(move(&d, to: 340), 340)
        XCTAssertEqual(move(&d, to: 20), 360, "clamped at a full turn")
        XCTAssertEqual(move(&d, to: 60), 360)
        XCTAssertEqual(move(&d, to: 50), 350, "the overshoot was absorbed")
        var n = drag(start: -300, grabAt: -300)
        XCTAssertEqual(move(&n, to: -350), -350)
        XCTAssertEqual(move(&n, to: -50), -360)
        XCTAssertEqual(move(&n, to: -40), -350)
    }

    func testCameraOnEitherSideOfTheRingPlaneFollowsTheFinger() {
        var above = drag(start: 90, grabAt: 90)
        var below = drag(start: 90, grabAt: 90, below: true)
        XCTAssertEqual(move(&above, to: 135), 135)
        XCTAssertEqual(move(&below, to: 135, below: true), 135,
                       "measured in 3D about the axis, so the handle stays under the pointer")
    }

    func testEdgeOnRingUsesTheScreenTangentConvertedByRadius() {
        // Looking along the ring's plane (square to the axis).
        let p = ringPoint(90)
        var d = RevolveRingDrag(center: center, axis: axis, radial: radial, radius: radius,
                                startValue: 90, grabOrigin: p + SIMD3(0, 0, 50),
                                grabDirection: SIMD3(0, 0, -1), snapToGrid: true)
        XCTAssertTrue(d.usesScreenFallback)
        // A quarter of the circumference is a quarter turn.
        let quarter = radius * .pi / 2
        XCTAssertEqual(d.update(rayOrigin: p, rayDirection: SIMD3(0, 0, -1), screenAlong: quarter), 180)
        XCTAssertEqual(d.update(rayOrigin: p, rayDirection: SIMD3(0, 0, -1), screenAlong: -quarter), 0)
        // Decided at grab: a later ray that would see the ring is ignored.
        let (o, dir) = ray(270)
        XCTAssertEqual(d.update(rayOrigin: o, rayDirection: dir, screenAlong: -quarter), 0)
    }

    func testSnappingSteps5DegreesOrStaysContinuous() {
        var snapped = drag(start: 90, grabAt: 90)
        XCTAssertEqual(move(&snapped, to: 93), 95)
        XCTAssertEqual(move(&snapped, to: 92.4), 90)
        var free = drag(start: 90, grabAt: 90, snap: false)
        XCTAssertEqual(move(&free, to: 93.3), 93.3, accuracy: 1e-6)
        // A restart without snapping still waits for a whole step.
        var restart = drag(start: 360, grabAt: 0, snap: false)
        XCTAssertEqual(move(&restart, to: -3), 360)
        XCTAssertEqual(move(&restart, to: -7.5), -7.5, accuracy: 1e-6)
    }
}
