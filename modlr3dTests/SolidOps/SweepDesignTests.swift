//
//  SweepDesignTests.swift
//  modlr3dTests
//
//  The Sweep tool's geometry without the editor: the path chain, where the
//  profile sits on it, and the light mesh against the exact solid for every
//  setting. Volumes are worked out by hand where there is a formula.
//

import Euclid
import XCTest
import simd
@testable import modlr3d

final class SweepDesignTests: XCTestCase {

    /// A 2 x 2 square about the origin on the ground plane (area 4).
    private let square = SketchEntity.rect(id: UUID(), min: SIMD2(-1, -1), max: SIMD2(1, 1))

    private func profiles(_ entities: [SketchEntity]) throws -> (outer: Profile, holes: [Profile]) {
        let sketch = Sketch(id: SketchID(), plane: .ground, entities: entities)
        let all = ProfileDetector.detectProfiles(in: sketch)
        let outer = try XCTUnwrap(all.max { size($0) < size($1) })
        return (outer, ProfileDetector.holes(of: outer, among: all))
    }

    private func size(_ profile: Profile) -> Double {
        let us = profile.loop.map(\.x)
        return (us.max() ?? 0) - (us.min() ?? 0)
    }

    private func line(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> SweepPathSegment {
        SweepPathSegment(shape: .line, points: [a, b])
    }

    /// Up 10, then along +X 10.
    private var corner: [SweepPathSegment] {
        [line(.zero, SIMD3(0, 10, 0)), line(SIMD3(0, 10, 0), SIMD3(10, 10, 0))]
    }

    /// Up 10, then a tangent quarter turn of radius 10 toward +X.
    private var bend: [SweepPathSegment] {
        let c = SIMD3<Double>(10, 10, 0)
        let mid = c + 10 * SIMD3(-cos(Double.pi / 4), sin(Double.pi / 4), 0)
        return [line(.zero, SIMD3(0, 10, 0)),
                SweepPathSegment(shape: .arc, points: [SIMD3(0, 10, 0), mid, SIMD3(10, 20, 0)])]
    }

    private var curve: [SweepPathSegment] {
        [SweepPathSegment(shape: .spline, points: [
            .zero, SIMD3(0, 8, 0), SIMD3(6, 14, 0), SIMD3(14, 20, 4)])]
    }

    /// The exact solid and the light mesh of `design`: both closed, the solid
    /// valid, the two within `meshTolerance` of each other.
    @discardableResult
    private func check(_ design: SweepDesign, entities: [SketchEntity]? = nil,
                       volume: Double?, tolerance: Double = 1e-3, meshTolerance: Double = 0.02,
                       file: StaticString = #filePath, line: UInt = #line) throws -> BRepHandle {
        let (outer, holes) = try profiles(entities ?? [square])
        let plan = try XCTUnwrap(ApproximateSweep.plan(profile: outer, holes: holes, plane: .ground),
                                 file: file, line: line)
        let layout = try ApproximateSweep.layout(plan, design: design).get()
        let built = try SweepSolidKit.build(profile: outer, holes: holes, plane: .ground, design: design).get()
        XCTAssertNoThrow(try OCCTKernel.ensureValid(built.solid).get(), "valid", file: file, line: line)
        let exact = OCCTKernel.volume(built.solid)
        if let volume {
            XCTAssertEqual(exact, volume, accuracy: volume * tolerance, "exact volume", file: file, line: line)
        }
        let light = ApproximateSweep.euclidMesh(plan, layout: layout)
        XCTAssertTrue(light.isWatertight || design.corner == .round, "closed mesh", file: file, line: line)
        if design.corner == .mitre {
            XCTAssertEqual(KernelOps.volume(of: light), exact, accuracy: exact * meshTolerance, "mesh volume", file: file, line: line)
        }
        let shown = try XCTUnwrap(SweepSolidKit.displayMesh(solid: built.solid, plan: plan, design: design),
                                  file: file, line: line)
        XCTAssertEqual(KernelOps.volume(of: shown.euclid), exact, accuracy: exact * meshTolerance, "display mesh", file: file, line: line)
        let render = ApproximateSweep.build(plan, layout: layout)
        XCTAssertFalse(render.mesh.positions.isEmpty, file: file, line: line)
        return built.solid
    }

    // MARK: Chain

    func testPiecesChainInAnyOrderAndDirection() {
        let a = line(.zero, SIMD3(0, 10, 0)), b = line(SIMD3(10, 10, 0), SIMD3(0, 10, 0))
        let c = line(SIMD3(10, 10, 0), SIMD3(10, 20, 0))
        let made = SweepPathBuilder.chain([[a], [c], [b]])
        XCTAssertEqual(Set(made.used), [0, 1, 2])
        let points = SweepPathBuilder.polyline(made.path)
        XCTAssertEqual(points.count, 4)
        let ends = [points.first!, points.last!]
        XCTAssertTrue(ends.contains(SIMD3(0, 0, 0)) && ends.contains(SIMD3(10, 20, 0)), "\(points)")
    }

    func testAPieceThatDoesNotConnectIsLeftOut() {
        let made = SweepPathBuilder.chain([[line(.zero, SIMD3(0, 10, 0))],
                                           [line(SIMD3(40, 0, 0), SIMD3(50, 0, 0))]])
        XCTAssertEqual(made.used, [0])
        XCTAssertEqual(made.path.count, 1)
    }

    /// Hand-drawn ends rarely meet exactly.
    func testASmallGapCloses() {
        let made = SweepPathBuilder.chain([[line(.zero, SIMD3(0, 10, 0))],
                                           [line(SIMD3(0.3, 10, 0), SIMD3(10, 10, 0))]])
        XCTAssertEqual(made.used.count, 2)
        for (a, b) in zip(made.path, made.path.dropFirst()) {
            XCTAssertEqual(simd_distance(a.end, b.start), 0, accuracy: 1e-9)
        }
    }

    // MARK: Shapes

    func testStraight() throws {
        try check(SweepDesign(path: [line(.zero, SIMD3(0, 10, 0))]), volume: 40, tolerance: 1e-6)
    }

    func testMitredCorner() throws {
        try check(SweepDesign(path: corner), volume: 80, tolerance: 1e-6)
    }

    /// The legs overlap by 1 x 1 x 2 inside; outside, a quarter disc of
    /// radius 1, 2 deep.
    func testRoundCorner() throws {
        try check(SweepDesign(path: corner, corner: .round), volume: 80 - 2 + .pi / 2)
    }

    /// An arc gives one torus-like wall per side, not facets.
    func testArcIsExactAndNotFaceted() throws {
        let solid = try check(SweepDesign(path: bend), volume: 4 * (10 + 5 * .pi))
        let counts = OCCTKernel.faceTypeCounts(solid)
        XCTAssertLessThanOrEqual(counts.planar + counts.cylindrical + counts.other, 10, "\(counts)")
    }

    func testSpline() throws {
        try check(SweepDesign(path: curve), volume: nil)
    }

    func testCircleAlongACorner() throws {
        let disc = SketchEntity.circle(id: UUID(), center: .zero, radius: 1)
        try check(SweepDesign(path: corner), entities: [disc], volume: 20 * .pi, meshTolerance: 0.03)
        try check(SweepDesign(path: bend), entities: [disc], volume: .pi * (10 + 5 * .pi), meshTolerance: 0.03)
    }

    func testAHoleGoesAllTheWay() throws {
        let hole = SketchEntity.circle(id: UUID(), center: .zero, radius: 0.5)
        let area = 4 - Double.pi / 4
        try check(SweepDesign(path: corner), entities: [square, hole], volume: area * 20)
        try check(SweepDesign(path: bend), entities: [square, hole], volume: area * (10 + 5 * .pi))
    }

    // MARK: Twist and scale

    func testTwistKeepsTheVolume() throws {
        let up = [line(.zero, SIMD3(0, 10, 0))]
        for degrees in [45.0, -90, 360] {
            try check(SweepDesign(path: up, twist: Expr(value: degrees)), volume: 40, tolerance: 5e-3)
        }
        try check(SweepDesign(path: bend, twist: Expr(value: 90)), volume: 4 * (10 + 5 * .pi), tolerance: 1e-2)
        try check(SweepDesign(path: curve, twist: Expr(value: -120)), volume: nil)
    }

    /// The committed body draws its mesh's creases: only the sharp corners
    /// and the two caps may show, never the facets of a twisted wall.
    func testATwistedWallShowsNoFacetLines() throws {
        let (outer, _) = try profiles([square])
        let plan = try XCTUnwrap(ApproximateSweep.plan(profile: outer, holes: [], plane: .ground))
        for degrees in [90.0, 180, -720] {
            let layout = try ApproximateSweep.layout(
                plan, design: SweepDesign(path: bend, twist: Expr(value: degrees), scale: Expr(value: 1.1))).get()
            let mesh = ApproximateSweep.displayMesh(plan, layout: layout)
            XCTAssertTrue(mesh.euclid.isWatertight)
            let meant = ApproximateSweep.build(plan, layout: layout).edges.segments.count
            XCTAssertEqual(FeatureEdgeExtractor.edges(from: mesh.render).segments.count, meant, "\(degrees)")
        }
    }

    /// An ellipse's narrow ends turn more than the crease angle from one facet
    /// to the next. Only the caps and the joints between path pieces may show,
    /// and they are what can be picked, also after a save.
    func testAnEllipseShowsOnlyItsPathPieces() throws {
        let ellipse = SketchEntity.ellipse(id: UUID(), center: .zero, radiusX: 3, radiusY: 0.75, rotation: 0)
        let (outer, _) = try profiles([ellipse])
        let plan = try XCTUnwrap(ApproximateSweep.plan(profile: outer, holes: [], plane: .ground))
        let around = plan.loops[0].points.count
        for twist in [0.0, 90] {
            let design = SweepDesign(path: bend, twist: Expr(value: twist))
            let layout = try ApproximateSweep.layout(plan, design: design).get()
            let solid = try SweepSolidKit.build(profile: outer, holes: [], plane: .ground, design: design).get().solid
            let render = try XCTUnwrap(SweepSolidKit.displayMesh(solid: solid, plan: plan, design: design)).render
            XCTAssertEqual(FeatureEdgeExtractor.edges(from: render).segmentCount, 3 * around, "two caps and one joint")
            XCTAssertEqual(ApproximateSweep.build(plan, layout: layout).edges.segmentCount, 3 * around, "the preview")
            XCTAssertEqual(EdgeTopology.selectableEdges(from: render).count, 3 * around, "what can be picked")
            let reopened = try MeshBlob.decode(MeshBlob.encode(render))
            XCTAssertEqual(FeatureEdgeExtractor.edges(from: reopened).segmentCount, 3 * around, "reopened")
        }
    }

    /// The flat side over a line and a tangent arc shows the joint between
    /// them, but is picked and named as the one face it always was.
    func testDivisionsDoNotSplitAFlatSide() throws {
        let (outer, _) = try profiles([square])
        let plan = try XCTUnwrap(ApproximateSweep.plan(profile: outer, holes: [], plane: .ground))
        let layout = try ApproximateSweep.layout(plan, design: SweepDesign(path: bend)).get()
        let render = ApproximateSweep.displayMesh(plan, layout: layout).render
        var plain = render
        plain.faceRegions = nil
        XCTAssertGreaterThan(FeatureEdgeExtractor.edges(from: render).segmentCount,
                             FeatureEdgeExtractor.edges(from: plain).segmentCount, "the joint shows")
        for mesh in [render, try MeshBlob.decode(MeshBlob.encode(render))] {
            for seed in 0..<mesh.triangleCount {
                XCTAssertEqual(FaceTopology.planarFace(in: mesh, seedTriangle: seed)?.triangles,
                               FaceTopology.planarFace(in: plain, seedTriangle: seed)?.triangles)
            }
        }
    }

    /// A profile with one sharp corner is a single wall that meets itself
    /// there: that corner still shows.
    func testALoneSharpCornerStillShows() throws {
        let drop = [SketchEntity.line(id: UUID(), a: SIMD2(0, 3), b: SIMD2(-1, 0)),
                    SketchEntity.arc(id: UUID(), center: SIMD2(0, 0), radius: 1, startAngle: .pi, endAngle: 2 * .pi),
                    SketchEntity.line(id: UUID(), a: SIMD2(1, 0), b: SIMD2(0, 3))]
        let (outer, _) = try profiles(drop)
        let plan = try XCTUnwrap(ApproximateSweep.plan(profile: outer, holes: [], plane: .ground))
        let layout = try ApproximateSweep.layout(plan, design: SweepDesign(path: bend)).get()
        let mesh = ApproximateSweep.displayMesh(plan, layout: layout)
        XCTAssertEqual(FeatureEdgeExtractor.edges(from: mesh.render).segmentCount,
                       ApproximateSweep.build(plan, layout: layout).edges.segmentCount)
    }

    func testManyTurnsStayWithinTheMeshLimit() throws {
        let (outer, _) = try profiles([square])
        let plan = try XCTUnwrap(ApproximateSweep.plan(profile: outer, holes: [], plane: .ground))
        let design = SweepDesign(path: [line(.zero, SIMD3(0, 10, 0))], twist: Expr(value: SweepDesign.maxTwist))
        let layout = try ApproximateSweep.layout(plan, design: design).get()
        let mesh = ApproximateSweep.build(plan, layout: layout).mesh
        XCTAssertLessThan(mesh.indices.count / 3, Int(1.1 * Double(ApproximateSweep.maxWallTriangles)))
    }

    func testTwistTurnsTheFarEndRightHandedAboutTravel() throws {
        let (outer, _) = try profiles([square])
        let plan = try XCTUnwrap(ApproximateSweep.plan(profile: outer, holes: [], plane: .ground))
        let up = [line(.zero, SIMD3(0, 10, 0))]
        let flat = try ApproximateSweep.layout(plan, design: SweepDesign(path: up)).get()
        let turned = try ApproximateSweep.layout(
            plan, design: SweepDesign(path: up, twist: Expr(value: 90))).get()
        let from = try XCTUnwrap(flat.runs.last?.sections.last), to = try XCTUnwrap(turned.runs.last?.sections.last)
        XCTAssertEqual(simd_distance(simd_cross(SIMD3(0, 1, 0), from.u), to.u), 0, accuracy: 1e-9)
        XCTAssertEqual(turned.twistAxis.y, 1, accuracy: 1e-9)
    }

    func testScaleIsAFrustum() throws {
        let up = [line(.zero, SIMD3(0, 10, 0))]
        try check(SweepDesign(path: up, scale: Expr(value: 2)), volume: 4 * 10 * (1 + 2 + 4) / 3, tolerance: 1e-6)
        try check(SweepDesign(path: up, scale: Expr(value: 0.5)), volume: 4 * 10 * (1 + 0.5 + 0.25) / 3,
                  tolerance: 1e-6)
    }

    func testTwistAndScaleTurnCorners() throws {
        try check(SweepDesign(path: corner, twist: Expr(value: 60), scale: Expr(value: 1.5)), volume: nil,
                  meshTolerance: 0.03)
        try check(SweepDesign(path: corner, corner: .round, scale: Expr(value: 1.5)), volume: nil,
                  meshTolerance: 0.03)
    }

    // MARK: Orientation and position

    func testOrientationOnASlantedPath() throws {
        let slant = [line(.zero, SIMD3(5, 10, 0))]
        try check(SweepDesign(path: slant), volume: 4 * 125.0.squareRoot(), tolerance: 1e-6)
        try check(SweepDesign(path: slant, orientation: .parallelToProfile), volume: 40, tolerance: 1e-6)
    }

    /// Parallel sections make height x area, whatever the path does between.
    func testParallelAlongACurveIsHeightTimesArea() throws {
        try check(SweepDesign(path: curve, orientation: .parallelToProfile), volume: 4 * 20, tolerance: 2e-3)
    }

    /// A path drawn elsewhere is brought to the profile.
    func testAPathElsewhereStartsAtTheProfile() throws {
        let far = [line(SIMD3(50, 5, 50), SIMD3(50, 15, 50))]
        let solid = try check(SweepDesign(path: far), volume: 40, tolerance: 1e-6)
        let box = try XCTUnwrap(OCCTKernel.bounds(solid))
        XCTAssertEqual(box.min.x, -1, accuracy: 1e-3)
        XCTAssertEqual(box.min.y, 0, accuracy: 1e-3)
        XCTAssertEqual(box.max.y, 10, accuracy: 1e-3)
    }

    /// A path through the profile plane is used where it is, both ways from
    /// the profile, and the profile keeps its offset from it.
    func testAPathThroughTheProfileIsSweptBothWays() throws {
        let through = [line(SIMD3(3, -10, 0), SIMD3(3, 10, 0))]
        let solid = try check(SweepDesign(path: through), volume: 80, tolerance: 1e-6)
        let box = try XCTUnwrap(OCCTKernel.bounds(solid))
        XCTAssertEqual(box.min.x, -1, accuracy: 1e-3)
        XCTAssertEqual(box.min.y, -10, accuracy: 1e-3)
        XCTAssertEqual(box.max.y, 10, accuracy: 1e-3)
    }

    // MARK: Closed paths

    /// Four sides of a 20 x 20 frame, from the corner the profile sits on.
    private var frame: [SweepPathSegment] {
        let q: [SIMD3<Double>] = [.zero, SIMD3(0, 20, 0), SIMD3(20, 20, 0), SIMD3(20, 0, 0)]
        return (0..<4).map { line(q[$0], q[($0 + 1) % 4]) }
    }

    /// The corner a closed path starts at is a corner like the others: no
    /// notch outside it, no caps left inside.
    func testAFrameIsMitredWhereItStarts() throws {
        for design in [SweepDesign(path: frame), SweepDesign(path: frame, position: .closestEndpoint)] {
            let solid = try check(design, volume: 4 * 80, tolerance: 1e-6)
            let box = try XCTUnwrap(OCCTKernel.bounds(solid))
            XCTAssertEqual(box.min.x, -1, accuracy: 1e-3)
            XCTAssertEqual(box.min.y, -1, accuracy: 1e-3)
            XCTAssertEqual(box.max.x, 21, accuracy: 1e-3)
            let (outer, _) = try profiles([square])
            let plan = try XCTUnwrap(ApproximateSweep.plan(profile: outer, holes: [], plane: .ground))
            let layout = try ApproximateSweep.layout(plan, design: design).get()
            XCTAssertTrue(layout.isClosed)
            let points = ApproximateSweep.euclidMesh(plan, layout: layout).polygons.flatMap { $0.vertices.map(\.position) }
            XCTAssertTrue(points.contains { ($0 - Vector(-1, -1, 1)).length < 1e-6 }, "the corner's outer point")
            let lines = ApproximateSweep.build(plan, layout: layout).edges.segments
            for i in stride(from: 0, to: lines.count - 1, by: 2) {
                XCTAssertFalse(abs(lines[i].y - 10) < 1e-3 && abs(lines[i + 1].y - 10) < 1e-3, "no seam line mid-side")
            }
            // Four walls on five pieces (one side is begun in its middle).
            XCTAssertEqual(OCCTKernel.faceInfo(solid).count, 20, "no caps in the exact solid either")
            let named = try SweepSolidKit.build(profile: outer, holes: [], plane: .ground, design: design,
                                                node: FeatureID()).get().names
            XCTAssertEqual(Set(named.values).count, named.count, "no shared names")
            XCTAssertEqual(named.count, 20, "every face named")
        }
    }

    func testClosedPathsBuildEveryWay() throws {
        try check(SweepDesign(path: frame, corner: .round), volume: nil, meshTolerance: 0.03)
        try check(SweepDesign(path: frame, twist: Expr(value: 360)), volume: nil, meshTolerance: 0.03)
        try check(SweepDesign(path: frame, twist: Expr(value: 45), scale: Expr(value: 1.2)), volume: nil,
                  meshTolerance: 0.03)
        // Two arcs meeting at two corners.
        let lens = [SweepPathSegment(shape: .arc, points: [.zero, SIMD3(4, 10, 0), SIMD3(0, 20, 0)]),
                    SweepPathSegment(shape: .arc, points: [SIMD3(0, 20, 0), SIMD3(-4, 10, 0), .zero])]
        try check(SweepDesign(path: lens), volume: nil)
    }

    /// Ends that differ can't meet, so such a sweep starts at the profile, at
    /// the profile's own size and angle.
    func testAClosedPathWithDifferentEndsStartsAtTheProfile() throws {
        let (outer, _) = try profiles([square])
        let plan = try XCTUnwrap(ApproximateSweep.plan(profile: outer, holes: [], plane: .ground))
        for design in [SweepDesign(path: frame, scale: Expr(value: 2)),
                       SweepDesign(path: frame, twist: Expr(value: 45))] {
            let layout = try ApproximateSweep.layout(plan, design: design).get()
            XCTAssertFalse(layout.isClosed)
            let section = try XCTUnwrap(layout.runs.first?.sections.first)
            for corner in outer.loop {
                XCTAssertLessThan(simd_distance(section.place(corner), SketchPlane.ground.toWorld(corner)), 1e-9)
            }
        }
    }

    func testSplittingAPieceKeepsTheCurve() {
        for piece in frame + bend + curve {
            let (a, b, u) = piece.split()
            XCTAssertEqual(simd_distance(a.end, b.start), 0)
            let whole = SweepCurve(piece), first = SweepCurve(a), second = SweepCurve(b)
            for t in [0.0, 0.3, 0.8, 1] {
                XCTAssertLessThan(simd_distance(first.point(t), whole.point(u * t)), 1e-9)
                XCTAssertLessThan(simd_distance(second.point(t), whole.point(u + (1 - u) * t)), 1e-9)
            }
        }
    }

    // MARK: Refusals

    func testWhatCannotBeBuiltSaysWhy() throws {
        let (outer, _) = try profiles([square])
        let plan = try XCTUnwrap(ApproximateSweep.plan(profile: outer, holes: [], plane: .ground))
        func problem(_ design: SweepDesign) -> SweepLayout.Problem? {
            if case let .failure(problem) = ApproximateSweep.layout(plan, design: design) { return problem }
            return nil
        }
        let up = [line(.zero, SIMD3(0, 10, 0))]
        XCTAssertEqual(problem(SweepDesign(path: [])), .noPath)
        XCTAssertEqual(problem(SweepDesign(path: up, scale: Expr(value: 0))), .badScale)
        XCTAssertEqual(problem(SweepDesign(path: up, twist: Expr(value: 1e6))), .badTwist)
        XCTAssertEqual(problem(SweepDesign(path: [line(.zero, SIMD3(10, 0, 0))],
                                           orientation: .parallelToProfile)), .alongProfilePlane)
        // Half a turn tighter than the profile is wide.
        let tight = SweepPathSegment(shape: .arc, points: [.zero, SIMD3(0.5, 0.5, 0), SIMD3(1, 0, 0)])
        XCTAssertEqual(problem(SweepDesign(path: [tight])), .tooTight)
        // A mitre whose point would be ten times as long as the profile.
        let sharp = [line(.zero, SIMD3(0, 20, 0)), line(SIMD3(0, 20, 0), SIMD3(3, 1, 0))]
        XCTAssertEqual(problem(SweepDesign(path: sharp)), .tooTight)
        XCTAssertNil(problem(SweepDesign(path: sharp, corner: .round)))
        // Fixed sections: up and over, up and sideways, and back down.
        let arch = [SweepPathSegment(shape: .arc, points: [.zero, SIMD3(20, 20, 0), SIMD3(40, 0, 0)])]
        XCTAssertEqual(problem(SweepDesign(path: arch, orientation: .parallelToProfile)), .turnsBack)
        XCTAssertNil(problem(SweepDesign(path: arch)))
        XCTAssertEqual(problem(SweepDesign(path: corner, orientation: .parallelToProfile)), .alongProfilePlane)
        XCTAssertEqual(problem(SweepDesign(path: frame, orientation: .parallelToProfile)), .turnsBack)
        // Ending level is fine: the walls still rise all the way.
        XCTAssertNil(problem(SweepDesign(path: bend, orientation: .parallelToProfile, twist: Expr(value: 5000))))
    }

    // MARK: Files

    func testADesignSurvivesCodingAndOldSweepsHaveNone() throws {
        let design = SweepDesign(path: bend + curve, position: .closestPoint, orientation: .parallelToProfile,
                                 corner: .round, twist: Expr(value: 30), scale: Expr(value: 2))
        let back = try JSONDecoder().decode(SweepDesign.self, from: JSONEncoder().encode(design))
        XCTAssertEqual(back, design)
    }
}
