//
//  RebuildQueueTests.swift
//  modlr3dTests
//
//  Step 6b-1: the rebuild queue driven through a real (in-memory) session:
//  call order and `then`, undo behind a detached commit, the sketch-edit
//  residual while busy, and idle inline calls staying synchronous.
//

import XCTest
import SwiftData
import simd
import Euclid
@testable import modlr3d

@MainActor
final class RebuildQueueTests: XCTestCase {
    nonisolated(unsafe) static var retained: [EditorViewModel] = []

    private func makeSession() throws -> DocumentSession {
        let schema = Schema([
            Project.self, PersistedBody.self, PersistedSketch.self,
            PersistedPlane.self, PersistedImage.self, PersistedSymbol.self,
        ])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])
        let context = ModelContext(container)
        let project = Project(name: "Rebuild Queue Test")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        return vm.session
    }

    private let rectA = UUID(), rectB = UUID()

    private func sketch() -> Sketch {
        Sketch(name: "S", plane: .ground, entities: [
            .rect(id: rectA, min: SIMD2(0, 0), max: SIMD2(10, 10)),
            .rect(id: rectB, min: SIMD2(30, 0), max: SIMD2(40, 10)),
        ])
    }

    private func extrude(_ sketch: Sketch, rect: UUID, seed: SIMD2<Double>) -> FeatureNode {
        FeatureNode(name: "Extrude", kind: .extrude(
            profile: ProfileRef(sketchID: sketch.id, entityIDs: [rect], holeEntityIDs: [], seedPoint: seed),
            plane: PlaneRef(source: .sketch(sketch.id)), distance: Expr(value: 10),
            symmetric: false, boolean: BooleanIntent(op: .newBody, resolvedTargets: []), extraProfiles: []),
            outputBodyIDs: [BodyID()])
    }

    /// A session holding the sketch and one built feature (A), applied inline.
    private func seeded() throws -> (DocumentSession, Sketch, FeatureNode) {
        let session = try makeSession()
        let s = sketch()
        session.perform(AddSketchCommand(sketch: s))
        let a = extrude(s, rect: rectA, seed: SIMD2(5, 5))
        let ticket = session.recordAndRebuild([a], title: "A", mode: .inline)
        XCTAssertTrue(ticket.isLanded)
        XCTAssertNotNil(session.document.body(with: a.outputBodyIDs[0]))
        return (session, s, a)
    }

    func testQueuedInlineRunsAfterTheDetachedRequestAndThensRunInOrder() async throws {
        let (session, s, a) = try seeded()
        let b = extrude(s, rect: rectB, seed: SIMD2(35, 5))
        var order: [String] = []
        session.recordAndRebuild([b], title: "B") { order.append("B") }
        let suppress = session.setSuppressed(a.id, true) { order.append("suppress") }
        XCTAssertTrue(session.isRebuildPending)
        XCTAssertFalse(suppress.isLanded)
        XCTAssertEqual(session.document.features.nodes.map(\.id), [a.id], "nothing applied yet")
        XCTAssertEqual(session.document.features.node(a.id)?.suppressed, false)

        await session.rebuildsSettled()
        XCTAssertFalse(session.isRebuildPending)
        XCTAssertTrue(suppress.isLanded)
        XCTAssertEqual(order, ["B", "suppress"])
        XCTAssertEqual(session.document.features.nodes.map(\.id), [a.id, b.id])
        XCTAssertEqual(session.document.features.node(a.id)?.suppressed, true)
        XCTAssertNil(session.document.body(with: a.outputBodyIDs[0]), "suppressed A's body is gone")
        XCTAssertNotNil(session.document.body(with: b.outputBodyIDs[0]))
    }

    func testUndoBehindADetachedCommitRevertsThatCommit() async throws {
        let (session, s, a) = try seeded()
        let bodiesBefore = session.document.bodies.map(\.id)
        let b = extrude(s, rect: rectB, seed: SIMD2(35, 5))
        session.recordAndRebuild([b], title: "B")
        XCTAssertTrue(session.isRebuildPending)
        session.undo()
        await session.rebuildsSettled()
        XCTAssertEqual(session.document.features.nodes.map(\.id), [a.id], "B undone, A kept")
        XCTAssertEqual(session.document.bodies.map(\.id), bodiesBefore)
        XCTAssertNotNil(session.document.body(with: a.outputBodyIDs[0]))
    }

    func testSketchEditWhileBusyCommutesAndUndoesAtomically() async throws {
        let (session, s, a) = try seeded()
        let b = extrude(s, rect: rectB, seed: SIMD2(35, 5))
        session.recordAndRebuild([b], title: "B")
        XCTAssertTrue(session.isRebuildPending)
        let depth = session.undoStack.undoCommands.count
        let before = SketchEntity.rect(id: rectA, min: SIMD2(0, 0), max: SIMD2(10, 10))
        let after = SketchEntity.rect(id: rectA, min: SIMD2(0, 0), max: SIMD2(20, 10))
        session.performWithSketchRebuild(UpdateSketchEntityCommand(sketchID: s.id, before: before, after: after),
                                         sketchID: s.id)
        XCTAssertEqual(session.document.sketches.first { $0.id == s.id }?.entities.first, after,
                       "the sketch edit lands immediately")
        XCTAssertEqual(session.undoStack.undoCommands.count, depth + 1)
        await session.rebuildsSettled()

        // B commuted below the sketch edit, and the queued sketch rebuild
        // amended the sketch edit into a single atomic step.
        XCTAssertEqual(session.undoStack.undoCommands.count, depth + 2)
        let bodyA = try XCTUnwrap(session.document.body(with: a.outputBodyIDs[0]))
        XCTAssertEqual(Double(bodyA.render.localAABB.max.x - bodyA.render.localAABB.min.x), 20, accuracy: 1e-3,
                       "A follows the edited sketch")
        XCTAssertNotNil(session.document.body(with: b.outputBodyIDs[0]))

        // One undo reverts BOTH the sketch edit and A's rebuild, while keeping B.
        session.undo()
        await session.rebuildsSettled()
        XCTAssertEqual(session.document.sketches.first { $0.id == s.id }?.entities.first, before)
        let revertedA = try XCTUnwrap(session.document.body(with: a.outputBodyIDs[0]))
        XCTAssertEqual(Double(revertedA.render.localAABB.max.x - revertedA.render.localAABB.min.x), 10, accuracy: 1e-3)
        XCTAssertNotNil(session.document.body(with: b.outputBodyIDs[0]), "B stays intact")

        // Second undo reverts B.
        session.undo()
        await session.rebuildsSettled()
        XCTAssertNil(session.document.body(with: b.outputBodyIDs[0]))
        XCTAssertEqual(session.document.features.nodes.map(\.id), [a.id])
    }

    /// A commit takes its own step back when its result is refused, even with
    /// a sketch edit made meanwhile on top of it.
    func testARefusedCommitLeavesASketchEditMadeMeanwhile() async throws {
        let (session, s, a) = try seeded()
        let b = extrude(s, rect: rectB, seed: SIMD2(35, 5))
        let depth = session.undoStack.undoCommands.count
        session.recordAndRebuild([b], title: "B") { session.rollBackLandedStep() }
        let before = SketchEntity.rect(id: rectA, min: SIMD2(0, 0), max: SIMD2(10, 10))
        let after = SketchEntity.rect(id: rectA, min: SIMD2(0, 0), max: SIMD2(20, 10))
        session.performWithSketchRebuild(UpdateSketchEntityCommand(sketchID: s.id, before: before, after: after),
                                         sketchID: s.id)
        await session.rebuildsSettled()

        func widthOfA() throws -> Double {
            let box = try XCTUnwrap(session.document.body(with: a.outputBodyIDs[0])).render.localAABB
            return Double(box.max.x - box.min.x)
        }
        XCTAssertEqual(session.document.features.nodes.map(\.id), [a.id], "the refused B is gone")
        XCTAssertNil(session.document.body(with: b.outputBodyIDs[0]))
        XCTAssertFalse(session.undoStack.canRedo)
        XCTAssertEqual(session.document.sketches.first { $0.id == s.id }?.entities.first, after, "the edit stays")
        XCTAssertEqual(try widthOfA(), 20, accuracy: 1e-3)
        XCTAssertEqual(session.undoStack.undoCommands.count, depth + 1, "the edit and A's rebuild are one step")

        session.undo()
        await session.rebuildsSettled()
        XCTAssertEqual(session.document.sketches.first { $0.id == s.id }?.entities.first, before)
        XCTAssertEqual(try widthOfA(), 10, accuracy: 1e-3)
    }

    /// The same, when the commit then falls back to a step of its own (the
    /// mesh result): the edit's rebuild builds on that step, so it lands
    /// above it, and undoing brings every state back in order.
    func testAFallbackAfterARefusedCommitUndoesInOrder() async throws {
        let (session, s, a) = try seeded()
        let id = a.outputBodyIDs[0]
        let b = extrude(s, rect: rectB, seed: SIMD2(35, 5))
        let depth = session.undoStack.undoCommands.count
        session.recordAndRebuild([b], title: "B") {
            session.rollBackLandedStep()
            guard let live = session.document.body(with: id) else { return XCTFail("A is gone") }
            session.perform(ReplaceBodyCommand(title: "Fallback", before: live, after: Body(
                id: id, name: live.name, transform: live.transform, primitive: nil,
                euclidMesh: .cube(size: 3), revision: 0)))
        }
        let before = SketchEntity.rect(id: rectA, min: SIMD2(0, 0), max: SIMD2(10, 10))
        let after = SketchEntity.rect(id: rectA, min: SIMD2(0, 0), max: SIMD2(20, 10))
        session.performWithSketchRebuild(UpdateSketchEntityCommand(sketchID: s.id, before: before, after: after),
                                         sketchID: s.id)
        await session.rebuildsSettled()

        func assertState(width: Double, edited: Bool, _ what: String) throws {
            let box = try XCTUnwrap(session.document.body(with: id), what).render.localAABB
            XCTAssertEqual(Double(box.max.x - box.min.x), width, accuracy: 1e-3, what)
            XCTAssertEqual(session.document.sketches.first { $0.id == s.id }?.entities.first,
                           edited ? after : before, what)
        }
        XCTAssertEqual(session.undoStack.undoCommands.count, depth + 3, "edit, fallback, the edit's rebuild")
        try assertState(width: 20, edited: true, "all applied")
        for (width, edited, what) in [(3.0, true, "rebuild undone"), (10, true, "fallback undone"),
                                      (10, false, "edit undone")] {
            session.undo()
            await session.rebuildsSettled()
            try assertState(width: width, edited: edited, what)
        }
        XCTAssertEqual(session.undoStack.undoCommands.count, depth)
        for _ in 0..<3 { session.redo(); await session.rebuildsSettled() }
        try assertState(width: 20, edited: true, "all redone")
    }

    /// Without an edit in between it is the top step; outside a commit's own
    /// `then` there is nothing to take back.
    func testRollBackTakesOnlyTheRunningCommitsStep() async throws {
        let (session, s, a) = try seeded()
        let depth = session.undoStack.undoCommands.count
        session.rollBackLandedStep()
        XCTAssertEqual(session.undoStack.undoCommands.count, depth)

        let b = extrude(s, rect: rectB, seed: SIMD2(35, 5))
        session.recordAndRebuild([b], title: "B") {
            session.rollBackLandedStep()
            session.rollBackLandedStep()
        }
        await session.rebuildsSettled()
        XCTAssertEqual(session.document.features.nodes.map(\.id), [a.id])
        XCTAssertEqual(session.undoStack.undoCommands.count, depth)
        XCTAssertFalse(session.undoStack.canRedo)
    }

    func testIdleInlineIsSynchronous() throws {
        let (session, _, a) = try seeded()
        let ticket = session.setSuppressed(a.id, true, mode: .inline)
        XCTAssertTrue(ticket.isLanded)
        XCTAssertFalse(session.isRebuildPending)
        XCTAssertEqual(session.document.features.node(a.id)?.suppressed, true)
        XCTAssertNil(session.document.body(with: a.outputBodyIDs[0]))
    }

    func testDetachedHistoryAndDeleteEntryPoints() async throws {
        let (session, s, a) = try seeded()
        let b = extrude(s, rect: rectB, seed: SIMD2(35, 5))
        session.recordAndRebuild([b], title: "B")
        await session.rebuildsSettled()

        let suppressTicket = session.setSuppressed(a.id, true)
        XCTAssertTrue(session.isRebuildPending)
        XCTAssertFalse(suppressTicket.isLanded)
        await session.rebuildsSettled()
        XCTAssertTrue(suppressTicket.isLanded)
        XCTAssertNil(session.document.body(with: a.outputBodyIDs[0]))

        session.setRollback(1)
        XCTAssertTrue(session.isRebuildPending)
        await session.rebuildsSettled()
        XCTAssertNil(session.document.body(with: b.outputBodyIDs[0]))

        session.setRollback(nil)
        await session.rebuildsSettled()
        XCTAssertNotNil(session.document.body(with: b.outputBodyIDs[0]))

        session.moveFeature(b.id, to: 0)
        XCTAssertTrue(session.isRebuildPending)
        await session.rebuildsSettled()
        XCTAssertEqual(session.document.features.nodes.map(\.id), [b.id, a.id])

        session.deleteFeature(a.id)
        XCTAssertTrue(session.isRebuildPending)
        await session.rebuildsSettled()
        XCTAssertEqual(session.document.features.nodes.map(\.id), [b.id])

        session.deleteBodies([b.outputBodyIDs[0]])
        XCTAssertTrue(session.isRebuildPending)
        await session.rebuildsSettled()
        XCTAssertNil(session.document.body(with: b.outputBodyIDs[0]))
    }

    func testIdleDetachedPerformWithSketchRebuildAmendsAtomically() async throws {
        let (session, s, a) = try seeded()
        let depth = session.undoStack.undoCommands.count
        let before = SketchEntity.rect(id: rectA, min: SIMD2(0, 0), max: SIMD2(10, 10))
        let after = SketchEntity.rect(id: rectA, min: SIMD2(0, 0), max: SIMD2(25, 10))
        let ticket = session.performWithSketchRebuild(
            UpdateSketchEntityCommand(sketchID: s.id, before: before, after: after),
            sketchID: s.id
        )
        XCTAssertEqual(session.document.sketches.first { $0.id == s.id }?.entities.first, after)
        XCTAssertEqual(session.undoStack.undoCommands.count, depth + 1)
        XCTAssertTrue(session.isRebuildPending)

        await session.rebuildsSettled()
        XCTAssertTrue(ticket.isLanded)
        XCTAssertEqual(session.undoStack.undoCommands.count, depth + 1, "body diff folded into sketch step")
        let bodyA = try XCTUnwrap(session.document.body(with: a.outputBodyIDs[0]))
        XCTAssertEqual(Double(bodyA.render.localAABB.max.x - bodyA.render.localAABB.min.x), 25, accuracy: 1e-3)

        session.undo()
        await session.rebuildsSettled()
        XCTAssertEqual(session.document.sketches.first { $0.id == s.id }?.entities.first, before)
        let reverted = try XCTUnwrap(session.document.body(with: a.outputBodyIDs[0]))
        XCTAssertEqual(Double(reverted.render.localAABB.max.x - reverted.render.localAABB.min.x), 10, accuracy: 1e-3)
    }

    func testDetachedVariablesDidChangeRebuildsFeatureFormula() async throws {
        let session = try makeSession()
        let s = sketch()
        session.perform(AddSketchCommand(sketch: s))
        let variable = Variable(name: "h", expression: "10", value: 10)
        session.perform(AddVariableCommand(variable: variable))
        let a = FeatureNode(name: "Extrude", kind: .extrude(
            profile: ProfileRef(sketchID: s.id, entityIDs: [rectA], holeEntityIDs: [], seedPoint: SIMD2(5, 5)),
            plane: PlaneRef(source: .sketch(s.id)), distance: Expr(value: 10, formula: "h"),
            symmetric: false, boolean: BooleanIntent(op: .newBody, resolvedTargets: []), extraProfiles: []),
            outputBodyIDs: [BodyID()])
        session.recordAndRebuild([a], title: "A", mode: .inline)

        var updated = variable
        updated.expression = "25"
        session.perform(EditVariableCommand(before: variable, after: updated))
        let ticket = session.variablesDidChange()
        XCTAssertTrue(session.isRebuildPending)
        await session.rebuildsSettled()
        XCTAssertTrue(ticket.isLanded)
        XCTAssertEqual(session.document.variables.first?.value, 25)
        let body = try XCTUnwrap(session.document.body(with: a.outputBodyIDs[0]))
        XCTAssertEqual(Double(body.render.localAABB.max.y - body.render.localAABB.min.y), 25, accuracy: 1e-3)
    }

    func testVariablesDidChangeWhileDetachedRebuildWarmsRunsAfterInFlightLands() async throws {
        let session = try makeSession()
        var s = sketch()
        s.constraints = [
            SketchConstraint(kind: .fixed, refs: [ConstraintRef(entityID: rectA, role: .endpointA)]),
        ]
        let cornersA = [
            ConstraintRef(entityID: rectA, role: .endpointA),
            ConstraintRef(entityID: rectA, role: .endpointB),
        ]
        s.dimensions = [
            SketchDimension(kind: .horizontal, refs: cornersA, value: 10, formula: "w"),
            SketchDimension(kind: .vertical, refs: cornersA, value: 10),
        ]
        session.perform(AddSketchCommand(sketch: s))

        let variable = Variable(name: "w", expression: "10", value: 10)
        session.perform(AddVariableCommand(variable: variable))

        let a = FeatureNode(name: "Extrude", kind: .extrude(
            profile: ProfileRef(sketchID: s.id, entityIDs: [rectA], holeEntityIDs: [], seedPoint: SIMD2(5, 5)),
            plane: PlaneRef(source: .sketch(s.id)), distance: Expr(value: 10),
            symmetric: false, boolean: BooleanIntent(op: .newBody, resolvedTargets: []), extraProfiles: []),
            outputBodyIDs: [BodyID()])
        let seedA = session.recordAndRebuild([a], title: "A", mode: .inline)
        XCTAssertTrue(seedA.isLanded)
        let depth = session.undoStack.undoCommands.count

        // Launch detached B so it is warming off-main when variablesDidChange runs.
        let b = extrude(s, rect: rectB, seed: SIMD2(35, 5))
        let ticketB = session.recordAndRebuild([b], title: "B")
        XCTAssertTrue(session.isRebuildPending)
        XCTAssertFalse(ticketB.isLanded)

        var updated = variable
        updated.expression = "20"
        session.perform(EditVariableCommand(before: variable, after: updated))
        let varTicket = session.variablesDidChange()
        XCTAssertFalse(varTicket.isLanded)
        XCTAssertEqual(session.document.sketches.first { $0.id == s.id }?.dimensions.first?.value, 10,
                       "sketch dimension re-solve is deferred behind in-flight B")
        XCTAssertEqual(session.document.features.nodes.map(\.id), [a.id], "B has not landed yet")

        await session.rebuildsSettled()
        XCTAssertTrue(ticketB.isLanded)
        XCTAssertTrue(varTicket.isLanded)
        XCTAssertEqual(session.document.features.nodes.map(\.id), [a.id, b.id])
        XCTAssertEqual(session.document.variables.first?.value, 20)
        XCTAssertEqual(session.document.sketches.first { $0.id == s.id }?.dimensions.first?.value, 20)
        let bodyA20 = try XCTUnwrap(session.document.body(with: a.outputBodyIDs[0]))
        XCTAssertEqual(Double(bodyA20.render.localAABB.max.x - bodyA20.render.localAABB.min.x), 20, accuracy: 1e-3)
        XCTAssertNotNil(session.document.body(with: b.outputBodyIDs[0]))

        // Undo 1: Update Sketch (bodyA width returns to 10; B intact).
        session.undo()
        await session.rebuildsSettled()
        let bodyA10AfterSketchUndo = try XCTUnwrap(session.document.body(with: a.outputBodyIDs[0]))
        XCTAssertEqual(Double(bodyA10AfterSketchUndo.render.localAABB.max.x - bodyA10AfterSketchUndo.render.localAABB.min.x),
                       10, accuracy: 1e-3)
        XCTAssertNotNil(session.document.body(with: b.outputBodyIDs[0]))

        // Undo 2: Variables sketch dimension + entity step (d1 reverts to 10; A/B intact).
        session.undo()
        await session.rebuildsSettled()
        XCTAssertEqual(session.document.sketches.first { $0.id == s.id }?.dimensions.first?.value, 10)
        XCTAssertNotNil(session.document.body(with: a.outputBodyIDs[0]))
        XCTAssertNotNil(session.document.body(with: b.outputBodyIDs[0]))

        // Undo 3: B (removes B without corrupting A).
        session.undo()
        await session.rebuildsSettled()
        XCTAssertEqual(session.document.features.nodes.map(\.id), [a.id])
        XCTAssertNil(session.document.body(with: b.outputBodyIDs[0]))
        let bodyAStill10 = try XCTUnwrap(session.document.body(with: a.outputBodyIDs[0]))
        XCTAssertEqual(Double(bodyAStill10.render.localAABB.max.x - bodyAStill10.render.localAABB.min.x),
                       10, accuracy: 1e-3)

        // Undo 4: EditVariableCommand (w reverts to 10).
        session.undo()
        await session.rebuildsSettled()
        XCTAssertEqual(session.undoStack.undoCommands.count, depth)
        XCTAssertEqual(session.document.variables.first?.expression, "10")
        XCTAssertEqual(session.document.variables.first?.value, 10)
        XCTAssertNotNil(session.document.body(with: a.outputBodyIDs[0]))
        XCTAssertNil(session.document.body(with: b.outputBodyIDs[0]))
    }

    func testSettleReturnsAtOnceWhenIdle() async throws {
        let (session, _, _) = try seeded()
        XCTAssertFalse(session.isRebuildPending)
        await session.rebuildsSettled()
        XCTAssertFalse(session.isRebuildPending)
    }

    func testEvalErrorsSettledWaitsForUndoBadgeReplay() async throws {
        let (session, s, a) = try seeded()
        // Add a second extrude that will break when its sketch entity is removed.
        let b = extrude(s, rect: rectB, seed: SIMD2(35, 5))
        session.recordAndRebuild([b], title: "B", mode: .inline)
        XCTAssertTrue(session.lastEvalErrors.isEmpty)

        // Delete rectB with dependent rebuild -> b reports a broken ref.
        session.performWithSketchRebuild(
            RemoveSketchEntitiesCommand(ids: [rectB], sketch: s),
            sketchID: s.id,
            mode: .inline
        )
        XCTAssertNotNil(session.lastEvalErrors[b.id], "b reports broken ref after its profile goes away")

        // Undo clears the error asynchronously via badgeReplay; evalErrorsSettled waits for it.
        session.undo()
        await session.rebuildsSettled()
        await session.evalErrorsSettled()
        XCTAssertTrue(session.lastEvalErrors.isEmpty, "restored state clears eval errors once settled")
        XCTAssertNotNil(session.document.body(with: a.outputBodyIDs[0]))
        XCTAssertNotNil(session.document.body(with: b.outputBodyIDs[0]))
    }

    #if DEBUG
    func testLandWarmMergesLiveOnlyMemoEntriesAdoptedWhileWarming() async throws {
        let (session, s, a) = try seeded()
        let b = extrude(s, rect: rectB, seed: SIMD2(35, 5))

        defer { session.debugBeforeLandWarm = nil }
        var injected = false
        session.debugBeforeLandWarm = { _ in
            guard !injected else { return }
            injected = true
            // Simulate a concurrent load/badge adoption updating node A's memo
            // while B was warming off-main.
            session.debugInjectEvalCacheEntry(for: a.id, fingerprint: 4242, alternateFingerprint: 9001)
        }

        session.recordAndRebuild([b], title: "B")
        await session.rebuildsSettled()

        XCTAssertTrue(injected)
        XCTAssertEqual(session.debugEvalCacheAlternateFingerprints(for: a.id), [4242, 9001],
                       "live entry and alternate adopted mid-warm survive mergedMemo and apply")
        XCTAssertNotNil(session.document.body(with: a.outputBodyIDs[0]))
        XCTAssertNotNil(session.document.body(with: b.outputBodyIDs[0]))
    }

    func testLandWarmReevaluatesUpToMaxAttemptsThenAppliesInline() async throws {
        let (session, s, a) = try seeded()
        let b = extrude(s, rect: rectB, seed: SIMD2(35, 5))

        defer { session.debugBeforeLandWarm = nil }
        var attempts: [Int] = []
        session.debugBeforeLandWarm = { attempt in
            attempts.append(attempt)
            // Mutate sketch A so both changeCount and evalInputsKey advance on
            // every warm landing, forcing re-evaluation up to maxDetachedRebuildAttempts.
            guard let liveSketch = session.document.sketches.first(where: { $0.id == s.id }),
                  let before = liveSketch.entities.first else { return }
            let width = 10.0 + Double(attempt) * 2.0
            let after = SketchEntity.rect(id: self.rectA, min: SIMD2(0, 0), max: SIMD2(width, 10))
            session.perform(UpdateSketchEntityCommand(sketchID: s.id, before: before, after: after))
        }

        session.recordAndRebuild([b], title: "B")
        await session.rebuildsSettled()

        XCTAssertEqual(attempts, Array(1...DocumentSession.maxDetachedRebuildAttempts))
        XCTAssertNotNil(session.document.body(with: b.outputBodyIDs[0]))
        let bodyA = try XCTUnwrap(session.document.body(with: a.outputBodyIDs[0]))
        let expectedWidth = 10.0 + Double(DocumentSession.maxDetachedRebuildAttempts) * 2.0
        XCTAssertEqual(Double(bodyA.render.localAABB.max.x - bodyA.render.localAABB.min.x),
                       expectedWidth, accuracy: 1e-3, "inline fallback applied latest sketch geometry")
    }
    #endif

    func testBackToBackSketchEditsWhileWarmingUndoAtomically() async throws {
        let (session, s, a) = try seeded()
        let depth = session.undoStack.undoCommands.count
        let r10 = SketchEntity.rect(id: rectA, min: SIMD2(0, 0), max: SIMD2(10, 10))
        let r20 = SketchEntity.rect(id: rectA, min: SIMD2(0, 0), max: SIMD2(20, 10))
        let r30 = SketchEntity.rect(id: rectA, min: SIMD2(0, 0), max: SIMD2(30, 10))

        session.performWithSketchRebuild(UpdateSketchEntityCommand(sketchID: s.id, before: r10, after: r20),
                                         sketchID: s.id)
        session.performWithSketchRebuild(UpdateSketchEntityCommand(sketchID: s.id, before: r20, after: r30),
                                         sketchID: s.id)
        await session.rebuildsSettled()

        XCTAssertEqual(session.undoStack.undoCommands.count, depth + 2)
        let body30 = try XCTUnwrap(session.document.body(with: a.outputBodyIDs[0]))
        XCTAssertEqual(Double(body30.render.localAABB.max.x - body30.render.localAABB.min.x), 30, accuracy: 1e-3)

        // Undo 1: both sketch and body return to width 20 together.
        session.undo()
        await session.rebuildsSettled()
        XCTAssertEqual(session.document.sketches.first { $0.id == s.id }?.entities.first, r20)
        let body20 = try XCTUnwrap(session.document.body(with: a.outputBodyIDs[0]))
        XCTAssertEqual(Double(body20.render.localAABB.max.x - body20.render.localAABB.min.x), 20, accuracy: 1e-3)

        // Undo 2: both sketch and body return to width 10 together.
        session.undo()
        await session.rebuildsSettled()
        XCTAssertEqual(session.document.sketches.first { $0.id == s.id }?.entities.first, r10)
        let body10 = try XCTUnwrap(session.document.body(with: a.outputBodyIDs[0]))
        XCTAssertEqual(Double(body10.render.localAABB.max.x - body10.render.localAABB.min.x), 10, accuracy: 1e-3)
    }

    func testTwoSketchEditsWhileUnrelatedRebuildWarmsUndoAtomically() async throws {
        let (session, s, a) = try seeded()
        let b = extrude(s, rect: rectB, seed: SIMD2(35, 5))
        let depth = session.undoStack.undoCommands.count
        let r10 = SketchEntity.rect(id: rectA, min: SIMD2(0, 0), max: SIMD2(10, 10))
        let r20 = SketchEntity.rect(id: rectA, min: SIMD2(0, 0), max: SIMD2(20, 10))
        let r30 = SketchEntity.rect(id: rectA, min: SIMD2(0, 0), max: SIMD2(30, 10))

        session.recordAndRebuild([b], title: "B")
        session.performWithSketchRebuild(UpdateSketchEntityCommand(sketchID: s.id, before: r10, after: r20),
                                         sketchID: s.id)
        session.performWithSketchRebuild(UpdateSketchEntityCommand(sketchID: s.id, before: r20, after: r30),
                                         sketchID: s.id)
        await session.rebuildsSettled()

        XCTAssertEqual(session.undoStack.undoCommands.count, depth + 3)
        let body30 = try XCTUnwrap(session.document.body(with: a.outputBodyIDs[0]))
        XCTAssertEqual(Double(body30.render.localAABB.max.x - body30.render.localAABB.min.x), 30, accuracy: 1e-3)
        XCTAssertNotNil(session.document.body(with: b.outputBodyIDs[0]))

        session.undo()
        await session.rebuildsSettled()
        XCTAssertEqual(session.document.sketches.first { $0.id == s.id }?.entities.first, r20)
        let body20 = try XCTUnwrap(session.document.body(with: a.outputBodyIDs[0]))
        XCTAssertEqual(Double(body20.render.localAABB.max.x - body20.render.localAABB.min.x), 20, accuracy: 1e-3)
        XCTAssertNotNil(session.document.body(with: b.outputBodyIDs[0]))

        session.undo()
        await session.rebuildsSettled()
        XCTAssertEqual(session.document.sketches.first { $0.id == s.id }?.entities.first, r10)
        let body10 = try XCTUnwrap(session.document.body(with: a.outputBodyIDs[0]))
        XCTAssertEqual(Double(body10.render.localAABB.max.x - body10.render.localAABB.min.x), 10, accuracy: 1e-3)
        XCTAssertNotNil(session.document.body(with: b.outputBodyIDs[0]))

        session.undo()
        await session.rebuildsSettled()
        XCTAssertNil(session.document.body(with: b.outputBodyIDs[0]))
    }

    func testTwoDifferentSketchesEditedBackToBackWhileBusyUndoAtomically() async throws {
        let (session, s1, a) = try seeded()
        let rect2 = UUID()
        let r2_10 = SketchEntity.rect(id: rect2, min: SIMD2(60, 0), max: SIMD2(70, 10))
        let r2_20 = SketchEntity.rect(id: rect2, min: SIMD2(60, 0), max: SIMD2(80, 10))
        let s2 = Sketch(name: "S2", plane: .ground, entities: [r2_10])
        session.perform(AddSketchCommand(sketch: s2))
        let c = extrude(s2, rect: rect2, seed: SIMD2(65, 5))
        let seedC = session.recordAndRebuild([c], title: "C", mode: .inline)
        XCTAssertTrue(seedC.isLanded)

        let depth = session.undoStack.undoCommands.count
        let r1_10 = SketchEntity.rect(id: rectA, min: SIMD2(0, 0), max: SIMD2(10, 10))
        let r1_20 = SketchEntity.rect(id: rectA, min: SIMD2(0, 0), max: SIMD2(20, 10))

        session.performWithSketchRebuild(UpdateSketchEntityCommand(sketchID: s1.id, before: r1_10, after: r1_20),
                                         sketchID: s1.id)
        session.performWithSketchRebuild(UpdateSketchEntityCommand(sketchID: s2.id, before: r2_10, after: r2_20),
                                         sketchID: s2.id)
        await session.rebuildsSettled()

        XCTAssertEqual(session.undoStack.undoCommands.count, depth + 2)
        let bodyA20 = try XCTUnwrap(session.document.body(with: a.outputBodyIDs[0]))
        XCTAssertEqual(Double(bodyA20.render.localAABB.max.x - bodyA20.render.localAABB.min.x), 20, accuracy: 1e-3)
        let bodyC20 = try XCTUnwrap(session.document.body(with: c.outputBodyIDs[0]))
        XCTAssertEqual(Double(bodyC20.render.localAABB.max.x - bodyC20.render.localAABB.min.x), 20, accuracy: 1e-3)

        // Undo 1: only s2 and c return to width 10; s1 and a stay at width 20.
        session.undo()
        await session.rebuildsSettled()
        XCTAssertEqual(session.document.sketches.first { $0.id == s2.id }?.entities.first, r2_10)
        XCTAssertEqual(session.document.sketches.first { $0.id == s1.id }?.entities.first, r1_20)
        let bodyC10 = try XCTUnwrap(session.document.body(with: c.outputBodyIDs[0]))
        XCTAssertEqual(Double(bodyC10.render.localAABB.max.x - bodyC10.render.localAABB.min.x), 10, accuracy: 1e-3)
        let bodyAStill20 = try XCTUnwrap(session.document.body(with: a.outputBodyIDs[0]))
        XCTAssertEqual(Double(bodyAStill20.render.localAABB.max.x - bodyAStill20.render.localAABB.min.x), 20, accuracy: 1e-3)

        // Undo 2: s1 and a return to width 10 together.
        session.undo()
        await session.rebuildsSettled()
        XCTAssertEqual(session.document.sketches.first { $0.id == s1.id }?.entities.first, r1_10)
        let bodyA10 = try XCTUnwrap(session.document.body(with: a.outputBodyIDs[0]))
        XCTAssertEqual(Double(bodyA10.render.localAABB.max.x - bodyA10.render.localAABB.min.x), 10, accuracy: 1e-3)
    }

    func testUnreferencedSketchEditBeforeReferencedEditWhileBusyStillCommutes() async throws {
        let (session, s, a) = try seeded()
        let rectU = UUID()
        let ru10 = SketchEntity.rect(id: rectU, min: SIMD2(60, 0), max: SIMD2(70, 10))
        let ru20 = SketchEntity.rect(id: rectU, min: SIMD2(60, 0), max: SIMD2(80, 10))
        let u = Sketch(name: "Unref", plane: .ground, entities: [ru10])
        session.perform(AddSketchCommand(sketch: u))

        let b = extrude(s, rect: rectB, seed: SIMD2(35, 5))
        let depth = session.undoStack.undoCommands.count
        let r10 = SketchEntity.rect(id: rectA, min: SIMD2(0, 0), max: SIMD2(10, 10))
        let r20 = SketchEntity.rect(id: rectA, min: SIMD2(0, 0), max: SIMD2(20, 10))

        session.recordAndRebuild([b], title: "B")
        session.performWithSketchRebuild(UpdateSketchEntityCommand(sketchID: u.id, before: ru10, after: ru20),
                                         sketchID: u.id)
        session.performWithSketchRebuild(UpdateSketchEntityCommand(sketchID: s.id, before: r10, after: r20),
                                         sketchID: s.id)
        await session.rebuildsSettled()

        XCTAssertEqual(session.undoStack.undoCommands.count, depth + 3)
        let bodyA20 = try XCTUnwrap(session.document.body(with: a.outputBodyIDs[0]))
        XCTAssertEqual(Double(bodyA20.render.localAABB.max.x - bodyA20.render.localAABB.min.x), 20, accuracy: 1e-3)
        XCTAssertNotNil(session.document.body(with: b.outputBodyIDs[0]))

        session.undo()
        await session.rebuildsSettled()
        XCTAssertEqual(session.document.sketches.first { $0.id == s.id }?.entities.first, r10)
        let bodyA10 = try XCTUnwrap(session.document.body(with: a.outputBodyIDs[0]))
        XCTAssertEqual(Double(bodyA10.render.localAABB.max.x - bodyA10.render.localAABB.min.x), 10, accuracy: 1e-3)
        XCTAssertEqual(session.document.sketches.first { $0.id == u.id }?.entities.first, ru20)
        XCTAssertNotNil(session.document.body(with: b.outputBodyIDs[0]))

        session.undo()
        await session.rebuildsSettled()
        XCTAssertEqual(session.document.sketches.first { $0.id == u.id }?.entities.first, ru10)
        XCTAssertNotNil(session.document.body(with: b.outputBodyIDs[0]))

        session.undo()
        await session.rebuildsSettled()
        XCTAssertNil(session.document.body(with: b.outputBodyIDs[0]))
    }

    func testSharesStorageDetectsFeatureMutationWithoutJsonEncode() {
        let s = sketch()
        let a = extrude(s, rect: rectA, seed: SIMD2(5, 5))
        let original = FeatureGraph(nodes: [a])

        let copy = original
        XCTAssertTrue(copy.sharesStorage(with: original))

        var rolledBack = original
        rolledBack.rollbackIndex = 0
        XCTAssertFalse(rolledBack.sharesStorage(with: original))

        var mutated = original
        mutated.nodes[0].name = "Renamed"
        XCTAssertFalse(mutated.sharesStorage(with: original))
    }

    func testLiveSketchRebuildFollowsWithoutUndoSpamAndRestoresOnCancel() async throws {
        let (session, s, a) = try seeded()
        let before = try XCTUnwrap(s.entities.first)
        let undoDepthBefore = session.undoStack.undoCommands.count

        // Simulate a drag tick pushing one sketch command and running live preview.
        let dragged = SketchEntity.rect(id: rectA, min: SIMD2(0, 0), max: SIMD2(18, 10))
        session.perform(UpdateSketchEntityCommand(sketchID: s.id, before: before, after: dragged))
        XCTAssertEqual(session.undoStack.undoCommands.count, undoDepthBefore + 1)

        session.scheduleLiveSketchRebuild(sketchID: s.id)
        for _ in 0..<100 where session.liveSketchWarmTask != nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        // Body updated live with NO extra undo entry.
        let liveBody = try XCTUnwrap(session.document.body(with: a.outputBodyIDs[0]))
        XCTAssertEqual(Double(liveBody.render.localAABB.max.x - liveBody.render.localAABB.min.x),
                       18, accuracy: 1e-3)
        XCTAssertEqual(session.undoStack.undoCommands.count, undoDepthBefore + 1)

        // Cancel restores pre-drag body geometry.
        session.cancelLiveSketchRebuild()
        let restored = try XCTUnwrap(session.document.body(with: a.outputBodyIDs[0]))
        XCTAssertEqual(Double(restored.render.localAABB.max.x - restored.render.localAABB.min.x),
                       10, accuracy: 1e-3)

        // Live preview followed by finish records exact preDrag -> final undo diff.
        session.scheduleLiveSketchRebuild(sketchID: s.id)
        for _ in 0..<100 where session.liveSketchWarmTask != nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        session.finishLiveSketchRebuild(sketchID: s.id, mode: .inline)
        let committed = try XCTUnwrap(session.document.body(with: a.outputBodyIDs[0]))
        XCTAssertEqual(Double(committed.render.localAABB.max.x - committed.render.localAABB.min.x),
                       18, accuracy: 1e-3)

        // Undo the rebuild restores width 10 (the pre-drag body, not 18).
        session.undo()
        await session.rebuildsSettled()
        let afterUndo = try XCTUnwrap(session.document.body(with: a.outputBodyIDs[0]))
        XCTAssertEqual(Double(afterUndo.render.localAABB.max.x - afterUndo.render.localAABB.min.x),
                       10, accuracy: 1e-3)
    }

    // MARK: Work and cancel

    @MainActor private final class Log { var items: [String] = [] }

    /// Work asked for from a request's `then` goes before what was queued
    /// meanwhile.
    func testWorkAskedForInAThenRunsBeforeRequestsWaiting() async throws {
        let (session, s, a) = try seeded()
        let log = Log()
        let b = extrude(s, rect: rectB, seed: SIMD2(35, 5))
        session.recordAndRebuild([b], title: "B") {
            log.items.append("B")
            session.enqueueWork {
                let land: @MainActor () -> Void = { log.items.append("work") }
                return { _ in land }
            }
        }
        session.setSuppressed(a.id, true) { log.items.append("suppress") }
        await session.rebuildsSettled()
        XCTAssertEqual(log.items, ["B", "work", "suppress"])
    }

    func testCancellingAQueuedRequestSkipsItAndItsThen() async throws {
        let (session, s, a) = try seeded()
        let log = Log()
        let b = extrude(s, rect: rectB, seed: SIMD2(35, 5))
        session.recordAndRebuild([b], title: "B") { log.items.append("B") }
        let suppress = session.setSuppressed(a.id, true) { log.items.append("suppress") }
        let rollback = session.setRollback(0) { log.items.append("rollback") }
        session.cancelRebuild(suppress)
        XCTAssertTrue(suppress.isLanded)
        await session.rebuildsSettled()
        XCTAssertTrue(rollback.isLanded)
        XCTAssertEqual(log.items, ["B", "rollback"])
        XCTAssertEqual(session.document.features.node(a.id)?.suppressed, false)
    }

    func testCancellingTheInFlightRequestRecordsNothing() async throws {
        let (session, s, a) = try seeded()
        let depth = session.undoStack.undoCommands.count
        let log = Log()
        let b = extrude(s, rect: rectB, seed: SIMD2(35, 5))
        let inFlight = session.recordAndRebuild([b], title: "B") { log.items.append("B") }
        session.setSuppressed(a.id, true) { log.items.append("suppress") }
        session.cancelRebuild(inFlight)
        XCTAssertTrue(inFlight.isLanded)
        await session.rebuildsSettled()
        XCTAssertEqual(log.items, ["suppress"])
        XCTAssertEqual(session.document.features.nodes.map(\.id), [a.id])
        XCTAssertNil(session.document.body(with: b.outputBodyIDs[0]))
        XCTAssertEqual(session.document.features.node(a.id)?.suppressed, true)
        XCTAssertEqual(session.undoStack.undoCommands.count, depth + 1)
    }

    /// An undo tapped while a request computes was meant for it: once the
    /// request is cancelled it takes back nothing, not the step before.
    func testAnUndoQueuedBehindACancelledRequestUndoesNothing() async throws {
        let (session, s, a) = try seeded()
        let depth = session.undoStack.undoCommands.count
        let log = Log()
        let b = extrude(s, rect: rectB, seed: SIMD2(35, 5))
        let inFlight = session.recordAndRebuild([b], title: "B")
        session.undo { log.items.append("undo") }
        session.cancelRebuild(inFlight)
        await session.rebuildsSettled()
        XCTAssertEqual(log.items, ["undo"], "its then still runs")
        XCTAssertEqual(session.document.features.nodes.map(\.id), [a.id])
        XCTAssertNotNil(session.document.body(with: a.outputBodyIDs[0]))
        XCTAssertEqual(session.undoStack.undoCommands.count, depth)
    }

    /// Only an undo right behind the cancelled request was meant for it: one
    /// asked for after something else still takes that back.
    func testAnUndoBehindALaterRequestStillUndoesIt() async throws {
        let (session, s, a) = try seeded()
        let depth = session.undoStack.undoCommands.count
        let b = extrude(s, rect: rectB, seed: SIMD2(35, 5))
        let inFlight = session.recordAndRebuild([b], title: "B")
        session.setSuppressed(a.id, true)
        session.undo()
        session.cancelRebuild(inFlight)
        await session.rebuildsSettled()
        XCTAssertEqual(session.document.features.node(a.id)?.suppressed, false)
        XCTAssertEqual(session.undoStack.undoCommands.count, depth)
        XCTAssertTrue(session.undoStack.canRedo)
    }

    /// A sketch edit made while work computes, whose landing then records a
    /// replay: the edit's rebuild stays in the edit's step, not the replay's,
    /// and an undo tapped after it takes back the replay.
    func testAReplayAskedForByWorkLeavesASketchEditItsOwnStep() async throws {
        for undoes in [false, true] {
            let (session, s, a) = try seeded()
            let id = a.outputBodyIDs[0]
            let depth = session.undoStack.undoCommands.count
            let b = extrude(s, rect: rectB, seed: SIMD2(35, 5))
            session.enqueueWork {
                let land: @MainActor () -> Void = { session.recordAndRebuild([b], title: "B", ahead: true) }
                return { _ in
                    Thread.sleep(forTimeInterval: 0.3)
                    return land
                }
            }
            session.performWithSketchRebuild(UpdateSketchEntityCommand(
                sketchID: s.id,
                before: .rect(id: rectA, min: SIMD2(0, 0), max: SIMD2(10, 10)),
                after: .rect(id: rectA, min: SIMD2(0, 0), max: SIMD2(20, 10))), sketchID: s.id)
            if undoes { session.undo() }
            await session.rebuildsSettled()
            if !undoes {
                XCTAssertEqual(session.undoStack.undoCommands.count, depth + 2, "edit, B")
                XCTAssertNotNil(session.document.body(with: b.outputBodyIDs[0]))
                session.undo()
                await session.rebuildsSettled()
            }
            XCTAssertNil(session.document.body(with: b.outputBodyIDs[0]), "B undone")
            func width() throws -> Double {
                let box = try XCTUnwrap(session.document.body(with: id)).render.localAABB
                return Double(box.max.x - box.min.x)
            }
            XCTAssertEqual(try width(), 20, accuracy: 1e-3, "the edit stays")
            session.undo()
            await session.rebuildsSettled()
            XCTAssertEqual(try width(), 10, accuracy: 1e-3, "the edit undone")
            XCTAssertEqual(session.undoStack.undoCommands.count, depth)
        }
    }

    /// A sketch edit made while work computes: its rebuild lands as its own
    /// step above the work's, so undo takes them back in order.
    func testASketchEditDuringWorkLandsItsRebuildAboveTheWorksStep() async throws {
        let (session, s, a) = try seeded()
        let id = a.outputBodyIDs[0]
        let depth = session.undoStack.undoCommands.count
        session.enqueueWork {
            let land: @MainActor () -> Void = {
                guard let live = session.document.body(with: id) else { return XCTFail("A is gone") }
                session.perform(ReplaceBodyCommand(title: "Work", before: live, after: Body(
                    id: id, name: live.name, transform: live.transform, primitive: nil,
                    euclidMesh: .cube(size: 3), revision: 0)))
            }
            return { _ in
                Thread.sleep(forTimeInterval: 0.3)
                return land
            }
        }
        let before = SketchEntity.rect(id: rectA, min: SIMD2(0, 0), max: SIMD2(10, 10))
        let after = SketchEntity.rect(id: rectA, min: SIMD2(0, 0), max: SIMD2(20, 10))
        session.performWithSketchRebuild(UpdateSketchEntityCommand(sketchID: s.id, before: before, after: after),
                                         sketchID: s.id)
        await session.rebuildsSettled()

        func assertState(width: Double, edited: Bool, _ what: String) throws {
            let box = try XCTUnwrap(session.document.body(with: id), what).render.localAABB
            XCTAssertEqual(Double(box.max.x - box.min.x), width, accuracy: 1e-3, what)
            XCTAssertEqual(session.document.sketches.first { $0.id == s.id }?.entities.first,
                           edited ? after : before, what)
        }
        XCTAssertEqual(session.undoStack.undoCommands.count, depth + 3, "edit, work, the edit's rebuild")
        try assertState(width: 20, edited: true, "all applied")
        for (width, edited, what) in [(3.0, true, "rebuild undone"), (10, true, "work undone"),
                                      (10, false, "edit undone")] {
            session.undo()
            await session.rebuildsSettled()
            try assertState(width: width, edited: edited, what)
        }
    }
}
