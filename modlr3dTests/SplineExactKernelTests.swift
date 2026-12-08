//
//  SplineExactKernelTests.swift
//  modlr3dTests
//
//  A spline with an in-step design reaches the kernel as its EXACT curve
//  (`SplineConstruction.exactCurve`: one cubic Bézier per designed span),
//  not as the dense bake the entity stores — so extrudes and fillets stay
//  as quick as the curve is simple, and the solid follows the design.
//

import XCTest
import simd
@testable import modlr3d

final class SplineExactKernelTests: XCTestCase {

    private let ring: [SIMD2<Double>] = [
        SIMD2(0, 0), SIMD2(30, 4), SIMD2(38, 22), SIMD2(20, 41), SIMD2(-6, 30), SIMD2(-12, 9)]

    // MARK: Exact curves

    func testFitExactCurveIsTheHermiteSpansWithC1KnotSpacing() throws {
        var design = SplineDesign(type: .fit, points: ring, closed: false)
        design.tangents[2] = SplineTangent(direction: simd_normalize(SIMD2(-1, 1)), inLength: 12, outLength: 4)
        let exact = try XCTUnwrap(SplineConstruction.exactCurve(design))
        let spans = SplineConstruction.hermiteSpans(design)
        XCTAssertEqual(exact.intervals.count, spans.count)
        XCTAssertEqual(exact.poles.count, 3 * spans.count + 1)
        XCTAssertEqual(exact.corners, 0)
        for (k, span) in spans.enumerated() {
            XCTAssertEqual(exact.poles[3 * k], span.p0)
            XCTAssertEqual(exact.poles[3 * k + 1], span.p1)
            XCTAssertEqual(exact.poles[3 * k + 2], span.p2)
            XCTAssertEqual(exact.poles[3 * k + 3], span.p3)
        }
        // Parametric C1 at every joint: equal derivatives in knot units.
        for k in 1..<spans.count {
            let incoming = (spans[k - 1].p3 - spans[k - 1].p2) / exact.intervals[k - 1]
            let outgoing = (spans[k].p1 - spans[k].p0) / exact.intervals[k]
            XCTAssertEqual(simd_length(incoming - outgoing), 0, accuracy: 1e-9, "joint \(k)")
        }
    }

    func testSharpPointIsACorner() throws {
        let design = SplineDesign(type: .fit, points: ring, closed: false)
        var sharp = try XCTUnwrap(SplineConstruction.togglingSharp(design, at: 2))
        sharp = SplineConstruction.applying(.splineTangent(index: 2, outgoing: false),
                                            at: ring[2] + SIMD2(4, 4), to: sharp)
        XCTAssertEqual(SplineConstruction.exactCurve(sharp)?.corners, 1)
    }

    func testControlExactCurveIsTheBSpline() throws {
        for closed in [false, true] {
            let design = SplineDesign(type: .control, points: ring, closed: closed)
            let exact = try XCTUnwrap(SplineConstruction.exactCurve(design))
            let spanCount = exact.intervals.count
            let samples = SplineConstruction.bSpline(control: ring, closed: closed, perSpan: 8)
            var index = 0
            for k in 0..<spanCount {
                let span = CatmullRomBezier.Span(p0: exact.poles[3 * k], p1: exact.poles[3 * k + 1],
                                                 p2: exact.poles[3 * k + 2], p3: exact.poles[3 * k + 3])
                for i in 0..<8 {
                    XCTAssertEqual(simd_length(CatmullRomBezier.point(span, Double(i) / 8) - samples[index]),
                                   0, accuracy: 1e-9, "closed=\(closed) span \(k)")
                    index += 1
                }
            }
        }
    }

    func testReversedCurveWalksBack() throws {
        let exact = try XCTUnwrap(SplineConstruction.exactCurve(SplineDesign(type: .fit, points: ring, closed: false)))
        let back = exact.reversed()
        XCTAssertEqual(back.start, exact.end)
        XCTAssertEqual(back.end, exact.start)
        XCTAssertEqual(back.intervals, exact.intervals.reversed())
    }

    /// Corners are carried by joint, so the kernel cuts where Swift counted
    /// them — and a reversed curve keeps them on the same points.
    func testCornerJointsFollowTheSharpPointBothWays() throws {
        let smooth = SplineDesign(type: .fit, points: ring, closed: false)
        var sharp = try XCTUnwrap(SplineConstruction.togglingSharp(smooth, at: 2))
        sharp = SplineConstruction.applying(.splineTangent(index: 2, outgoing: false),
                                            at: ring[2] + SIMD2(4, 4), to: sharp)
        let exact = try XCTUnwrap(SplineConstruction.exactCurve(sharp))
        XCTAssertEqual(exact.cornerJoints, [2], "the span starting at fit point 2")
        XCTAssertEqual(exact.poles[3 * 2], ring[2])
        let back = exact.reversed()
        XCTAssertEqual(back.cornerJoints, [exact.intervals.count - 2])
        XCTAssertEqual(back.poles[3 * back.cornerJoints[0]], ring[2])
    }

    // MARK: Kernel

    private func sketch(_ design: SplineDesign, id: UUID, sketchID: SketchID) -> Sketch {
        Sketch(id: sketchID, name: "S", plane: .ground,
               entities: [.spline(id: id, points: SplineConstruction.bake(design), closed: design.closed)],
               splineDesigns: [id: design])
    }

    private func extrude(_ sketch: Sketch, spline: UUID) throws -> BRepHandle {
        let feature = FeatureID(), bodyID = BodyID()
        let node = FeatureNode(id: feature, name: "E", kind: .extrude(
            profile: ProfileRef(sketchID: sketch.id, entityIDs: [spline], holeEntityIDs: [],
                                seedPoint: SIMD2(12, 18)),
            plane: PlaneRef(source: .sketch(sketch.id)), distance: Expr(value: 10),
            symmetric: false, boolean: BooleanIntent(op: .newBody, resolvedTargets: []),
            extraProfiles: []), outputBodyIDs: [bodyID])
        var rev: UInt64 = 0
        let result = FeatureGraph(nodes: [node]).evaluate(
            sketches: [sketch], planes: [], naming: SignatureNaming(),
            nextRevision: { rev += 1; return rev })
        XCTAssertTrue(result.errors.isEmpty, "\(result.errors)")
        return try XCTUnwrap(result.bodies.first { $0.id == bodyID }?.brep)
    }

    func testDesignedClosedSplinesExtrudeToOneExactWallAndFillet() throws {
        for type in [SplineType.fit, .control] {
            let id = UUID(), sketchID = SketchID()
            let design = SplineDesign(type: type, points: ring, closed: true)
            let s = sketch(design, id: id, sketchID: sketchID)
            let profile = try XCTUnwrap(ProfileDetector.detectProfiles(in: s).first)
            XCTAssertNotNil(profile.segments.first?.exact, "\(type): carried exactly")
            let brep = try extrude(s, spline: id)
            let counts = OCCTKernel.faceTypeCounts(brep)
            XCTAssertEqual(counts.planar, 2, "\(type)")
            XCTAssertEqual(counts.other, 1, "\(type): one B-spline wall")
            // The solid follows the design: volume = area of the exact loop × 10.
            let loop = SplineConstruction.bake(design)
            let dense = SketchEntity.splinePoints(loop, closed: true, segmentsPerSpan: 8)
            let area = abs(Profile.signedArea(dense))
            XCTAssertEqual(OCCTKernel.volume(brep), area * 10, accuracy: area * 10 * 1e-3, "\(type)")
            var filleted = 0
            for edge in 1...3 {
                if case .success = OCCTKernel.filletResultWithAncestry(brep, edgeIndices: [edge], radius: 2) {
                    filleted += 1
                }
            }
            XCTAssertGreaterThan(filleted, 0, "\(type): a rim fillet builds")
        }
    }

    /// A closed Fit spline with a sharp point — at its first point (the
    /// curve's own seam) or mid-curve — walls with one face per side of the
    /// corner, never one face creased along it, so its edges fillet.
    func testClosedSplineWithASharpPointWallsAtTheCornerAndFillets() throws {
        for index in [0, 2] {
            let smooth = SplineDesign(type: .fit, points: ring, closed: true)
            var design = try XCTUnwrap(SplineConstruction.togglingSharp(smooth, at: index))
            design = SplineConstruction.applying(.splineTangent(index: index, outgoing: false),
                                                 at: ring[index] + SIMD2(4, 4), to: design)
            XCTAssertEqual(SplineConstruction.exactCurve(design)?.corners, 1)
            let id = UUID()
            let brep = try extrude(sketch(design, id: id, sketchID: SketchID()), spline: id)
            XCTAssertEqual(OCCTKernel.faceTypeCounts(brep).other, 2, "sharp point \(index): a wall each side")
            var filleted = 0
            for edge in 1...6 {
                if case .success = OCCTKernel.filletResultWithAncestry(brep, edgeIndices: [edge], radius: 1) {
                    filleted += 1
                }
            }
            XCTAssertEqual(filleted, 5, "sharp point \(index): rims and the corner fillet (the tangent seam has nothing to round)")
        }
    }

    func testProfileLoopSamplesADenseBakeLightly() {
        let baked = SplineConstruction.bake(SplineDesign(type: .fit, points: ring, closed: true))
        XCTAssertGreaterThan(baked.count, 100)
        XCTAssertLessThanOrEqual(ProfileDetector.splineSamples(baked, closed: true).count, 2 * baked.count + 1)
        XCTAssertEqual(ProfileDetector.splineSamples(ring, closed: true).count,
                       SketchEntity.splinePoints(ring, closed: true).count, "a sparse spline keeps full detail")
    }
}
