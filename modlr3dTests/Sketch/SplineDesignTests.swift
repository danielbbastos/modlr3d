//
//  SplineDesignTests.swift
//  modlr3dTests
//
//  Editable splines: Spline tool strokes (one segment per stroke), the `Sketch.splineDesigns` side
//  table, baking tangent handles into fit points, the tangent knob drag, and
//  keeping a design in step with its entity.
//

import XCTest
import SwiftData
import simd
@testable import modlr3d

final class SplineDesignTests: XCTestCase {

    private let fitPoints: [SIMD2<Double>] = [SIMD2(0, 0), SIMD2(10, 6), SIMD2(20, -2), SIMD2(32, 4)]

    // MARK: Codable

    func testSplineDesignsRoundTrip() throws {
        let id = UUID()
        var design = SplineDesign(type: .fit, points: fitPoints, closed: false)
        design.tangents[1] = SplineTangent(direction: SIMD2(1, 0), inLength: 2, outLength: 3)
        let sketch = Sketch(plane: .ground,
                            entities: [.spline(id: id, points: SplineConstruction.bake(design), closed: false)],
                            splineDesigns: [id: design])
        let decoded = try JSONDecoder().decode(Sketch.self, from: JSONEncoder().encode(sketch))
        XCTAssertEqual(decoded.splineDesigns, [id: design])
        XCTAssertEqual(decoded, sketch)
    }

    func testLegacySketchWithoutSplineDesignsDecodes() throws {
        let sketch = Sketch(plane: .ground, entities: [.spline(id: UUID(), points: fitPoints, closed: false)])
        var json = try XCTUnwrap(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(sketch)) as? [String: Any])
        json.removeValue(forKey: "splineDesigns")
        let decoded = try JSONDecoder().decode(
            Sketch.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(decoded.splineDesigns, [:])
        XCTAssertEqual(decoded.entities, sketch.entities)
    }

    // MARK: Baking

    func testFitDesignBakePassesThroughItsPoints() {
        for closed in [false, true] {
            let baked = SplineConstruction.bake(SplineDesign(type: .fit, points: fitPoints, closed: closed))
            for p in fitPoints {
                XCTAssertTrue(baked.contains { simd_length($0 - p) < 1e-9 }, "closed=\(closed)")
            }
        }
    }

    func testTwoPointFitIsStraightUntilItsStartHasADirection() throws {
        let a = SIMD2<Double>(0, 0), b = SIMD2<Double>(10, 0)
        var design = SplineDesign(type: .fit, points: [a, b], closed: false)
        XCTAssertTrue(SplineConstruction.bake(design).allSatisfy { abs($0.y) < 1e-9 })
        // A start direction along the chord keeps it straight.
        design.tangents[0] = SplineTangent(direction: SIMD2(1, 0), inLength: 0, outLength: 10.0 / 3)
        XCTAssertTrue(SplineConstruction.bake(design).allSatisfy { abs($0.y) < 1e-9 })
        // Tilted: it leaves along the direction and bends to the end, with
        // no curvature there (a natural end).
        let tilt = simd_normalize(SIMD2<Double>(1, 1))
        design.tangents[0] = SplineTangent(direction: tilt, inLength: 0, outLength: 10.0 / 3)
        let span = try XCTUnwrap(SplineConstruction.hermiteSpans(design).first)
        XCTAssertEqual(simd_length(simd_normalize(span.p1 - span.p0) - tilt), 0, accuracy: 1e-12)
        XCTAssertEqual(simd_length(span.p1 - 2 * span.p2 + span.p3), 0, accuracy: 1e-9)
        XCTAssertGreaterThan(SplineConstruction.bake(design).map(\.y).max()!, 1)
    }

    func testFitSplineIsCurvatureContinuousWithNaturalEnds() {
        for closed in [false, true] {
            let spans = SplineConstruction.hermiteSpans(SplineDesign(type: .fit, points: fitPoints, closed: closed))
            let h = spans.map { simd_length($0.p3 - $0.p0) }
            let joints = closed ? Array(spans.indices) : Array(spans.indices.dropLast())
            for k in joints {
                let next = (k + 1) % spans.count
                // Derivatives and second derivatives per unit chord length.
                let d0 = 3 * (spans[k].p3 - spans[k].p2) / h[k]
                let d1 = 3 * (spans[next].p1 - spans[next].p0) / h[next]
                XCTAssertEqual(simd_length(d0 - d1), 0, accuracy: 1e-9, "closed=\(closed)")
                let c0 = 6 * (spans[k].p1 - 2 * spans[k].p2 + spans[k].p3) / (h[k] * h[k])
                let c1 = 6 * (spans[next].p0 - 2 * spans[next].p1 + spans[next].p2) / (h[next] * h[next])
                XCTAssertEqual(simd_length(c0 - c1), 0, accuracy: 1e-9, "closed=\(closed)")
            }
            if !closed, let first = spans.first, let last = spans.last {
                XCTAssertEqual(simd_length(first.p0 - 2 * first.p1 + first.p2), 0, accuracy: 1e-9)
                XCTAssertEqual(simd_length(last.p1 - 2 * last.p2 + last.p3), 0, accuracy: 1e-9)
            }
        }
    }

    func testControlDesignBakesToBSplineFitPoints() {
        let design = SplineDesign(type: .control, points: fitPoints, closed: false)
        XCTAssertEqual(SplineConstruction.bake(design),
                       SplineConstruction.fitPoints(control: fitPoints, closed: false))
    }

    func testBakedTangentCurveStaysWithinTenthOfAMillimetre() {
        for closed in [false, true] {
            var design = SplineDesign(type: .fit, points: fitPoints, closed: closed)
            design.tangents[1] = SplineTangent(direction: simd_normalize(SIMD2(1, -1)), inLength: 6, outLength: 2)
            design.tangents[0] = SplineTangent(direction: SIMD2(0, 1), inLength: 3, outLength: 5)
            let baked = SplineConstruction.bake(design)
            XCTAssertEqual(baked.first, fitPoints.first)
            if !closed { XCTAssertEqual(baked.last, fitPoints.last) }
            let drawn = SketchEntity.splinePoints(baked, closed: closed, segmentsPerSpan: 16)
            let segments = Array(zip(drawn, drawn.dropFirst())) + (closed ? [(drawn.last!, drawn.first!)] : [])
            for span in SplineConstruction.hermiteSpans(design) {
                for i in 0...64 {
                    let p = CatmullRomBezier.point(span, Double(i) / 64)
                    let d = segments.map { SketchHitTester.distanceToSegment(p, a: $0.0, b: $0.1) }.min()!
                    XCTAssertLessThan(d, 0.1, "closed=\(closed)")
                }
            }
        }
    }

    // MARK: Tangent handles

    func testDefaultTangentIsTheCurvesOwnArms() throws {
        let design = SplineDesign(type: .fit, points: fitPoints, closed: false)
        let t = try XCTUnwrap(SplineConstruction.tangent(of: design, at: 1))
        let spans = SplineConstruction.hermiteSpans(design)
        let expected = simd_normalize(spans[1].p1 - spans[1].p0)
        XCTAssertEqual(simd_length(t.direction - expected), 0, accuracy: 1e-12)
        XCTAssertEqual(t.inLength, simd_length(spans[0].p3 - spans[0].p2), accuracy: 1e-12)
        XCTAssertEqual(t.outLength, simd_length(spans[1].p1 - spans[1].p0), accuracy: 1e-12)
        // Pinning that handle as an override leaves the curve as it was.
        var pinned = design
        pinned.tangents[1] = t
        for (a, b) in zip(SplineConstruction.bake(pinned), SplineConstruction.bake(design)) {
            XCTAssertEqual(simd_length(a - b), 0, accuracy: 1e-9)
        }
        let knobs = SplineConstruction.tangentKnobs(of: design, at: 0)
        XCTAssertNil(knobs.incoming, "An open spline's start has one arm")
        XCTAssertNotNil(knobs.outgoing)
    }

    func testDraggingASmoothKnobMirrorsTheOtherArm() throws {
        let design = SplineDesign(type: .fit, points: fitPoints, closed: false)
        let before = try XCTUnwrap(SplineConstruction.tangent(of: design, at: 1))
        let out = try XCTUnwrap(SplineConstruction.draggedTangent(
            design, index: 1, outgoing: true, knob: fitPoints[1] + SIMD2(0, 4)))
        XCTAssertEqual(out.direction, SIMD2(0, 1))
        XCTAssertEqual(out.outLength, 4, accuracy: 1e-12)
        XCTAssertEqual(out.inLength, 4, accuracy: 1e-12, "the other arm matches its length")
        XCTAssertNotEqual(before.inLength, 4)
        let incoming = try XCTUnwrap(SplineConstruction.draggedTangent(
            design, index: 1, outgoing: false, knob: fitPoints[1] + SIMD2(-3, 0)))
        XCTAssertEqual(incoming.direction, SIMD2(1, 0))
        XCTAssertEqual(incoming.inLength, 3, accuracy: 1e-12)
        XCTAssertEqual(incoming.outLength, 3, accuracy: 1e-12)

        let edited = SplineConstruction.applying(.splineTangent(index: 1, outgoing: true),
                                                 at: fitPoints[1] + SIMD2(0, 4), to: design)
        XCTAssertEqual(edited.tangents[1], out)
        let knobs = SplineConstruction.tangentKnobs(of: edited, at: 1)
        XCTAssertEqual(simd_length(knobs.outgoing! - (fitPoints[1] + SIMD2(0, 4))), 0, accuracy: 1e-12)
    }

    func testHitTestPrefersSelectedKnobThenPoints() {
        let design = SplineDesign(type: .fit, points: fitPoints, closed: false)
        let knob = SplineConstruction.tangentKnobs(of: design, at: 1).outgoing!
        let hit = SketchHitTester.nearestSplineDesignControl(to: knob, design: design, selectedPoints: [1], tolerance: 0.5)
        XCTAssertEqual(hit?.kind, .splineTangent(index: 1, outgoing: true))
        let point = SketchHitTester.nearestSplineDesignControl(
            to: fitPoints[2] + SIMD2(0.1, 0), design: design, selectedPoints: [], tolerance: 0.5)
        XCTAssertEqual(point?.kind, .splinePoint(2))
        // Every picked point's handle can be grabbed.
        let other = SplineConstruction.tangentKnobs(of: design, at: 2).incoming!
        let second = SketchHitTester.nearestSplineDesignControl(
            to: other, design: design, selectedPoints: [1, 2], tolerance: 0.5)
        XCTAssertEqual(second?.kind, .splineTangent(index: 2, outgoing: false))
    }

    func testSharpPointTurnsEachArmOnItsOwn() throws {
        let design = SplineDesign(type: .fit, points: fitPoints, closed: false)
        XCTAssertFalse(SplineConstruction.canToggleSharp(design, at: 0), "an open end has one arm")
        XCTAssertTrue(SplineConstruction.canToggleSharp(design, at: 1))
        let sharp = try XCTUnwrap(SplineConstruction.togglingSharp(design, at: 1))
        XCTAssertEqual(sharp.tangents[1]?.isSharp, true)
        // Pinning leaves the curve where it was.
        for (a, b) in zip(SplineConstruction.bake(sharp), SplineConstruction.bake(design)) {
            XCTAssertEqual(simd_length(a - b), 0, accuracy: 1e-9)
        }
        let before = SplineConstruction.tangentKnobs(of: sharp, at: 1)
        let moved = SplineConstruction.applying(.splineTangent(index: 1, outgoing: false),
                                                at: fitPoints[1] + SIMD2(-2, 3), to: sharp)
        let after = SplineConstruction.tangentKnobs(of: moved, at: 1)
        XCTAssertEqual(try XCTUnwrap(after.incoming), fitPoints[1] + SIMD2(-2, 3))
        XCTAssertEqual(after.outgoing, before.outgoing, "the other arm stays put")
        // Smooth again: arms collinear along the outgoing direction.
        let smooth = try XCTUnwrap(SplineConstruction.togglingSharp(moved, at: 1))
        XCTAssertEqual(smooth.tangents[1]?.isSharp, false)
        let knobs = SplineConstruction.tangentKnobs(of: smooth, at: 1)
        let inArm = simd_normalize(fitPoints[1] - knobs.incoming!)
        let outArm = simd_normalize(knobs.outgoing! - fitPoints[1])
        XCTAssertEqual(simd_length(inArm - outArm), 0, accuracy: 1e-9)
    }

    func testSharpTangentsDecodeWithoutTheNewField() throws {
        let smooth = SplineTangent(direction: SIMD2(1, 0), inLength: 1, outLength: 2)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(smooth)) as? [String: Any])
        json.removeValue(forKey: "inDirection")
        let decoded = try JSONDecoder().decode(SplineTangent.self,
                                               from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(decoded, smooth)
        var sharp = smooth
        sharp.inDirection = SIMD2(0, 1)
        XCTAssertEqual(try JSONDecoder().decode(SplineTangent.self, from: JSONEncoder().encode(sharp)), sharp)
    }

    // MARK: Editing

    func testControlVertexEditRebakes() {
        let design = SplineDesign(type: .control, points: fitPoints, closed: false)
        let edited = SplineConstruction.applying(.splinePoint(1), at: SIMD2(12, 12), to: design)
        var moved = fitPoints
        moved[1] = SIMD2(12, 12)
        XCTAssertEqual(edited.points, moved)
        XCTAssertEqual(SplineConstruction.bake(edited), SplineConstruction.fitPoints(control: moved, closed: false))
    }

    // MARK: Reconciliation

    func testDesignFollowsMovedEndpoint() throws {
        let design = SplineDesign(type: .control, points: fitPoints, closed: false)
        var entityPoints = SplineConstruction.bake(design)
        entityPoints[entityPoints.count - 1] += SIMD2(1, 2)
        let followed = try XCTUnwrap(SplineConstruction.reconcile(design, entityPoints: entityPoints, closed: false))
        XCTAssertEqual(followed.points.last, fitPoints.last! + SIMD2(1, 2))
        XCTAssertEqual(Array(followed.points.dropLast()), Array(fitPoints.dropLast()))
    }

    func testDesignFollowsRotationAndScale() throws {
        var design = SplineDesign(type: .fit, points: fitPoints, closed: false)
        design.tangents[1] = SplineTangent(direction: SIMD2(1, 0), inLength: 2, outLength: 3)
        let angle = 0.7, scale = 2.0, shift = SIMD2<Double>(5, -3)
        func map(_ p: SIMD2<Double>) -> SIMD2<Double> {
            SIMD2(cos(angle) * p.x - sin(angle) * p.y, sin(angle) * p.x + cos(angle) * p.y) * scale + shift
        }
        let moved = SplineConstruction.bake(design).map(map)
        let followed = try XCTUnwrap(SplineConstruction.reconcile(design, entityPoints: moved, closed: false))
        for (a, b) in zip(followed.points, fitPoints.map(map)) { XCTAssertLessThan(simd_length(a - b), 1e-9) }
        let t = try XCTUnwrap(followed.tangents[1])
        XCTAssertEqual(t.direction.x, cos(angle), accuracy: 1e-9)
        XCTAssertEqual(t.direction.y, sin(angle), accuracy: 1e-9)
        XCTAssertEqual(t.inLength, 4, accuracy: 1e-9)
        XCTAssertEqual(t.outLength, 6, accuracy: 1e-9)
        for (a, b) in zip(SplineConstruction.bake(followed), moved) { XCTAssertLessThan(simd_length(a - b), 1e-6) }
    }

    func testDesignFollowsMirror() throws {
        let design = SplineDesign(type: .control, points: fitPoints, closed: false)
        let mirrored = SplineConstruction.bake(design).map { SIMD2(-$0.x, $0.y) }
        let followed = try XCTUnwrap(SplineConstruction.reconcile(design, entityPoints: mirrored, closed: false))
        for (a, b) in zip(followed.points, fitPoints) { XCTAssertLessThan(simd_length(a - SIMD2(-b.x, b.y)), 1e-9) }
    }

    func testOtherChangesDropTheDesign() {
        let design = SplineDesign(type: .fit, points: fitPoints, closed: false)
        XCTAssertNil(SplineConstruction.reconcile(design, entityPoints: Array(fitPoints.dropLast()), closed: false))
        var bent = fitPoints
        bent[1] += SIMD2(0, 3)
        XCTAssertNil(SplineConstruction.reconcile(design, entityPoints: bent, closed: false))
    }

    func testSketchSplineDesignIgnoresMissingOrStaleEntries() {
        let id = UUID()
        let design = SplineDesign(type: .fit, points: fitPoints, closed: false)
        var sketch = Sketch(plane: .ground,
                            entities: [.spline(id: id, points: SplineConstruction.bake(design), closed: false)],
                            splineDesigns: [id: design])
        XCTAssertEqual(sketch.splineDesign(for: id), design)
        sketch.entities = [.line(id: id, a: .zero, b: SIMD2(1, 0))]
        XCTAssertNil(sketch.splineDesign(for: id))
    }

    func testSolverMovedEndExposesTheBakeTheNextEditCommits() throws {
        let id = UUID()
        let design = SplineDesign(type: .control, points: fitPoints, closed: false)
        var entityPoints = SplineConstruction.bake(design)
        // As the solver would: weld the last end elsewhere, interior untouched.
        entityPoints[entityPoints.count - 1] += SIMD2(1, 2)
        let sketch = Sketch(plane: .ground, entities: [.spline(id: id, points: entityPoints, closed: false)],
                            splineDesigns: [id: design])
        let shown = try XCTUnwrap(sketch.splineDesignWithBake(for: id))
        XCTAssertTrue(shown.stale)
        XCTAssertEqual(shown.design, sketch.splineDesign(for: id))
        XCTAssertEqual(shown.baked, SplineConstruction.bake(shown.design))
        XCTAssertEqual(shown.baked.first, entityPoints.first)
        XCTAssertLessThan(simd_length(shown.baked.last! - entityPoints.last!), 1e-9)
        // A zero-movement edit leaves the design as shown: nothing to push,
        // and the curve it would commit is the one already drawn.
        let last = shown.design.points.count - 1
        let edited = SplineConstruction.applying(.splinePoint(last), at: shown.design.points[last], to: shown.design)
        XCTAssertEqual(edited, shown.design)
        XCTAssertEqual(SplineConstruction.bake(edited), shown.baked)
    }

    func testInStepDesignIsNotStale() throws {
        let id = UUID()
        let design = SplineDesign(type: .fit, points: fitPoints, closed: false)
        let sketch = Sketch(plane: .ground,
                            entities: [.spline(id: id, points: SplineConstruction.bake(design), closed: false)],
                            splineDesigns: [id: design])
        XCTAssertFalse(try XCTUnwrap(sketch.splineDesignWithBake(for: id)).stale)
    }

    // MARK: Stroke points

    func testDroppingNearDuplicatesKeepsFarStrokeEnd() {
        let pts: [SIMD2<Double>] = [SIMD2(0.05, 0), SIMD2(2, 0), SIMD2(2.05, 0), SIMD2(5, 0)]
        XCTAssertEqual(SplineConstruction.droppingNearDuplicates(pts, after: .zero, tolerance: 0.1),
                       [SIMD2(2, 0), SIMD2(5, 0)])
        XCTAssertEqual(SplineConstruction.droppingNearDuplicates([SIMD2(5.05, 0)], after: SIMD2(5, 0), tolerance: 0.1),
                       [])
        XCTAssertEqual(SplineConstruction.droppingNearDuplicates([SIMD2(1, 0)], after: nil, tolerance: 0.1),
                       [SIMD2(1, 0)])
    }

    // MARK: Commands

    func testAddAndRemoveCommandsCarryTheDesign() {
        let id = UUID()
        let design = SplineDesign(type: .control, points: fitPoints, closed: false)
        let entity = SketchEntity.spline(id: id, points: SplineConstruction.bake(design), closed: false)
        var document = DesignDocument()
        let sketch = Sketch(plane: .ground)
        document.sketches.append(sketch)
        let add = AddSketchEntityCommand(sketchID: sketch.id, entity: entity, splineDesign: design)
        add.apply(to: &document)
        XCTAssertEqual(document.sketches[0].splineDesigns[id], design)
        let remove = RemoveSketchEntitiesCommand(ids: [id], sketch: document.sketches[0])
        remove.apply(to: &document)
        XCTAssertNil(document.sketches[0].splineDesigns[id])
        remove.revert(in: &document)
        XCTAssertEqual(document.sketches[0].splineDesigns[id], design)
        add.revert(in: &document)
        XCTAssertTrue(document.sketches[0].splineDesigns.isEmpty)
    }

    func testUpdateCommandSwapsDesign() {
        let id = UUID()
        let design = SplineDesign(type: .control, points: fitPoints, closed: false)
        let edited = SplineConstruction.applying(.splinePoint(2), at: SIMD2(20, 8), to: design)
        let before = SketchEntity.spline(id: id, points: SplineConstruction.bake(design), closed: false)
        let after = SketchEntity.spline(id: id, points: SplineConstruction.bake(edited), closed: false)
        var document = DesignDocument()
        let sketch = Sketch(plane: .ground, entities: [before], splineDesigns: [id: design])
        document.sketches.append(sketch)
        let command = UpdateSketchEntityCommand(sketchID: sketch.id, before: before, after: after,
                                                splineDesignChange: .init(before: design, after: edited))
        command.apply(to: &document)
        XCTAssertEqual(document.sketches[0].splineDesign(for: id), edited)
        command.revert(in: &document)
        XCTAssertEqual(document.sketches[0].splineDesign(for: id), design)
    }

    // MARK: Spline tool strokes (view model)

    @MainActor private static var retained: [EditorViewModel] = []

    @MainActor private func makeViewModel(type: SplineType) throws -> EditorViewModel {
        let schema = Schema([Project.self, PersistedBody.self, PersistedSketch.self,
                             PersistedPlane.self, PersistedImage.self, PersistedSymbol.self])
        let container = try ModelContainer(for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let project = Project(name: "Spline strokes")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        let savedSettings = vm.autoConstrainSettings
        addTeardownBlock { @MainActor in vm.autoConstrainSettings = savedSettings }
        vm.autoConstrainSettings.enabled = false
        vm.startSketch(tool: .spline)
        vm.handle(.tap(ray: Ray(origin: SIMD3(50, 10, 50), direction: SIMD3(0, -1, 0))))
        vm.setSplineType(type)
        return vm
    }

    @MainActor private func ray(_ vm: EditorViewModel, _ point: SIMD2<Double>) -> Ray {
        let plane = vm.activeSketch!.plane
        return Ray(origin: SIMD3<Float>(plane.toWorld(point) + plane.normal * 10),
                   direction: SIMD3<Float>(-plane.normal))
    }

    /// One pencil stroke through `path` (first point = press, last = lift).
    @MainActor private func stroke(_ vm: EditorViewModel, _ path: [SIMD2<Double>]) {
        XCTAssertTrue(vm.beginSketchStroke(ray: ray(vm, path[0])))
        for p in path.dropFirst() { vm.updateSketchStroke(ray: ray(vm, p)) }
        vm.endSketchStroke(ray: ray(vm, path.last!))
    }

    @MainActor private func splines(_ vm: EditorViewModel) -> [(id: UUID, design: SplineDesign?)] {
        let sketch = vm.activeSketch!
        return sketch.entities.compactMap { entity in
            guard case let .spline(id, _, _) = entity else { return nil }
            return (id, sketch.splineDesign(for: id))
        }
    }

    @MainActor func testFitStrokeAddsExactlyOnePointAndCommitsOnLift() throws {
        let vm = try makeViewModel(type: .fit)
        // A wiggly freehand path still adds one point: its end.
        stroke(vm, [SIMD2(0, 0), SIMD2(3, 4), SIMD2(6, -3), SIMD2(9, 5), SIMD2(12, 0)])
        XCTAssertNil(vm.pendingEntity)
        let all = splines(vm)
        XCTAssertEqual(all.count, 1)
        let design = try XCTUnwrap(all.first?.design)
        XCTAssertEqual(design.type, .fit)
        XCTAssertEqual(design.points, [SIMD2(0, 0), SIMD2(12, 0)])
    }

    @MainActor func testFitStrokePreviewIsTheSplineThroughThePen() throws {
        let vm = try makeViewModel(type: .fit)
        stroke(vm, [SIMD2(0, 0), SIMD2(10, 0)])
        XCTAssertTrue(vm.beginSketchStroke(ray: ray(vm, SIMD2(10, 0))))
        vm.updateSketchStroke(ray: ray(vm, SIMD2(13, 7)))
        vm.updateSketchStroke(ray: ray(vm, SIMD2(20, 5)))
        guard case let .spline(_, points, _)? = vm.pendingEntity else {
            return XCTFail("expected a live spline preview")
        }
        var expected = try XCTUnwrap(splines(vm).first?.design)
        expected.points.append(SIMD2(20, 5))
        XCTAssertEqual(points, SplineConstruction.bake(expected))
        vm.endSketchStroke(ray: ray(vm, SIMD2(20, 5)))
    }

    @MainActor func testStrokeFromEndExtendsSameSplineWithOneUndoStepEach() throws {
        let vm = try makeViewModel(type: .fit)
        stroke(vm, [SIMD2(0, 0), SIMD2(10, 0)])
        let id = try XCTUnwrap(splines(vm).first?.id)
        stroke(vm, [SIMD2(10, 0), SIMD2(15, 3), SIMD2(20, 5)])
        stroke(vm, [SIMD2(20, 5), SIMD2(30, 0)])
        var all = splines(vm)
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all[0].id, id)
        XCTAssertEqual(all[0].design?.points, [SIMD2(0, 0), SIMD2(10, 0), SIMD2(20, 5), SIMD2(30, 0)])

        vm.undo()
        all = splines(vm)
        XCTAssertEqual(all.map(\.id), [id])
        XCTAssertEqual(all[0].design?.points, [SIMD2(0, 0), SIMD2(10, 0), SIMD2(20, 5)])
        vm.undo()
        XCTAssertEqual(splines(vm).first?.design?.points, [SIMD2(0, 0), SIMD2(10, 0)])
        vm.redo()
        XCTAssertEqual(splines(vm).first?.design?.points, [SIMD2(0, 0), SIMD2(10, 0), SIMD2(20, 5)])
        XCTAssertNil(vm.pendingEntity)
    }

    @MainActor func testStrokeFromUnpickedFirstPointExtendsAtTheStart() throws {
        let vm = try makeViewModel(type: .control)
        stroke(vm, [SIMD2(0, 0), SIMD2(10, 0)])
        stroke(vm, [SIMD2(10, 0), SIMD2(20, 5)])
        let id = try XCTUnwrap(splines(vm).first?.id)
        stroke(vm, [SIMD2(0, 0), SIMD2(-5, 3), SIMD2(-10, 5)])
        let all = splines(vm)
        XCTAssertEqual(all.map(\.id), [id])
        XCTAssertEqual(all[0].design?.points, [SIMD2(-10, 5), SIMD2(0, 0), SIMD2(10, 0), SIMD2(20, 5)])
        vm.undo()
        XCTAssertEqual(splines(vm).first?.design?.points, [SIMD2(0, 0), SIMD2(10, 0), SIMD2(20, 5)])
    }

    @MainActor func testPickedEndPointsDragInsteadOfExtending() throws {
        let vm = try makeViewModel(type: .control)
        stroke(vm, [SIMD2(0, 0), SIMD2(10, 0)])
        stroke(vm, [SIMD2(10, 0), SIMD2(20, 5)])
        let id = try XCTUnwrap(splines(vm).first?.id)
        tap(vm, SIMD2(20, 5))
        XCTAssertEqual(vm.selectedSplinePoints, [.init(entityID: id, index: 2)])
        stroke(vm, [SIMD2(20, 5), SIMD2(25, 10)])
        XCTAssertEqual(splines(vm).first?.design?.points, [SIMD2(0, 0), SIMD2(10, 0), SIMD2(25, 10)])
        XCTAssertEqual(vm.selectedSplinePoints, [.init(entityID: id, index: 2)])

        tap(vm, SIMD2(0, 0))
        tap(vm, SIMD2(25, 10))
        XCTAssertEqual(vm.selectedSplinePoints, [.init(entityID: id, index: 0)])
        stroke(vm, [SIMD2(0, 0), SIMD2(-5, -5)])
        XCTAssertEqual(splines(vm).first?.design?.points, [SIMD2(-5, -5), SIMD2(10, 0), SIMD2(25, 10)])
        XCTAssertEqual(splines(vm).count, 1)
    }

    func testAddingAtStartShiftsTangentOverrides() {
        let tangent = SplineTangent(direction: SIMD2(1, 0), inLength: 1, outLength: 2)
        let design = SplineDesign(type: .fit, points: [SIMD2(0, 0), SIMD2(1, 0)], closed: false,
                                  tangents: [1: tangent])
        let front = SplineConstruction.adding(SIMD2(-1, 0), to: design, atStart: true)
        XCTAssertEqual(front.points, [SIMD2(-1, 0), SIMD2(0, 0), SIMD2(1, 0)])
        XCTAssertEqual(front.tangents, [2: tangent])
        let back = SplineConstruction.adding(SIMD2(2, 0), to: design, atStart: false)
        XCTAssertEqual(back.points.last, SIMD2(2, 0))
        XCTAssertEqual(back.tangents, [1: tangent])
    }

    @MainActor func testStrokeElsewhereStartsNewSpline() throws {
        let vm = try makeViewModel(type: .control)
        stroke(vm, [SIMD2(0, 0), SIMD2(10, 0)])
        stroke(vm, [SIMD2(0, 20), SIMD2(10, 20)])
        let all = splines(vm)
        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(Set(all.compactMap { $0.design?.points.count }), [2])
        XCTAssertTrue(all.allSatisfy { $0.design?.type == .control })
    }

    @MainActor func testStrokeEndingOnFirstPointCloses() throws {
        let vm = try makeViewModel(type: .control)
        stroke(vm, [SIMD2(0, 0), SIMD2(10, 0)])
        stroke(vm, [SIMD2(10, 0), SIMD2(10, 10)])
        stroke(vm, [SIMD2(10, 10), SIMD2(0, 10)])
        stroke(vm, [SIMD2(0, 10), SIMD2(0, 0)])
        let all = splines(vm)
        XCTAssertEqual(all.count, 1)
        let design = try XCTUnwrap(all[0].design)
        XCTAssertTrue(design.closed)
        XCTAssertEqual(design.points, [SIMD2(0, 0), SIMD2(10, 0), SIMD2(10, 10), SIMD2(0, 10)])
    }

    @MainActor func testPressOnUnselectedSplinePointDragsIt() throws {
        let vm = try makeViewModel(type: .fit)
        stroke(vm, [SIMD2(0, 0), SIMD2(10, 0)])
        stroke(vm, [SIMD2(10, 0), SIMD2(20, 5)])
        vm.selectedSketchEntityIDs = []
        // The middle point is not the end: the press drags it.
        stroke(vm, [SIMD2(10, 0), SIMD2(10, 4), SIMD2(10, 8)])
        let all = splines(vm)
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all[0].design?.points, [SIMD2(0, 0), SIMD2(10, 8), SIMD2(20, 5)])
    }

    @MainActor func testPressOnEndWithoutMovingSelectsThePoint() throws {
        let vm = try makeViewModel(type: .fit)
        stroke(vm, [SIMD2(0, 0), SIMD2(10, 0)])
        let id = try XCTUnwrap(splines(vm).first?.id)
        stroke(vm, [SIMD2(10, 0), SIMD2(10, 0)])
        XCTAssertEqual(splines(vm).first?.design?.points.count, 2)
        XCTAssertEqual(vm.selectedSplinePoint, .init(entityID: id, index: 1))
    }

    // MARK: Review fixes

    func testUpdateCommandTitleDefaultsToMoveAndTakesSplineTitle() {
        let entity = SketchEntity.spline(id: UUID(), points: fitPoints, closed: false)
        let sketchID = Sketch(plane: .ground, entities: []).id
        XCTAssertEqual(UpdateSketchEntityCommand(sketchID: sketchID, before: entity, after: entity).title, L("Move"))
        XCTAssertEqual(UpdateSketchEntityCommand(sketchID: sketchID, before: entity, after: entity,
                                                 title: L("Edit Spline")).title, L("Edit Spline"))
    }

    /// A line hanging off the spline's end point, tied to it by a coincident.
    @MainActor private func addLineCoincident(_ vm: EditorViewModel, splineID: UUID, role: PointRole,
                                              at point: SIMD2<Double>) -> SketchConstraint {
        let sketchID = vm.activeSketch!.id
        let line = SketchEntity.line(id: UUID(), a: point, b: point + SIMD2(0, -10))
        let constraint = SketchConstraint(kind: .coincident, refs: [
            ConstraintRef(entityID: splineID, role: role), ConstraintRef(entityID: line.id, role: .endpointA)])
        vm.session.perform(AddSketchEntityCommand(sketchID: sketchID, entity: line))
        vm.session.perform(AddSketchConstraintCommand(sketchID: sketchID, constraint: constraint))
        return constraint
    }

    @MainActor func testExtendingDropsOldEndReferencesInSameUndoStep() throws {
        let vm = try makeViewModel(type: .fit)
        stroke(vm, [SIMD2(0, 0), SIMD2(10, 0)])
        let id = try XCTUnwrap(splines(vm).first?.id)
        let constraint = addLineCoincident(vm, splineID: id, role: .endpointB, at: SIMD2(10, 0))
        let sketchID = vm.activeSketch!.id
        vm.session.perform(DisconnectSketchEndpointsCommand(
            sketchID: sketchID, beforeConstraints: vm.activeSketch!.constraints,
            afterConstraints: vm.activeSketch!.constraints, beforeEndpoints: [],
            afterEndpoints: [ConstraintRef(entityID: id, role: .endpointB)]))
        let geometryBefore = vm.activeSketch!.entities

        stroke(vm, [SIMD2(10, 0), SIMD2(20, 5)])
        var sketch = vm.activeSketch!
        XCTAssertEqual(sketch.splineDesign(for: id)?.points, [SIMD2(0, 0), SIMD2(10, 0), SIMD2(20, 5)])
        XCTAssertFalse(sketch.constraints.contains { $0.id == constraint.id })
        XCTAssertTrue(sketch.disconnectedEndpoints.isEmpty)
        // The new end stays where it was drawn (nothing pulls it back).
        guard case let .spline(_, points, _)? = sketch.entities.first(where: { $0.id == id }) else {
            return XCTFail("spline missing")
        }
        XCTAssertEqual(points.last, SIMD2(20, 5))

        vm.undo()
        sketch = vm.activeSketch!
        XCTAssertTrue(sketch.constraints.contains { $0.id == constraint.id })
        XCTAssertEqual(sketch.disconnectedEndpoints, [ConstraintRef(entityID: id, role: .endpointB)])
        XCTAssertEqual(sketch.entities, geometryBefore)
        XCTAssertEqual(sketch.splineDesign(for: id)?.points, [SIMD2(0, 0), SIMD2(10, 0)])
    }

    @MainActor func testClosingDropsBothEndReferences() throws {
        let vm = try makeViewModel(type: .control)
        stroke(vm, [SIMD2(0, 0), SIMD2(10, 0)])
        stroke(vm, [SIMD2(10, 0), SIMD2(10, 10)])
        stroke(vm, [SIMD2(10, 10), SIMD2(0, 10)])
        let id = try XCTUnwrap(splines(vm).first?.id)
        let endA = addLineCoincident(vm, splineID: id, role: .endpointA, at: SIMD2(-20, -20))
        let endB = addLineCoincident(vm, splineID: id, role: .endpointB, at: SIMD2(-30, -30))
        stroke(vm, [SIMD2(0, 10), SIMD2(0, 0)])
        let sketch = vm.activeSketch!
        XCTAssertEqual(sketch.splineDesign(for: id)?.closed, true)
        XCTAssertFalse(sketch.constraints.contains { $0.id == endA.id || $0.id == endB.id })
        vm.undo()
        XCTAssertEqual(Set(vm.activeSketch!.constraints.map(\.id)).isSuperset(of: [endA.id, endB.id]), true)
    }

    @MainActor func testNearestSplinePointWinsAcrossSplines() throws {
        let vm = try makeViewModel(type: .fit)
        stroke(vm, [SIMD2(0, 0), SIMD2(10, 0)])
        // A second spline whose start sits 0.2 above the first's (added
        // directly: a stroke there would grab the first spline's point).
        let second = SplineDesign(type: .fit, points: [SIMD2(0, 0.2), SIMD2(-10, 5)], closed: false)
        vm.session.perform(AddSketchEntityCommand(
            sketchID: vm.activeSketch!.id,
            entity: .spline(id: UUID(), points: SplineConstruction.bake(second), closed: false),
            splineDesign: second))
        let ids = splines(vm).map(\.id)
        XCTAssertEqual(ids.count, 2)
        XCTAssertEqual(vm.activeSketch!.splineDesign(for: ids[1])?.points.first, SIMD2(0, 0.2))
        // Both first points are within the 0.24 control reach (default camera
        // scale); the press is nearer the second spline's.
        vm.selectedSketchEntityIDs = []
        stroke(vm, [SIMD2(0, 0.15), SIMD2(0, 5), SIMD2(0, 8)])
        let sketch = vm.activeSketch!
        XCTAssertEqual(sketch.splineDesign(for: ids[0])?.points.first, SIMD2(0, 0))
        XCTAssertEqual(sketch.splineDesign(for: ids[1])?.points.first, SIMD2(0, 8))
    }

    @MainActor func testReleaseCommitsThePreviewedEnd() throws {
        let vm = try makeViewModel(type: .fit)
        XCTAssertTrue(vm.beginSketchStroke(ray: ray(vm, SIMD2(0, 0))))
        vm.updateSketchStroke(ray: ray(vm, SIMD2(12, 3)))
        // The lift lands elsewhere: the committed end is the one shown.
        vm.endSketchStroke(ray: ray(vm, SIMD2(12.4, 3.3)))
        XCTAssertEqual(splines(vm).first?.design?.points, [SIMD2(0, 0), SIMD2(12, 3)])
    }

    // MARK: Picked points, multi-point drags, ghost, editing outside sketch mode

    func testTranslatingMovesOnlyPickedPointsRigidly() {
        var design = SplineDesign(type: .fit, points: fitPoints, closed: false)
        design.tangents[1] = SplineTangent(direction: SIMD2(1, 0), inLength: 2, outLength: 3)
        let moved = SplineConstruction.translating(design, indices: [1, 2, 9], by: SIMD2(3, -4))
        XCTAssertEqual(moved.points, [fitPoints[0], fitPoints[1] + SIMD2(3, -4),
                                      fitPoints[2] + SIMD2(3, -4), fitPoints[3]])
        XCTAssertEqual(moved.points[2] - moved.points[1], fitPoints[2] - fitPoints[1])
        XCTAssertEqual(moved.tangents, design.tangents)
    }

    func testTogglingSplinePointsStaysOnOneSpline() {
        typealias Pick = EditorViewModel.SplinePointSelection
        let a = UUID(), b = UUID()
        var picks: Set<Pick> = []
        picks = EditorViewModel.togglingSplinePoint(Pick(entityID: a, index: 0), in: picks)
        picks = EditorViewModel.togglingSplinePoint(Pick(entityID: a, index: 2), in: picks)
        XCTAssertEqual(picks, [Pick(entityID: a, index: 0), Pick(entityID: a, index: 2)])
        picks = EditorViewModel.togglingSplinePoint(Pick(entityID: a, index: 0), in: picks)
        XCTAssertEqual(picks, [Pick(entityID: a, index: 2)])
        picks = EditorViewModel.togglingSplinePoint(Pick(entityID: b, index: 1), in: picks)
        XCTAssertEqual(picks, [Pick(entityID: b, index: 1)])
    }

    @MainActor func testStraightFitStrokeStaysStraight() throws {
        let vm = try makeViewModel(type: .fit)
        stroke(vm, [SIMD2(0, 0), SIMD2(4, 0), SIMD2(12, 0)])
        let id = try XCTUnwrap(splines(vm).first?.id)
        guard case let .spline(_, points, _)? = vm.activeSketch?.entities.first(where: { $0.id == id }) else {
            return XCTFail("expected a spline")
        }
        XCTAssertTrue(points.allSatisfy { abs($0.y) < 1e-9 })
    }

    @MainActor func testTiltedFitStrokeLeavesAlongItsInitialDirection() throws {
        let vm = try makeViewModel(type: .fit)
        // Heads straight up first, then sweeps over to the right.
        stroke(vm, [SIMD2(0, 0), SIMD2(0, 3), SIMD2(4, 9), SIMD2(10, 10)])
        let design = try XCTUnwrap(splines(vm).first?.design)
        XCTAssertEqual(design.points, [SIMD2(0, 0), SIMD2(10, 10)])
        let start = try XCTUnwrap(design.tangents[0])
        XCTAssertEqual(simd_length(start.direction - SIMD2(0, 1)), 0, accuracy: 1e-9)
        XCTAssertEqual(start.drawn, true, "the stroke set it, not the user")
        // Extending from the end keeps the joint smooth and adds no override.
        stroke(vm, [SIMD2(10, 10), SIMD2(14, 6), SIMD2(20, 0)])
        let extended = try XCTUnwrap(splines(vm).first?.design)
        XCTAssertEqual(extended.points.count, 3)
        XCTAssertEqual(Set(extended.tangents.keys), [0])
    }

    /// As in the reference: the stroke's start direction holds only while
    /// drawing; the first edit releases it, so dragging the end reshapes the
    /// whole curve — the straight first segment included.
    @MainActor func testFirstEditReleasesTheDrawnStartDirection() async throws {
        let vm = try makeViewModel(type: .fit)
        stroke(vm, [SIMD2(0, 0), SIMD2(0, 4), SIMD2(0, 10)])
        await vm.session.rebuildsSettled()
        stroke(vm, [SIMD2(0, 10), SIMD2(10, 15)])
        await vm.session.rebuildsSettled()
        let before = try XCTUnwrap(splines(vm).first?.design)
        XCTAssertEqual(before.tangents[0]?.drawn, true)
        tap(vm, SIMD2(10, 15))
        await vm.session.rebuildsSettled()
        XCTAssertTrue(vm.beginSketchStroke(ray: ray(vm, SIMD2(10, 15))))
        vm.updateSketchStroke(ray: ray(vm, SIMD2(13, 15.1)))
        await vm.session.rebuildsSettled()
        XCTAssertEqual(Set(vm.activeGuides.map(\.kind)), [.horizontal, .vertical], "the point sits on a grid corner")
        vm.endSketchStroke(ray: ray(vm, SIMD2(13, 15.1)))
        await vm.session.rebuildsSettled()
        XCTAssertTrue(vm.activeGuides.isEmpty)
        let after = try XCTUnwrap(splines(vm).first?.design)
        XCTAssertEqual(after.points.last, SIMD2(13, 15))
        XCTAssertNil(after.tangents[0], "released")
        let first = try XCTUnwrap(SplineConstruction.hermiteSpans(after).first)
        XCTAssertGreaterThan(abs(CatmullRomBezier.point(first, 0.5).x), 0.1, "the first segment bends too")
    }

    func testDraggingTheDrawnHandleMakesItTheUsers() throws {
        var design = SplineDesign(type: .fit, points: fitPoints, closed: false)
        design.tangents[0] = SplineTangent(direction: SIMD2(1, 0), inLength: 0, outLength: 2, drawn: true)
        let dragged = SplineConstruction.applying(.splineTangent(index: 0, outgoing: true),
                                                  at: fitPoints[0] + SIMD2(0, 3), to: design)
        XCTAssertEqual(dragged.tangents[0]?.drawn, nil)
        XCTAssertEqual(dragged.tangents[0]?.direction, SIMD2(0, 1))
        let moved = SplineConstruction.applying(.splinePoint(2), at: fitPoints[2] + SIMD2(1, 1), to: design)
        XCTAssertNil(moved.tangents[0])
    }

    /// A tangent knob turns about its fit point and snaps by angle (here the
    /// diagonal), with one guide: the whole line through the fit point.
    @MainActor func testTangentKnobSnapsToTheDiagonal() throws {
        let vm = try makeViewModel(type: .fit)
        stroke(vm, [SIMD2(0, 0), SIMD2(10, 0)])
        stroke(vm, [SIMD2(10, 0), SIMD2(20, 6)])
        stroke(vm, [SIMD2(20, 6), SIMD2(30, 0)])
        tap(vm, SIMD2(20, 6))
        let design = try XCTUnwrap(splines(vm).first?.design)
        let knob = try XCTUnwrap(SplineConstruction.tangentKnobs(of: design, at: 2).outgoing)
        XCTAssertTrue(vm.beginSketchStroke(ray: ray(vm, knob)))
        let pen = SIMD2<Double>(24.03, 10)
        vm.updateSketchStroke(ray: ray(vm, pen))
        XCTAssertEqual(vm.activeGuides.count, 1)
        let guide = try XCTUnwrap(vm.activeGuides.first)
        XCTAssertEqual(guide.kind, .parallel)
        XCTAssertEqual(simd_normalize(guide.b - guide.a).x, 0.5.squareRoot(), accuracy: 1e-9)
        vm.endSketchStroke(ray: ray(vm, pen))
        XCTAssertTrue(vm.activeGuides.isEmpty)
        let edited = try XCTUnwrap(splines(vm).first?.design)
        let moved = try XCTUnwrap(SplineConstruction.tangentKnobs(of: edited, at: 2).outgoing)
        XCTAssertEqual(moved.x - 20, moved.y - 6, accuracy: 1e-6, "on the 45° line")
    }

    /// A knob snaps to the axes, both diagonals and its own starting
    /// direction (and spot) — never to grid corners.
    func testKnobSnapsByAngleOnly() {
        typealias VM = EditorViewModel
        let pivot = SIMD2<Double>(10, 10)
        // Near horizontal: slides along it, at any length; a full line.
        var snap = VM.splineKnobSnap(SIMD2(13.37, 10.2), pivot: pivot, original: nil, window: 0.5, reach: 100)
        XCTAssertEqual(snap.point, SIMD2(13.37, 10))
        XCTAssertEqual(snap.guide, .init(kind: .horizontal, a: SIMD2(-90, 10), b: SIMD2(110, 10)))
        // The other diagonal, behind the pivot.
        snap = VM.splineKnobSnap(SIMD2(7.1, 13.1), pivot: pivot, original: nil, window: 0.5, reach: 100)
        XCTAssertEqual(snap.point.x, 7, accuracy: 1e-9)
        XCTAssertEqual(snap.point.y, 13, accuracy: 1e-9)
        XCTAssertEqual(snap.guide?.kind, .parallel)
        // Off every line: free, even right on a grid corner.
        snap = VM.splineKnobSnap(SIMD2(13, 12), pivot: pivot, original: nil, window: 0.5, reach: 100)
        XCTAssertEqual(snap.point, SIMD2(13, 12))
        XCTAssertNil(snap.guide)
        // The starting direction (here ~63°) is a snap line too, and near
        // its old spot the knob settles back on it.
        let original = pivot + SIMD2(1, 2) * 2
        snap = VM.splineKnobSnap(pivot + SIMD2(1, 2) * 3 + SIMD2(0.2, -0.1), pivot: pivot, original: original,
                                 window: 0.5, reach: 100)
        XCTAssertEqual(simd_length(snap.point - (pivot + SIMD2(1, 2) * 3)), 0, accuracy: 1e-9)
        XCTAssertEqual(snap.guide?.kind, .parallel)
        snap = VM.splineKnobSnap(original + SIMD2(0.1, 0.05), pivot: pivot, original: original,
                                 window: 0.5, reach: 100)
        XCTAssertEqual(snap.point, original)
    }

    /// Each axis catches on its own; a guide is a ray the way the point
    /// heads (grid) or from the point it lines up with (reference).
    func testDragSnapCatchesAxesAndRaysGuides() {
        typealias VM = EditorViewModel
        // Near one vertical grid line only: slides along it, one ray, heading down.
        var snap = VM.splineDragSnap(SIMD2(4.1, 2.5), references: [], gridStep: 1, gridWindow: 0.3,
                                     referenceWindow: 0.5, heading: SIMD2(1, -1), reach: 100)
        XCTAssertEqual(snap.point, SIMD2(4, 2.5))
        XCTAssertEqual(snap.guides, [.init(kind: .vertical, a: SIMD2(4, 2.5), b: SIMD2(4, -97.5))])
        // A corner: both axes, two rays (an L the way it heads), not a cross.
        snap = VM.splineDragSnap(SIMD2(4.1, 2.9), references: [], gridStep: 1, gridWindow: 0.3,
                                 referenceWindow: 0.5, heading: SIMD2(-1, 1), reach: 100)
        XCTAssertEqual(snap.point, SIMD2(4, 3))
        XCTAssertEqual(snap.guides.map(\.b), [SIMD2(4, 103), SIMD2(-96, 3)])
        // Lined up with another point: caught there (before the grid), and
        // the ray runs from that point through the dragged one.
        snap = VM.splineDragSnap(SIMD2(7.45, 10.2), references: [SIMD2(20, 10.3)], gridStep: 1,
                                 gridWindow: 0.3, referenceWindow: 0.5, heading: SIMD2(1, 1), reach: 100)
        XCTAssertEqual(snap.point, SIMD2(7.45, 10.3))
        XCTAssertEqual(snap.guides, [.init(kind: .horizontal, a: SIMD2(20, 10.3), b: SIMD2(-92.55, 10.3))])
        // Nothing near: free, no guides.
        snap = VM.splineDragSnap(SIMD2(7.45, 10.5), references: [], gridStep: 1, gridWindow: 0.3,
                                 referenceWindow: 0.5, heading: SIMD2(1, 1), reach: 100)
        XCTAssertEqual(snap.point, SIMD2(7.45, 10.5))
        XCTAssertTrue(snap.guides.isEmpty)
    }

    @MainActor func testBadgeTogglesThePickedInteriorPointSharp() throws {
        let vm = try makeViewModel(type: .fit)
        stroke(vm, [SIMD2(0, 0), SIMD2(10, 0)])
        stroke(vm, [SIMD2(10, 0), SIMD2(20, 6)])
        XCTAssertNil(vm.splinePointBadge)
        tap(vm, SIMD2(20, 6))
        XCTAssertNil(vm.splinePointBadge, "an end point has no sharp toggle")
        tap(vm, SIMD2(20, 6))
        tap(vm, SIMD2(10, 0))
        let badge = try XCTUnwrap(vm.splinePointBadge)
        XCTAssertFalse(badge.isSharp)
        vm.toggleSelectedSplinePointSharp()
        XCTAssertEqual(vm.splinePointBadge?.isSharp, true)
        XCTAssertEqual(splines(vm).first?.design?.tangents[1]?.isSharp, true)
        vm.undo()
        XCTAssertNil(splines(vm).first?.design?.tangents[1], "one undo step")
    }

    @MainActor func testTapOnEmptyCanvasPlacesNoSplinePoint() throws {
        let vm = try makeViewModel(type: .fit)
        tap(vm, SIMD2(5, 5))
        tap(vm, SIMD2(15, 5))
        XCTAssertTrue(splines(vm).isEmpty)
        XCTAssertNil(vm.pendingEntity)
    }

    func testSecondaryLinesShareOneMutedColour() {
        for dark in [false, true] {
            let c = EditorViewModel.secondaryLineColor(darkCanvas: dark)
            XCTAssertEqual(EditorViewModel.splineConstructionColor(darkCanvas: dark), c)
            XCTAssertLessThan(c.w, 0.9, "muted, not full strength")
        }
        XCTAssertLessThan(EditorViewModel.secondaryLineColor(darkCanvas: true).x, 0.7, "not bright white")
    }

    func testConstructionAndGhostColoursAreGreyAndApartFromCurveColours() {
        for dark in [false, true] {
            let construction = EditorViewModel.splineConstructionColor(darkCanvas: dark)
            let ghost = EditorViewModel.splineGhostColor(darkCanvas: dark)
            for c in [construction, ghost] {
                XCTAssertLessThan(max(c.x, c.y, c.z) - min(c.x, c.y, c.z), 0.1, "grey-ish")
            }
            XCTAssertLessThan(ghost.w, 0.5)
            XCTAssertNotEqual(construction, EditorViewModel.splinePickColor)
            XCTAssertNotEqual(construction, EditorViewModel.underDefinedSketchColor)
        }
    }

    /// A tap at `point` on the sketch plane.
    @MainActor private func tap(_ vm: EditorViewModel, _ point: SIMD2<Double>) {
        vm.handle(.tap(ray: ray(vm, point)))
    }

    @MainActor func testTapsTogglePickedPointsAndADrawingStrokeClearsThem() throws {
        let vm = try makeViewModel(type: .control)
        stroke(vm, [SIMD2(0, 0), SIMD2(10, 0)])
        stroke(vm, [SIMD2(10, 0), SIMD2(20, 5)])
        let id = try XCTUnwrap(splines(vm).first?.id)
        tap(vm, SIMD2(0, 0))
        tap(vm, SIMD2(10, 0))
        XCTAssertEqual(vm.selectedSplinePoints, [.init(entityID: id, index: 0), .init(entityID: id, index: 1)])
        tap(vm, SIMD2(0, 0))
        XCTAssertEqual(vm.selectedSplinePoints, [.init(entityID: id, index: 1)])
        // A stroke on a picked point drags it and keeps the pick.
        stroke(vm, [SIMD2(10, 0), SIMD2(10, 3)])
        XCTAssertEqual(vm.selectedSplinePoints, [.init(entityID: id, index: 1)])
        XCTAssertEqual(splines(vm).first?.design?.points[1], SIMD2(10, 3))
        // A new drawing stroke drops it.
        stroke(vm, [SIMD2(0, 40), SIMD2(10, 40)])
        XCTAssertTrue(vm.selectedSplinePoints.isEmpty)
        tap(vm, SIMD2(10, 3))
        XCTAssertFalse(vm.selectedSplinePoints.isEmpty)
        tap(vm, SIMD2(-30, -30))
        XCTAssertTrue(vm.selectedSplinePoints.isEmpty)
    }

    @MainActor func testPicksOfARemovedSplineAreDropped() throws {
        let vm = try makeViewModel(type: .control)
        stroke(vm, [SIMD2(0, 0), SIMD2(10, 0)])
        let id = try XCTUnwrap(splines(vm).first?.id)
        tap(vm, SIMD2(0, 0))
        XCTAssertEqual(vm.selectedSplinePoints, [.init(entityID: id, index: 0)])
        vm.session.perform(RemoveSketchEntitiesCommand(ids: [id], sketch: vm.activeSketch!))
        XCTAssertTrue(vm.selectedSplinePoints.isEmpty, "a pick must not outlive its spline")
        XCTAssertNil(vm.selectedSplinePoint)
    }

    @MainActor func testDraggingAPickedPointMovesAllPickedPointsInOneUndoStep() throws {
        let vm = try makeViewModel(type: .fit)
        stroke(vm, [SIMD2(0, 0), SIMD2(10, 0)])
        stroke(vm, [SIMD2(10, 0), SIMD2(20, 5)])
        stroke(vm, [SIMD2(20, 5), SIMD2(30, 0)])
        let id = try XCTUnwrap(splines(vm).first?.id)
        tap(vm, SIMD2(10, 0))
        tap(vm, SIMD2(20, 5))
        XCTAssertEqual(vm.selectedSplinePoints.count, 2)
        stroke(vm, [SIMD2(10, 0), SIMD2(11, 3), SIMD2(12, 6)])
        let design = try XCTUnwrap(vm.activeSketch!.splineDesign(for: id))
        XCTAssertEqual(design.points, [SIMD2(0, 0), SIMD2(12, 6), SIMD2(22, 11), SIMD2(30, 0)])
        XCTAssertEqual(vm.selectedSplinePoints.count, 2, "the pick survives the drag")
        vm.undo()
        XCTAssertEqual(vm.activeSketch!.splineDesign(for: id)?.points,
                       [SIMD2(0, 0), SIMD2(10, 0), SIMD2(20, 5), SIMD2(30, 0)])
    }

    @MainActor func testExtendingDrawsTheCommittedSplineOnlyAsAGhost() throws {
        let vm = try makeViewModel(type: .fit)
        stroke(vm, [SIMD2(0, 0), SIMD2(10, 0)])
        let sketch = vm.activeSketch!
        let entity = try XCTUnwrap(sketch.entities.first)
        let committed = SketchTessellator.segments(for: [entity], on: sketch.plane)
        let ghost = EditorViewModel.splineGhostColor(darkCanvas: vm.darkCanvas)
        func batches() -> [SketchLineBatch] {
            vm.scene.sketchLines.filter { $0.segments == committed }
        }
        XCTAssertTrue(vm.beginSketchStroke(ray: ray(vm, SIMD2(10, 0))))
        vm.updateSketchStroke(ray: ray(vm, SIMD2(20, 5)))
        XCTAssertEqual(batches().map(\.color), [ghost])
        vm.endSketchStroke(ray: ray(vm, SIMD2(20, 5)))
        XCTAssertFalse(vm.scene.sketchLines.contains { $0.color == ghost })
    }

    @MainActor func testSelectedSplinePointsEditOutsideSketchMode() throws {
        let vm = try makeViewModel(type: .fit)
        stroke(vm, [SIMD2(0, 0), SIMD2(10, 0)])
        stroke(vm, [SIMD2(10, 0), SIMD2(20, 5)])
        let id = try XCTUnwrap(splines(vm).first?.id)
        let plane = vm.activeSketch!.plane
        let sketchID = vm.activeSketch!.id
        func modelRay(_ p: SIMD2<Double>) -> Ray {
            Ray(origin: SIMD3<Float>(plane.toWorld(p) + plane.normal * 10), direction: SIMD3<Float>(-plane.normal))
        }
        func design() -> SplineDesign? {
            vm.session.document.sketches.first { $0.id == sketchID }?.splineDesign(for: id)
        }
        vm.finishSketch()
        XCTAssertFalse(vm.mode.isSketching)
        // Not selected: no design-point drag.
        XCTAssertFalse(vm.beginModelSplineDesignDrag(ray: modelRay(SIMD2(10, 0))))
        vm.selectedSketchEntityIDs = [id]
        XCTAssertEqual(vm.mode, .idle)
        XCTAssertTrue(vm.beginModelSplineDesignDrag(ray: modelRay(SIMD2(10, 0))))
        XCTAssertEqual(vm.selectedSplinePoints, [.init(entityID: id, index: 1)])
        vm.updateModelSplineDesignDrag(ray: modelRay(SIMD2(10, 3)))
        vm.updateModelSplineDesignDrag(ray: modelRay(SIMD2(10, 6)))
        vm.endModelSplineDesignDrag()
        XCTAssertEqual(design()?.points, [SIMD2(0, 0), SIMD2(10, 6), SIMD2(20, 5)])
        guard case let .spline(_, baked, _)? = vm.session.document.sketches
            .first(where: { $0.id == sketchID })?.entities.first(where: { $0.id == id }) else {
            return XCTFail("spline entity missing")
        }
        XCTAssertEqual(baked, SplineConstruction.bake(try XCTUnwrap(design())))
        XCTAssertFalse(vm.mode.isSketching)
        vm.undo()
        XCTAssertEqual(design()?.points, [SIMD2(0, 0), SIMD2(10, 0), SIMD2(20, 5)])
    }
}
