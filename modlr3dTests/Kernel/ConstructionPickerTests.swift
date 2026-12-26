//
//  ConstructionPickerTests.swift
//  modlr3dTests
//
//  The pick rules Construct ▸ Plane and Axis share, as pure values: the
//  line a tap ray takes, what a re-tap removes, and which picks survive a
//  removal.
//

import XCTest
import simd
@testable import modlr3d

final class ConstructionPickerTests: XCTestCase {

    private typealias Picker = ConstructionPicker
    private typealias Candidate = ConstructionPicker.LineCandidate

    private let down = (origin: SIMD3<Double>(0, 50, 0), direction: SIMD3<Double>(0, -1, 0))

    private func line(_ kind: RevolveAxisPicker.Kind, x: Double, tag: Int) -> Candidate {
        Candidate(kind: kind, points: [SIMD3(x, 0, -10), SIMD3(x, 0, 10)],
                  source: .point(SIMD3(Double(tag), 0, 0)))
    }

    func testTheNearestLineWinsAndKindOnlyBreaksNearTies() throws {
        let edge = line(.bodyEdge, x: 0.02, tag: 1)
        let farAxis = line(.constructionAxis, x: 0.12, tag: 2)
        let hit = try XCTUnwrap(Picker.pickLine(rayOrigin: down.origin, rayDirection: down.direction,
                                                candidates: [farAxis, edge], tolerance: 0.16))
        XCTAssertEqual(hit.candidate.source, edge.source, "a clearly closer edge beats a farther axis")
        XCTAssertEqual(hit.at.x, 0.02, accuracy: 1e-9)

        let nearAxis = line(.constructionAxis, x: 0.04, tag: 3)
        let tie = try XCTUnwrap(Picker.pickLine(rayOrigin: down.origin, rayDirection: down.direction,
                                                candidates: [edge, nearAxis], tolerance: 0.16))
        XCTAssertEqual(tie.candidate.source, nearAxis.source, "a near-tie goes to the axis")

        XCTAssertNil(Picker.pickLine(rayOrigin: down.origin, rayDirection: down.direction,
                                     candidates: [line(.sketchLine, x: 1, tag: 4)], tolerance: 0.16))
    }

    func testABodyEdgeBehindASurfaceIsHidden() {
        let edge = Candidate(kind: .bodyEdge, points: [SIMD3(0.01, 0, -5), SIMD3(0.01, 0, 5)],
                             source: .point(.zero))
        XCTAssertNotNil(Picker.pickLine(rayOrigin: down.origin, rayDirection: down.direction,
                                        candidates: [edge], tolerance: 0.16))
        XCTAssertNil(Picker.pickLine(rayOrigin: down.origin, rayDirection: down.direction,
                                     candidates: [edge], tolerance: 0.16, occlusionDepth: 20),
                     "a surface 20 along the ray hides an edge 50 along it")
        var sketch = edge
        sketch.kind = .sketchLine
        XCTAssertNotNil(Picker.pickLine(rayOrigin: down.origin, rayDirection: down.direction,
                                        candidates: [sketch], tolerance: 0.16, occlusionDepth: 20),
                        "only body edges are hidden")
    }

    func testCurvePolylinesCloseClosedCurves() throws {
        let plane = SketchPlane.ground
        let circle = Picker.curvePolylines(of: .circle(id: UUID(), center: .zero, radius: 3), on: plane)
        XCTAssertEqual(circle.count, 1)
        let loop = try XCTUnwrap(circle.first)
        XCTAssertGreaterThan(loop.count, 8)
        XCTAssertLessThan(simd_length(loop[0] - loop[loop.count - 1]), 1e-9, "repeats the first point")
        XCTAssertEqual(Picker.curvePolylines(
            of: .rect(id: UUID(), min: .zero, max: SIMD2(2, 1)), on: plane).count, 4, "one per side")
        let line = Picker.curvePolylines(of: .line(id: UUID(), a: SIMD2(1, 2), b: SIMD2(3, 4)), on: plane)
        XCTAssertEqual(line.first?.first, plane.toWorld(SIMD2(1, 2)), "the line's own endpoints")
    }

    // MARK: What a tap does

    private func source(_ x: Double) -> ConstructionSource { .originPlane(normal: SIMD3(x, 0, 0)) }

    func testSlotTapAppendsRemovesAndRestarts() {
        let slots: [ConstructionPickKind] = [.face, .face]
        func tap(_ picked: [ConstructionSource], _ hit: ConstructionSource?) -> Picker.SlotTap<Int> {
            Picker.slotTap(slots: slots, picked: picked, tolerance: 0.1) { _ in hit.map { (7, $0) } }
        }
        guard case .append(7, source(1)) = tap([], source(1)) else { return XCTFail("append") }
        guard case .remove(0) = tap([source(1)], source(1)) else { return XCTFail("re-tap removes") }
        guard case .remove(1) = tap([source(1), source(2)], source(2)) else { return XCTFail("full: removes") }
        guard case .restart(7, source(3)) = tap([source(1), source(2)], source(3)) else {
            return XCTFail("full: something else starts over")
        }
        guard case .miss(.face) = tap([source(1)], nil) else { return XCTFail("miss") }
    }

    func testATapForAnotherSlotKindFillsIt() {
        // Parallel to Face at Point: the face, then a point on it.
        let face = ConstructionSource.bodyFace(BodyID(), triangles: [1, 2], meshRevision: 1)
        let outcome: Picker.SlotTap<Int> = Picker.slotTap(
            slots: [.face, .point], picked: [face], tolerance: 0.1
        ) { kind in kind == .point ? (1, .point(.zero)) : (0, face) }
        guard case .append(1, .point(.zero, false)) = outcome else { return XCTFail("\(outcome)") }
    }

    func testOffsetNeverRemoves() {
        let outcome: Picker.SlotTap<Int> = Picker.slotTap(
            slots: [.face], picked: [source(1)], removable: false, tolerance: 0.1) { _ in (0, source(1)) }
        guard case .restart = outcome else { return XCTFail("\(outcome)") }
    }

    func testPointsMatchWithinTolerance() {
        let a = ConstructionSource.point(SIMD3(1, 0, 0))
        XCTAssertTrue(a.isSame(as: .point(SIMD3(1.05, 0, 0)), tolerance: 0.1))
        XCTAssertFalse(a.isSame(as: .point(SIMD3(1.2, 0, 0)), tolerance: 0.1))
        let id = BodyID()
        let edge = ConstructionSource.bodyEdge(id, points: [SIMD3(0, 0, 0), SIMD3(1, 0, 0)], meshRevision: 1)
        XCTAssertTrue(edge.isSame(as: .bodyEdge(id, points: [SIMD3(1, 0, 0), SIMD3(0, 0, 0)], meshRevision: 1),
                                  tolerance: 0.1), "either way round")
    }

    func testRemainingKeepsOrderOrClearsAll() {
        XCTAssertEqual(Picker.remaining(slots: [.point, .point, .point], count: 3, removing: [1]), [0, 2])
        XCTAssertNil(Picker.remaining(slots: [.edge, .point], count: 2, removing: [0]),
                     "a point left in the edge slot clears them all")
        XCTAssertEqual(Picker.remaining(slots: [.edge, .point], count: 2, removing: [1]), [0])
        XCTAssertEqual(Picker.remaining(slots: nil, count: 2, removing: [0]), [1], "automatic keeps any")
    }

    func testAVisibleLineWinsOverAHiddenOne() throws {
        // The surface is 20 along the ray; lines sit 50 along it.
        let hiddenAxis = line(.constructionAxis, x: 0.01, tag: 1)
        let visible = Candidate(kind: .sketchLine, points: [SIMD3(0.1, 40, -5), SIMD3(0.1, 40, 5)],
                                source: .point(SIMD3(2, 0, 0)))
        func pick(_ c: [Candidate], _ hidden: Picker.HiddenLines) -> ConstructionSource? {
            Picker.pickLine(rayOrigin: down.origin, rayDirection: down.direction, candidates: c,
                            tolerance: 0.16, occlusionDepth: 20, hidden: hidden)?.candidate.source
        }
        XCTAssertEqual(pick([hiddenAxis, visible], .visibleFirst), visible.source)
        XCTAssertEqual(pick([hiddenAxis], .visibleFirst), hiddenAxis.source, "taken when nothing visible is near")
        XCTAssertNil(pick([hiddenAxis], .allHidden))
    }

    func testOwnSpotMoves() {
        let face = ConstructionSource.bodyFace(BodyID(), triangles: [1], meshRevision: 1)
        let moved: Picker.SlotTap<SIMD3<Double>> = Picker.slotTap(
            slots: [.face], picked: [face], tolerance: 0.1, spotRule: .own,
            pickedSpots: [.point(SIMD3(0, 0, 0))], spot: { .point($0) }) { _ in (SIMD3(1, 0, 0), face) }
        guard case .move(0, _, _) = moved else { return XCTFail("\(moved)") }
        let removed: Picker.SlotTap<SIMD3<Double>> = Picker.slotTap(
            slots: [.face], picked: [face], tolerance: 0.1, spotRule: .own,
            pickedSpots: [.point(SIMD3(0, 0, 0))], spot: { .point($0) }) { _ in (SIMD3(0.05, 0, 0), face) }
        guard case .remove(0) = removed else { return XCTFail("\(removed)") }
    }

    func testTheNearestPointOfACurveIsOnTheSideInView() throws {
        // A square loop seen edge on: front and back lie in the same place.
        let loop = [SIMD3<Double>(-5, 0, 5), SIMD3(5, 0, 5), SIMD3(5, 0, -5), SIMD3(-5, 0, -5), SIMD3(-5, 0, 5)]
        let hit = try XCTUnwrap(Picker.nearest(on: loop, rayOrigin: SIMD3(1, 3, 50), direction: SIMD3(0, 0, -2)))
        XCTAssertLessThan(simd_length(hit.point - SIMD3(1, 0, 5)), 1e-9)
        XCTAssertEqual(hit.distance, 3, accuracy: 1e-9)
        XCTAssertNil(Picker.nearest(on: [], rayOrigin: .zero, direction: SIMD3(0, 0, 1)))
    }

    func testSamePlaceSameKindGoesToTheNearerLine() {
        // Two body edges equally far from a straight-down ray, one above
        // the other: the upper (nearer) one, in either order.
        let upper = Candidate(kind: .bodyEdge, points: [SIMD3(0.05, 10, -5), SIMD3(0.05, 10, 5)],
                              source: .point(SIMD3(1, 0, 0)))
        let lower = Candidate(kind: .bodyEdge, points: [SIMD3(0.05, 0, -5), SIMD3(0.05, 0, 5)],
                              source: .point(SIMD3(2, 0, 0)))
        for order in [[upper, lower], [lower, upper]] {
            let hit = Picker.pickLine(rayOrigin: down.origin, rayDirection: down.direction,
                                      candidates: order, tolerance: 0.16)
            XCTAssertEqual(hit?.candidate.source, upper.source)
        }
    }

    func testOcclusionIsAskedAtTheLinesOwnPointBestFirst() {
        let near = Candidate(kind: .sketchLine, points: [SIMD3(0.01, 0, -5), SIMD3(0.01, 0, 5)],
                             source: .point(SIMD3(1, 0, 0)))
        let far = Candidate(kind: .sketchLine, points: [SIMD3(0.1, 0, -5), SIMD3(0.1, 0, 5)],
                            source: .point(SIMD3(2, 0, 0)))
        var asked: [Double] = []
        let hit = Picker.pickLine(rayOrigin: down.origin, rayDirection: down.direction, candidates: [far, near],
                                  tolerance: 0.16, hidden: .allHidden) { p in
            asked.append(p.x)
            return p.x < 0.05
        }
        XCTAssertEqual(hit?.candidate.source, far.source, "the nearer one is hidden")
        XCTAssertEqual(asked.count, 2, "asked once each, and only for lines in reach")
    }

    func testSnappedPointsCompareExactly() {
        let a = ConstructionSource.point(SIMD3(1, 0, 0), snapped: true)
        XCTAssertFalse(a.isSame(as: .point(SIMD3(1.05, 0, 0), snapped: true), tolerance: 0.16))
        XCTAssertTrue(a.isSame(as: .point(SIMD3(1, 0, 0), snapped: true), tolerance: 0.16))
        XCTAssertFalse(a.isSame(as: .point(SIMD3(1.05, 0, 0)), tolerance: 0.16), "mixed: only exactly")
        XCTAssertTrue(ConstructionSource.point(SIMD3(1, 0, 0)).isSame(as: .point(SIMD3(1.05, 0, 0)), tolerance: 0.16))
    }

    func testACurveIsTakenWhereItIsVisibleAndAtItsNearerPart() {
        // A loop seen edge-on: the far side first, then the near side, both
        // under the ray.
        let loop = Candidate(kind: .bodyEdge, points: [
            SIMD3(0.05, 0, -5), SIMD3(0.05, 0, 5), SIMD3(0.05, 10, 5), SIMD3(0.05, 10, -5), SIMD3(0.05, 0, -5),
        ], source: .point(.zero))
        let near = Picker.pickLine(rayOrigin: down.origin, rayDirection: down.direction,
                                   candidates: [loop], tolerance: 0.16)
        XCTAssertEqual(near?.at.y ?? -1, 10, accuracy: 1e-9, "the near side")
        // The part nearest the tap is hidden; the rest of the curve is not.
        let bent = Candidate(kind: .bodyEdge, points: [
            SIMD3(0.02, 0, -5), SIMD3(0.02, 0, 5), SIMD3(0.1, 10, 5), SIMD3(0.1, 10, -5),
        ], source: .point(.zero))
        let visible = Picker.pickLine(rayOrigin: down.origin, rayDirection: down.direction,
                                      candidates: [bent], tolerance: 0.16) { $0.y < 5 }
        XCTAssertEqual(visible?.at.y ?? -1, 10, accuracy: 1e-9)
    }

    func testAFineCurveIsTakenAtThePointNearestTheTap() {
        // Running away from the eye, so nearer pieces are always at hand.
        let points = (0...4000).map { i -> SIMD3<Double> in
            let s = Double(i) / 2000 - 1
            return SIMD3(0.08, 3 * s, s)
        }
        for order in [points, points.reversed()] {
            var asked = 0
            let hit = Picker.pickLine(
                rayOrigin: down.origin, rayDirection: down.direction,
                candidates: [Candidate(kind: .bodyEdge, points: order, source: .point(.zero))],
                tolerance: 0.16) { _ in asked += 1; return true }
            XCTAssertNil(hit, "all hidden")
            XCTAssertLessThan(asked, 60, "asked per stretch, not per piece")
            let taken = Picker.pickLine(
                rayOrigin: down.origin, rayDirection: down.direction,
                candidates: [Candidate(kind: .bodyEdge, points: order, source: .point(.zero))], tolerance: 0.16)
            XCTAssertEqual(taken?.at.z ?? 1, 0, accuracy: 1e-3)
        }
    }

    // MARK: Mesh edge graph

    private func piece(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> SelectableEdge {
        SelectableEdge(start: a, end: b, normalA: SIMD3(0, 1, 0), normalB: SIMD3(0, 1, 0), isConvex: true)
    }

    func testAMeshCurveStopsAtAJunctionWithoutLosingThePiecesBeyond() {
        // Two pieces run on from (2, 0, 0), both a gentle bend away.
        let edges = [
            piece(SIMD3(0, 0, 0), SIMD3(1, 0, 0)), piece(SIMD3(2, 0, 0), SIMD3(1, 0, 0)),
            piece(SIMD3(2, 0, 0), SIMD3(3, 0, 0.1)), piece(SIMD3(2, 0, 0), SIMD3(3, 0, -0.1)),
        ]
        var graph = ConstructionEdgeGraph(edges: edges)
        let stem = graph.meaning(of: 0, kind: .curve)
        XCTAssertEqual(stem.run, [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(2, 0, 0)])
        XCTAssertEqual(stem.covered.sorted(), [0, 1], "the branches can still be picked")
        for branch in [2, 3] {
            let own = graph.meaning(of: branch, kind: .curve)
            XCTAssertEqual(own.run?.count, 2)
            XCTAssertEqual(own.covered, [branch], "the tapped piece is always in its own curve")
        }
    }

    func testALongMeshRimIsOrderedQuickly() {
        let count = 10_000
        func at(_ i: Int) -> SIMD3<Float> {
            let a = 2 * Double.pi * Double(i % count) / Double(count)
            return SIMD3(Float(100 * cos(a)), 0, Float(100 * sin(a)))
        }
        var order = Array(0..<count)
        var generator = SystemRandomNumberGenerator()
        order.shuffle(using: &generator)
        let edges = order.map { $0 % 2 == 0 ? piece(at($0), at($0 + 1)) : piece(at($0 + 1), at($0)) }
        var graph = ConstructionEdgeGraph(edges: edges)
        let started = Date()
        let rim = graph.meaning(of: 17, kind: .curve)
        XCTAssertNil(graph.meaning(of: 17, kind: .edge).run, "one facet of a rim")
        let seconds = Date().timeIntervalSince(started)
        print("Long rim: \(seconds * 1000) ms")
        XCTAssertLessThan(seconds, 2, "a rim is ordered in one walk")
        guard let points = rim.run else { return XCTFail("refused") }
        XCTAssertEqual(points.count, count + 1)
        XCTAssertEqual(points.first, points.last, "closed")
        for i in 1..<points.count where simd_length(points[i] - points[i - 1]) > 0.07 {
            return XCTFail("a jump at \(i)")
        }
    }

    func testAMeshCurveStartsAtTheSamePlaceWhicheverPieceIsTapped() {
        func ring(_ i: Int) -> SIMD3<Float> {
            let a = 2 * Float.pi * Float(i % 24) / 24
            return SIMD3(5 * cos(a), 0, 5 * sin(a))
        }
        func bow(_ i: Int) -> SIMD3<Float> {
            let a = Float(i) * 0.1
            return SIMD3(5 * sin(a), 0, 5 * cos(a))
        }
        for (name, at, count) in [("ring", ring, 24), ("open curve", bow, 10)] {
            var expected: [SIMD3<Double>]?
            // Pieces in another order and facing either way each time, as
            // the body's edges may be listed between two taps.
            for seed in 0..<count {
                let edges = (0..<count).shuffled().map { i in
                    Bool.random() ? piece(at(i), at(i + 1)) : piece(at(i + 1), at(i))
                }
                var graph = ConstructionEdgeGraph(edges: edges)
                guard let run = graph.meaning(of: seed, kind: .curve).run else { return XCTFail(name) }
                XCTAssertEqual(run.count, count + 1, name)
                if let expected { XCTAssertEqual(run, expected, "\(name), piece \(seed)") }
                expected = run
            }
        }
    }

    func testCurvesThroughTheSamePointsInAnotherOrderAreTwoPicks() {
        let id = BodyID()
        let a = SIMD3<Double>(0, 0, 0), b = SIMD3<Double>(1, 0, 0)
        let c = SIMD3<Double>(1, 0, 1), d = SIMD3<Double>(0, 0, 1)
        func curve(_ points: [SIMD3<Double>]) -> ConstructionSource {
            .bodyEdge(id, points: points, meshRevision: 1)
        }
        XCTAssertFalse(curve([a, b, c, d]).isSame(as: curve([a, c, b, d]), tolerance: 0.1), "open")
        XCTAssertFalse(curve([a, b, c, d, a]).isSame(as: curve([a, c, b, d, a]), tolerance: 0.1), "closed")
        XCTAssertTrue(curve([a, b, c, d]).isSame(as: curve([d, c, b, a]), tolerance: 0.1), "the other way round")
        XCTAssertTrue(curve([a, b, c, d, a]).isSame(as: curve([a, d, c, b, a]), tolerance: 0.1), "a loop, the other way")
    }
}
