//
//  CircularPatternStateTests.swift
//  modlr3dTests
//
//  Pure-value unit tests for CircularPatternState, CircularPatternText,
//  CircularPatternGizmoOverlay formatting, and PatternKit circular angleType /
//  Uniform orientation (rotateInstances: false) math and Codable round-trip.
//

import XCTest
import simd
@testable import modlr3d

final class CircularPatternStateTests: XCTestCase {

    // MARK: - Pure state

    func testOpeningDefaults() {
        let a = BodyID()
        let state = CircularPatternState.opening(sources: [a], center: SIMD3(10, 0, 5))
        XCTAssertEqual(state.sources, [a])
        XCTAssertEqual(state.center, SIMD3(10, 0, 5))
        XCTAssertEqual(state.angleType, .total)
        XCTAssertEqual(state.angleDegrees, 0)
        XCTAssertEqual(state.count, 1)
        XCTAssertTrue(state.rotateInstances)
        XCTAssertFalse(state.showsActiveRing)
        XCTAssertFalse(state.canApply)
        XCTAssertEqual(state.status, .needsQuantity)
    }

    func testBeginRingDragActivatesPlaneAndBumpsQuantityToThree() {
        let a = BodyID()
        var state = CircularPatternState.opening(sources: [a], center: .zero)
        state.beginRingDrag(1) // Y axis
        XCTAssertEqual(state.activeRing, 1)
        XCTAssertEqual(state.axis, SIMD3(0, 1, 0))
        XCTAssertEqual(state.count, 3)
        XCTAssertFalse(state.showsActiveRing, "at 0° outside drag, all three rings show")
        XCTAssertEqual(state.status, .needsAngle)

        state.setAngle(180)
        XCTAssertTrue(state.showsActiveRing)
        XCTAssertTrue(state.canApply)
        XCTAssertEqual(state.status, .ready(bodies: 3))
    }

    func testReturningAngleToZeroRestoresCompleteGizmo() {
        let a = BodyID()
        var state = CircularPatternState.opening(sources: [a], center: .zero)
        state.beginRingDrag(1)
        state.setAngle(90, dragging: true)
        XCTAssertTrue(state.showsActiveRing)
        XCTAssertEqual(state.count, 3)

        // Crossing 0° mid-drag keeps the active ring and count steady.
        state.setAngle(0, dragging: true)
        XCTAssertEqual(state.activeRing, 1)
        XCTAssertEqual(state.count, 3)

        // Releasing at 0° restores the complete 3-ring gizmo and 1× count.
        state.resetToIdleRing()
        XCTAssertNil(state.activeRing)
        XCTAssertEqual(state.count, 1)
        XCTAssertFalse(state.showsActiveRing)

        // Typing 0 directly also restores the complete 3-ring gizmo.
        state.beginRingDrag(2)
        state.setAngle(120)
        XCTAssertTrue(state.showsActiveRing)
        state.setAngle(0)
        XCTAssertNil(state.activeRing)
        XCTAssertEqual(state.count, 1)
        XCTAssertFalse(state.showsActiveRing)
    }

    func testCameraFacingOctantAndRingRadialsFollowOrbit() {
        let center = SIMD3<Double>(5, 0, 5)
        XCTAssertEqual(CircularPatternState.cameraFacingOctant(eye: SIMD3(15, 10, 15), center: center),
                       SIMD3(1, 1, 1))
        XCTAssertEqual(CircularPatternState.cameraFacingOctant(eye: SIMD3(-10, 10, -10), center: center),
                       SIMD3(-1, 1, -1))
        XCTAssertEqual(CircularPatternState.cameraFacingOctant(eye: SIMD3(15, -8, -10), center: center),
                       SIMD3(1, -1, -1))

        let rY = CircularPatternState.facingRadial(forWorldAxis: 1, eye: SIMD3(-10, 10, -10), center: center)
        XCTAssertLessThan(rY.x, 0)
        XCTAssertEqual(rY.y, 0, accuracy: 1e-12)
        XCTAssertLessThan(rY.z, 0)
        XCTAssertEqual(simd_length(rY), 1, accuracy: 1e-12)
    }

    func testSwitchAngleTypeKeepsNumericAngle() {
        let a = BodyID()
        var state = CircularPatternState.opening(sources: [a], center: .zero)
        state.setCount(4)
        state.setAngle(-120)
        state.setAngleType(.spacing)
        XCTAssertEqual(state.angleType, .spacing)
        XCTAssertEqual(state.angleDegrees, -120)
        XCTAssertEqual(state.spec.angleType, .spacing)
    }

    func testMultiBodyClampsQuantityWithinLimit() {
        let ids = (0..<400).map { _ in BodyID() }
        var state = CircularPatternState.opening(sources: ids, center: .zero)
        state.setCount(10)
        XCTAssertEqual(state.count, 2) // 400 × 2 = 800 <= 1000
        XCTAssertEqual(state.maxQuantity, 2)
    }

    func testResultTransitionsAndTargetPicking() {
        let src = BodyID(), other = BodyID()
        var state = CircularPatternState.opening(sources: [src], center: .zero)
        state.setCount(4)
        state.setAngle(360)

        state.setOp(.subtract, touching: [])
        XCTAssertEqual(state.op, .subtract)
        XCTAssertTrue(state.pickingTargets)
        XCTAssertEqual(state.status, .needsTargets(.subtract))
        XCTAssertFalse(state.canApply)

        state.tap(other)
        XCTAssertEqual(state.targets, [other])
        XCTAssertEqual(state.status, .ready(bodies: 1))
        XCTAssertTrue(state.canApply)

        // Subtract allows a source body to be a target too.
        state.tap(src)
        XCTAssertEqual(state.targets, [other, src])

        // Switching to Union strips sources from targets.
        state.setOp(.union, touching: [])
        XCTAssertEqual(state.targets, [other])
        XCTAssertTrue(state.canApply)
    }

    // MARK: - PatternKit math & Codable

    func testCircularUniformOrientationOrbitsAboutOriginWithoutRotating() {
        let spec = PatternSpec(
            kind: .circular,
            axis: SIMD3(0, 0, 1),
            center: .zero,
            count: 4,
            totalAngle: 2 * .pi,
            rotateInstances: false
        )
        let ref = SIMD3<Double>(20, 0, 0)
        let transforms = PatternKit.transforms(for: spec, referencePoint: ref)
        XCTAssertEqual(transforms.count, 4)

        // Instance 1: 90° CCW around Z from (20,0,0) -> (0,20,0), translation = (-20, 20, 0), rotation = identity
        let p1 = transforms[1].applying(to: ref)
        XCTAssertEqual(p1.x, 0, accuracy: 1e-6)
        XCTAssertEqual(p1.y, 20, accuracy: 1e-6)
        XCTAssertEqual(p1.z, 0, accuracy: 1e-6)
        XCTAssertEqual(transforms[1].rotation.angle, 0, accuracy: 1e-9)

        // Instance 2: 180° -> (-20, 0, 0)
        let p2 = transforms[2].applying(to: ref)
        XCTAssertEqual(p2.x, -20, accuracy: 1e-6)
        XCTAssertEqual(p2.y, 0, accuracy: 1e-6)
        XCTAssertEqual(transforms[2].rotation.angle, 0, accuracy: 1e-9)
    }

    func testCircularSpacingAngleTypeStepsDirectly() {
        let spec = PatternSpec(
            kind: .circular,
            axis: SIMD3(0, 0, 1),
            center: .zero,
            count: 4,
            totalAngle: 30 * .pi / 180,
            rotateInstances: true,
            angleType: .spacing
        )
        let transforms = PatternKit.transforms(for: spec)
        XCTAssertEqual(transforms.count, 4)
        // Instance 3 should be at 90° (3 × 30°), not 30°!
        let p = transforms[3].applying(to: SIMD3(10, 0, 0))
        XCTAssertEqual(p.x, 0, accuracy: 1e-6)
        XCTAssertEqual(p.y, 10, accuracy: 1e-6)
    }

    func testPatternSpecAngleTypeCodableBackwardCompat() throws {
        let legacyJSON = #"{"kind":"circular","axis":[0,1,0],"center":[0,0,0],"count":6,"spacing":0,"totalAngle":6.283185307179586,"rotateInstances":true}"#
        let decoded = try JSONDecoder().decode(PatternSpec.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(decoded.angleType)
        XCTAssertEqual(decoded.circularAngleType, .total)

        let spacingSpec = PatternSpec(
            kind: .circular, axis: SIMD3(0, 1, 0), center: SIMD3(5, 0, 0),
            count: 5, totalAngle: 45 * .pi / 180, rotateInstances: false, angleType: .spacing)
        let data = try JSONEncoder().encode(spacingSpec)
        let roundTripped = try JSONDecoder().decode(PatternSpec.self, from: data)
        XCTAssertEqual(roundTripped, spacingSpec)
        XCTAssertEqual(roundTripped.circularAngleType, .spacing)
    }

    func testFromSpecRestoresAllFieldsAndResult() {
        let src1 = BodyID(), src2 = BodyID(), target = BodyID()
        let spec = PatternSpec(
            kind: .circular,
            axis: SIMD3(0, 0, 1),
            center: SIMD3(10, 20, 0),
            count: 5,
            totalAngle: -45 * .pi / 180,
            rotateInstances: false,
            angleType: .spacing
        )
        let result = BooleanIntent(op: .subtract,
                                   resolvedTargets: [BodyRef(producer: FeatureID(), bodyID: target)])
        let state = CircularPatternState.from(spec: spec, sources: [src1, src2], result: result)
        XCTAssertEqual(state.sources, [src1, src2])
        XCTAssertEqual(state.center, SIMD3(10, 20, 0))
        XCTAssertEqual(state.axis, SIMD3(0, 0, 1))
        XCTAssertEqual(state.activeRing, 2)
        XCTAssertEqual(state.count, 5)
        XCTAssertEqual(state.angleType, .spacing)
        XCTAssertEqual(state.angleDegrees, -45, accuracy: 1e-9)
        XCTAssertFalse(state.rotateInstances)
        XCTAssertEqual(state.op, .subtract)
        XCTAssertEqual(state.targets, [target])
        XCTAssertTrue(state.showsActiveRing)
        XCTAssertTrue(state.canApply)
    }

    func testFormattedDegreesAndTextHelpers() {
        XCTAssertEqual(CircularPatternGizmoOverlay.formattedDegrees(0), "0°")
        XCTAssertEqual(CircularPatternGizmoOverlay.formattedDegrees(-0.0001), "0°")
        XCTAssertEqual(CircularPatternGizmoOverlay.formattedDegrees(-250), "-250°")
        XCTAssertEqual(CircularPatternGizmoOverlay.formattedDegrees(37.5), "37.5°")
        XCTAssertTrue(CircularPatternText.status(.needsAngle).isFailure)
        XCTAssertTrue(CircularPatternText.status(.needsQuantity).isFailure)
        XCTAssertFalse(CircularPatternText.status(.ready(bodies: 4)).isFailure)
    }
}
