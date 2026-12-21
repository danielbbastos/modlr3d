//
//  EvalMemoAlternatesTests.swift
//  modlr3dTests
//
//  The replay memo keeps a few previous results per node, so undo/redo,
//  re-edits, un-suppress and roll-forward splice instead of re-running.
//  Pure values: FeatureGraph + sketches, no session.
//

import XCTest
import simd
@testable import modlr3d

final class EvalMemoAlternatesTests: XCTestCase {

    private struct Fixture {
        let sketchA = SketchID(), sketchB = SketchID()
        let rectA = UUID(), rectB = UUID()
        let nodeA = FeatureID(), nodeB = FeatureID(), nodeU = FeatureID()
        let bodyA = BodyID(), bodyB = BodyID()

        func sketches() -> [Sketch] {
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
                   withB: Bool = true, rollback: Int? = nil) -> FeatureGraph {
            var nodes = [extrude(nodeA, sketch: sketchA, rect: rectA, body: bodyA,
                                 distance: distanceA, seed: SIMD2(2, 2))]
            if withB {
                nodes.append(extrude(nodeB, sketch: sketchB, rect: rectB, body: bodyB,
                                     distance: distanceB, seed: SIMD2(10, 10)))
            }
            nodes.append(FeatureNode(id: nodeU, name: "U", kind: .boolean(
                kind: .union, target: BodyRef(producer: nodeA, bodyID: bodyA),
                tools: [BodyRef(producer: nodeB, bodyID: bodyB)]), outputBodyIDs: [bodyA]))
            var g = FeatureGraph(nodes: nodes)
            g.rollbackIndex = rollback
            return g
        }
    }

    private var counter: UInt64 = 0

    private func replay(_ graph: FeatureGraph, _ sketches: [Sketch],
                        cache: inout EvalCache) -> EvalResult {
        graph.evaluate(sketches: sketches, planes: [], naming: SignatureNaming(),
                       nextRevision: { self.counter += 1; return self.counter }, cache: &cache)
    }

    private func assertSameBodies(_ a: EvalResult, _ b: EvalResult, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.bodies.map(\.id), b.bodies.map(\.id), file: file, line: line)
        XCTAssertEqual(a.bodies.map(\.meshRevision), b.bodies.map(\.meshRevision), file: file, line: line)
        for (x, y) in zip(a.bodies, b.bodies) {
            XCTAssertEqual(MeasureKit.volume(of: x), MeasureKit.volume(of: y), accuracy: 1e-9, file: file, line: line)
            XCTAssertEqual(x.render.positions.count, y.render.positions.count, file: file, line: line)
        }
    }

    func testRevertingAnEditSplicesEverything() {
        let f = Fixture(); var cache = EvalCache()
        let original = replay(f.graph(), f.sketches(), cache: &cache)
        _ = replay(f.graph(distanceA: 20), f.sketches(), cache: &cache)
        XCTAssertGreaterThan(cache.lastRan, 0)
        let back = replay(f.graph(), f.sketches(), cache: &cache)
        XCTAssertEqual(cache.lastRan, 0)
        XCTAssertEqual(cache.lastSkipped, 3)
        assertSameBodies(back, original)
    }

    func testRevertingTheToolSplicesDownstreamToo() {
        let f = Fixture(); var cache = EvalCache()
        let original = replay(f.graph(), f.sketches(), cache: &cache)
        _ = replay(f.graph(distanceB: 30), f.sketches(), cache: &cache)
        XCTAssertEqual(cache.lastRan, 2, "tool and union re-run")
        let back = replay(f.graph(), f.sketches(), cache: &cache)
        XCTAssertEqual(cache.lastRan, 0)
        assertSameBodies(back, original)
    }

    func testCapEvictsTheOldestAlternate() {
        let f = Fixture(); var cache = EvalCache()
        for d in [10.0, 11, 12, 13, 14] { _ = replay(f.graph(distanceA: d), f.sketches(), cache: &cache) }
        XCTAssertEqual(cache.alternates[f.nodeA]?.count, EvalCache.maxAlternatesPerNode)
        _ = replay(f.graph(distanceA: 10), f.sketches(), cache: &cache)
        XCTAssertGreaterThanOrEqual(cache.lastRan, 2, "evicted: A and the union run again")
        // The most recent alternate still splices.
        _ = replay(f.graph(distanceA: 14), f.sketches(), cache: &cache)
        XCTAssertEqual(cache.lastRan, 0, "14 was retained as an alternate")
    }

    func testUnsuppressRunsNothing() {
        let f = Fixture(); var cache = EvalCache()
        _ = replay(f.graph(), f.sketches(), cache: &cache)
        var suppressed = f.graph()
        suppressed.nodes[1].suppressed = true
        _ = replay(suppressed, f.sketches(), cache: &cache)
        XCTAssertNotNil(cache.alternates[f.nodeB], "the suppressed node's result is retained")
        _ = replay(f.graph(), f.sketches(), cache: &cache)
        XCTAssertEqual(cache.lastRan, 0)
    }

    func testRollbackThenRollForwardRunsNothing() {
        let f = Fixture(); var cache = EvalCache()
        _ = replay(f.graph(), f.sketches(), cache: &cache)
        _ = replay(f.graph(rollback: 1), f.sketches(), cache: &cache)
        XCTAssertEqual(cache.entries.count, 1)
        _ = replay(f.graph(), f.sketches(), cache: &cache)
        XCTAssertEqual(cache.lastRan, 0)
        XCTAssertEqual(cache.lastSkipped, 3)
    }

    func testRemovedNodeIsPrunedFromAlternates() {
        let f = Fixture(); var cache = EvalCache()
        _ = replay(f.graph(distanceB: 10), f.sketches(), cache: &cache)
        _ = replay(f.graph(distanceB: 20), f.sketches(), cache: &cache)
        XCTAssertNotNil(cache.alternates[f.nodeB])
        _ = replay(f.graph(withB: false), f.sketches(), cache: &cache)
        XCTAssertNil(cache.alternates[f.nodeB])
        XCTAssertNil(cache.entries[f.nodeB])
    }

    func testReplayWithAlternateMatchesUncachedReplay() {
        let f = Fixture(); var cache = EvalCache()
        _ = replay(f.graph(), f.sketches(), cache: &cache)
        _ = replay(f.graph(distanceA: 25), f.sketches(), cache: &cache)
        let cached = replay(f.graph(), f.sketches(), cache: &cache)
        XCTAssertEqual(cache.lastRan, 0)
        var fresh: UInt64 = 0
        let uncached = f.graph().evaluate(sketches: f.sketches(), planes: [], naming: SignatureNaming(),
                                          nextRevision: { fresh += 1; return fresh })
        XCTAssertEqual(cached.bodies.map(\.id), uncached.bodies.map(\.id))
        for (c, u) in zip(cached.bodies, uncached.bodies) {
            XCTAssertEqual(MeasureKit.volume(of: c), MeasureKit.volume(of: u), accuracy: 1e-9)
            XCTAssertEqual(c.render.positions.count, u.render.positions.count)
            XCTAssertEqual(c.render.triangleCount, u.render.triangleCount)
            XCTAssertEqual(c.render.localAABB.min, u.render.localAABB.min)
            XCTAssertEqual(c.render.localAABB.max, u.render.localAABB.max)
        }
        XCTAssertEqual(cached.errors, uncached.errors)
    }

    func testBadgeReplay() {
        let f = Fixture()
        // Union whose tool node is missing: a broken ref.
        var graph = f.graph()
        graph.nodes.remove(at: 1)
        let sketches = f.sketches()
        let key = graph.evalInputsKey(sketches: sketches, planes: [])
        XCTAssertNil(DocumentSession.badgeReplay(features: graph, sketches: sketches, planes: [],
                                                 naming: SignatureNaming(), cache: EvalCache(),
                                                 knownKey: key))
        var fresh: UInt64 = 0
        let sync = graph.evaluate(sketches: sketches, planes: [], naming: SignatureNaming(),
                                  nextRevision: { fresh += 1; return fresh })
        XCTAssertFalse(sync.errors.isEmpty)
        let replay = DocumentSession.badgeReplay(features: graph, sketches: sketches, planes: [],
                                                 naming: SignatureNaming(), cache: EvalCache(),
                                                 knownKey: nil)
        XCTAssertEqual(replay?.errors, sync.errors)
        XCTAssertEqual(replay?.key, key)
    }

    func testScratchAllocatorHandsOutDisjointIncreasingBlocks() {
        let a = DocumentSession.reserveScratchRevisions()
        let b = DocumentSession.reserveScratchRevisions()
        XCTAssertGreaterThanOrEqual(a, DocumentSession.scratchRevisionBase)
        XCTAssertGreaterThanOrEqual(b, a + (1 << 32))

        let lock = NSLock(); var starts: [UInt64] = []
        DispatchQueue.concurrentPerform(iterations: 64) { _ in
            let s = DocumentSession.reserveScratchRevisions(1000)
            lock.lock(); starts.append(s); lock.unlock()
        }
        let sorted = starts.sorted()
        XCTAssertEqual(Set(sorted).count, 64)
        for (x, y) in zip(sorted, sorted.dropFirst()) { XCTAssertGreaterThanOrEqual(y, x + 1000) }
        XCTAssertGreaterThanOrEqual(sorted[0], b + (1 << 32))
    }

    func testBadgeReplayDoesNotMutateItsInputCache() {
        let f = Fixture(); var cache = EvalCache()
        _ = replay(f.graph(), f.sketches(), cache: &cache)
        _ = replay(f.graph(distanceA: 20), f.sketches(), cache: &cache)
        let entriesBefore = cache.entries.mapValues(\.fingerprint)
        let altsBefore = cache.alternates.mapValues { $0.map(\.fingerprint) }
        _ = DocumentSession.badgeReplay(features: f.graph(), sketches: f.sketches(), planes: [],
                                        naming: SignatureNaming(), cache: cache, knownKey: nil)
        XCTAssertEqual(cache.entries.mapValues(\.fingerprint), entriesBefore)
        XCTAssertEqual(cache.alternates.mapValues { $0.map(\.fingerprint) }, altsBefore)
    }

    func testBadgeAdoptDecision() {
        typealias S = DocumentSession
        XCTAssertEqual(S.badgeAdoptDecision(stampAtSnapshot: 1, stampNow: 2, generation: 5, changeCountNow: 5), .drop)
        XCTAssertEqual(S.badgeAdoptDecision(stampAtSnapshot: 1, stampNow: 2, generation: 5, changeCountNow: 6), .drop)
        XCTAssertEqual(S.badgeAdoptDecision(stampAtSnapshot: 1, stampNow: 1, generation: 5, changeCountNow: 6), .rerun)
        XCTAssertEqual(S.badgeAdoptDecision(stampAtSnapshot: 1, stampNow: 1, generation: 5, changeCountNow: 5), .apply)
    }
}
