//
//  AsyncRebuildTests.swift
//  modlr3dTests
//
//  Step 6b-1: the pure halves of the off-main rebuild queue. A memo warmed
//  off the main actor (`DocumentSession.warmRebuild`) must make the apply on
//  main a pure cache hit that plans exactly what a cold synchronous rebuild
//  plans, and the landing decision must pick apply / re-warm / inline / no-op
//  as designed. DocumentSession itself needs SwiftData, so only the static,
//  nonisolated parts are exercised here.
//

import XCTest
import simd
@testable import modlr3d

@MainActor
final class AsyncRebuildTests: XCTestCase {

    // MARK: - Fixture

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
                   withUnion: Bool = true) -> FeatureGraph {
            var nodes = [
                extrude(nodeA, sketch: sketchA, rect: rectA, body: bodyA,
                        distance: distanceA, seed: SIMD2(2, 2)),
                extrude(nodeB, sketch: sketchB, rect: rectB, body: bodyB,
                        distance: distanceB, seed: SIMD2(10, 10)),
            ]
            if withUnion {
                nodes.append(FeatureNode(id: nodeU, name: "U", kind: .boolean(
                    kind: .union, target: BodyRef(producer: nodeA, bodyID: bodyA),
                    tools: [BodyRef(producer: nodeB, bodyID: bodyB)]), outputBodyIDs: [bodyA]))
            }
            return FeatureGraph(nodes: nodes)
        }
    }

    /// The session's apply, minus SwiftData: plan, apply, adopt.
    private struct Applied {
        var doc: DesignDocument
        var cache: EvalCache
        var plan: RebuildPlan
    }

    private func apply(_ graph: FeatureGraph, on doc: DesignDocument, cache: EvalCache,
                       sketches: [Sketch], leading: [DocumentCommand] = []) -> Applied {
        var doc = doc
        var cache = cache
        let plan = RebuildPlanner.plan(
            editedGraph: graph, previousGraph: doc.features, document: doc,
            sketches: sketches, planes: [], naming: SignatureNaming(),
            cache: &cache, nextRevision: { doc.nextRevision() },
            leadingCommands: leading, title: "Rebuild")
        for command in plan.commands { command.apply(to: &doc) }
        doc.features = graph
        cache.adopt(Dictionary(uniqueKeysWithValues: doc.bodies.map { ($0.id, $0) }),
                    order: doc.features.nodes.map(\.id))
        return Applied(doc: doc, cache: cache, plan: plan)
    }

    private func warm(_ graph: FeatureGraph, sketches: [Sketch], cache: EvalCache) -> EvalCache {
        DocumentSession.warmRebuild(graph: graph, sketches: sketches, planes: [],
                                    naming: SignatureNaming(), cache: cache)
    }

    private func commandSignature(_ plan: RebuildPlan) -> [String] {
        plan.commands.map { command in
            switch command {
            case let add as AddBodyCommand: return "add \(add.body.id.raw)"
            case let replace as ReplaceBodyCommand: return "replace \(replace.after.id.raw)"
            case let delete as DeleteBodiesCommand:
                return "delete \(delete.removed.map(\.body.id.raw.uuidString).sorted())"
            default: return String(describing: type(of: command))
            }
        }
    }

    private func assertSameGeometry(_ a: DesignDocument, _ b: DesignDocument,
                                    file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.bodies.map(\.id), b.bodies.map(\.id), file: file, line: line)
        for (x, y) in zip(a.bodies, b.bodies) {
            XCTAssertEqual(x.render.triangleCount, y.render.triangleCount, file: file, line: line)
            let p = x.render.localAABB, q = y.render.localAABB
            XCTAssertLessThan(simd_reduce_max(simd_abs(p.min - q.min)), 1e-5, file: file, line: line)
            XCTAssertLessThan(simd_reduce_max(simd_abs(p.max - q.max)), 1e-5, file: file, line: line)
            XCTAssertEqual(MeasureKit.volume(of: x), MeasureKit.volume(of: y), accuracy: 1e-6,
                           file: file, line: line)
        }
    }

    // MARK: - detached == sync

    func testWarmedPlanMatchesColdPlanForExtrudeAndUnion() {
        let f = Fixture()
        let graph = f.graph()
        let cold = apply(graph, on: DesignDocument(), cache: EvalCache(), sketches: f.sketches)

        let warmed = warm(graph, sketches: f.sketches, cache: EvalCache())
        let detached = apply(graph, on: DesignDocument(), cache: warmed, sketches: f.sketches)

        XCTAssertEqual(detached.cache.lastRan, 0, "the apply after a warm is all cache hits")
        XCTAssertEqual(commandSignature(detached.plan), commandSignature(cold.plan))
        XCTAssertEqual(detached.plan.errors.count, cold.plan.errors.count)
        XCTAssertTrue(cold.plan.errors.isEmpty)
        XCTAssertEqual(detached.plan.resultBodyIDs, cold.plan.resultBodyIDs)
        assertSameGeometry(detached.doc, cold.doc)
    }

    func testWarmedPlanMatchesColdPlanForAnEditOfAnExistingNode() throws {
        let f = Fixture()
        let base = apply(f.graph(), on: DesignDocument(), cache: EvalCache(), sketches: f.sketches)
        var edited = f.graph(distanceB: 25)
        // Ride the edit as a leading command, the way `editFeature` does.
        let nodeB = try XCTUnwrap(base.doc.features.node(f.nodeB))
        let editedKind = try XCTUnwrap(edited.node(f.nodeB)).kind
        let edit = EditFeatureCommand(featureID: f.nodeB, before: nodeB.kind, after: editedKind)
        edited.rollbackIndex = base.doc.features.rollbackIndex

        let cold = apply(edited, on: base.doc, cache: base.cache, sketches: f.sketches, leading: [edit])
        XCTAssertGreaterThan(cold.cache.lastRan, 0)

        let warmed = warm(edited, sketches: f.sketches, cache: base.cache)
        let detached = apply(edited, on: base.doc, cache: warmed, sketches: f.sketches, leading: [edit])

        XCTAssertEqual(detached.cache.lastRan, 0)
        XCTAssertEqual(commandSignature(detached.plan), commandSignature(cold.plan))
        XCTAssertTrue(detached.plan.commands.first is EditFeatureCommand)
        XCTAssertEqual(detached.plan.resultBodyIDs, cold.plan.resultBodyIDs)
        assertSameGeometry(detached.doc, cold.doc)
    }

    func testWarmDoesNotMutateItsInputCache() {
        let f = Fixture()
        let base = apply(f.graph(), on: DesignDocument(), cache: EvalCache(), sketches: f.sketches)
        let input = base.cache
        let fingerprints = input.entries.mapValues(\.fingerprint)
        let warmed = warm(f.graph(distanceA: 30), sketches: f.sketches, cache: input)
        XCTAssertEqual(input.entries.mapValues(\.fingerprint), fingerprints)
        XCTAssertEqual(input.lastRan, base.cache.lastRan)
        XCTAssertNotEqual(warmed.entries.mapValues(\.fingerprint), fingerprints,
                          "the warmed copy remembers the edited node")
    }

    // MARK: - Landing decision

    func testLandingDecisionTable() {
        typealias S = DocumentSession
        XCTAssertEqual(S.rebuildLandingDecision(builderReturnedNil: false, changeCountMoved: false,
                                                evaluatedKey: 1, currentKey: 1, attempt: 1), .apply)
        XCTAssertEqual(S.rebuildLandingDecision(builderReturnedNil: false, changeCountMoved: true,
                                                evaluatedKey: 7, currentKey: 7, attempt: 1), .apply)
        XCTAssertEqual(S.rebuildLandingDecision(builderReturnedNil: false, changeCountMoved: true,
                                                evaluatedKey: 7, currentKey: 8, attempt: 1), .reevaluate)
        XCTAssertEqual(S.rebuildLandingDecision(builderReturnedNil: false, changeCountMoved: true,
                                                evaluatedKey: nil, currentKey: nil, attempt: 2), .reevaluate)
        XCTAssertEqual(S.rebuildLandingDecision(builderReturnedNil: false, changeCountMoved: true,
                                                evaluatedKey: 7, currentKey: 8,
                                                attempt: S.maxDetachedRebuildAttempts), .applyInline)
        XCTAssertEqual(S.rebuildLandingDecision(builderReturnedNil: true, changeCountMoved: true,
                                                evaluatedKey: 7, currentKey: nil, attempt: 1), .noop)
    }

    // MARK: - Concurrency

    func testConcurrentWarmsAreIndependent() async {
        let f = Fixture()
        let sketches = f.sketches
        let graphA = f.graph(distanceA: 12)
        let graphB = f.graph(distanceB: 18)
        async let a = Task.detached {
            DocumentSession.warmRebuild(graph: graphA, sketches: sketches, planes: [],
                                        naming: SignatureNaming(), cache: EvalCache())
        }.value
        async let b = Task.detached {
            DocumentSession.warmRebuild(graph: graphB, sketches: sketches, planes: [],
                                        naming: SignatureNaming(), cache: EvalCache())
        }.value
        let (warmA, warmB) = await (a, b)

        func revisions(_ cache: EvalCache) -> Set<UInt64> {
            var out = Set<UInt64>()
            for entry in cache.entries.values {
                for op in entry.delta.ops {
                    if case let .put(body, _, _) = op { out.insert(body.meshRevision) }
                }
            }
            return out
        }
        let ra = revisions(warmA), rb = revisions(warmB)
        XCTAssertFalse(ra.isEmpty); XCTAssertFalse(rb.isEmpty)
        XCTAssertTrue(ra.isDisjoint(with: rb), "each warm mints from its own scratch block")
        XCTAssertTrue(ra.allSatisfy { $0 >= DocumentSession.scratchRevisionBase })

        // Each warm is a valid memo for its own graph and nothing else leaked in.
        let appliedA = apply(graphA, on: DesignDocument(), cache: warmA, sketches: sketches)
        let appliedB = apply(graphB, on: DesignDocument(), cache: warmB, sketches: sketches)
        XCTAssertEqual(appliedA.cache.lastRan, 0)
        XCTAssertEqual(appliedB.cache.lastRan, 0)
        let coldA = apply(graphA, on: DesignDocument(), cache: EvalCache(), sketches: sketches)
        assertSameGeometry(appliedA.doc, coldA.doc)
    }

    // MARK: - Merging a warmed memo into the live one

    private func entry(_ fingerprint: UInt64) -> EvalCacheEntry {
        EvalCacheEntry(fingerprint: fingerprint, delta: EvalNodeDelta())
    }

    func testMergedMemoKeepsLiveOnlyNodesAndFoldsLiveEntriesIntoAlternates() {
        let shared = FeatureID(), liveOnly = FeatureID(), warmOnly = FeatureID()
        var warmed = EvalCache()
        warmed.entries[shared] = entry(1)
        warmed.entries[warmOnly] = entry(9)
        warmed.lastRan = 3; warmed.lastSkipped = 4
        var live = EvalCache()
        live.entries[shared] = entry(2)
        live.entries[liveOnly] = entry(5)
        live.alternates[liveOnly] = [entry(6)]

        let merged = DocumentSession.mergedMemo(warmed: warmed, live: live)
        XCTAssertEqual(merged.entries[liveOnly]?.fingerprint, 5, "a node only live knows survives")
        XCTAssertEqual(merged.alternates[liveOnly]?.map(\.fingerprint), [6])
        XCTAssertEqual(merged.entries[warmOnly]?.fingerprint, 9)
        XCTAssertEqual(merged.entries[shared]?.fingerprint, 1, "warmed's entry wins")
        XCTAssertEqual(merged.alternates[shared]?.map(\.fingerprint), [2], "live's entry kept as an alternate")
        XCTAssertEqual(merged.lastRan, 3); XCTAssertEqual(merged.lastSkipped, 4)
    }

    func testMergedMemoCapsAlternatesAndNeverRepeatsTheCurrentFingerprint() {
        let node = FeatureID()
        var warmed = EvalCache()
        warmed.entries[node] = entry(1)
        warmed.alternates[node] = [entry(2)]
        var live = EvalCache()
        live.entries[node] = entry(1)               // same as warmed's current
        live.alternates[node] = [entry(2), entry(3), entry(4), entry(1)]

        let merged = DocumentSession.mergedMemo(warmed: warmed, live: live)
        let alts = merged.alternates[node]?.map(\.fingerprint) ?? []
        XCTAssertEqual(alts, [2, 3], "warmed's first, de-duplicated, capped")
        XCTAssertLessThanOrEqual(alts.count, EvalCache.maxAlternatesPerNode)
        XCTAssertFalse(alts.contains(1))
        XCTAssertEqual(merged.entries[node]?.fingerprint, 1)
    }

    // MARK: - Between-node cancellation

    func testBetweenNodeCancellationStopsEarlyAndPreservesDownstreamEntries() {
        let f = Fixture()
        let base = apply(f.graph(), on: DesignDocument(), cache: EvalCache(), sketches: f.sketches)
        let originalB = base.cache.entries[f.nodeB]?.fingerprint
        let originalU = base.cache.entries[f.nodeU]?.fingerprint
        XCTAssertNotNil(originalB); XCTAssertNotNil(originalU)

        let edited = f.graph(distanceA: 20)
        var cache = base.cache
        var checks = 0
        var counter = DocumentSession.reserveScratchRevisions()
        let result = edited.evaluate(
            sketches: f.sketches, planes: [], naming: SignatureNaming(),
            nextRevision: { counter &+= 1; return counter },
            cache: &cache,
            isCancelled: {
                checks += 1
                // Allow nodeA (checks == 1), cancel before nodeB (checks == 2).
                return checks > 1
            })

        XCTAssertTrue(result.wasCancelled)
        XCTAssertTrue(result.bodies.isEmpty)
        XCTAssertTrue(result.errors.isEmpty)
        XCTAssertEqual(cache.lastRan, 1, "only nodeA ran before cancellation")
        XCTAssertEqual(cache.lastSkipped, 0)
        XCTAssertNotEqual(cache.entries[f.nodeA]?.fingerprint, base.cache.entries[f.nodeA]?.fingerprint)
        XCTAssertEqual(cache.entries[f.nodeB]?.fingerprint, originalB,
                       "untouched downstream entries survive cancellation")
        XCTAssertEqual(cache.entries[f.nodeU]?.fingerprint, originalU)
    }

    func testWarmRebuildAndBadgeReplayRespectCancellation() {
        let f = Fixture()
        let base = apply(f.graph(), on: DesignDocument(), cache: EvalCache(), sketches: f.sketches)
        let edited = f.graph(distanceA: 25)

        let warmed = DocumentSession.warmRebuild(
            graph: edited, sketches: f.sketches, planes: [],
            naming: SignatureNaming(), cache: base.cache,
            isCancelled: { true })
        XCTAssertEqual(warmed.entries[f.nodeA]?.fingerprint, base.cache.entries[f.nodeA]?.fingerprint)
        XCTAssertEqual(warmed.lastRan, 0)

        let replay = DocumentSession.badgeReplay(
            features: edited, sketches: f.sketches, planes: [],
            naming: SignatureNaming(), cache: base.cache, knownKey: nil,
            isCancelled: { true })
        XCTAssertNil(replay)
    }
}
