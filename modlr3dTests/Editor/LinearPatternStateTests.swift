//
//  LinearPatternStateTests.swift
//  modlr3dTests
//
//  Pattern – Linear's values and rules as pure values: opening defaults,
//  drags, Spacing / Total, the 1,000 limit, refusals, sources, arrow
//  positions, and a recorded step mapped to the three slots and back.
//

import SwiftUI
import XCTest
import simd
@testable import modlr3d

final class LinearPatternStateTests: XCTestCase {
    private let a = BodyID(), b = BodyID()

    func testOpeningDefaults() {
        let s = LinearPatternState.opening(sources: [a, b], spacing: 60)
        XCTAssertEqual(s.sources, [a, b])
        XCTAssertEqual(s.directions.map(\.axis), LinearPatternState.worldAxes)
        XCTAssertEqual(s.directions[0].count, 3)
        XCTAssertEqual(s.directions[0].distance, 60)
        XCTAssertEqual(s.directions[0].distanceType, .spacing)
        XCTAssertEqual(s.directions[1].count, 1); XCTAssertEqual(s.directions[1].distance, 0)
        XCTAssertEqual(s.directions[2].count, 1); XCTAssertEqual(s.directions[2].distance, 0)
        XCTAssertEqual(s.active, 0)
        XCTAssertEqual(s.status, .ready(bodies: 6))
    }

    func testFirstDragTakesADirectionFromOneToThree() {
        var s = LinearPatternState.opening(sources: [a], spacing: 10)
        s.beginDrag(1, resting: 4)
        XCTAssertEqual(s.active, 1)
        XCTAssertEqual(s.directions[1].count, 3)
        XCTAssertEqual(s.arrowOffset(1, rest: 6, margin: 2), 6, "the arrow stays under the finger")
        s.setCount(1, 5)
        s.setDistance(1, 9)
        s.beginDrag(1, resting: 4)
        XCTAssertEqual(s.directions[1].distance, 9, "a used direction keeps its distance")
        XCTAssertEqual(s.directions[1].count, 5, "a used direction keeps its quantity")
        // Fewer than 3 when the limit says so.
        var full = LinearPatternState.opening(sources: [a], spacing: 10)
        full.setCount(0, 500)
        full.beginDrag(1, resting: 4)
        XCTAssertEqual(full.directions[1].count, 2)
    }

    func testSignFlipsTheArrowAndSpacingTotalKeepTheNumber() {
        var s = LinearPatternState.opening(sources: [a], spacing: 10)
        s.setDistance(0, -30)
        XCTAssertEqual(s.arrowDirection(0), SIMD3(-1, 0, 0))
        XCTAssertEqual(s.arrowOffset(0, rest: 5, margin: 2), -32)
        XCTAssertEqual(PatternKit.transforms(for: s.spec).last?.translation.x ?? 0, -60, accuracy: 1e-9)
        s.setDistanceType(0, .total)
        XCTAssertEqual(s.directions[0].distance, -30, "the number stays, its meaning changes")
        XCTAssertEqual(s.directions[0].pattern.step, -15, accuracy: 1e-12)
        XCTAssertEqual(PatternKit.transforms(for: s.spec).last?.translation.x ?? 0, -30, accuracy: 1e-9)
        // Total puts the arrow past the last copy, Spacing past the first:
        // both at the distance, so a drag moves it 1:1.
        XCTAssertEqual(s.arrowOffset(0, rest: 5, margin: 2), -32)
    }

    func testAnUnusedArrowRestsAtTheArmLength() {
        let s = LinearPatternState.opening(sources: [a], spacing: 10)
        XCTAssertEqual(s.arrowOffset(1, rest: 7, margin: 2), 7)
        XCTAssertEqual(s.arrowDirection(1), SIMD3(0, 1, 0))
        XCTAssertEqual(s.arrowOffset(0, rest: 7, margin: 2), 12)
    }

    func testTheLimitClampsQuantities() {
        var s = LinearPatternState.opening(sources: [a, b], spacing: 10)
        s.setCount(0, 5000)
        XCTAssertEqual(s.directions[0].count, 500)
        s.setCount(1, 10)
        XCTAssertEqual(s.directions[1].count, 1, "no room left")
        s.setCount(0, 10)
        s.setCount(1, 100)
        XCTAssertEqual(s.directions[1].count, 50)
        XCTAssertLessThanOrEqual(s.totalBodies, PatternKit.maxPatternResult)
        // A third source brings the counts back within the limit.
        s.toggleSource(BodyID())
        XCTAssertLessThanOrEqual(s.totalBodies, PatternKit.maxPatternResult)
    }

    func testRefusals() {
        var s = LinearPatternState.opening(sources: [a], spacing: 10)
        s.setDistance(0, 0)
        XCTAssertEqual(s.status, .needsDistance)
        XCTAssertFalse(s.canApply)
        s.setDistance(0, 5)
        s.setCount(0, 1)
        XCTAssertEqual(s.status, .needsQuantity)
        XCTAssertFalse(s.canApply)
        s.toggleSource(a)
        XCTAssertEqual(s.status, .noBodies)
        XCTAssertEqual(LinearPatternText.status(.noBodies).text, "Tap a body to pattern")
        XCTAssertEqual(LinearPatternText.status(.needsDistance).text, "Set a distance")
        XCTAssertEqual(LinearPatternText.status(.needsQuantity).text, "Set a quantity of 2 or more")
        XCTAssertEqual(LinearPatternText.status(.ready(bodies: 30)), BodyToolText.Status(text: "30 bodies", isFailure: false))
        // An unused direction at 0 mm is fine.
        let open = LinearPatternState.opening(sources: [a], spacing: 10)
        XCTAssertTrue(open.canApply)
    }

    func testAddingAndRemovingSources() {
        var s = LinearPatternState.opening(sources: [a], spacing: 10)
        s.toggleSource(b)
        XCTAssertEqual(s.sources, [a, b])
        s.toggleSource(a)
        XCTAssertEqual(s.sources, [b])
        s.keepSources { $0 != b }
        XCTAssertTrue(s.sources.isEmpty)
    }

    func testARecordedOneDirectionStepLandsInItsSlotAndComesBackUnchanged() {
        let z = PatternSpec(kind: .linear, axis: SIMD3(0, 0, 1), count: 4, spacing: 7)
        let s = LinearPatternState.from(spec: z, sources: [a])
        XCTAssertEqual(s.directions[2].count, 4)
        XCTAssertEqual(s.directions[2].distance, 7)
        XCTAssertEqual(s.directions[0].count, 1)
        XCTAssertEqual(PatternKit.transforms(for: s.spec), PatternKit.transforms(for: z))
        // A negative world line keeps its own vector in the matching slot.
        let minusY = LinearPatternState.from(spec: PatternSpec(kind: .linear, axis: SIMD3(0, -1, 0), count: 2, spacing: 3),
                                             sources: [a])
        XCTAssertEqual(minusY.directions[1].axis, SIMD3(0, -1, 0))
        // An unusual line goes into slot 1.
        let odd = SIMD3<Double>(1, 1, 0) / 2.0.squareRoot()
        let o = LinearPatternState.from(spec: PatternSpec(kind: .linear, axis: odd, count: 3, spacing: 2), sources: [a])
        XCTAssertEqual(o.directions[0].axis, odd)
        XCTAssertEqual(o.directions[0].count, 3)
    }

    func testARecordedDirectionsStepComesBackExactly() {
        let dirs = [PatternDirection(axis: SIMD3(1, 0, 0), distanceType: .total, distance: 33.3, count: 4),
                    PatternDirection(axis: SIMD3(0, 0, 1), distance: -6, count: 2),
                    PatternDirection(axis: SIMD3(0, 1, 0), distance: 0, count: 1)]
        let spec = PatternSpec(kind: .linear, directions: dirs)
        let s = LinearPatternState.from(spec: spec, sources: [a, b])
        XCTAssertEqual(s.spec, spec, "values left alone are written back exactly")
        XCTAssertEqual(s.sources, [a, b])
        // Ids survive a re-record of an older step through the tool.
        let old = PatternSpec(kind: .linear, axis: SIMD3(0, 0, 1), count: 3, spacing: 5)
        let ids = [BodyID(), BodyID()]
        let back = PatternKit.remappedOutputIDs(oldSpec: old, oldSources: [a], oldOutputs: ids,
                                                newSpec: LinearPatternState.from(spec: old, sources: [a]).spec,
                                                newSources: [a])
        XCTAssertEqual(back, ids)
    }

    func testAShorterStepFillsItsSlotsWithTheAxesItDoesNotUse() {
        func axes(_ recorded: [SIMD3<Double>]) -> [SIMD3<Double>] {
            let dirs = recorded.map { PatternDirection(axis: $0, distance: 5, count: 2) }
            let s = LinearPatternState.from(spec: PatternSpec(kind: .linear, directions: dirs), sources: [a])
            XCTAssertEqual(s.directions.map(\.count), recorded.map { _ in 2 } + Array(repeating: 1, count: 3 - recorded.count))
            return s.directions.map(\.axis)
        }
        let x = SIMD3<Double>(1, 0, 0), y = SIMD3<Double>(0, 1, 0), z = SIMD3<Double>(0, 0, 1)
        XCTAssertEqual(axes([x]), [x, y, z])
        XCTAssertEqual(axes([y]), [y, x, z])
        XCTAssertEqual(axes([z, x]), [z, x, y])
        XCTAssertEqual(axes([-y]), [-y, x, z], "running backwards still uses it")
        XCTAssertEqual(axes([y, y]), [y, y, x])
        let odd = SIMD3<Double>(1, 1, 0) / 2.0.squareRoot()
        XCTAssertEqual(axes([odd]), [odd, x, y])
    }

    func testOnlyXYZInOrderNeedNoAxisRows() {
        var s = LinearPatternState.opening(sources: [a], spacing: 10)
        XCTAssertTrue(s.hasDefaultAxes)
        s.setAxis(1, SIMD3(1, 0, 0))
        XCTAssertFalse(s.hasDefaultAxes, "two along X must stay changeable")
        s.setAxis(1, SIMD3(0, -1, 0))
        XCTAssertFalse(s.hasDefaultAxes)
    }

    func testMixedOwnedAndUnownedSourcesArePartitionedInOrder() {
        let c = BodyID()
        let parts = LinearPatternState.partition([a, b, c]) { $0 != b }
        XCTAssertEqual(parts.owned, [a, c])
        XCTAssertEqual(parts.plain, [b])
    }

    func testBadgesNeverReadUpsideDown() {
        for degrees in stride(from: -180.0, through: 180, by: 15) {
            let r = degrees * .pi / 180
            let angle = PatternGizmoOverlay.uprightAngle(CGVector(dx: cos(r), dy: sin(r)))
            XCTAssertTrue(angle > -100 * Double.pi / 180 && angle <= 80 * Double.pi / 180 + 1e-9, "\(degrees)")
        }
        // Either side of vertical reads the same way up, so it never flips
        // as the camera moves.
        for degrees in [-95.0, -90, -85, 85, 90, 95] {
            let r = degrees * .pi / 180
            let angle = PatternGizmoOverlay.uprightAngle(CGVector(dx: cos(r), dy: sin(r)))
            XCTAssertEqual(angle, -.pi / 2, accuracy: 6 * .pi / 180, "\(degrees)")
        }
    }

    // MARK: Result

    func testLeavingNewBodyPrefillsTargetsAndFillsThem() {
        let c = BodyID(), d = BodyID()
        var s = LinearPatternState.opening(sources: [a], spacing: 10)
        s.setOp(.subtract, touching: [a, c])
        XCTAssertEqual(s.targets, [c], "a source is a target only when picked")
        XCTAssertTrue(s.pickingTargets)
        s.tap(d)
        XCTAssertEqual(s.targets, [c, d])
        s.setOp(.intersect, touching: [b])
        XCTAssertEqual(s.targets, [c, d], "switching among results keeps the targets")
        s.setOp(.newBody, touching: [])
        XCTAssertFalse(s.pickingTargets)
        XCTAssertEqual(s.targets, [c, d], "remembered")
        XCTAssertEqual(s.status, .ready(bodies: 3), "and ignored")
        s.tap(c)
        XCTAssertEqual(s.sources, [a, c], "under New Body a tap fills the sources")
        XCTAssertEqual(s.targets, [d], "and takes a body out of the targets")
        s.setOp(.union, touching: [b])
        XCTAssertEqual(s.targets, [d], "targets already there are kept")
    }

    func testTapsLeaveTheirListOrJoinTheOneBeingFilled() {
        let c = BodyID()
        var s = LinearPatternState.opening(sources: [a], spacing: 10)
        s.setOp(.subtract, touching: [])
        s.tap(b)
        XCTAssertEqual(s.targets, [b])
        s.tap(b)
        XCTAssertEqual(s.targets, [], "a target leaves")
        s.pickingTargets = false
        s.tap(c)
        XCTAssertEqual(s.sources, [a, c], "Add on Bodies fills the sources")
        s.tap(a); s.tap(c)
        XCTAssertTrue(s.sources.isEmpty)
        s.pickingTargets = true
        s.tap(b)
        XCTAssertEqual(s.sources, [b], "with no source a tap fills the sources")
        s.tap(c)
        XCTAssertEqual(s.targets, [c])
        s.toggleSource(c)
        XCTAssertEqual(s.sources, [b, c]); XCTAssertEqual(s.targets, [])
    }

    /// The original can be what its copies cut, or are intersected with.
    func testTheOriginalCanBePickedAsATarget() {
        for op in [BooleanIntent.Op.subtract, .intersect] {
            var s = LinearPatternState.opening(sources: [a], spacing: 10)
            s.setOp(op, touching: [])
            s.tap(a)
            XCTAssertEqual(s.sources, [a], "still what is copied"); XCTAssertEqual(s.targets, [a])
            XCTAssertEqual(s.status, .ready(bodies: 1))
            s.tap(a)
            XCTAssertEqual(s.sources, [a]); XCTAssertEqual(s.targets, [])
            s.tap(a)
            s.setOp(.union, touching: [])
            XCTAssertEqual(s.targets, [], "a union already has it")
            s.setOp(op, touching: [])
            s.tap(a)
            s.pickingTargets = false
            s.tap(a)
            XCTAssertTrue(s.sources.isEmpty); XCTAssertTrue(s.targets.isEmpty, "gone from both")
        }
    }

    func testAResultMissingItsTargetsTakesTheNextTap() {
        let c = BodyID()
        var s = LinearPatternState.opening(sources: [a], spacing: 10)
        s.setOp(.subtract, touching: [b])
        s.pickingTargets = false
        s.targets.removeAll()
        XCTAssertTrue(s.pickingTargets, "the last target left a Subtract")
        s.setOp(.union, touching: [])
        s.tap(c)
        s.pickingTargets = false
        s.targets.removeAll()
        XCTAssertFalse(s.pickingTargets, "a Union needs none")
        s.setOp(.intersect, touching: [])
        s.tap(b)
        XCTAssertEqual(s.targets, [b]); XCTAssertEqual(s.sources, [a])
    }

    func testTargetsArePrunedAndCountTheResult() {
        var s = LinearPatternState.opening(sources: [a], spacing: 10)
        s.setOp(.intersect, touching: [])
        XCTAssertEqual(s.status, .needsTargets(.intersect))
        XCTAssertFalse(s.canApply)
        XCTAssertEqual(LinearPatternText.status(s.status).text, BooleanToolText.emptyList(.intersect, primary: false))
        s.setOp(.subtract, touching: [])
        XCTAssertEqual(LinearPatternText.status(s.status).text, BooleanToolText.emptyList(.subtract, primary: true))
        let c = BodyID()
        s.tap(b); s.tap(c)
        XCTAssertEqual(s.status, .ready(bodies: 2))
        s.keepSources { $0 != c }
        XCTAssertEqual(s.targets, [b])
        s.setOp(.union, touching: [])
        XCTAssertEqual(s.status, .ready(bodies: 1))
        s.targets = []
        XCTAssertTrue(s.canApply, "a union needs no target")
    }

    func testARecordedResultOpensAndIsWrittenBack() {
        let producer = FeatureID()
        let result = BooleanIntent(op: .subtract, resolvedTargets: [BodyRef(producer: producer, bodyID: b)])
        let s = LinearPatternState.from(spec: PatternSpec(kind: .linear, axis: SIMD3(1, 0, 0), count: 3, spacing: 5),
                                        sources: [a], result: result)
        XCTAssertEqual(s.op, .subtract)
        XCTAssertEqual(s.targets, [b])
        XCTAssertEqual(s.result { BodyRef(producer: producer, bodyID: $0) }, result)
        var plain = s
        plain.setOp(.newBody, touching: [])
        XCTAssertNil(plain.result { BodyRef(producer: producer, bodyID: $0) })
        XCTAssertEqual(LinearPatternState.from(spec: s.spec, sources: [a]).op, .newBody)
    }

    func testGizmoBadgeStyleAndGuideColor() {
        let active = PatternGizmoOverlay.badgeStyle(active: true)
        let inactive = PatternGizmoOverlay.badgeStyle(active: false)
        XCTAssertEqual(active.foreground, .blue)
        XCTAssertEqual(active.border, .blue)
        XCTAssertGreaterThan(active.borderWidth, inactive.borderWidth)
        XCTAssertEqual(inactive.foreground, .primary)
        XCTAssertNotEqual(inactive.border, .blue)
        XCTAssertNotEqual(PatternGizmoOverlay.guideLineColor(darkCanvas: true),
                          PatternGizmoOverlay.guideLineColor(darkCanvas: false))
    }

    func testHiddenGhostEdgesDesaturateAndFade() {
        let tint = SIMD4<Float>(0.15, 0.72, 0.78, 1)
        let visible = Renderer.ghostEdgeColor(tint: tint, hidden: false)
        let hidden = Renderer.ghostEdgeColor(tint: tint, hidden: true)
        let visibleSpread = max(visible.x, max(visible.y, visible.z)) - min(visible.x, min(visible.y, visible.z))
        let hiddenSpread = max(hidden.x, max(hidden.y, hidden.z)) - min(hidden.x, min(hidden.y, hidden.z))
        XCTAssertLessThan(hiddenSpread, visibleSpread * 0.5, "hidden ghost edges should be less saturated")
        XCTAssertLessThan(Renderer.hiddenGhostEdgeAlpha, 0.3)
        XCTAssertGreaterThan(Renderer.hiddenGhostEdgeAlpha, 0)
    }

    func testLinearPatternSourceShowsThroughOverlappingCopies() {
        XCTAssertTrue(EditorViewModel.linearPatternShowsThrough(a, isOpen: true, sources: [a, b]))
        XCTAssertFalse(EditorViewModel.linearPatternShowsThrough(BodyID(), isOpen: true, sources: [a, b]))
        XCTAssertFalse(EditorViewModel.linearPatternShowsThrough(a, isOpen: false, sources: [a, b]))
        XCTAssertFalse(EditorViewModel.linearPatternShowsThrough(a, isOpen: true, sources: nil))
    }
}
