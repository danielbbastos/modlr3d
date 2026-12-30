//
//  TranslateToolStateTests.swift
//  modlr3dTests
//

import XCTest
import SwiftData
import Euclid
import simd
@testable import modlr3d

final class TranslateToolStateTests: XCTestCase {
    func testInitDeduplicatesAndSetsDefaultActiveSlot() {
        let empty = TranslateToolState()
        XCTAssertTrue(empty.bodies.isEmpty)
        XCTAssertNil(empty.planeID)
        XCTAssertFalse(empty.hasTargets)
        XCTAssertFalse(empty.copy)
        XCTAssertEqual(empty.active, .bodies)

        let b1 = BodyID()
        let b2 = BodyID()
        let withBodies = TranslateToolState(bodies: [b1, b2, b1])
        XCTAssertEqual(withBodies.bodies, [b1, b2])
        XCTAssertTrue(withBodies.hasTargets)
        XCTAssertEqual(withBodies.active, .start)

        let plane = ConstructionPlaneID()
        let withPlane = TranslateToolState(planeID: plane)
        XCTAssertTrue(withPlane.hasTargets)
        XCTAssertEqual(withPlane.active, .start)

        let explicit = TranslateToolState(bodies: [b1], active: .end)
        XCTAssertEqual(explicit.active, .end)
    }

    func testSetPointTransitions() {
        let b1 = BodyID()
        let p1 = SIMD3<Double>(1, 2, 3)
        let p2 = SIMD3<Double>(4, 6, 3)
        let p3 = SIMD3<Double>(10, 0, 0)

        var state = TranslateToolState(bodies: [b1])
        XCTAssertEqual(state.active, .start)

        // Setting Start advances active to End when End is nil.
        state.setPoint(p1)
        XCTAssertEqual(state.start, p1)
        XCTAssertEqual(state.active, .end)

        // Setting End clears active to nil.
        state.setPoint(p2)
        XCTAssertEqual(state.end, p2)
        XCTAssertNil(state.active)

        // setPoint when active is nil is a no-op.
        state.setPoint(p3)
        XCTAssertEqual(state.start, p1)
        XCTAssertEqual(state.end, p2)
        XCTAssertNil(state.active)

        // setPoint when active is .bodies is a no-op.
        state.activate(.bodies)
        XCTAssertEqual(state.active, .bodies)
        state.setPoint(p3)
        XCTAssertEqual(state.start, p1)
        XCTAssertEqual(state.end, p2)
        XCTAssertEqual(state.active, .bodies)

        // Setting Start when End is already set clears active to nil.
        state.activate(.start)
        state.setPoint(p3)
        XCTAssertEqual(state.start, p3)
        XCTAssertEqual(state.end, p2)
        XCTAssertNil(state.active)
    }

    func testTapPickedPointAndClearPoint() {
        let b1 = BodyID()
        let p1 = SIMD3<Double>(1, 0, 0)
        let p2 = SIMD3<Double>(5, 0, 0)
        var state = TranslateToolState(bodies: [b1], start: p1, end: p2)

        state.tapPickedPoint(.start)
        XCTAssertNil(state.start)
        XCTAssertEqual(state.end, p2)
        XCTAssertEqual(state.active, .start)

        state.setPoint(p1)
        XCTAssertNil(state.active, "End is already set, so active becomes nil")

        state.tapPickedPoint(.end)
        XCTAssertEqual(state.start, p1)
        XCTAssertNil(state.end)
        XCTAssertEqual(state.active, .end)

        state.clearPoint(.start)
        XCTAssertNil(state.start)
        XCTAssertEqual(state.active, .start)

        // Clearing .bodies is a no-op.
        state.clearPoint(.bodies)
        XCTAssertEqual(state.active, .start)
    }

    func testToggleAndRemoveBodyPreserveOrderAndUpdateActiveWhenEmpty() {
        let b1 = BodyID()
        let b2 = BodyID()
        let b3 = BodyID()
        var state = TranslateToolState()

        state.toggleBody(b1)
        state.toggleBody(b2)
        state.toggleBody(b3)
        XCTAssertEqual(state.bodies, [b1, b2, b3])

        state.activate(.start)
        state.toggleBody(b2)
        XCTAssertEqual(state.bodies, [b1, b3])
        XCTAssertEqual(state.active, .start)

        state.removeBody(b1)
        XCTAssertEqual(state.bodies, [b3])
        XCTAssertEqual(state.active, .start)

        // Removing the last body activates .bodies.
        state.toggleBody(b3)
        XCTAssertTrue(state.bodies.isEmpty)
        XCTAssertEqual(state.active, .bodies)

        state.toggleBody(b1)
        state.activate(.end)
        state.removeBody(b1)
        XCTAssertTrue(state.bodies.isEmpty)
        XCTAssertEqual(state.active, .bodies)
    }

    func testPlaneTargetBlocksToggleBodyAndActivateBodies() {
        let plane = ConstructionPlaneID()
        let b1 = BodyID()
        var state = TranslateToolState(planeID: plane)

        XCTAssertEqual(state.active, .start)
        state.toggleBody(b1)
        XCTAssertTrue(state.bodies.isEmpty)
        XCTAssertEqual(state.planeID, plane)

        state.activate(.bodies)
        XCTAssertEqual(state.active, .start)

        state.activate(.end)
        XCTAssertEqual(state.active, .end)
    }

    func testDeltaSamePointAndPreviewAvailability() {
        let b1 = BodyID()
        let origin = SIMD3<Double>(1, 2, 3)

        let missingEnd = TranslateToolState(bodies: [b1], start: origin)
        XCTAssertNil(missingEnd.delta)
        XCTAssertFalse(missingEnd.isSamePoint)
        XCTAssertFalse(missingEnd.hasPreview)
        XCTAssertFalse(missingEnd.canApply)

        let exactSame = TranslateToolState(bodies: [b1], start: origin, end: origin)
        XCTAssertEqual(exactSame.delta, .zero)
        XCTAssertTrue(exactSame.isSamePoint)
        XCTAssertFalse(exactSame.hasPreview)
        XCTAssertFalse(exactSame.canApply)

        let withinTolerance = TranslateToolState(
            bodies: [b1],
            start: origin,
            end: origin + SIMD3<Double>(0.5e-9, 0, 0)
        )
        XCTAssertTrue(withinTolerance.isSamePoint)
        XCTAssertFalse(withinTolerance.hasPreview)
        XCTAssertFalse(withinTolerance.canApply)

        let aboveTolerance = TranslateToolState(
            bodies: [b1],
            start: origin,
            end: origin + SIMD3<Double>(2e-9, 0, 0)
        )
        XCTAssertFalse(aboveTolerance.isSamePoint)
        XCTAssertTrue(aboveTolerance.hasPreview)
        XCTAssertTrue(aboveTolerance.canApply)

        let moved = TranslateToolState(
            bodies: [b1],
            start: origin,
            end: SIMD3<Double>(4, 6, 3)
        )
        XCTAssertEqual(moved.delta, SIMD3<Double>(3, 4, 0))
        XCTAssertFalse(moved.isSamePoint)
        XCTAssertTrue(moved.hasPreview)
        XCTAssertTrue(moved.canApply)

        let noTargets = TranslateToolState(
            start: origin,
            end: SIMD3<Double>(4, 6, 3)
        )
        XCTAssertFalse(noTargets.hasPreview)
        XCTAssertFalse(noTargets.canApply)
    }

    func testPrunedBodiesAndPlaneTarget() {
        let b1 = BodyID()
        let b2 = BodyID()
        let b3 = BodyID()
        let state = TranslateToolState(bodies: [b1, b2, b3], active: .end)

        let partial = state.pruned(keeping: [b3, b1])
        XCTAssertEqual(partial.bodies, [b1, b3])
        XCTAssertEqual(partial.active, .end)

        let emptied = state.pruned(keeping: [])
        XCTAssertTrue(emptied.bodies.isEmpty)
        XCTAssertEqual(emptied.active, .bodies)

        let plane = ConstructionPlaneID()
        let planeState = TranslateToolState(planeID: plane, active: .end)
        let prunedPlane = planeState.pruned(keeping: [])
        XCTAssertEqual(prunedPlane.planeID, plane)
        XCTAssertEqual(prunedPlane.active, .end)
    }

    func testSplitBodiesPreservesOrder() {
        let p1 = BodyID()
        let d1 = BodyID()
        let p2 = BodyID()
        let d2 = BodyID()
        let producers: Set<BodyID> = [p1, p2]

        let split = TranslateToolState.splitBodies([p1, d1, p2, d2]) { producers.contains($0) }
        XCTAssertEqual(split.parametric, [p1, p2])
        XCTAssertEqual(split.direct, [d1, d2])
    }

    func testTranslateToolTextStatusAndInstruction() {
        XCTAssertEqual(TranslateToolText.title, "Translate")

        let b1 = BodyID()
        let b2 = BodyID()
        let plane = ConstructionPlaneID()
        let p1 = SIMD3<Double>(0, 0, 0)
        let p2 = SIMD3<Double>(5, 0, 0)

        let empty = TranslateToolState()
        XCTAssertNil(TranslateToolText.status(state: empty))
        XCTAssertEqual(TranslateToolText.instruction(state: empty), "Select bodies to move")

        let oneBodyNoStart = TranslateToolState(bodies: [b1])
        XCTAssertEqual(TranslateToolText.status(state: oneBodyNoStart),
                       .init(text: "1 body", isFailure: false))
        XCTAssertEqual(TranslateToolText.instruction(state: oneBodyNoStart), "Tap a start point")

        let twoBodiesNoEnd = TranslateToolState(bodies: [b1, b2], start: p1)
        XCTAssertEqual(TranslateToolText.status(state: twoBodiesNoEnd),
                       .init(text: "2 bodies", isFailure: false))
        XCTAssertEqual(TranslateToolText.instruction(state: twoBodiesNoEnd), "Tap an end point")

        let planeState = TranslateToolState(planeID: plane, start: p1)
        XCTAssertEqual(TranslateToolText.status(state: planeState),
                       .init(text: "1 plane", isFailure: false))
        XCTAssertEqual(TranslateToolText.instruction(state: planeState), "Tap an end point")

        let samePoint = TranslateToolState(bodies: [b1, b2], start: p1, end: p1)
        XCTAssertEqual(TranslateToolText.status(state: samePoint),
                       .init(text: "Start and end are the same point", isFailure: true))
        XCTAssertEqual(TranslateToolText.instruction(state: samePoint), "Tap a point to change it")

        let ready = TranslateToolState(bodies: [b1], start: p1, end: p2)
        XCTAssertEqual(TranslateToolText.status(state: ready),
                       .init(text: "1 body", isFailure: false))
        XCTAssertEqual(TranslateToolText.instruction(state: ready), "Tap a point to change it, or Apply")
    }

    func testReconciledOutputBodyIDs() {
        let b1 = BodyID()
        let b2 = BodyID()
        let b3 = BodyID()
        let o1 = BodyID()
        let o2 = BodyID()
        let fresh1 = BodyID()
        let fresh2 = BodyID()
        let fresh3 = BodyID()

        func minted(_ ids: [BodyID]) -> () -> BodyID {
            var queue = ids
            return { queue.removeFirst() }
        }

        // Move unchanged: keeps recorded output ID; empty recorded outputs mints one fresh ID.
        XCTAssertEqual(
            TranslateToolState.reconciledOutputBodyIDs(
                recordedBodies: [b1, b2],
                recordedOutputs: [o1],
                recordedCopy: false,
                newBodies: [b1, b2],
                newCopy: false,
                mint: minted([fresh1])
            ),
            [o1]
        )
        XCTAssertEqual(
            TranslateToolState.reconciledOutputBodyIDs(
                recordedBodies: [b1],
                recordedOutputs: [],
                recordedCopy: false,
                newBodies: [b1],
                newCopy: false,
                mint: minted([fresh1])
            ),
            [fresh1]
        )

        // Copy unchanged: keeps recorded output IDs.
        XCTAssertEqual(
            TranslateToolState.reconciledOutputBodyIDs(
                recordedBodies: [b1, b2],
                recordedOutputs: [o1, o2],
                recordedCopy: true,
                newBodies: [b1, b2],
                newCopy: true,
                mint: minted([fresh1])
            ),
            [o1, o2]
        )

        // Move -> Copy: mints one fresh ID per body in newBodies.
        XCTAssertEqual(
            TranslateToolState.reconciledOutputBodyIDs(
                recordedBodies: [b1, b2],
                recordedOutputs: [o1],
                recordedCopy: false,
                newBodies: [b1, b2, b3],
                newCopy: true,
                mint: minted([fresh1, fresh2, fresh3])
            ),
            [fresh1, fresh2, fresh3]
        )

        // Copy -> Move: mints one fresh unused ID, different from old copy IDs.
        let copyToMove = TranslateToolState.reconciledOutputBodyIDs(
            recordedBodies: [b1, b2],
            recordedOutputs: [o1, o2],
            recordedCopy: true,
            newBodies: [b1, b2],
            newCopy: false,
            mint: minted([fresh1])
        )
        XCTAssertEqual(copyToMove, [fresh1])
        XCTAssertFalse([o1, o2].contains(copyToMove[0]))

        // Copy with body added: surviving body keeps its copy ID; added body gets a fresh ID.
        XCTAssertEqual(
            TranslateToolState.reconciledOutputBodyIDs(
                recordedBodies: [b1],
                recordedOutputs: [o1],
                recordedCopy: true,
                newBodies: [b1, b2],
                newCopy: true,
                mint: minted([fresh1])
            ),
            [o1, fresh1]
        )

        // Copy with body removed: surviving body keeps its copy ID.
        XCTAssertEqual(
            TranslateToolState.reconciledOutputBodyIDs(
                recordedBodies: [b1, b2],
                recordedOutputs: [o1, o2],
                recordedCopy: true,
                newBodies: [b2],
                newCopy: true,
                mint: minted([fresh1])
            ),
            [o2]
        )

        // Copy with bodies reordered: surviving IDs follow body, not position.
        XCTAssertEqual(
            TranslateToolState.reconciledOutputBodyIDs(
                recordedBodies: [b1, b2],
                recordedOutputs: [o1, o2],
                recordedCopy: true,
                newBodies: [b2, b1],
                newCopy: true,
                mint: minted([fresh1])
            ),
            [o2, o1]
        )
    }

    func testFaceTargetInitCopyAndSlotRestrictions() {
        let faceBody = BodyID()
        let otherBody = BodyID()
        var state = TranslateToolState(bodies: [otherBody], faceBodyID: faceBody, copy: true)

        XCTAssertTrue(state.isFaceTarget)
        XCTAssertFalse(state.canCopy)
        XCTAssertFalse(state.copy, "Face target forces copy off even when copy: true is passed")
        XCTAssertTrue(state.bodies.isEmpty)
        XCTAssertTrue(state.hasTargets)
        XCTAssertEqual(state.active, .start)
        XCTAssertTrue(state.showsFaceArrows)

        state.toggleCopy()
        XCTAssertFalse(state.copy)
        state.setCopy(true)
        XCTAssertFalse(state.copy)

        state.toggleBody(otherBody)
        XCTAssertTrue(state.bodies.isEmpty)
        XCTAssertEqual(state.faceBodyID, faceBody)

        state.activate(.bodies)
        XCTAssertEqual(state.active, .start)

        state.removeBody(faceBody)
        XCTAssertEqual(state.faceBodyID, faceBody)
    }

    func testFaceTargetArrowVisibilityAndPointTransitions() {
        let faceBody = BodyID()
        let p1 = SIMD3<Double>(0, 0, 0)
        let p2 = SIMD3<Double>(0, 10, 0)

        var state = TranslateToolState(faceBodyID: faceBody, failureMessage: "Previous failure")
        XCTAssertTrue(state.showsFaceArrows)
        XCTAssertEqual(TranslateToolText.status(state: state),
                       .init(text: "Previous failure", isFailure: true))
        XCTAssertEqual(TranslateToolText.instruction(state: state),
                       "Drag an arrow or tap a start point")

        // Setting Start hides arrows, advances to End, and clears any failure message.
        state.setPoint(p1)
        XCTAssertNil(state.failureMessage)
        XCTAssertFalse(state.showsFaceArrows)
        XCTAssertEqual(state.active, .end)
        XCTAssertFalse(state.hasPreview)
        XCTAssertEqual(TranslateToolText.status(state: state),
                       .init(text: "1 face", isFailure: false))
        XCTAssertEqual(TranslateToolText.instruction(state: state), "Tap an end point")

        // Setting End enables preview and clears active slot.
        state.setPoint(p2)
        XCTAssertNil(state.active)
        XCTAssertTrue(state.hasPreview)
        XCTAssertTrue(state.canApply)
        XCTAssertFalse(state.showsFaceArrows)
        XCTAssertEqual(TranslateToolText.instruction(state: state),
                       "Tap a point to change it, or Apply")

        // Equal points disable preview while keeping arrows hidden.
        state.tapPickedPoint(.end)
        XCTAssertEqual(state.active, .end)
        XCTAssertFalse(state.showsFaceArrows)
        state.setPoint(p1)
        XCTAssertTrue(state.isSamePoint)
        XCTAssertFalse(state.hasPreview)
        XCTAssertFalse(state.canApply)

        // Clearing Start restores face arrows.
        state.failureMessage = "Couldn't move the face to that point"
        state.clearPoint(.start)
        XCTAssertNil(state.failureMessage)
        XCTAssertTrue(state.showsFaceArrows)
        XCTAssertEqual(state.active, .start)
        XCTAssertEqual(state.end, p1)
    }

    func testFaceTargetPruning() {
        let faceBody = BodyID()
        let state = TranslateToolState(faceBodyID: faceBody, active: .end)

        let kept = state.pruned(keeping: [faceBody])
        XCTAssertEqual(kept.faceBodyID, faceBody)
        XCTAssertEqual(kept.active, .end)

        let removed = state.pruned(keeping: [])
        XCTAssertNil(removed.faceBodyID)
        XCTAssertFalse(removed.hasTargets)
        XCTAssertEqual(removed.active, .bodies)
    }
}

@MainActor
final class TranslateToolDotVisibilityTests: XCTestCase {
    private static var retained: [EditorViewModel] = []

    private func makeViewModel() throws -> EditorViewModel {
        let schema = Schema([
            Project.self, PersistedBody.self, PersistedSketch.self,
            PersistedPlane.self, PersistedImage.self, PersistedSymbol.self,
        ])
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let project = Project(name: "Translate Dots")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        return vm
    }

    private func makeCylinder(radius: Double = 10, height: Double = 20) throws -> Body {
        let plane = SketchPlane(origin: .zero, xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 0, 1))
        let ids = [UUID(), UUID(), UUID(), UUID()]
        let rect = Profile(loop: [SIMD2(0, 0), SIMD2(radius, 0), SIMD2(radius, height), SIMD2(0, height)],
                           kind: .polygonal, sourceEntityIDs: Set(ids), edgeEntityIDs: ids)
        let solid = try XCTUnwrap(OCCTKernel.revolveSolid(
            outer: rect, holes: [], plane: plane,
            axisOrigin: .zero, axisDirection: SIMD3(0, 0, 1), angleRadians: 2 * .pi))
        var body = Body(id: BodyID(), name: "Cylinder", transform: .identity, primitive: nil,
                        euclidMesh: Euclid.Mesh([]), revision: 0)
        XCTAssertTrue(body.adoptBRep(solid))
        return body
    }

    private func contains(_ points: [SIMD3<Double>], _ p: SIMD3<Double>, tol: Double = 1e-3) -> Bool {
        points.contains { simd_length($0 - p) <= tol }
    }

    func testCylinderDotsIncludeCenterAndCapCentersAndBottomRimDots() throws {
        let vm = try makeViewModel()
        let cylinder = try makeCylinder(radius: 10, height: 20)
        vm.session.document.bodies = [cylinder]

        let dots = vm.translateDots(for: cylinder)
        XCTAssertTrue(contains(dots, SIMD3(0, 0, 10)), "cylinder mid-axis center")
        XCTAssertTrue(contains(dots, SIMD3(0, 0, 0)), "bottom cap center")
        XCTAssertTrue(contains(dots, SIMD3(0, 0, 20)), "top cap center")
        XCTAssertTrue(contains(dots, SIMD3(10, 0, 0)), "bottom rim start/seam dot")
        XCTAssertTrue(contains(dots, SIMD3(-10, 0, 0)), "bottom rim midpoint dot")
    }

    func testTranslateHintMarkersShowThrough() throws {
        let vm = try makeViewModel()
        let cylinder = try makeCylinder(radius: 10, height: 20)
        vm.session.document.bodies = [cylinder]
        vm.selection = [cylinder.id]
        vm.beginTranslatePick()

        let hints = vm.translatePointMarkers.filter { $0.style == .hint }
        XCTAssertFalse(hints.isEmpty)
        XCTAssertTrue(hints.allSatisfy(\.showsThrough))
    }

    func testTranslateTapPicksOccludedDots() throws {
        let vm = try makeViewModel()
        let cylinder = try makeCylinder(radius: 10, height: 20)
        vm.session.document.bodies = [cylinder]
        vm.selection = [cylinder.id]
        vm.beginTranslatePick()

        // Ray from +Y pointing directly at the cylinder center (0, 0, 10),
        // occluded by the cylinder's outer wall at y = 10 and clear of the +X seam midpoint (10, 0, 10).
        let centerRay = Ray(origin: SIMD3<Float>(0, 50, 10), direction: SIMD3<Float>(0, -1, 0))
        vm.handleTranslateToolTap(ray: centerRay)
        let pickedCenter = try XCTUnwrap(vm.translateTool?.start)
        XCTAssertEqual(simd_length(pickedCenter - SIMD3(0, 0, 10)), 0, accuracy: 1e-3)

        // Clear start and pick the bottom cap center through the cylinder wall
        // (off the X axis so it does not pass straight through the seam rim dot at (10, 0, 0)).
        vm.clearTranslatePoint(.start)
        let bottomRay = Ray(origin: SIMD3<Float>(0, 50, 0), direction: SIMD3<Float>(0, -1, 0))
        vm.handleTranslateToolTap(ray: bottomRay)
        let pickedBottom = try XCTUnwrap(vm.translateTool?.start)
        XCTAssertEqual(simd_length(pickedBottom - SIMD3(0, 0, 0)), 0, accuracy: 1e-3)

        // Clear start and pick a buried dot on a revealed face behind the cylinder.
        vm.clearTranslatePoint(.start)
        let buried = SIMD3<Double>(-4, 0, 6)
        vm.translateRevealedFace = ConstructionPointHost(
            bodyID: cylinder.id,
            meshRevision: cylinder.meshRevision,
            triangles: [0],
            hints: [buried]
        )
        let buriedRay = Ray(origin: SIMD3<Float>(50, 0, 6), direction: SIMD3<Float>(-1, 0, 0))
        vm.handleTranslateToolTap(ray: buriedRay)
        let pickedBuried = try XCTUnwrap(vm.translateTool?.start)
        XCTAssertEqual(simd_length(pickedBuried - buried), 0, accuracy: 1e-3)
    }
}
