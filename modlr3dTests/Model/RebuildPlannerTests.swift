//
//  RebuildPlannerTests.swift
//  modlr3dTests
//
//  The rebuild diff — skip-unchanged replace, add, delete-consumed, metadata
//  preservation, leading commands — as pure values (docs/OFF_MAIN_EVAL_DESIGN.md
//  slice 0). Until the planner was extracted these semantics were exercised
//  only by the 46-minute UI suite, because DocumentSession needs SwiftData.
//

import XCTest
import simd
@testable import modlr3d

@MainActor
final class RebuildPlannerTests: XCTestCase {

    /// A minimal stand-in for the session's rebuild loop: one document, one
    /// memo, revisions minted from the DOCUMENT's counter (as the session
    /// does, so replay-minted and apply-minted revisions never collide),
    /// commands applied, memo adopted to the applied bodies.
    @MainActor
    private final class MiniSession {
        var doc = DesignDocument()
        var cache = EvalCache()

        @discardableResult
        func rebuild(_ graph: FeatureGraph, leading: [DocumentCommand] = [],
                     sketches: [Sketch]) -> RebuildPlan {
            let plan = RebuildPlanner.plan(
                editedGraph: graph, previousGraph: doc.features, document: doc,
                sketches: sketches, planes: [], naming: SignatureNaming(),
                cache: &cache, nextRevision: { self.doc.nextRevision() },
                leadingCommands: leading, title: "Rebuild")
            for command in plan.commands { command.apply(to: &doc) }
            doc.features = graph
            cache.adopt(Dictionary(uniqueKeysWithValues: doc.bodies.map { ($0.id, $0) }),
                        order: doc.features.nodes.map(\.id))
            return plan
        }
    }

    private struct Fixture {
        let sketchA = SketchID(), sketchB = SketchID()
        let rectA = UUID(), rectB = UUID()
        let nodeA = FeatureID(), nodeB = FeatureID(), nodeU = FeatureID()
        let bodyA = BodyID(), bodyB = BodyID()

        var sketches: [Sketch] {
            [Sketch(id: sketchA, name: "A", plane: .ground, entities: [
                .rect(id: rectA, min: SIMD2(0, 0), max: SIMD2(10, 10))]),
             Sketch(id: sketchB, name: "B", plane: .ground, entities: [
                .rect(id: rectB, min: SIMD2(5, 5), max: SIMD2(15, 15))])]
        }

        func extrude(_ id: FeatureID, sketch: SketchID, rect: UUID, body: BodyID,
                     distance: Double, seed: SIMD2<Double>) -> FeatureNode {
            FeatureNode(id: id, name: "E", kind: .extrude(
                profile: ProfileRef(sketchID: sketch, entityIDs: [rect],
                                    holeEntityIDs: [], seedPoint: seed),
                plane: PlaneRef(source: .sketch(sketch)), distance: Expr(value: distance),
                symmetric: false, boolean: BooleanIntent(op: .newBody, resolvedTargets: []),
                extraProfiles: []), outputBodyIDs: [body])
        }

        func graph(distanceA: Double = 10, distanceB: Double = 10,
                   withB: Bool = true, withUnion: Bool = false) -> FeatureGraph {
            var nodes = [extrude(nodeA, sketch: sketchA, rect: rectA, body: bodyA,
                                 distance: distanceA, seed: SIMD2(2, 2))]
            if withB {
                nodes.append(extrude(nodeB, sketch: sketchB, rect: rectB, body: bodyB,
                                     distance: distanceB, seed: SIMD2(10, 10)))
            }
            if withUnion {
                nodes.append(FeatureNode(id: nodeU, name: "U", kind: .boolean(
                    kind: .union, target: BodyRef(producer: nodeA, bodyID: bodyA),
                    tools: [BodyRef(producer: nodeB, bodyID: bodyB)]), outputBodyIDs: [bodyA]))
            }
            return FeatureGraph(nodes: nodes)
        }
    }

    private func kinds(_ plan: RebuildPlan) -> (add: Int, replace: Int, delete: Int, edit: Int) {
        (plan.commands.filter { $0 is AddBodyCommand }.count,
         plan.commands.filter { $0 is ReplaceBodyCommand }.count,
         plan.commands.filter { $0 is DeleteBodiesCommand }.count,
         plan.commands.filter { $0 is EditFeatureCommand }.count)
    }

    func testFreshDocumentAddsEveryProducedBody() {
        let f = Fixture(), s = MiniSession()
        let plan = s.rebuild(f.graph(), sketches: f.sketches)
        XCTAssertEqual(kinds(plan).add, 2)
        XCTAssertEqual(kinds(plan).replace, 0); XCTAssertEqual(kinds(plan).delete, 0)
        XCTAssertEqual(s.doc.bodies.count, 2)
        XCTAssertEqual(Set(plan.resultBodyIDs), [f.bodyA, f.bodyB])
        XCTAssertTrue(plan.errors.isEmpty)
    }

    /// The memo + skip-unchanged, pinned purely: an identical rebuild after
    /// adoption produces NO commands at all — no replace, no re-mint.
    func testUnchangedRebuildProducesNoCommands() {
        let f = Fixture(), s = MiniSession()
        s.rebuild(f.graph(), sketches: f.sketches)
        let revisions = s.doc.bodies.map(\.meshRevision)
        let plan = s.rebuild(f.graph(), sketches: f.sketches)
        XCTAssertTrue(plan.commands.isEmpty, "nothing changed: nothing to perform")
        XCTAssertEqual(s.cache.lastSkipped, 2); XCTAssertEqual(s.cache.lastRan, 0)
        XCTAssertEqual(s.doc.bodies.map(\.meshRevision), revisions, "revisions untouched")
    }

    func testEditingOneNodeReplacesOnlyItsBody() throws {
        let f = Fixture(), s = MiniSession()
        s.rebuild(f.graph(), sketches: f.sketches)
        let before = try XCTUnwrap(s.doc.body(with: f.bodyB))
        let plan = s.rebuild(f.graph(distanceB: 20), sketches: f.sketches)
        XCTAssertEqual(kinds(plan).replace, 1); XCTAssertEqual(kinds(plan).add, 0)
        let replace = try XCTUnwrap(plan.commands.first { $0 is ReplaceBodyCommand } as? ReplaceBodyCommand)
        XCTAssertEqual(replace.after.id, f.bodyB)
        let after = try XCTUnwrap(s.doc.body(with: f.bodyB))
        XCTAssertGreaterThan(MeasureKit.volume(of: after), MeasureKit.volume(of: before))
        XCTAssertNotEqual(after.meshRevision, before.meshRevision)
    }

    func testRemovingANodeDeletesItsOrphanedBody() throws {
        let f = Fixture(), s = MiniSession()
        s.rebuild(f.graph(), sketches: f.sketches)
        let plan = s.rebuild(f.graph(withB: false), sketches: f.sketches)
        XCTAssertEqual(kinds(plan).delete, 1)
        let delete = try XCTUnwrap(plan.commands.first { $0 is DeleteBodiesCommand } as? DeleteBodiesCommand)
        XCTAssertEqual(delete.removed.map(\.body.id), [f.bodyB])
        XCTAssertEqual(s.doc.bodies.map(\.id), [f.bodyA])
        XCTAssertEqual(kinds(plan).replace, 0, "A was untouched (spliced)")
    }

    /// A boolean consumes its tool: on a fresh document only the target is
    /// added; editing the tool afterwards replaces the target (the union
    /// re-ran) and never tries to delete a tool that was never in the document.
    func testConsumedToolNeverReachesTheDocument() throws {
        let f = Fixture(), s = MiniSession()
        let first = s.rebuild(f.graph(withUnion: true), sketches: f.sketches)
        XCTAssertEqual(kinds(first).add, 1); XCTAssertEqual(kinds(first).delete, 0)
        XCTAssertEqual(s.doc.bodies.map(\.id), [f.bodyA])
        let edited = s.rebuild(f.graph(distanceB: 20, withUnion: true), sketches: f.sketches)
        XCTAssertEqual(kinds(edited).replace, 1); XCTAssertEqual(kinds(edited).add, 0)
        XCTAssertEqual(kinds(edited).delete, 0)
    }

    /// Steps of one kind share a name ("Extrude"); the bodies they make do not:
    /// each is a numbered "Body", skipping names already in the document.
    func testNewBodiesAreNumberedSoNoTwoShareAName() throws {
        let f = Fixture(), s = MiniSession()
        s.rebuild(f.graph(withB: false), sketches: f.sketches)
        XCTAssertEqual(s.doc.body(with: f.bodyA)?.name, "Body 1")
        s.rebuild(f.graph(), sketches: f.sketches)
        XCTAssertEqual(s.doc.body(with: f.bodyB)?.name, "Body 2")
        // An edit keeps both names.
        s.rebuild(f.graph(distanceA: 20, distanceB: 20), sketches: f.sketches)
        XCTAssertEqual(s.doc.bodies.map(\.name).sorted(), ["Body 1", "Body 2"])

        let both = MiniSession()
        both.rebuild(f.graph(), sketches: f.sketches)
        XCTAssertEqual(both.doc.bodies.map(\.name).sorted(), ["Body 1", "Body 2"], "two in one rebuild")
    }

    /// Built to here moved back and on again: a body keeps its name, also one
    /// the user gave it.
    func testABodyTheHistoryMakesAgainGetsItsNameBack() throws {
        let f = Fixture(), s = MiniSession()
        s.rebuild(f.graph(), sketches: f.sketches)
        let index = try XCTUnwrap(s.doc.bodyIndex(of: f.bodyB))
        s.doc.bodies[index].name = "Bracket"
        var back = f.graph()
        back.rollbackIndex = 1
        s.rebuild(back, sketches: f.sketches)
        XCTAssertNil(s.doc.body(with: f.bodyB))
        s.rebuild(f.graph(), sketches: f.sketches)
        XCTAssertEqual(s.doc.body(with: f.bodyB)?.name, "Bracket")
    }

    /// A pattern step makes several bodies under its one name.
    func testPatternCopiesAreNumbered() {
        let f = Fixture(), s = MiniSession()
        var graph = f.graph(withB: false)
        graph.nodes.append(FeatureNode(name: "Pattern", kind: .pattern(
            body: BodyRef(producer: f.nodeA, bodyID: f.bodyA),
            spec: PatternSpec(axis: SIMD3(1, 0, 0), count: 4, spacing: 30)),
            outputBodyIDs: [BodyID(), BodyID(), BodyID()]))
        s.rebuild(graph, sketches: f.sketches)
        XCTAssertEqual(s.doc.bodies.map(\.name).sorted(), ["Body 1", "Body 2", "Body 3", "Body 4"])
    }

    /// A pattern's extra source is a real dependency: editing its producer
    /// rebuilds that source's copies, and suppressing it breaks the step.
    func testPatternExtraBodyIsADependency() throws {
        let f = Fixture(), s = MiniSession()
        let patternID = FeatureID()
        let copies = [BodyID(), BodyID()]   // one copy of A, then one of B
        func graph(distanceB: Double, suppressB: Bool = false) -> FeatureGraph {
            var g = f.graph(distanceB: distanceB)
            if suppressB, let i = g.index(of: f.nodeB) { g.nodes[i].suppressed = true }
            g.nodes.append(FeatureNode(id: patternID, name: "Pattern", kind: .pattern(
                body: BodyRef(producer: f.nodeA, bodyID: f.bodyA),
                spec: PatternSpec(kind: .linear, directions: [PatternDirection(axis: SIMD3(1, 0, 0), distance: 40, count: 2)]),
                extraBodies: [BodyRef(producer: f.nodeB, bodyID: f.bodyB)]), outputBodyIDs: copies))
            return g
        }
        s.rebuild(graph(distanceB: 10), sketches: f.sketches)
        XCTAssertEqual(s.doc.bodies.count, 4)
        let before = try XCTUnwrap(s.doc.body(with: copies[1]))
        let plan = s.rebuild(graph(distanceB: 20), sketches: f.sketches)
        let replaced = Set(plan.commands.compactMap { ($0 as? ReplaceBodyCommand)?.after.id })
        XCTAssertTrue(replaced.contains(copies[1]), "B's copy follows B's edit")
        let after = try XCTUnwrap(s.doc.body(with: copies[1]))
        XCTAssertGreaterThan(MeasureKit.volume(of: after), MeasureKit.volume(of: before))

        let broken = s.rebuild(graph(distanceB: 20, suppressB: true), sketches: f.sketches)
        guard case .brokenRef? = broken.errors[patternID] else { return XCTFail("\(broken.errors)") }
    }

    func testReplacePreservesUserMetadata() throws {
        let f = Fixture(), s = MiniSession()
        s.rebuild(f.graph(), sketches: f.sketches)
        let i = try XCTUnwrap(s.doc.bodyIndex(of: f.bodyA))
        s.doc.bodies[i].name = "Custom name"
        s.doc.bodies[i].isHidden = true
        let plan = s.rebuild(f.graph(distanceA: 20), sketches: f.sketches)
        let replace = try XCTUnwrap(plan.commands.first { $0 is ReplaceBodyCommand } as? ReplaceBodyCommand)
        XCTAssertEqual(replace.after.name, "Custom name")
        XCTAssertTrue(replace.after.isHidden)
    }

    /// Leading commands come first and, on their own, make the plan
    /// non-empty — an edit that changes no geometry still records itself.
    func testLeadingCommandsComeFirstEvenWhenGeometryIsUnchanged() throws {
        let f = Fixture(), s = MiniSession()
        s.rebuild(f.graph(), sketches: f.sketches)
        let node = try XCTUnwrap(f.graph().node(f.nodeA))
        let edit = EditFeatureCommand(featureID: f.nodeA, before: node.kind, after: node.kind)
        let plan = s.rebuild(f.graph(), leading: [edit], sketches: f.sketches)
        XCTAssertEqual(plan.commands.count, 1)
        XCTAssertTrue(plan.commands[0] is EditFeatureCommand)
    }

    // MARK: Delete Body (2026-12-03: a deleted solid came back on the next extrude)

    /// The bug, pinned: taking a history-made body out of the document alone
    /// does not survive the next rebuild — the replay adds it back.
    func testDocumentOnlyDeleteComesBackAtTheNextRebuild() {
        let f = Fixture(), s = MiniSession()
        s.rebuild(f.graph(withB: false), sketches: f.sketches)
        DeleteBodiesCommand(ids: [f.bodyA], document: s.doc).apply(to: &s.doc)
        XCTAssertTrue(s.doc.bodies.isEmpty)
        s.rebuild(f.graph(), sketches: f.sketches)
        XCTAssertEqual(Set(s.doc.bodies.map(\.id)), [f.bodyA, f.bodyB],
                       "why Delete has to be recorded in the history")
    }

    /// The fix: a `.deleteBody` node removes the body at this rebuild and
    /// keeps it gone when a new sketch is extruded afterwards; taking the
    /// node out of the history brings the body back.
    func testRecordedDeleteStaysDeletedAcrossLaterRebuilds() throws {
        let f = Fixture(), s = MiniSession()
        s.rebuild(f.graph(withB: false), sketches: f.sketches)
        var graph = f.graph(withB: false)
        let delete = FeatureNode(name: "Delete", kind: .deleteBody(
            bodies: [BodyRef(producer: f.nodeA, bodyID: f.bodyA)]), outputBodyIDs: [])
        graph.nodes.append(delete)
        let plan = s.rebuild(graph, sketches: f.sketches)
        XCTAssertEqual(kinds(plan).delete, 1)
        XCTAssertTrue(s.doc.bodies.isEmpty)
        XCTAssertTrue(plan.errors.isEmpty)

        graph.nodes.append(f.extrude(f.nodeB, sketch: f.sketchB, rect: f.rectB, body: f.bodyB,
                                     distance: 10, seed: SIMD2(10, 10)))
        let next = s.rebuild(graph, sketches: f.sketches)
        XCTAssertEqual(s.doc.bodies.map(\.id), [f.bodyB], "only the new extrude")
        XCTAssertEqual(kinds(next).add, 1)
        XCTAssertTrue(next.errors.isEmpty)

        graph.nodes.removeAll { $0.id == delete.id }
        s.rebuild(graph, sketches: f.sketches)
        XCTAssertEqual(Set(s.doc.bodies.map(\.id)), [f.bodyA, f.bodyB])
    }

    /// A delete whose body is already gone (consumed upstream) is reported
    /// rather than silently kept, and the node still codes round-trip.
    func testDeleteBodyOfAMissingBodyIsABrokenRef() throws {
        let f = Fixture(), s = MiniSession()
        let missing = FeatureNode(name: "Delete", kind: .deleteBody(
            bodies: [BodyRef(producer: f.nodeB, bodyID: BodyID())]), outputBodyIDs: [])
        var graph = f.graph(withB: false)
        graph.nodes.append(missing)
        let plan = s.rebuild(graph, sketches: f.sketches)
        XCTAssertEqual(plan.errors[missing.id], .brokenRef("deleted body unresolved"))
        XCTAssertEqual(s.doc.bodies.map(\.id), [f.bodyA])

        let data = try JSONEncoder().encode(graph)
        let decoded = try JSONDecoder().decode(FeatureGraph.self, from: data)
        guard case let .deleteBody(bodies)? = decoded.nodes.last?.kind else {
            return XCTFail("kind did not round-trip")
        }
        guard case let .deleteBody(original) = missing.kind else { return XCTFail() }
        XCTAssertEqual(bodies, original)
    }

    func testFailedReplayPreservesExistingClosedSolid() throws {
        let f = Fixture(), s = MiniSession()
        s.rebuild(f.graph(withB: false), sketches: f.sketches)
        let original = try XCTUnwrap(s.doc.body(with: f.bodyA))
        XCTAssertTrue(MeshIntegrity.isClosed(original.render))

        // Degraded candidate (empty mesh / no solid).
        var degraded = original
        degraded.brep = nil
        degraded.render = RenderMesh(positions: [], normals: [], indices: [])

        XCTAssertTrue(RebuildPlanner.shouldKeepExistingSolid(
            existing: original, candidate: degraded, hasErrors: true))
        XCTAssertFalse(RebuildPlanner.shouldKeepExistingSolid(
            existing: original, candidate: degraded, hasErrors: false))
        XCTAssertFalse(RebuildPlanner.shouldKeepExistingSolid(
            existing: original, candidate: original, hasErrors: true))
    }

    func testFailingNodeReferencingBodyPreservesClosedSolid() throws {
        let f = Fixture(), s = MiniSession()
        s.rebuild(f.graph(withB: false), sketches: f.sketches)
        let original = try XCTUnwrap(s.doc.body(with: f.bodyA))
        XCTAssertTrue(MeshIntegrity.isClosed(original.render))

        var graph = f.graph(withB: false)
        let failingShell = FeatureNode(
            name: "Shell",
            kind: .shell(
                body: BodyRef(producer: f.nodeA, bodyID: f.bodyA),
                openFaces: [],
                thickness: Expr(value: 0), corner: nil
            ),
            outputBodyIDs: []
        )
        graph.nodes.append(failingShell)

        let plan = s.rebuild(graph, sketches: f.sketches)
        XCTAssertNotNil(plan.errors[failingShell.id])
        XCTAssertTrue(
            RebuildPlanner.errorAffectedBodyIDs(in: graph, errors: plan.errors).contains(f.bodyA)
        )
        let downgrades = plan.commands.compactMap { $0 as? ReplaceBodyCommand }.filter { command in
            command.after.id == f.bodyA && !MeshIntegrity.isClosed(command.after.render)
        }
        XCTAssertTrue(downgrades.isEmpty, "must not emit a ReplaceBodyCommand downgrading bodyA")

        let after = try XCTUnwrap(s.doc.body(with: f.bodyA))
        XCTAssertTrue(MeshIntegrity.isClosed(after.render))
        if let brep = after.brep {
            XCTAssertGreaterThan(OCCTKernel.solidCount(brep), 0)
        }
    }

    func testErrorOnUnrelatedBodyDoesNotPutBodyAInErrorAffectedBodyIDs() throws {
        let f = Fixture(), s = MiniSession()
        var graph = f.graph()
        let failingShellB = FeatureNode(
            name: "Shell B",
            kind: .shell(
                body: BodyRef(producer: f.nodeB, bodyID: f.bodyB),
                openFaces: [],
                thickness: Expr(value: 0), corner: nil
            ),
            outputBodyIDs: []
        )
        graph.nodes.append(failingShellB)

        let plan = s.rebuild(graph, sketches: f.sketches)
        XCTAssertNotNil(plan.errors[failingShellB.id])

        let affectedFromPlan = RebuildPlanner.errorAffectedBodyIDs(in: graph, errors: plan.errors)
        XCTAssertTrue(affectedFromPlan.contains(f.bodyB))
        XCTAssertFalse(affectedFromPlan.contains(f.bodyA))

        let affectedFromNodeB = RebuildPlanner.errorAffectedBodyIDs(
            in: graph,
            errors: [f.nodeB: .kernelFailure("unrelated failure")]
        )
        XCTAssertEqual(affectedFromNodeB, [f.bodyB])
        XCTAssertFalse(affectedFromNodeB.contains(f.bodyA))
    }
}
