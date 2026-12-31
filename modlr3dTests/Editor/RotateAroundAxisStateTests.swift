//
//  RotateAroundAxisStateTests.swift
//  modlr3dTests
//

import XCTest
import simd
@testable import modlr3d

final class RotateAroundAxisStateTests: XCTestCase {

    // MARK: - Helpers

    private func makeStraightEdge(
        bodyID: BodyID = BodyID(),
        start: SIMD3<Float>,
        end: SIMD3<Float>,
        meshRevision: UInt64 = 1
    ) -> (item: MixedPick.EdgeItem, point: SIMD3<Double>, direction: SIMD3<Double>, anchor: SIMD3<Double>) {
        let selectable = SelectableEdge(
            start: start,
            end: end,
            normalA: SIMD3(0, 1, 0),
            normalB: SIMD3(0, 0, 1),
            isConvex: true
        )
        let item = MixedPick.EdgeItem(bodyID: bodyID, meshRevision: meshRevision, edges: [selectable])
        let p = SIMD3<Double>(start)
        let d = simd_normalize(SIMD3<Double>(end - start))
        let anchor = SIMD3<Double>(selectable.midpoint)
        return (item, p, d, anchor)
    }

    private func makeCurvedEdge(
        bodyID: BodyID = BodyID(),
        midpoint: SIMD3<Float>,
        meshRevision: UInt64 = 1
    ) -> (item: MixedPick.EdgeItem, point: SIMD3<Double>, anchor: SIMD3<Double>) {
        let selectable = SelectableEdge(
            start: midpoint - SIMD3(0.5, 0, 0),
            end: midpoint + SIMD3(0.5, 0, 0),
            normalA: SIMD3(0, 1, 0),
            normalB: SIMD3(0, 0, 1),
            isConvex: true
        )
        let item = MixedPick.EdgeItem(bodyID: bodyID, meshRevision: meshRevision, edges: [selectable])
        let anchor = SIMD3<Double>(midpoint)
        return (item, anchor, anchor)
    }

    private func makeFace(
        bodyID: BodyID = BodyID(),
        triangles: [Int] = [0, 1],
        meshRevision: UInt64 = 1
    ) -> MixedPick.FaceItem {
        MixedPick.FaceItem(bodyID: bodyID, meshRevision: meshRevision, triangles: triangles)
    }

    private func worldXAxis() -> RotateAroundAxisState.Axis {
        RotateAroundAxisState.Axis(
            source: .worldAxis(SIMD3(1, 0, 0)),
            point: .zero,
            direction: SIMD3(5, 0, 0),
            anchor: SIMD3(1, 0, 0),
            label: "X axis"
        )
    }

    // MARK: - Edge Tap Table

    func testFirstEdgeCycleViaTapEdge_AxisThenItemThenOff() {
        let b1 = BodyID()
        let e1 = makeStraightEdge(bodyID: b1, start: SIMD3(0, 0, 0), end: SIMD3(2, 0, 0))
        var state = RotateAroundAxisState()

        // Tap 1: becomes axis
        state.tapEdge(e1.item, point: e1.point, direction: e1.direction, anchor: e1.anchor)
        XCTAssertEqual(state.axis?.edge, e1.item)
        XCTAssertTrue(state.items.isEmpty)

        // Tap 2: axis -> item (hasBeenAxis = true)
        state.tapEdge(e1.item, point: e1.point, direction: e1.direction, anchor: e1.anchor)
        XCTAssertNil(state.axis)
        XCTAssertEqual(state.items.count, 1)
        XCTAssertEqual(state.items[0].target, .edge(e1.item))
        XCTAssertTrue(state.items[0].hasBeenAxis)

        // Tap 3: item -> off
        state.tapEdge(e1.item, point: e1.point, direction: e1.direction, anchor: e1.anchor)
        XCTAssertNil(state.axis)
        XCTAssertTrue(state.items.isEmpty)
    }

    func testFirstEdgeCycleViaBadges_AxisThenItemThenOff() {
        let b1 = BodyID()
        let e1 = makeStraightEdge(bodyID: b1, start: SIMD3(0, 0, 0), end: SIMD3(2, 0, 0))
        var state = RotateAroundAxisState()

        state.tapEdge(e1.item, point: e1.point, direction: e1.direction, anchor: e1.anchor)
        XCTAssertEqual(state.axis?.edge, e1.item)

        state.tapAxisBadge()
        XCTAssertNil(state.axis)
        XCTAssertEqual(state.items.count, 1)
        XCTAssertTrue(state.items[0].hasBeenAxis)

        state.tapItemBadge(at: 0)
        XCTAssertNil(state.axis)
        XCTAssertTrue(state.items.isEmpty)
    }

    func testSecondEdgeWhileAxisExists_ItemThenAxisReplacesFirstThenItemThenOff() {
        let b1 = BodyID()
        let e1 = makeStraightEdge(bodyID: b1, start: SIMD3(0, 0, 0), end: SIMD3(2, 0, 0))
        let e2 = makeStraightEdge(bodyID: b1, start: SIMD3(0, 2, 0), end: SIMD3(2, 2, 0))
        var state = RotateAroundAxisState()

        // E1 becomes axis
        state.tapEdge(e1.item, point: e1.point, direction: e1.direction, anchor: e1.anchor)
        XCTAssertEqual(state.axis?.edge, e1.item)

        // E2 tapped while axis exists: becomes item, does NOT replace axis
        state.tapEdge(e2.item, point: e2.point, direction: e2.direction, anchor: e2.anchor)
        XCTAssertEqual(state.axis?.edge, e1.item)
        XCTAssertEqual(state.items.count, 1)
        XCTAssertEqual(state.items[0].target, .edge(e2.item))
        XCTAssertFalse(state.items[0].hasBeenAxis)

        // E2 tapped again (or badge): becomes axis; E1 is completely deselected (not in items)
        state.tapEdge(e2.item, point: e2.point, direction: e2.direction, anchor: e2.anchor)
        XCTAssertEqual(state.axis?.edge, e2.item)
        XCTAssertTrue(state.items.isEmpty)

        // E2 tapped again: becomes item with hasBeenAxis = true
        state.tapEdge(e2.item, point: e2.point, direction: e2.direction, anchor: e2.anchor)
        XCTAssertNil(state.axis)
        XCTAssertEqual(state.items.count, 1)
        XCTAssertEqual(state.items[0].target, .edge(e2.item))
        XCTAssertTrue(state.items[0].hasBeenAxis)

        // E2 tapped again: off
        state.tapEdge(e2.item, point: e2.point, direction: e2.direction, anchor: e2.anchor)
        XCTAssertNil(state.axis)
        XCTAssertTrue(state.items.isEmpty)
    }

    func testSecondEdgeBadgeAlsoPromotesToAxisAndDropsFirstAxis() {
        let b1 = BodyID()
        let e1 = makeStraightEdge(bodyID: b1, start: SIMD3(0, 0, 0), end: SIMD3(2, 0, 0))
        let e2 = makeStraightEdge(bodyID: b1, start: SIMD3(0, 2, 0), end: SIMD3(2, 2, 0))
        var state = RotateAroundAxisState()

        state.tapEdge(e1.item, point: e1.point, direction: e1.direction, anchor: e1.anchor)
        state.tapEdge(e2.item, point: e2.point, direction: e2.direction, anchor: e2.anchor)
        XCTAssertEqual(state.items.count, 1)

        state.tapItemBadge(at: 0)
        XCTAssertEqual(state.axis?.edge, e2.item)
        XCTAssertTrue(state.items.isEmpty)
    }

    func testTwoEdgeItemsWithNoAxisThenThirdStraightEdgeBecomesAxis() {
        let b1 = BodyID()
        let e1 = makeStraightEdge(bodyID: b1, start: SIMD3(0, 0, 0), end: SIMD3(1, 0, 0))
        let e2 = makeStraightEdge(bodyID: b1, start: SIMD3(0, 1, 0), end: SIMD3(1, 1, 0))
        let e3 = makeStraightEdge(bodyID: b1, start: SIMD3(0, 2, 0), end: SIMD3(1, 2, 0))
        var state = RotateAroundAxisState()

        // Put e1 and e2 into items by picking an axis first, adding them, then clearing axis
        state.tapAxisLine(worldXAxis())
        state.tapEdge(e1.item, point: e1.point, direction: e1.direction, anchor: e1.anchor)
        state.tapEdge(e2.item, point: e2.point, direction: e2.direction, anchor: e2.anchor)
        state.clearAxis()
        XCTAssertNil(state.axis)
        XCTAssertEqual(state.edgeCount, 2)

        // Third straight edge becomes the axis
        state.tapEdge(e3.item, point: e3.point, direction: e3.direction, anchor: e3.anchor)
        XCTAssertEqual(state.axis?.edge, e3.item)
        XCTAssertEqual(state.edgeCount, 2)
    }

    func testCurvedEdgeBecomesItemEvenWithoutAxisAndBadgeRemovesIt() {
        let b1 = BodyID()
        let curved = makeCurvedEdge(bodyID: b1, midpoint: SIMD3(3, 0, 0))
        var state = RotateAroundAxisState()

        state.tapEdge(curved.item, point: curved.point, direction: nil, anchor: curved.anchor)
        XCTAssertNil(state.axis)
        XCTAssertEqual(state.items.count, 1)
        XCTAssertEqual(state.items[0].target, .edge(curved.item))

        // Re-tap removes it; never becomes axis
        state.tapEdge(curved.item, point: curved.point, direction: nil, anchor: curved.anchor)
        XCTAssertNil(state.axis)
        XCTAssertTrue(state.items.isEmpty)

        // Add again and remove via badge
        state.tapEdge(curved.item, point: curved.point, direction: nil, anchor: curved.anchor)
        XCTAssertEqual(state.items.count, 1)
        state.tapItemBadge(at: 0)
        XCTAssertNil(state.axis)
        XCTAssertTrue(state.items.isEmpty)
    }

    // MARK: - World, Construction, and Sketch Axes

    func testWorldAxisReplacesEdgeAxisAndRetapOrBadgeClearsIt() {
        let b1 = BodyID()
        let e1 = makeStraightEdge(bodyID: b1, start: SIMD3(0, 0, 0), end: SIMD3(2, 0, 0))
        var state = RotateAroundAxisState()

        state.tapEdge(e1.item, point: e1.point, direction: e1.direction, anchor: e1.anchor)
        XCTAssertEqual(state.axis?.edge, e1.item)

        let worldX = worldXAxis()
        state.tapAxisLine(worldX)
        XCTAssertEqual(state.axis?.source, .worldAxis(SIMD3(1, 0, 0)))
        XCTAssertEqual(state.axis?.direction, SIMD3(1, 0, 0))
        XCTAssertNil(state.axis?.edge)
        XCTAssertTrue(state.items.isEmpty, "Replaced edge axis must not become an item")

        // Re-tapping same world axis clears it
        state.tapAxisLine(worldX)
        XCTAssertNil(state.axis)

        // Re-pick world axis, then tap axis badge clears it without adding an item
        state.tapAxisLine(worldX)
        XCTAssertNotNil(state.axis)
        state.tapAxisBadge()
        XCTAssertNil(state.axis)
        XCTAssertTrue(state.items.isEmpty)
    }

    func testConstructionAxisAndSketchLineBehavior() {
        let axisID = ConstructionAxisID()
        let constructionAxis = RotateAroundAxisState.Axis(
            source: .constructionAxis(axisID),
            point: SIMD3(1, 2, 3),
            direction: SIMD3(0, 4, 0),
            anchor: SIMD3(1, 2, 3),
            label: "Axis 1"
        )
        let sketchID = SketchID()
        let entityID = UUID()
        let sketchAxis = RotateAroundAxisState.Axis(
            source: .sketchEntity(sketchID, entity: entityID, side: 2),
            point: .zero,
            direction: SIMD3(0, 0, 3),
            anchor: SIMD3(0, 0, 1),
            label: "Line"
        )

        var state = RotateAroundAxisState()
        state.tapAxisLine(constructionAxis)
        XCTAssertEqual(state.axis?.source, .constructionAxis(axisID))
        XCTAssertEqual(state.axis?.direction, SIMD3(0, 1, 0))

        // Different axis replaces it
        state.tapAxisLine(sketchAxis)
        XCTAssertEqual(state.axis?.source, .sketchEntity(sketchID, entity: entityID, side: 2))
        XCTAssertEqual(state.axis?.direction, SIMD3(0, 0, 1))

        // Tapping same sketch line clears it
        state.tapAxisLine(sketchAxis)
        XCTAssertNil(state.axis)

        // Re-picking construction axis then tapping badge clears it
        state.tapAxisLine(constructionAxis)
        state.tapAxisBadge()
        XCTAssertNil(state.axis)
        XCTAssertTrue(state.items.isEmpty)
    }

    func testClearAxisDropsEdgeAxisWithoutConvertingToItem() {
        let b1 = BodyID()
        let e1 = makeStraightEdge(bodyID: b1, start: SIMD3(0, 0, 0), end: SIMD3(2, 0, 0))
        var state = RotateAroundAxisState()

        state.tapEdge(e1.item, point: e1.point, direction: e1.direction, anchor: e1.anchor)
        XCTAssertNotNil(state.axis)

        state.clearAxis()
        XCTAssertNil(state.axis)
        XCTAssertTrue(state.items.isEmpty)
    }

    // MARK: - Faces & Bodies

    func testFacePickedAndRemovedByRetapOrBadge() {
        let b1 = BodyID()
        let face = makeFace(bodyID: b1, triangles: [2, 3, 4])
        let anchor = SIMD3<Double>(1, 2, 0)
        var state = RotateAroundAxisState()

        state.tapFace(face, anchor: anchor)
        XCTAssertEqual(state.faceCount, 1)
        XCTAssertEqual(state.items[0].target, .face(face))

        // Re-tap with same triangles (different order) removes it
        let sameFaceDifferentOrder = makeFace(bodyID: b1, triangles: [4, 2, 3])
        state.tapFace(sameFaceDifferentOrder, anchor: anchor)
        XCTAssertTrue(state.items.isEmpty)

        // Add again and remove via badge
        state.tapFace(face, anchor: anchor)
        XCTAssertEqual(state.faceCount, 1)
        state.tapItemBadge(at: 0)
        XCTAssertTrue(state.items.isEmpty)
    }

    func testDoubleTapFaceAbsorbsFaceAndEdgeItemsIntoBodyAndDoubleTapBodyRemovesIt() {
        let b1 = BodyID()
        let b2 = BodyID()
        let f1 = makeFace(bodyID: b1, triangles: [0, 1])
        let f2 = makeFace(bodyID: b2, triangles: [5, 6])
        let e1 = makeStraightEdge(bodyID: b1, start: SIMD3(0, 0, 0), end: SIMD3(1, 0, 0))
        let eAxis = makeStraightEdge(bodyID: b1, start: SIMD3(0, 1, 0), end: SIMD3(1, 1, 0))
        var state = RotateAroundAxisState()

        // eAxis is axis on b1; e1 and f1 are items on b1; f2 is on b2
        state.tapEdge(eAxis.item, point: eAxis.point, direction: eAxis.direction, anchor: eAxis.anchor)
        state.tapEdge(e1.item, point: e1.point, direction: e1.direction, anchor: e1.anchor)
        state.tapFace(f1, anchor: SIMD3(0.5, 0.5, 0))
        state.tapFace(f2, anchor: SIMD3(5, 0, 0))
        XCTAssertEqual(state.items.count, 3)

        // Double-tap f1 on b1: absorbs b1's face and edge items into .body(b1), keeps f2 and b1's axis
        state.doubleTapFace(f1, bodyAnchor: SIMD3(0.5, 0.5, 0.5))
        XCTAssertEqual(state.bodyCount, 1)
        XCTAssertEqual(state.faceCount, 1)
        XCTAssertEqual(state.edgeCount, 0)
        XCTAssertEqual(state.items.map(\.target), [.face(f2), .body(b1)])
        XCTAssertEqual(state.axis?.edge, eAxis.item, "Body can still turn around its own edge axis")

        // Single tap on face of a body item does nothing
        state.tapFace(f1, anchor: SIMD3(0.5, 0.5, 0))
        XCTAssertEqual(state.items.map(\.target), [.face(f2), .body(b1)])

        // Double-tap body item removes it
        state.doubleTapBody(b1, anchor: SIMD3(0.5, 0.5, 0.5))
        XCTAssertEqual(state.items.map(\.target), [.face(f2)])
    }

    // MARK: - Angle, Copy, CanApply, Instructions, Chip Removals

    func testAnglePreservedAcrossAllMutations() {
        let b1 = BodyID()
        let e1 = makeStraightEdge(bodyID: b1, start: SIMD3(0, 0, 0), end: SIMD3(1, 0, 0))
        let f1 = makeFace(bodyID: b1, triangles: [0, 1])
        var state = RotateAroundAxisState(angleDegrees: 37.5)

        state.tapEdge(e1.item, point: e1.point, direction: e1.direction, anchor: e1.anchor)
        XCTAssertEqual(state.angleDegrees, 37.5)
        state.tapAxisBadge()
        XCTAssertEqual(state.angleDegrees, 37.5)
        state.tapItemBadge(at: 0)
        XCTAssertEqual(state.angleDegrees, 37.5)
        state.tapFace(f1, anchor: .zero)
        XCTAssertEqual(state.angleDegrees, 37.5)
        state.doubleTapFace(f1, bodyAnchor: .zero)
        XCTAssertEqual(state.angleDegrees, 37.5)
        state.tapAxisLine(worldXAxis())
        XCTAssertEqual(state.angleDegrees, 37.5)
        state.clearAxis()
        XCTAssertEqual(state.angleDegrees, 37.5)
        state.removeBodies()
        XCTAssertEqual(state.angleDegrees, 37.5)
    }

    func testCopyAndCanCopyRules() {
        let b1 = BodyID()
        let e1 = makeStraightEdge(bodyID: b1, start: SIMD3(0, 0, 0), end: SIMD3(1, 0, 0))
        let e2 = makeStraightEdge(bodyID: b1, start: SIMD3(0, 1, 0), end: SIMD3(1, 1, 0))
        let f1 = makeFace(bodyID: b1, triangles: [0, 1])

        var state = RotateAroundAxisState()
        XCTAssertFalse(state.canCopy)

        // Body only: canCopy is true and copy can stay on
        state.doubleTapBody(b1, anchor: .zero)
        state.copy = true
        XCTAssertTrue(state.canCopy)

        // Adding straight edge as axis leaves copy intact
        state.tapEdge(e1.item, point: e1.point, direction: e1.direction, anchor: e1.anchor)
        XCTAssertTrue(state.canCopy)
        XCTAssertTrue(state.copy)

        // Demoting axis edge into an item turns copy off
        state.tapAxisBadge()
        XCTAssertFalse(state.canCopy)
        XCTAssertFalse(state.copy)

        // Clear edge item, re-enable copy on body, then add edge item while axis exists
        state.removeEdges()
        XCTAssertTrue(state.canCopy)
        state.copy = true
        state.tapAxisLine(worldXAxis())
        state.tapEdge(e2.item, point: e2.point, direction: e2.direction, anchor: e2.anchor)
        XCTAssertFalse(state.canCopy)
        XCTAssertFalse(state.copy)

        // Clear edge item, re-enable copy, then add face on another body
        state.removeEdges()
        state.copy = true
        let b2 = BodyID()
        let f2 = makeFace(bodyID: b2, triangles: [0])
        state.tapFace(f2, anchor: .zero)
        XCTAssertFalse(state.canCopy)
        XCTAssertFalse(state.copy)

        // Pure face state also cannot copy
        state.removeBodies()
        XCTAssertFalse(state.canCopy)
        _ = f1
    }

    func testCanApplyConditions() {
        let b1 = BodyID()
        var state = RotateAroundAxisState()

        // Missing items and axis
        state.angleDegrees = 45
        XCTAssertFalse(state.hasPreview)
        XCTAssertFalse(state.canApply)

        // Items only
        state.doubleTapBody(b1, anchor: .zero)
        XCTAssertFalse(state.hasPreview)
        XCTAssertFalse(state.canApply)

        // Axis only
        state.removeBodies()
        state.tapAxisLine(worldXAxis())
        XCTAssertFalse(state.hasPreview)
        XCTAssertFalse(state.canApply)

        // Both present, valid angle
        state.doubleTapBody(b1, anchor: .zero)
        XCTAssertTrue(state.hasPreview)
        XCTAssertTrue(state.canApply)

        // Zero, 360-multiple, and non-finite angles block apply
        for noChange in [0.0, 360.0, -360.0, 720.0, -720.0, .nan, .infinity, -.infinity] {
            state.angleDegrees = noChange
            XCTAssertTrue(state.isNoChangeAngle, "Expected no-change for \(noChange)")
            XCTAssertFalse(state.canApply, "Expected canApply false for \(noChange)")
        }

        // Valid angle again, blocked by failureMessage or isComputing
        state.angleDegrees = 45
        XCTAssertTrue(state.canApply)

        state.failureMessage = "Cannot rotate"
        XCTAssertFalse(state.canApply)
        state.failureMessage = nil

        state.isComputing = true
        XCTAssertFalse(state.canApply)
        state.isComputing = false
        XCTAssertTrue(state.canApply)
    }

    func testInstructionStringsForAllFourStates() {
        let b1 = BodyID()
        var state = RotateAroundAxisState()
        XCTAssertEqual(state.instruction, "Tap what to rotate, and an edge or axis to rotate around")

        state.doubleTapBody(b1, anchor: .zero)
        XCTAssertEqual(state.instruction, "Tap an edge or axis to rotate around")

        state.removeBodies()
        state.tapAxisLine(worldXAxis())
        XCTAssertEqual(state.instruction, "Tap bodies, faces or edges to rotate")

        state.doubleTapBody(b1, anchor: .zero)
        XCTAssertEqual(state.instruction, "Drag the handle or type an angle")
    }

    func testOptionsChipRemovalHelpers() {
        let b1 = BodyID()
        let b2 = BodyID()
        let f1 = makeFace(bodyID: b1, triangles: [0])
        let e1 = makeStraightEdge(bodyID: b2, start: SIMD3(0, 0, 0), end: SIMD3(1, 0, 0))
        var state = RotateAroundAxisState()

        state.tapAxisLine(worldXAxis())
        state.doubleTapBody(b1, anchor: .zero)
        state.tapFace(makeFace(bodyID: b2, triangles: [1]), anchor: .zero)
        state.tapEdge(e1.item, point: e1.point, direction: e1.direction, anchor: e1.anchor)
        XCTAssertEqual(state.bodyCount, 1)
        XCTAssertEqual(state.faceCount, 1)
        XCTAssertEqual(state.edgeCount, 1)

        state.removeBodyItem(b1)
        XCTAssertEqual(state.bodyCount, 0)
        XCTAssertEqual(state.faceCount, 1)

        state.tapFace(f1, anchor: .zero)
        state.removeItems(for: b2)
        XCTAssertEqual(state.faceCount, 1)
        XCTAssertEqual(state.edgeCount, 0)

        state.removeFaces()
        XCTAssertTrue(state.items.isEmpty)
    }

    // MARK: - Badge Overlap Avoidance & Body Anchor

    func testBadgeLayoutAvoidsReservedPoint() {
        let reserved = CGPoint(x: 100, y: 100)
        let placed = BooleanBadgeLayout.layout([reserved], avoiding: [reserved])
        XCTAssertEqual(placed.count, 1)
        let dist = hypot(placed[0].x - reserved.x, placed[0].y - reserved.y)
        XCTAssertGreaterThanOrEqual(dist, BooleanBadgeLayout.spacing - 1e-6)
    }

    func testDoubleTapBodyStoresSurfaceAnchor() {
        let b1 = BodyID()
        let tapAnchor = SIMD3<Double>(12.5, -3.0, 8.25)
        var state = RotateAroundAxisState()

        state.doubleTapBody(b1, anchor: tapAnchor)
        XCTAssertEqual(state.items.count, 1)
        XCTAssertEqual(state.items[0].target, .body(b1))
        XCTAssertEqual(state.items[0].anchor, tapAnchor)
    }
}
