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

    /// Known residual: while busy, the sketch edit lands at once as its own
    /// step and the dependent rebuild queues as a second one.
    func testSketchEditWhileBusyLandsNowAsTwoSteps() async throws {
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
        // B's warm saw the change count move, re-evaluated against the new
        // sketch, and its commit carried A's rebuilt body; the queued Update
        // Sketch then had nothing left to change. Two steps: the sketch edit
        // and B (which now also holds A's resize).
        XCTAssertEqual(session.undoStack.undoCommands.count, depth + 2)
        let bodyA = try XCTUnwrap(session.document.body(with: a.outputBodyIDs[0]))
        XCTAssertEqual(Double(bodyA.render.localAABB.max.x - bodyA.render.localAABB.min.x), 20, accuracy: 1e-3,
                       "A follows the edited sketch")
    }

    func testIdleInlineIsSynchronous() throws {
        let (session, _, a) = try seeded()
        let ticket = session.setSuppressed(a.id, true)
        XCTAssertTrue(ticket.isLanded)
        XCTAssertFalse(session.isRebuildPending)
        XCTAssertEqual(session.document.features.node(a.id)?.suppressed, true)
        XCTAssertNil(session.document.body(with: a.outputBodyIDs[0]))
    }

    func testSettleReturnsAtOnceWhenIdle() async throws {
        let (session, _, _) = try seeded()
        XCTAssertFalse(session.isRebuildPending)
        await session.rebuildsSettled()
        XCTAssertFalse(session.isRebuildPending)
    }
}
