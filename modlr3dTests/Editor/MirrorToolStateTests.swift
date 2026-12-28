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

    func testPrunedDropsMissingBodies() {
        let b1 = BodyID()
        let b2 = BodyID()
        let state = MirrorToolState(bodies: [b1, b2])
        let pruned = state.pruned(keeping: [b2])
        XCTAssertEqual(pruned.bodies, [b2])
    }
}
