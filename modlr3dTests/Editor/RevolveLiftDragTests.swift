//
//  RevolveLiftDragTests.swift
//  modlr3dTests
//
//  Revolve's elevation arrow drag as pure maths: the nearest point on the
//  axis line to the ray from several view directions, both signs, the
//  end-on screen fallback, and the grabbed angle kept through 0.
//

import XCTest
import simd
@testable import modlr3d

final class RevolveLiftDragTests: XCTestCase {

    // Axis +Y through (2, 3, 4).
    private let origin = SIMD3<Double>(2, 3, 4)
    private let axis = SIMD3<Double>(0, 1, 0)

    /// A ray from `from` (an offset off the axis) through the axis point
    /// at height `h`.
    private func ray(toHeight h: Double, from offset: SIMD3<Double>) -> (SIMD3<Double>, SIMD3<Double>) {
        let target = origin + axis * h
        let o = target + offset
        return (o, simd_normalize(target - o))
    }

    private func lift(start: Double = 0, angle: Double = 360, grabFrom offset: SIMD3<Double>)
        -> RevolveLiftDrag {
        let (o, d) = ray(toHeight: start, from: offset)
        return RevolveLiftDrag(origin: origin, axis: axis, startElevation: start, startAngle: angle,
                               grabOrigin: o, grabDirection: d)
    }

    func testFollowsTheAxisFromSeveralViews() throws {
        let views: [SIMD3<Double>] = [
            SIMD3(0, 0, 50),        // side on
            SIMD3(40, 20, 30),      // from above at an angle
            SIMD3(-30, -25, 10),    // from below
            SIMD3(20, 40, 15),      // steep, but not end-on
        ]
        for view in views {
            let d = lift(start: 0, grabFrom: view)
            XCTAssertFalse(d.usesScreenFallback, "\(view)")
            for h in [12.5, -7.0, 30.0] {
                let (o, dir) = ray(toHeight: h, from: view)
                let e = try XCTUnwrap(d.elevation(rayOrigin: o, rayDirection: dir, screenAlong: 0))
                XCTAssertEqual(e, h, accuracy: 1e-6, "\(view) at \(h)")
            }
        }
    }

    func testMeasuresFromTheGrabAndTheStartElevation() throws {
        let view = SIMD3<Double>(10, 5, 40)
        // Grabbed at 20 (where the arrow is) with the elevation 20.
        let d = lift(start: 20, grabFrom: view)
        let (up, upDir) = ray(toHeight: 35, from: view)
        XCTAssertEqual(try XCTUnwrap(d.elevation(rayOrigin: up, rayDirection: upDir, screenAlong: 0)),
                       35, accuracy: 1e-6)
        let (down, downDir) = ray(toHeight: -15, from: view)
        XCTAssertEqual(try XCTUnwrap(d.elevation(rayOrigin: down, rayDirection: downDir, screenAlong: 0)),
                       -15, accuracy: 1e-6, "through 0 to negative")
    }

    func testEndOnUsesTheScreenDistance() throws {
        let d = lift(start: 5, grabFrom: SIMD3(0.5, 80, 0))
        XCTAssertTrue(d.usesScreenFallback)
        let (o, dir) = ray(toHeight: 50, from: SIMD3(0.5, 80, 0))
        XCTAssertEqual(try XCTUnwrap(d.elevation(rayOrigin: o, rayDirection: dir, screenAlong: 12)), 17)
        XCTAssertEqual(try XCTUnwrap(d.elevation(rayOrigin: o, rayDirection: dir, screenAlong: -9)), -4)
    }

    func testTheGrabbedAngleIsKeptThroughZero() {
        let d = lift(start: 20, angle: 720, grabFrom: SIMD3(0, 0, 50))
        XCTAssertEqual(d.angle(atElevation: 20), 720)
        XCTAssertEqual(d.angle(atElevation: 0), 360, "flat: clamped to a full turn")
        XCTAssertEqual(d.angle(atElevation: -20), 720, "off 0 again: the grabbed angle")
        let negative = lift(start: 10, angle: -1080, grabFrom: SIMD3(0, 0, 50))
        XCTAssertEqual(negative.angle(atElevation: 0), -360)
        XCTAssertEqual(negative.angle(atElevation: 5), -1080)
    }

    func testNormalisedPair() {
        XCTAssertEqual(EditorViewModel.normalisedRevolve(angle: 720, elevation: 0).angle, 360)
        XCTAssertEqual(EditorViewModel.normalisedRevolve(angle: -500, elevation: 0).angle, -360)
        XCTAssertEqual(EditorViewModel.normalisedRevolve(angle: 720, elevation: 3).angle, 720)
        XCTAssertEqual(EditorViewModel.normalisedRevolve(angle: 1e9, elevation: -3).angle,
                       RevolveValidity.maxDegrees)
    }
}
