//
//  SplineDesignTests.swift
//  modlr3dTests
//
//  Editable splines: stroke simplification, the `Sketch.splineDesigns` side
//  table, baking tangent handles into fit points, the tangent knob drag, and
//  keeping a design in step with its entity.
//

import XCTest
import simd
@testable import modlr3d

final class SplineDesignTests: XCTestCase {

    private let fitPoints: [SIMD2<Double>] = [SIMD2(0, 0), SIMD2(10, 6), SIMD2(20, -2), SIMD2(32, 4)]

    // MARK: Stroke simplification

    func testSimplifyStrokeKeepsEndsAndShape() {
        let samples = (0...200).map { i -> SIMD2<Double> in
            let a = Double(i) / 200 * .pi / 2
            return SIMD2(20 * cos(a), 20 * sin(a))
        }
        let tolerance = 0.3
        let reduced = SplineConstruction.simplifyStroke(samples, tolerance: tolerance)
        XCTAssertEqual(reduced.first, samples.first)
        XCTAssertEqual(reduced.last, samples.last)
        XCTAssertGreaterThanOrEqual(reduced.count, 3)
        XCTAssertLessThan(reduced.count, 20)
        for p in samples {
            let d = zip(reduced, reduced.dropFirst()).map {
                SketchHitTester.distanceToSegment(p, a: $0.0, b: $0.1)
            }.min()!
            XCTAssertLessThanOrEqual(d, tolerance + 1e-9)
        }
    }

    func testSimplifyStraightStrokeIsTwoPoints() {
        let samples = (0...50).map { SIMD2<Double>(Double($0), 0) }
        XCTAssertEqual(SplineConstruction.simplifyStroke(samples, tolerance: 0.3),
                       [SIMD2(0, 0), SIMD2(50, 0)])
    }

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

    func testFitDesignWithoutTangentsBakesToItsPoints() {
        XCTAssertEqual(SplineConstruction.bake(SplineDesign(type: .fit, points: fitPoints, closed: false)), fitPoints)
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

    func testDefaultTangentFollowsCatmullRomWithThirdChordArms() throws {
        let design = SplineDesign(type: .fit, points: fitPoints, closed: false)
        let t = try XCTUnwrap(SplineConstruction.tangent(of: design, at: 1))
        let span = CatmullRomBezier.spans(fitPoints, closed: false)[1]
        let expected = simd_normalize(span.p1 - span.p0)
        XCTAssertEqual(simd_length(t.direction - expected), 0, accuracy: 1e-12)
        XCTAssertEqual(t.inLength, simd_length(fitPoints[1] - fitPoints[0]) / 3, accuracy: 1e-12)
        XCTAssertEqual(t.outLength, simd_length(fitPoints[2] - fitPoints[1]) / 3, accuracy: 1e-12)
        let knobs = SplineConstruction.tangentKnobs(of: design, at: 0)
        XCTAssertNil(knobs.incoming, "An open spline's start has one arm")
        XCTAssertNotNil(knobs.outgoing)
    }

    func testDraggingKnobSetsDirectionAndThatArmOnly() throws {
        let design = SplineDesign(type: .fit, points: fitPoints, closed: false)
        let before = try XCTUnwrap(SplineConstruction.tangent(of: design, at: 1))
        let out = try XCTUnwrap(SplineConstruction.draggedTangent(
            design, index: 1, outgoing: true, knob: fitPoints[1] + SIMD2(0, 4)))
        XCTAssertEqual(out.direction, SIMD2(0, 1))
        XCTAssertEqual(out.outLength, 4, accuracy: 1e-12)
        XCTAssertEqual(out.inLength, before.inLength, accuracy: 1e-12)
        let incoming = try XCTUnwrap(SplineConstruction.draggedTangent(
            design, index: 1, outgoing: false, knob: fitPoints[1] + SIMD2(-3, 0)))
        XCTAssertEqual(incoming.direction, SIMD2(1, 0))
        XCTAssertEqual(incoming.inLength, 3, accuracy: 1e-12)
        XCTAssertEqual(incoming.outLength, before.outLength, accuracy: 1e-12)

        let edited = SplineConstruction.applying(.splineTangent(index: 1, outgoing: true),
                                                 at: fitPoints[1] + SIMD2(0, 4), to: design)
        XCTAssertEqual(edited.tangents[1], out)
        let knobs = SplineConstruction.tangentKnobs(of: edited, at: 1)
        XCTAssertEqual(simd_length(knobs.outgoing! - (fitPoints[1] + SIMD2(0, 4))), 0, accuracy: 1e-12)
    }

    func testHitTestPrefersSelectedKnobThenPoints() {
        let design = SplineDesign(type: .fit, points: fitPoints, closed: false)
        let knob = SplineConstruction.tangentKnobs(of: design, at: 1).outgoing!
        let hit = SketchHitTester.nearestSplineDesignControl(to: knob, design: design, selectedPoint: 1, tolerance: 0.5)
        XCTAssertEqual(hit?.kind, .splineTangent(index: 1, outgoing: true))
        let point = SketchHitTester.nearestSplineDesignControl(
            to: fitPoints[2] + SIMD2(0.1, 0), design: design, selectedPoint: nil, tolerance: 0.5)
        XCTAssertEqual(point?.kind, .splinePoint(2))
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
        var sketch = Sketch(plane: .ground, entities: [.spline(id: id, points: fitPoints, closed: false)],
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
}
