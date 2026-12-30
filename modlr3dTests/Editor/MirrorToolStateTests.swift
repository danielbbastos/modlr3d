//
//  MirrorToolStateTests.swift
//  modlr3dTests
//

import XCTest
import simd
@testable import modlr3d

final class MirrorToolStateTests: XCTestCase {
    func testInitialPickModeDependsOnTargets() {
        let empty = MirrorToolState()
        XCTAssertFalse(empty.hasTargets)
        XCTAssertFalse(empty.canApply)
        XCTAssertEqual(empty.pickMode, .targets)
        XCTAssertEqual(MirrorToolText.instruction(state: empty), "Tap bodies to mirror")

        let b1 = BodyID()
        let preselected = MirrorToolState(bodies: [b1, b1])
        XCTAssertEqual(preselected.bodies, [b1], "Deduplicates body IDs")
        XCTAssertTrue(preselected.hasTargets)
        XCTAssertFalse(preselected.canApply)
        XCTAssertEqual(preselected.pickMode, .plane)
        XCTAssertEqual(MirrorToolText.instruction(state: preselected), "Tap a face or plane as the mirror plane")
    }

    func testTapBodyAndPlaneLifecycle() {
        let b1 = BodyID()
        let b2 = BodyID()
        var state = MirrorToolState()
        state.tapBody(b1)
        state.tapBody(b2)
        XCTAssertEqual(state.bodies, [b1, b2])
        XCTAssertEqual(MirrorToolText.status(state: state)?.text, "2 bodies")
        XCTAssertEqual(MirrorToolText.status(state: state)?.isFailure, false)

        state.tapBody(b1)
        XCTAssertEqual(state.bodies, [b2])
        XCTAssertEqual(MirrorToolText.status(state: state)?.text, "1 body")

        let plane = SketchPlane(origin: .zero, xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0))
        state.setPlane(plane, label: "XY Plane")
        XCTAssertTrue(state.canApply)
        XCTAssertEqual(state.mirrorPlaneLabel, "XY Plane")
        XCTAssertEqual(MirrorToolText.instruction(state: state), "Tap Apply to mirror, or pick another plane")

        state.clearPlane()
        XCTAssertNil(state.mirrorPlane)
        XCTAssertNil(state.mirrorPlaneLabel)
        XCTAssertFalse(state.canApply)
        XCTAssertEqual(state.pickMode, .plane)
    }

    func testFailureStatusOverridesCountAndBlocksApply() {
        let b1 = BodyID()
        let plane = SketchPlane(origin: .zero, xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0))
        let state = MirrorToolState(
            bodies: [b1],
            mirrorPlane: plane,
            mirrorPlaneLabel: "XY Plane",
            failureMessage: "Mirror produced no geometry."
        )
        XCTAssertFalse(state.canApply)
        XCTAssertEqual(MirrorToolText.status(state: state),
                       .init(text: "Mirror produced no geometry.", isFailure: true))
    }

    func testPrunedDropsMissingBodiesAndPlanes() {
        let b1 = BodyID()
        let b2 = BodyID()
        let p1 = ConstructionPlaneID(raw: UUID())
        let p2 = ConstructionPlaneID(raw: UUID())
        let state = MirrorToolState(bodies: [b1, b2], planeTargets: [p1, p2])
        let pruned = state.pruned(keeping: [b2], planes: [p2])
        XCTAssertEqual(pruned.bodies, [b2])
        XCTAssertEqual(pruned.planeTargets, [p2])
    }

    func testThreeStateCycleForBodyFace() {
        let b1 = BodyID()
        let b2 = BodyID()
        let facePlane = SketchPlane(origin: SIMD3(5, 0, 0), xAxis: SIMD3(0, 1, 0), yAxis: SIMD3(0, 0, 1))
        var state = MirrorToolState(bodies: [b1])

        // State 1: planar face of b2 becomes the mirror plane.
        state.setPlane(facePlane, label: "Face", source: .bodyFace(b2))
        XCTAssertEqual(state.mirrorPlane, facePlane)
        XCTAssertEqual(state.mirrorPlaneSource, .bodyFace(b2))
        XCTAssertTrue(state.canConvertMirrorPlaneToTarget)
        XCTAssertTrue(state.canApply)

        // State 2: tapping the mirror-plane badge converts b2 to a target body.
        state.cycleMirrorPlaneBadge()
        XCTAssertNil(state.mirrorPlane)
        XCTAssertNil(state.mirrorPlaneSource)
        XCTAssertNil(state.mirrorPlaneLabel)
        XCTAssertEqual(state.bodies, [b1, b2])
        XCTAssertFalse(state.canConvertMirrorPlaneToTarget)
        XCTAssertFalse(state.canApply)
        XCTAssertEqual(state.pickMode, .plane)

        // State 3: tapping b2's body badge removes it from targets.
        state.removeBody(b2)
        XCTAssertEqual(state.bodies, [b1])
    }

    func testThreeStateCycleForConstructionPlaneAlongsideBodies() {
        let b1 = BodyID()
        let p1 = ConstructionPlaneID(raw: UUID())
        let plane = SketchPlane(origin: SIMD3(0, 2, 0), xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 0, 1))
        var state = MirrorToolState(bodies: [b1])

        // State 1: construction plane acts as mirror plane.
        state.setPlane(plane, label: "Plane 1", source: .constructionPlane(p1))
        XCTAssertTrue(state.canConvertMirrorPlaneToTarget)
        XCTAssertTrue(state.canApply)

        // State 2: tapping badge converts it into a mirrored plane target, keeping b1.
        state.cycleMirrorPlaneBadge()
        XCTAssertNil(state.mirrorPlane)
        XCTAssertEqual(state.bodies, [b1])
        XCTAssertEqual(state.planeTargets, [p1])
        XCTAssertEqual(MirrorToolText.status(state: state)?.text, "1 body, 1 plane")
        XCTAssertEqual(state.pickMode, .plane)

        // State 3: removing the plane target leaves only b1.
        state.removePlaneTarget(p1)
        XCTAssertEqual(state.planeTargets, [])
        XCTAssertEqual(state.bodies, [b1])
        XCTAssertEqual(MirrorToolText.status(state: state)?.text, "1 body")
    }

    func testMirrorPlaneBadgeOnAlreadySelectedBodyClearsOnlyPlane() {
        let b1 = BodyID()
        let facePlane = SketchPlane(origin: .zero, xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0))
        var state = MirrorToolState(bodies: [b1])

        state.setPlane(facePlane, label: "Face", source: .bodyFace(b1))
        XCTAssertFalse(state.canConvertMirrorPlaneToTarget)

        state.cycleMirrorPlaneBadge()
        XCTAssertNil(state.mirrorPlane)
        XCTAssertEqual(state.bodies, [b1], "Must keep b1 without duplicating or removing it")
    }

    func testMirrorPlaneBadgeOnAlreadyTargetedConstructionPlaneClearsOnlyPlane() {
        let p1 = ConstructionPlaneID(raw: UUID())
        let plane = SketchPlane(origin: .zero, xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0))
        var state = MirrorToolState(planeTargets: [p1])

        state.setPlane(plane, label: "Plane 1", source: .constructionPlane(p1))
        XCTAssertFalse(state.canConvertMirrorPlaneToTarget)

        state.cycleMirrorPlaneBadge()
        XCTAssertNil(state.mirrorPlane)
        XCTAssertEqual(state.planeTargets, [p1], "Must keep p1 without duplicating or removing it")
    }

    func testMirrorPlaneBadgeOnWorldPlaneJustClears() {
        let b1 = BodyID()
        var state = MirrorToolState(bodies: [b1])
        state.setPlane(.worldXY, label: "XY Plane", source: .worldPlane)
        XCTAssertFalse(state.canConvertMirrorPlaneToTarget)

        state.cycleMirrorPlaneBadge()
        XCTAssertNil(state.mirrorPlane)
        XCTAssertEqual(state.bodies, [b1])
        XCTAssertEqual(state.planeTargets, [])
    }

    func testAddBodyIsIdempotentAndKeepsPlaneTargets() {
        let b1 = BodyID()
        let p1 = ConstructionPlaneID(raw: UUID())
        var state = MirrorToolState(planeTargets: [p1])

        state.addBody(b1)
        state.addBody(b1)
        XCTAssertEqual(state.bodies, [b1])
        XCTAssertEqual(state.planeTargets, [p1])
    }

    func testStatusFormattingForPlanesAndBodies() {
        let p1 = ConstructionPlaneID(raw: UUID())
        let p2 = ConstructionPlaneID(raw: UUID())
        let b1 = BodyID()
        let b2 = BodyID()

        XCTAssertEqual(MirrorToolText.status(state: MirrorToolState(planeTargets: [p1]))?.text, "1 plane")
        XCTAssertEqual(MirrorToolText.status(state: MirrorToolState(planeTargets: [p1, p2]))?.text, "2 planes")
        XCTAssertEqual(
            MirrorToolText.status(state: MirrorToolState(bodies: [b1, b2], planeTargets: [p1]))?.text,
            "2 bodies, 1 plane"
        )
    }

    func testPlaneDisplaySizeAndAnchorLifecycle() {
        let b1 = BodyID()
        let plane = SketchPlane(origin: SIMD3(1, 2, 3), xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0))
        let anchor = SIMD3<Double>(1.5, 2.5, 3.0)
        var state = MirrorToolState()

        state.setPlane(plane, label: "Face", source: .bodyFace(b1), displaySize: 16.0, anchor: anchor)
        XCTAssertEqual(state.mirrorPlaneDisplaySize, 16.0)
        XCTAssertEqual(state.mirrorPlaneAnchor, anchor)

        state.clearPlane()
        XCTAssertNil(state.mirrorPlaneDisplaySize)
        XCTAssertNil(state.mirrorPlaneAnchor)

        state.setPlane(plane, label: "Face", source: .bodyFace(b1), displaySize: 12.0, anchor: anchor)
        state.cycleMirrorPlaneBadge()
        XCTAssertNil(state.mirrorPlaneDisplaySize)
        XCTAssertNil(state.mirrorPlaneAnchor)
        XCTAssertEqual(state.bodies, [b1])
    }

    func testReflectedPlaneReflectsOriginAndPreservesHandedness() {
        func assertRightHandedOrthonormal(_ plane: SketchPlane, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(simd_length(plane.xAxis), 1.0, accuracy: 1e-9, file: file, line: line)
            XCTAssertEqual(simd_length(plane.yAxis), 1.0, accuracy: 1e-9, file: file, line: line)
            XCTAssertEqual(simd_length(plane.normal), 1.0, accuracy: 1e-9, file: file, line: line)
            XCTAssertEqual(simd_dot(plane.xAxis, plane.yAxis), 0.0, accuracy: 1e-9, file: file, line: line)
            let cross = simd_cross(plane.xAxis, plane.yAxis)
            XCTAssertEqual(cross.x, plane.normal.x, accuracy: 1e-9, file: file, line: line)
            XCTAssertEqual(cross.y, plane.normal.y, accuracy: 1e-9, file: file, line: line)
            XCTAssertEqual(cross.z, plane.normal.z, accuracy: 1e-9, file: file, line: line)
        }

        let source = SketchPlane(
            origin: SIMD3(3, 2, 1),
            xAxis: SIMD3(1, 0, 0),
            yAxis: SIMD3(0, 1, 0)
        )
        let reflected = EditorViewModel.reflectedPlane(source, across: .worldYZ)
        XCTAssertEqual(reflected.origin.x, -3.0, accuracy: 1e-9)
        XCTAssertEqual(reflected.origin.y, 2.0, accuracy: 1e-9)
        XCTAssertEqual(reflected.origin.z, 1.0, accuracy: 1e-9)
        assertRightHandedOrthonormal(reflected)

        let restored = EditorViewModel.reflectedPlane(reflected, across: .worldYZ)
        XCTAssertEqual(restored.origin.x, 3.0, accuracy: 1e-9)
        XCTAssertEqual(restored.origin.y, 2.0, accuracy: 1e-9)
        XCTAssertEqual(restored.origin.z, 1.0, accuracy: 1e-9)
        assertRightHandedOrthonormal(restored)

        let tiltedMirror = SketchPlane.readable(
            origin: SIMD3(0, 1, 0),
            normal: simd_normalize(SIMD3(1, 1, 0))
        )
        let reflectedTilted = EditorViewModel.reflectedPlane(source, across: tiltedMirror)
        assertRightHandedOrthonormal(reflectedTilted)
    }
}
