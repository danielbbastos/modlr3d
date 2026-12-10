//
//  ArcSolverWeldTests.swift
//  modlr3dTests
//
//  Arcs are first-class solver citizens: start/end points are solver points
//  welded to adjoining line ends, so closed profiles survive constraints.
//

import XCTest
import SwiftData
import simd
@testable import modlr3d

@MainActor
final class ArcSolverWeldTests: XCTestCase {
    private static var retained: [EditorViewModel] = []

    private func makeViewModel() throws -> EditorViewModel {
        let schema = Schema([Project.self, PersistedBody.self, PersistedSketch.self,
                             PersistedPlane.self, PersistedImage.self, PersistedSymbol.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let context = ModelContext(try ModelContainer(for: schema, configurations: [config]))
        let project = Project(name: "Arc Weld Test")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        return vm
    }

    private func openSketch(_ vm: EditorViewModel, _ entities: [SketchEntity]) -> Sketch {
        let sketch = Sketch(plane: .ground, entities: entities)
        vm.session.perform(AddSketchCommand(sketch: sketch))
        vm.mode = .sketching(sketch.id, tool: nil)
        return sketch
    }

    private func pt(_ e: SketchEntity, _ role: PointRole) -> SIMD2<Double> {
        SketchHitTester.modelPoints(of: e).first { $0.role == role }!.point
    }
    private func entity(_ s: Sketch, _ id: UUID) -> SketchEntity { s.entities.first { $0.id == id }! }

    private struct Slot { var entities: [SketchEntity]; var l1: UUID; var l2: UUID; var a1: UUID; var a2: UUID }
    /// Bottom line (slightly skewed), arc at c2, top line back, arc at c1; exact joins.
    private func slot() -> Slot {
        let c1 = SIMD2(0.0, 0), c2 = SIMD2(10.0, 0.5), r = 2.0
        let dir = simd_normalize(c2 - c1)
        let n = SIMD2(-dir.y, dir.x)
        let l1 = UUID(), l2 = UUID(), a1 = UUID(), a2 = UUID()
        let base = atan2(n.y, n.x)
        let es: [SketchEntity] = [
            .line(id: l1, a: c1 - n * r, b: c2 - n * r),
            .arc(id: a2, center: c2, radius: r, startAngle: base - .pi, endAngle: base),
            .line(id: l2, a: c2 + n * r, b: c1 + n * r),
            .arc(id: a1, center: c1, radius: r, startAngle: base, endAngle: base + .pi),
        ]
        return Slot(entities: es, l1: l1, l2: l2, a1: a1, a2: a2)
    }

    private func gaps(_ s: Sketch, _ sl: Slot) -> [Double] {
        let L1 = entity(s, sl.l1), L2 = entity(s, sl.l2), A1 = entity(s, sl.a1), A2 = entity(s, sl.a2)
        return [simd_distance(pt(L1, .endpointB), pt(A2, .endpointA)),
                simd_distance(pt(A2, .endpointB), pt(L2, .endpointA)),
                simd_distance(pt(L2, .endpointB), pt(A1, .endpointA)),
                simd_distance(pt(A1, .endpointB), pt(L1, .endpointA))]
    }

    func testSlotStaysClosedAfterHorizontal() throws {
        let vm = try makeViewModel()
        let sl = slot()
        let sketch = openSketch(vm, sl.entities)
        XCTAssertEqual(ProfileDetector.detectProfiles(in: sketch).count, 1)
        for g in gaps(sketch, sl) { XCTAssertLessThanOrEqual(g, 1e-9) }
        vm.selectSketchEntitiesInOrder([sl.l1])
        vm.applyConstraint(.horizontal)
        let after = try XCTUnwrap(vm.activeSketch)
        XCTAssertEqual(after.constraints.count, 1)
        for g in gaps(after, sl) { XCTAssertLessThanOrEqual(g, 1e-6) }
        XCTAssertEqual(ProfileDetector.detectProfiles(in: after).count, 1)
        let L1 = entity(after, sl.l1)
        XCTAssertEqual(pt(L1, .endpointA).y, pt(L1, .endpointB).y, accuracy: 1e-6)
    }

    func testFilletedLBracketStaysClosed() throws {
        let vm = try makeViewModel()
        let f = 2.0
        let bottom = UUID(), right = UUID(), top = UUID(), left = UUID(), fillet = UUID()
        let es: [SketchEntity] = [
            .line(id: bottom, a: SIMD2(f, 0), b: SIMD2(10, 0.4)),
            .line(id: right, a: SIMD2(10, 0.4), b: SIMD2(10, 6)),
            .line(id: top, a: SIMD2(10, 6), b: SIMD2(0, 6)),
            .line(id: left, a: SIMD2(0, 6), b: SIMD2(0, f)),
            .arc(id: fillet, center: SIMD2(f, f), radius: f, startAngle: .pi, endAngle: 1.5 * .pi),
        ]
        let sketch = openSketch(vm, es)
        XCTAssertEqual(ProfileDetector.detectProfiles(in: sketch).count, 1)
        vm.selectSketchEntitiesInOrder([bottom])
        vm.applyConstraint(.horizontal)
        let after = try XCTUnwrap(vm.activeSketch)
        XCTAssertEqual(ProfileDetector.detectProfiles(in: after).count, 1)
        XCTAssertLessThanOrEqual(simd_distance(pt(entity(after, fillet), .endpointB),
                                               pt(entity(after, bottom), .endpointA)), 1e-6)
        XCTAssertLessThanOrEqual(simd_distance(pt(entity(after, fillet), .endpointA),
                                               pt(entity(after, left), .endpointB)), 1e-6)
    }

    func testCoincidentWeldsLineEndToArcEnd() throws {
        let vm = try makeViewModel()
        let ln = UUID(), arc = UUID()
        _ = openSketch(vm, [
            .line(id: ln, a: SIMD2(5, 5), b: SIMD2(8, 5)),
            .arc(id: arc, center: .zero, radius: 3, startAngle: 0, endAngle: .pi / 2),
        ])
        vm.selectedSketchPoints = [.init(entityID: ln, role: .endpointA),
                                   .init(entityID: arc, role: .endpointB)]
        XCTAssertTrue(vm.canApplyConstraint(.coincident))
        vm.applyConstraint(.coincident)
        let after = try XCTUnwrap(vm.activeSketch)
        let a = entity(after, arc)
        XCTAssertLessThanOrEqual(simd_distance(pt(entity(after, ln), .endpointA), pt(a, .endpointB)), 1e-6)
        guard case let .arc(_, c, r, _, _) = a else { return XCTFail() }
        for role in [PointRole.endpointA, .endpointB] {
            XCTAssertEqual(simd_distance(pt(a, role), c), r, accuracy: 1e-6)
        }
    }

    func testFreeArcHasFiveDOF() {
        let s = Sketch(plane: .ground, entities: [
            .arc(id: UUID(), center: SIMD2(1, 2), radius: 3, startAngle: 0.3, endAngle: 2.0)])
        XCTAssertEqual(SketchSolverBridge.definitionReport(s).dof, 5)
    }

    func testWholeArcLockKeepsAllArcParameters() {
        let id = UUID()
        var s = Sketch(plane: .ground, entities: [
            .arc(id: id, center: SIMD2(1, 2), radius: 3, startAngle: 0.3, endAngle: 2.0)])
        s.constraints = [SketchConstraint(kind: .fixed, refs: [.init(entityID: id, role: .whole)])]
        let out = SketchSolverBridge.solveOutcome(s, movingEntity: id, dragTarget: SIMD2(9, 9))
        XCTAssertEqual(out.dof, 0)
        guard case let .arc(_, c, r, sa, ea) = out.entities[0] else { return XCTFail() }
        XCTAssertEqual(c, SIMD2(1, 2))
        XCTAssertEqual(r, 3, accuracy: 1e-9)
        XCTAssertEqual(sa, 0.3, accuracy: 1e-9)
        XCTAssertEqual(ea, 2.0, accuracy: 1e-9)
    }

    func testDragArcEndpointMovesWeldedLineEnd() {
        let ln = UUID(), arc = UUID()
        var s = Sketch(plane: .ground, entities: [
            .line(id: ln, a: SIMD2(3, 0), b: SIMD2(3, -5)),
            .arc(id: arc, center: .zero, radius: 3, startAngle: 0, endAngle: .pi / 2),
        ])
        s.constraints = [SketchConstraint(kind: .vertical, refs: [.init(entityID: ln, role: .whole)])]
        let out = SketchSolverBridge.solveOutcome(s, movingEntity: arc, dragTarget: SIMD2(2.9, 0.8))
        XCTAssertTrue(out.converged)
        guard case let .line(_, a, _) = out.entities[0] else { return XCTFail() }
        XCTAssertLessThanOrEqual(simd_distance(a, pt(out.entities[1], .endpointA)), 1e-6)
    }

    func testUntouchedArcWriteBackIsIdentical() {
        for start in [0.4, .pi - 1e-13, -.pi + 1e-13, 3.0] {
            let arc = UUID(), ln = UUID()
            var s = Sketch(plane: .ground, entities: [
                .arc(id: arc, center: SIMD2(1, 1), radius: 2, startAngle: start, endAngle: start + 1.9),
                .line(id: ln, a: SIMD2(8, 8), b: SIMD2(9, 8)),
            ])
            s.constraints = [SketchConstraint(kind: .horizontal, refs: [.init(entityID: ln, role: .whole)])]
            let out = SketchSolverBridge.solveOutcome(s, movingEntity: nil, dragTarget: nil)
            XCTAssertEqual(out.entities[0], s.entities[0])
        }
    }

    func testMovedArcStartAngleDoesNotJumpByTwoPi() {
        let arc = UUID(), ln = UUID()
        let start = Double.pi - 0.05
        let startPt = SketchEntity.arcPoint(center: .zero, radius: 2, angle: start)
        var s = Sketch(plane: .ground, entities: [
            .arc(id: arc, center: .zero, radius: 2, startAngle: start, endAngle: start + 1.0),
            .line(id: ln, a: startPt, b: SIMD2(-6, startPt.y)),
        ])
        s.constraints = [SketchConstraint(kind: .horizontal, refs: [.init(entityID: ln, role: .whole)]),
                         SketchConstraint(kind: .fixed, refs: [.init(entityID: ln, role: .endpointB)])]
        // Pull the arc's start point down; line end slides, start angle moves slightly.
        let out = SketchSolverBridge.solveOutcome(s, movingEntity: arc, dragTarget: SIMD2(-2, 0.0))
        guard case let .arc(_, _, _, sa, ea) = out.entities[0] else { return XCTFail() }
        XCTAssertEqual(sa, start, accuracy: 0.5, "start angle moves continuously, no 2π jump")
        XCTAssertEqual(ea - sa, 1.0, accuracy: 0.05)
    }

    func testArcAngleDimensionDrivesSweep() {
        let arc = UUID()
        var s = Sketch(plane: .ground, entities: [
            .arc(id: arc, center: .zero, radius: 2, startAngle: 0.2, endAngle: 1.2)])
        s.dimensions = [SketchDimension(kind: .angle, refs: [.init(entityID: arc, role: .whole)], value: 2.0)]
        let out = SketchSolverBridge.solveOutcome(s, movingEntity: nil, dragTarget: nil)
        guard case let .arc(_, c, r, sa, ea) = out.entities[0] else { return XCTFail() }
        XCTAssertEqual(SketchEntity.arcSweep(startAngle: sa, endAngle: ea), 2.0, accuracy: 1e-6)
        // The edit grows the sweep from the original start ray: center, radius
        // and start angle stay where they were drawn.
        XCTAssertEqual(simd_length(c), 0, accuracy: 1e-9)
        XCTAssertEqual(r, 2, accuracy: 1e-9)
        XCTAssertEqual(sa, 0.2, accuracy: 1e-9)
    }
}
