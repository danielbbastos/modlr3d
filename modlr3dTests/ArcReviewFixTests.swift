//
//  ArcReviewFixTests.swift
//  modlr3dTests
//
//  Arc control drags (rigid center, single-end), conflict attribution for
//  intrinsic arc rows, and arc symmetric links from the mirror command.
//

import XCTest
import simd
@testable import modlr3d

@MainActor
final class ArcReviewFixTests: XCTestCase {
    private func arcParts(_ e: SketchEntity) -> (c: SIMD2<Double>, r: Double, sa: Double, ea: Double) {
        guard case let .arc(_, c, r, sa, ea) = e else { fatalError("not an arc") }
        return (c, r, sa, ea)
    }
    private func ends(_ e: SketchEntity) -> (SIMD2<Double>, SIMD2<Double>) {
        let a = arcParts(e)
        return (SketchEntity.arcPoint(center: a.c, radius: a.r, angle: a.sa),
                SketchEntity.arcPoint(center: a.c, radius: a.r, angle: a.ea))
    }

    private func dragSketch() -> (Sketch, arc: UUID, line: UUID) {
        let arc = UUID(), ln = UUID(), far = UUID()
        var s = Sketch(plane: .ground, entities: [
            .arc(id: arc, center: .zero, radius: 3, startAngle: 0, endAngle: .pi / 2),
            .line(id: ln, a: SIMD2(3, 0), b: SIMD2(6, -2)),
            .line(id: far, a: SIMD2(20, 20), b: SIMD2(25, 20)),
        ])
        s.constraints = [SketchConstraint(kind: .horizontal, refs: [.init(entityID: far, role: .whole)])]
        return (s, arc, ln)
    }

    func testCenterDragTranslatesArcRigidly() {
        let (s, arc, _) = dragSketch()
        let out = SketchSolverBridge.solveOutcome(
            s, movingEntity: arc, dragTarget: SIMD2(2.5, 0.5), dragRole: .center)
        let a = arcParts(out.entities[0])
        XCTAssertEqual(simd_distance(a.c, SIMD2(2.5, 0.5)), 0, accuracy: 1e-6)
        XCTAssertEqual(a.r, 3, accuracy: 1e-6)
        XCTAssertEqual(a.sa, 0, accuracy: 1e-6)
        XCTAssertEqual(SketchEntity.arcSweep(startAngle: a.sa, endAngle: a.ea), .pi / 2, accuracy: 1e-6)
    }

    func testCenterDragOfLockedCenterArcLeavesArcUnchanged() {
        var (s, arc, _) = dragSketch()
        s.constraints.append(SketchConstraint(kind: .fixed, refs: [.init(entityID: arc, role: .center)]))
        let out = SketchSolverBridge.solveOutcome(
            s, movingEntity: arc, dragTarget: SIMD2(2.5, 0.5), dragRole: .center)
        let before = arcParts(s.entities[0]), after = arcParts(out.entities[0])
        XCTAssertEqual(simd_distance(after.c, before.c), 0, accuracy: 1e-9)
        XCTAssertEqual(after.r, before.r, accuracy: 1e-9)
        XCTAssertEqual(after.sa, before.sa, accuracy: 1e-9, "the arc must not swing around its pinned center")
        XCTAssertEqual(after.ea, before.ea, accuracy: 1e-9)
    }

    func testEndpointDragReshapesOnlyThatEnd() {
        let (s, arc, _) = dragSketch()
        let target = SIMD2(3 * cos(1.2), 3 * sin(1.2))
        let out = SketchSolverBridge.solveOutcome(
            s, movingEntity: arc, dragTarget: target, dragRole: .endpointB)
        let a = arcParts(out.entities[0])
        let end = ends(out.entities[0]).1
        XCTAssertEqual(simd_distance(end, target), 0, accuracy: 1e-6)
        XCTAssertEqual(simd_distance(end, a.c), a.r, accuracy: 1e-6)
    }

    func testWeldedLineFollowsCenterDrag() {
        var (s, arc, ln) = dragSketch()
        s.constraints.append(SketchConstraint(kind: .coincident, refs: [
            .init(entityID: ln, role: .endpointA), .init(entityID: arc, role: .endpointA)]))
        let out = SketchSolverBridge.solveOutcome(
            s, movingEntity: arc, dragTarget: SIMD2(2.5, 0.5), dragRole: .center)
        guard case let .line(_, la, _) = out.entities[1] else { return XCTFail() }
        XCTAssertEqual(simd_distance(la, ends(out.entities[0]).0), 0, accuracy: 1e-6)
        XCTAssertEqual(simd_distance(arcParts(out.entities[0]).c, SIMD2(2.5, 0.5)), 0, accuracy: 1e-6)
    }

    func testDragRoleMapping() {
        XCTAssertEqual(EditorViewModel.solverRole(for: .center), .center)
        XCTAssertEqual(EditorViewModel.solverRole(for: .arcStart), .endpointA)
        XCTAssertEqual(EditorViewModel.solverRole(for: .arcEnd), .endpointB)
        XCTAssertEqual(EditorViewModel.solverRole(for: .lineStart), .endpointA)
        XCTAssertEqual(EditorViewModel.solverRole(for: .lineEnd), .endpointB)
        XCTAssertNil(EditorViewModel.solverRole(for: .radius))
        XCTAssertNil(EditorViewModel.solverRole(for: nil))
    }

    func testOverConstrainedArcAttributionIsNeverEmpty() {
        let arc = UUID()
        var s = Sketch(plane: .ground, entities: [
            .arc(id: arc, center: .zero, radius: 3, startAngle: 0, endAngle: .pi / 2)])
        s.constraints = [PointRole.center, .endpointA, .endpointB].map {
            SketchConstraint(kind: .fixed, refs: [.init(entityID: arc, role: $0)])
        }
        let dim = SketchDimension(kind: .radius, refs: [.init(entityID: arc, role: .whole)], value: 5)
        s.dimensions = [dim]
        XCTAssertGreaterThan(SketchSolverBridge.residualNorm(s), 1e-3)
        let blame = SketchSolverBridge.conflictAttribution(s)
        XCTAssertFalse(blame.isEmpty)
        let partners = SketchSolverBridge.conflictPartners(in: s, excludingDimensions: [dim.id])
        XCTAssertFalse(partners.dimensionIDs.contains(dim.id))
    }

    func testMirrorArcLinksCenterAndSwappedEnds() {
        let arc = UUID(), axis = UUID()
        var s = Sketch(plane: .ground, entities: [
            .line(id: axis, a: SIMD2(10, -5), b: SIMD2(10, 5)),
            .arc(id: arc, center: SIMD2(2, 0), radius: 3, startAngle: 0.2, endAngle: 1.4),
        ])
        guard let cmd = MirrorSketchEntitiesCommand(
            sketchID: s.id, sourceEntityIDs: [arc], axisEntityID: axis, sketch: s)
        else { return XCTFail() }
        XCTAssertEqual(cmd.addedConstraints.count, 3)
        let pairs = cmd.addedConstraints.map { ($0.refs[0].role, $0.refs[1].role) }
        XCTAssertTrue(pairs.contains { $0 == (.center, .center) })
        XCTAssertTrue(pairs.contains { $0 == (.endpointA, .endpointB) })
        XCTAssertTrue(pairs.contains { $0 == (.endpointB, .endpointA) })

        s.entities.append(contentsOf: cmd.addedEntities)
        s.constraints.append(contentsOf: cmd.addedConstraints)
        s.constraints.append(SketchConstraint(kind: .fixed, refs: [.init(entityID: axis, role: .whole)]))
        XCTAssertEqual(SketchSolverBridge.residualNorm(s), 0, accuracy: 1e-6)

        s.dimensions = [SketchDimension(kind: .radius, refs: [.init(entityID: arc, role: .whole)], value: 4)]
        let out = SketchSolverBridge.solveOutcome(s, movingEntity: nil, dragTarget: nil)
        let src = out.entities.first { $0.id == arc }!
        let mir = out.entities.first { $0.id == cmd.addedEntities[0].id }!
        XCTAssertEqual(arcParts(src).r, 4, accuracy: 1e-6)
        let (sa, sb) = ends(src), (ma, mb) = ends(mir)
        func refl(_ p: SIMD2<Double>) -> SIMD2<Double> { SIMD2(20 - p.x, p.y) }
        XCTAssertEqual(simd_distance(refl(sa), mb), 0, accuracy: 1e-6)
        XCTAssertEqual(simd_distance(refl(sb), ma), 0, accuracy: 1e-6)
    }
}
