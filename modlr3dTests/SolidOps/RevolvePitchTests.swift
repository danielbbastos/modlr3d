//
//  RevolvePitchTests.swift
//  modlr3dTests
//
//  RevolvePitch: turns and pitch as another reading of a revolve's angle
//  and elevation, both ways, signed, and clamped at the limits.
//

import XCTest
@testable import modlr3d

final class RevolvePitchTests: XCTestCase {

    func testTurnsAndPitchFromAngleAndElevation() throws {
        XCTAssertEqual(RevolvePitch.turns(angle: 720), 2)
        XCTAssertEqual(RevolvePitch.turns(angle: -180), -0.5)
        XCTAssertEqual(try XCTUnwrap(RevolvePitch.pitch(angle: 720, elevation: 40)), 20, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(RevolvePitch.pitch(angle: -720, elevation: 40)), 20, accuracy: 1e-12,
                       "the pitch takes the elevation's sign, not the angle's")
        XCTAssertEqual(try XCTUnwrap(RevolvePitch.pitch(angle: 180, elevation: -5)), -10, accuracy: 1e-12)
        XCTAssertNil(RevolvePitch.pitch(angle: 0, elevation: 10), "no pitch at 0°")
    }

    func testAngleAndElevationFromTurnsAndPitch() {
        let coil = RevolvePitch.revolve(turns: 10, pitch: 2)
        XCTAssertEqual(coil.angle, 3600)
        XCTAssertEqual(coil.elevation, 20)
        let back = RevolvePitch.revolve(turns: -1.5, pitch: 4)
        XCTAssertEqual(back.angle, -540)
        XCTAssertEqual(back.elevation, 6, "negative turns turn the other way, still rising")
        let down = RevolvePitch.revolve(turns: 2, pitch: -3)
        XCTAssertEqual(down.elevation, -6)
        let none = RevolvePitch.revolve(turns: 0, pitch: 5)
        XCTAssertEqual(none.angle, 0)
        XCTAssertEqual(none.elevation, 0)
        XCTAssertEqual(RevolvePitch.revolve(turns: -2, pitch: 0).elevation.sign, .plus, "no -0")
    }

    func testRoundTrip() throws {
        for (angle, elevation) in [(720.0, 40.0), (-1080, 15), (90, -3), (36_000, 200)] {
            let pitch = try XCTUnwrap(RevolvePitch.pitch(angle: angle, elevation: elevation))
            let r = RevolvePitch.revolve(turns: RevolvePitch.turns(angle: angle), pitch: pitch)
            XCTAssertEqual(r.angle, angle, accuracy: 1e-9)
            XCTAssertEqual(r.elevation, elevation, accuracy: 1e-9)
        }
    }

    func testClampingKeepsThePitch() {
        let many = RevolvePitch.revolve(turns: 150, pitch: 2)
        XCTAssertEqual(many.angle, RevolveValidity.maxDegrees)
        XCTAssertEqual(many.elevation, 200, "pitch × the clamped turns")
        XCTAssertEqual(RevolvePitch.revolve(turns: -150, pitch: 2).angle, -RevolveValidity.maxDegrees)
        let flat = RevolvePitch.revolve(turns: 5, pitch: 0)
        XCTAssertEqual(flat.angle, 360, "flat: one turn at most")
        XCTAssertEqual(flat.elevation, 0)
        XCTAssertEqual(RevolvePitch.revolve(turns: -5, pitch: 0).angle, -360)
        XCTAssertEqual(RevolvePitch.maxTurns(pitch: 0), 1)
        XCTAssertEqual(RevolvePitch.maxTurns(pitch: -1), 100)
    }
}
