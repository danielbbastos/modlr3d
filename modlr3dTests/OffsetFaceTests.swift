//
//  OffsetFaceTests.swift
//  modlr3dTests
//
//  Offset Face (spec §4.2) — what a tapped face opens, as in the reference app. The
//  behaviour that matters is that the NEIGHBOURS follow: a pulled top face
//  drags a 45° side wall up with it (no step, no Boolean prism), a hole's
//  wall changes the hole's radius analytically, and a fillet tangent to the
//  picked face moves with it. All of it is only checkable on real B-rep
//  geometry, so the bodies here are built through OCCT and checked by
//  volume, bounds and surface radius. Pure values throughout: no
//  `DocumentSession`, no `ModelContainer`.
//

import XCTest
import simd
import Euclid
@testable import modlr3d

final class OffsetFaceTests: XCTestCase {

    private final class RevisionSource {
        private var value: UInt64 = 0
        func next() -> UInt64 { value += 1; return value }
    }

    override func setUpWithError() throws {
        try XCTSkipUnless(OCCTKernel.useOCCTAsSourceOfTruth, "offset face is B-rep only")
    }

    // MARK: Fixtures

    private func body(_ handle: BRepHandle) throws -> Body {
        var body = Body(id: BodyID(), name: "part", transform: .identity, primitive: nil,
                        euclidMesh: Euclid.Mesh([]), revision: 1)
        XCTAssertTrue(body.adoptBRep(handle))
        return body
    }

    /// A prism whose section (in XY) is (0,0) (20,0) (20,10) (10,10),
    /// extruded 10 along Z: a flat top at y = 10 and a left wall leaning at
    /// 45° from (0,0) up to (10,10). Volume 150 × 10 = 1500.
    private func leaningPrism() throws -> BRepHandle {
        let section = Profile(loop: [SIMD2(0, 0), SIMD2(20, 0), SIMD2(20, 10), SIMD2(10, 10)],
                              kind: .polygonal, sourceEntityIDs: [])
        return try XCTUnwrap(OCCTKernel.extrudeSolid(
            outer: section, holes: [], extras: [], zMin: 0, zMax: 10,
            origin: .zero, xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0),
            normal: SIMD3(0, 0, 1)))
    }

    /// The triangle of `body`'s render nearest `point` whose normal is `normal`.
    private func seed(in body: Body, near point: SIMD3<Double>,
                      normal: SIMD3<Double>) throws -> Int {
        var best: (t: Int, d: Double)?
        for t in 0..<body.render.triangleCount {
            guard let tri = OffsetFaceKit.triangle(t, in: body.render),
                  simd_dot(tri.normal, normal) > 0.999 else { continue }
            let d = simd_distance(tri.centroid, point)
            if best.map({ d < $0.d }) ?? true { best = (t, d) }
        }
        return try XCTUnwrap(best?.t, "a facet facing \(normal) near \(point)")
    }

    private func cylinderRadii(_ handle: BRepHandle) -> [Double] {
        OCCTKernel.faceInfo(handle).compactMap {
            if case let .cylindrical(radius)? = $0.signature?.kind { return radius }
            return nil
        }.sorted()
    }

    private func offset(_ handle: BRepHandle, _ target: OffsetFaceKit.Target,
                        by distance: Double, includeTangent: Bool = true) throws -> BRepHandle {
        try OCCTKernel.offsetFacesResult(
            handle, at: [target.samplePoint], distance: distance,
            tolerance: OCCTKernel.matchTolerance(for: handle),
            includeTangent: includeTangent).get()
    }

    // MARK: A 45° neighbour extends and trims

    func testPullingTheTopExtendsTheLeaningNeighbour() throws {
        let prism = try leaningPrism()
        XCTAssertEqual(OCCTKernel.volume(prism), 1500, accuracy: 1e-6)
        let part = try body(prism)
        let target = try XCTUnwrap(OffsetFaceKit.target(
            in: part.render,
            seedTriangle: try seed(in: part, near: SIMD3(15, 10, 5), normal: SIMD3(0, 1, 0))))
        XCTAssertEqual(target.surface, .planar)
        XCTAssertEqual(target.normal.y, 1, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(target.thickness), 10, accuracy: 1e-6,
                       "the bottom is 10 below the top")
        XCTAssertNotNil(target.signature)

        let pulled = try offset(prism, target, by: 5)
        // The 45° wall grows to meet the raised top: the top now runs from
        // x = 15 to 20 at y = 15, section (20 + 5) / 2 × 15 = 187.5. The
        // face's own prism (what Extrude adds) would have been 10 × 10 × 5 =
        // 500 on top of 1500, with a step in the wall.
        XCTAssertEqual(OCCTKernel.volume(pulled), 1875, accuracy: 1e-3)
        let bounds = try XCTUnwrap(OCCTKernel.bounds(pulled))
        XCTAssertEqual(bounds.max.y, 15, accuracy: 1e-6)
        XCTAssertEqual(bounds.min.x, 0, accuracy: 1e-6)
        XCTAssertEqual(OCCTKernel.faceTypeCounts(pulled).planar, 6,
                       "no Boolean: the same six faces, moved and extended")
    }

    /// Total reads the thickness UNDER the face: on a T whose top overhangs a
    /// ledge 2 below it at one end, the top's thickness is still the stem's 10.
    func testTotalThicknessIsMeasuredUnderTheFace() throws {
        let section = Profile(loop: [SIMD2(5, 0), SIMD2(20, 0), SIMD2(20, 10), SIMD2(0, 10),
                                     SIMD2(0, 8), SIMD2(5, 8)],
                              kind: .polygonal, sourceEntityIDs: [])
        let tee = try XCTUnwrap(OCCTKernel.extrudeSolid(
            outer: section, holes: [], extras: [], zMin: 0, zMax: 10,
            origin: .zero, xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0),
            normal: SIMD3(0, 0, 1)))
        let part = try body(tee)
        let seedTriangle = try seed(in: part, near: SIMD3(15, 10, 5), normal: SIMD3(0, 1, 0))
        let target = try XCTUnwrap(OffsetFaceKit.target(in: part.render, seedTriangle: seedTriangle))
        guard target.samplePoint.x > 5 else {
            throw XCTSkip("the tapped facet's centroid lies over the ledge")
        }
        XCTAssertEqual(try XCTUnwrap(target.thickness), 10, accuracy: 1e-6,
                       "the ledge's underside, 2 below at x < 5, is not under this point")
    }

    /// The highlight follows the face into the preview: the pulled top is found
    /// in the result at its new height, its whole (extended) outline.
    func testThePickedFaceIsFoundInTheResult() throws {
        let prism = try leaningPrism()
        let part = try body(prism)
        let target = try XCTUnwrap(OffsetFaceKit.target(
            in: part.render,
            seedTriangle: try seed(in: part, near: SIMD3(15, 10, 5), normal: SIMD3(0, 1, 0))))
        let result = try body(try offset(prism, target, by: 5))
        let found = OffsetFaceKit.faceTriangles(
            in: result.render, near: target.samplePoint + target.normal * 5, normal: target.normal)
        XCTAssertFalse(found.isEmpty)
        for t in found {
            let tri = try XCTUnwrap(OffsetFaceKit.triangle(t, in: result.render))
            XCTAssertEqual(tri.centroid.y, 15, accuracy: 1e-4)
            XCTAssertEqual(tri.normal.y, 1, accuracy: 1e-6)
        }
        XCTAssertEqual(MeasureKit.faceArea(result.render, triangles: found), 5 * 10, accuracy: 1e-3,
                       "the top now runs x 15…20 across the 10 deep prism")
    }

    func testPushingTheTopTrimsTheLeaningNeighbour() throws {
        let prism = try leaningPrism()
        let part = try body(prism)
        let target = try XCTUnwrap(OffsetFaceKit.target(
            in: part.render,
            seedTriangle: try seed(in: part, near: SIMD3(15, 10, 5), normal: SIMD3(0, 1, 0))))
        let pushed = try offset(prism, target, by: -4)
        // Top at y = 6, from x = 6 to 20: (20 + 14) / 2 × 6 = 102.
        XCTAssertEqual(OCCTKernel.volume(pushed), 1020, accuracy: 1e-3)
        XCTAssertEqual(try XCTUnwrap(OCCTKernel.bounds(pushed)).max.y, 6, accuracy: 1e-6)
    }

    /// A box chamfered on every edge: pulling the top makes the four top
    /// chamfers meet the raised face at corners where three faces meet. With
    /// adjacent-only intersection OCCT built an inside-out solid there and the
    /// tool refused every value (reported 2026-12-03); the complete
    /// intersection candidate builds it, and the chamfers extend.
    func testPullingTheTopOfAChamferedBoxExtendsTheChamfers() throws {
        let box = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 40, depth: 30, height: 10), placement: .identity))
        let edges = Array(OCCTKernel.edgeMidpoints(box).values)
        XCTAssertEqual(edges.count, 12)
        let chamfered = try OCCTKernel.chamferResult(
            box, at: edges, distance: 1.5, tolerance: OCCTKernel.matchTolerance(for: box)).get()
        let b = try XCTUnwrap(OCCTKernel.bounds(chamfered))
        let before = OCCTKernel.volume(chamfered)
        let part = try body(chamfered)
        let top = SIMD3((b.min.x + b.max.x) / 2, b.max.y, (b.min.z + b.max.z) / 2)
        let target = try XCTUnwrap(OffsetFaceKit.target(
            in: part.render, seedTriangle: try seed(in: part, near: top, normal: SIMD3(0, 1, 0))))

        // The 37 × 27 top rises 3 and the 45° chamfers follow it in: the
        // added slab is ∫₀³ (37 − 2t)(27 − 2t) dt = 2457.
        let pulled = try offset(chamfered, target, by: 3)
        XCTAssertEqual(OCCTKernel.volume(pulled) - before, 2457, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(OCCTKernel.bounds(pulled)).max.y, b.max.y + 3, accuracy: 1e-6)
        let pushed = try offset(chamfered, target, by: -3)
        XCTAssertLessThan(OCCTKernel.volume(pushed), before)
        XCTAssertEqual(try XCTUnwrap(OCCTKernel.bounds(pushed)).max.y, b.max.y - 3, accuracy: 1e-6)
    }

    /// A chamfer pushed in far enough to cut into the round beside it takes
    /// faces away, which BRepOffset cannot follow (it threw from −4 on); the
    /// flat-push cut builds it, as the reference app does (2026-12-03 video: −7, −15).
    func testAChamferPushedIntoTheRoundBesideItStillBuilds() throws {
        let (rounded, _, b) = try roundedBox()
        // Chamfer the edge where the top meets the +x side, 4 back.
        let edges = OCCTKernel.edgeMidpoints(rounded)
        let edgeTarget = SIMD3(b.max.x, b.max.y, (b.min.z + b.max.z) / 2)
        let chamferEdge = try XCTUnwrap(edges.values.min {
            simd_distance($0, edgeTarget) < simd_distance($1, edgeTarget)
        })
        let shape = try OCCTKernel.chamferResult(
            rounded, at: [chamferEdge], distance: 4,
            tolerance: OCCTKernel.matchTolerance(for: rounded)).get()
        let part = try body(shape)
        let bevel = SIMD3(b.max.x - 2, b.max.y - 2, (b.min.z + b.max.z) / 2 - 5)
        let target = try XCTUnwrap(OffsetFaceKit.target(
            in: part.render, seedTriangle: try seed(in: part, near: bevel,
                                                    normal: simd_normalize(SIMD3(1, 1, 0)))))
        XCTAssertEqual(target.surface, .planar)
        let before = OCCTKernel.volume(shape)
        var last = before
        for d in [-2.0, -4.0, -8.0] {
            let pushed = try offset(shape, target, by: d)
            let v = OCCTKernel.volume(pushed)
            XCTAssertLessThan(v, last, "pushing \(d) removes more")
            last = v
        }
    }

    func testPushingThroughTheBodyIsRefused() throws {
        let prism = try leaningPrism()
        let part = try body(prism)
        let target = try XCTUnwrap(OffsetFaceKit.target(
            in: part.render,
            seedTriangle: try seed(in: part, near: SIMD3(15, 10, 5), normal: SIMD3(0, 1, 0))))
        let result = OCCTKernel.offsetFacesResult(
            prism, at: [target.samplePoint], distance: -15,
            tolerance: OCCTKernel.matchTolerance(for: prism))
        if case .success = result {
            XCTFail("an offset deeper than the body is 10 thick cannot be a solid")
        }
    }

    // MARK: A hole's wall changes the hole's radius

    private let boxFeature = FeatureID()
    private let drillFeature = FeatureID()
    private let offsetFeature = FeatureID()
    private let boxID = BodyID()
    private let toolID = BodyID()
    private var boxRef: BodyRef { BodyRef(producer: boxFeature, bodyID: boxID) }

    /// A `size` cube with a Ø4 through-hole up the middle.
    private func drilledNodes(size: Double = 10) -> [FeatureNode] {
        [
            FeatureNode(
                id: boxFeature, name: "Box",
                kind: .primitive(spec: .box(width: size, depth: size, height: 10),
                                 placement: .identity),
                outputBodyIDs: [boxID]),
            FeatureNode(
                id: drillFeature, name: "Drill",
                kind: .primitive(spec: .cylinder(radius: 2, height: 30), placement: .identity),
                outputBodyIDs: [toolID]),
            FeatureNode(
                id: FeatureID(), name: "Cut",
                kind: .boolean(kind: .subtract, target: boxRef,
                               tools: [BodyRef(producer: drillFeature, bodyID: toolID)]),
                outputBodyIDs: []),
        ]
    }

    private func evaluate(_ nodes: [FeatureNode]) -> EvalResult {
        FeatureGraph(nodes: nodes).evaluate(
            sketches: [], planes: [], naming: SignatureNaming(),
            nextRevision: RevisionSource().next)
    }

    private func holeTarget(in body: Body) throws -> OffsetFaceKit.Target {
        for t in 0..<body.render.triangleCount {
            if let cyl = FaceTopology.cylindricalFace(in: body.render, seedTriangle: t),
               abs(cyl.radius - 2) < 0.1 {
                return try XCTUnwrap(OffsetFaceKit.target(in: body.render, seedTriangle: t))
            }
        }
        throw XCTSkip("the drilled box has no Ø4 wall to pick")
    }

    func testAHoleWallIsPickedAsAConcaveCylinder() throws {
        let drilled = try XCTUnwrap(evaluate(drilledNodes()).bodies.first)
        let target = try holeTarget(in: drilled)
        guard case let .cylinder(radius, convex) = target.surface else {
            return XCTFail("a hole's wall is a cylinder, got \(target.surface)")
        }
        XCTAssertEqual(radius, 2, accuracy: 0.05)
        XCTAssertFalse(convex, "the solid is outside a hole's wall")
        // Outward (out of the solid) on a hole's wall points at the axis.
        let radial = SIMD3(target.samplePoint.x, 0, target.samplePoint.z)
        XCTAssertLessThan(simd_dot(target.normal, radial), 0)
        XCTAssertEqual(target.distanceTypes, [.offset, .radius, .diameter])
    }

    func testOffsettingAHoleWallChangesItsRadiusAnalytically() throws {
        let drilled = try XCTUnwrap(evaluate(drilledNodes()).bodies.first)
        let brep = try XCTUnwrap(drilled.brep)
        let target = try holeTarget(in: drilled)
        XCTAssertEqual(cylinderRadii(brep), [2])

        // Radius 3 typed in the bar: a hole grows by REMOVING material.
        let toThree = try XCTUnwrap(OffsetFaceKit.offset(for: 3, type: .radius, target: target))
        XCTAssertEqual(toThree, -1, accuracy: 0.05)
        let wider = try offset(brep, target, by: toThree)
        XCTAssertEqual(cylinderRadii(wider).count, 1)
        XCTAssertEqual(cylinderRadii(wider)[0], 3, accuracy: 0.05,
                       "still one exact cylinder, now R3")
        XCTAssertEqual(OCCTKernel.volume(wider), 1000 - .pi * 9 * 10, accuracy: 2)

        // Diameter 2: the hole shrinks to R1 by adding material.
        let toOne = try XCTUnwrap(OffsetFaceKit.offset(for: 2, type: .diameter, target: target))
        let narrower = try offset(brep, target, by: toOne)
        XCTAssertEqual(cylinderRadii(narrower)[0], 1, accuracy: 0.05)
        XCTAssertEqual(OCCTKernel.volume(narrower), 1000 - .pi * 10, accuracy: 2)
    }

    func testOffsettingABossWallGrowsItsRadius() throws {
        let rod = try XCTUnwrap(OCCTKernel.primitiveShape(.cylinder(radius: 5, height: 10),
                                                          placement: .identity))
        let part = try body(rod)
        var seedTriangle: Int?
        for t in 0..<part.render.triangleCount
            where FaceTopology.cylindricalFace(in: part.render, seedTriangle: t) != nil {
            seedTriangle = t
            break
        }
        let target = try XCTUnwrap(OffsetFaceKit.target(
            in: part.render, seedTriangle: try XCTUnwrap(seedTriangle)))
        guard case let .cylinder(radius, convex) = target.surface else {
            return XCTFail("a rod's wall is a cylinder")
        }
        XCTAssertEqual(radius, 5, accuracy: 0.05)
        XCTAssertTrue(convex)
        let grown = try offset(rod, target, by: 2)
        XCTAssertEqual(cylinderRadii(grown)[0], 7, accuracy: 0.05)
        XCTAssertEqual(OCCTKernel.volume(grown), .pi * 49 * 10, accuracy: 1)
    }

    // MARK: Tangent faces are carried along

    func testAFilletTangentToThePickedFaceMovesWithIt() throws {
        // 20 (x) × 10 (y, up) × 10 (z) with an R2 round on the edge where the
        // top meets the +z side.
        let box = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 20, depth: 10, height: 10), placement: .identity))
        let b = try XCTUnwrap(OCCTKernel.bounds(box))
        let edgeMid = SIMD3((b.min.x + b.max.x) / 2, b.max.y, b.max.z)
        let rounded = try OCCTKernel.filletResult(
            box, at: [edgeMid], radius: 2, tolerance: OCCTKernel.matchTolerance(for: box)).get()
        XCTAssertEqual(cylinderRadii(rounded), [2])
        let part = try body(rounded)
        let topCentre = SIMD3((b.min.x + b.max.x) / 2, b.max.y, b.min.z + 2)
        let target = try XCTUnwrap(OffsetFaceKit.target(
            in: part.render,
            seedTriangle: try seed(in: part, near: topCentre, normal: SIMD3(0, 1, 0))))
        XCTAssertEqual(target.surface, .planar, "the flat top, not the round beside it")

        // The chain is top → fillet → side: all three move out by 3.
        XCTAssertEqual(OCCTKernel.offsetFaceCount(
            rounded, at: [target.samplePoint], tolerance: OCCTKernel.matchTolerance(for: rounded)), 3)
        XCTAssertEqual(OCCTKernel.offsetFaceCount(
            rounded, at: [target.samplePoint], tolerance: OCCTKernel.matchTolerance(for: rounded),
            includeTangent: false), 1)
        let moved = try offset(rounded, target, by: 3)
        XCTAssertEqual(cylinderRadii(moved), [5], "the round grows by the offset: R2 → R5")
        let after = try XCTUnwrap(OCCTKernel.bounds(moved))
        XCTAssertEqual(after.max.y - b.max.y, 3, accuracy: 1e-6, "the top moved")
        XCTAssertEqual(after.max.z - b.max.z, 3, accuracy: 1e-6, "the tangent side moved too")
        // 20 × 13 × 13 less the corner the R5 round takes off.
        let expected = 20 * 13 * 13 - (1 - Double.pi / 4) * 25 * 20
        XCTAssertEqual(OCCTKernel.volume(moved), expected, accuracy: 1e-2)
    }

    // MARK: A round's radius (Offset Face's Radius on a fillet)

    /// 40 (x) × 20 (y, up) × 30 (z) with an R5 round where the top meets the
    /// +z side, and a point on the middle of the round.
    private func roundedBox() throws -> (handle: BRepHandle, onRound: SIMD3<Double>,
                                         bounds: (min: SIMD3<Double>, max: SIMD3<Double>)) {
        let box = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 40, depth: 30, height: 20), placement: .identity))
        let b = try XCTUnwrap(OCCTKernel.bounds(box))
        let edgeMid = SIMD3((b.min.x + b.max.x) / 2, b.max.y, b.max.z)
        let rounded = try OCCTKernel.filletResult(
            box, at: [edgeMid], radius: 5, tolerance: OCCTKernel.matchTolerance(for: box)).get()
        // Halfway round the quarter circle: 5 − 5/√2 in from both faces.
        let k = 5 - 5 / 2.0.squareRoot()
        return (rounded, SIMD3(edgeMid.x, b.max.y - k, b.max.z - k), b)
    }

    /// Offset (not Radius) on a round moves its whole tangent chain — top,
    /// round, side — and the round is a concentric offset of itself: R5
    /// pushed in 3 is R2, and pushed in 5 or more it is gone and the top and
    /// side meet in a sharp edge (the reference app, 2026-12-03 recording). BRepOffset
    /// can't take a round through zero: it handed back a sliver.
    func testARoundPushedPastItsRadiusLeavesASharpEdge() throws {
        let (rounded, onRound, b) = try roundedBox()
        let tol = OCCTKernel.matchTolerance(for: rounded)
        func push(_ d: Double) throws -> BRepHandle {
            try OCCTKernel.offsetFacesResult(rounded, at: [onRound], distance: d,
                                             tolerance: tol).get()
        }
        let shallow = try push(-3)
        XCTAssertEqual(cylinderRadii(shallow), [2])
        XCTAssertEqual(OCCTKernel.volume(shallow), 40 * 17 * 27 - (1 - .pi / 4) * 4 * 40,
                       accuracy: 1e-2)
        // Saved with the document, every offset must read back. BRepOffset
        // trims its 2D lines at ±10000000, which the load's plausibility
        // check took for an out-of-range reference: the body reopened as a
        // mesh with "1 shape(s) opened without some detail" (2026-12-03).
        let saved = try XCTUnwrap(OCCTKernel.serialize(shallow))
        XCTAssertNotNil(OCCTKernel.deserialize(saved), "an ordinary offset reads back")
        for d in [-5.0, -8.0] {
            let deep = try push(d)
            XCTAssertEqual(cylinderRadii(deep), [], "\(d): the round is gone")
            XCTAssertEqual(OCCTKernel.volume(deep), 40 * (20 + d) * (30 + d), accuracy: 1e-2, "\(d)")
            let after = try XCTUnwrap(OCCTKernel.bounds(deep))
            XCTAssertEqual(after.max.y, b.max.y + d, accuracy: 1e-6, "\(d): the top moved")
            XCTAssertEqual(after.max.z, b.max.z + d, accuracy: 1e-6, "\(d): the side moved")
            let data = try XCTUnwrap(OCCTKernel.serialize(deep), "\(d): serializes")
            let back = try XCTUnwrap(OCCTKernel.deserialize(data), "\(d): reads back")
            XCTAssertEqual(OCCTKernel.volume(back), OCCTKernel.volume(deep), accuracy: 1e-6)
        }
    }

    /// The recording's part: a chamfer, then a round between the chamfer and
    /// the side. Pushed in past the round's radius, the chamfer and the side
    /// move in and meet sharp; pulled out, the round grows with them.
    func testAChamferAndRoundChainPushedPastTheRound() throws {
        let box = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 40, depth: 30, height: 20), placement: .identity))
        let b = try XCTUnwrap(OCCTKernel.bounds(box))
        let topEdge = SIMD3((b.min.x + b.max.x) / 2, b.max.y, b.max.z)
        let chamfered = try OCCTKernel.chamferResult(
            box, at: [topEdge], distance: 6, tolerance: OCCTKernel.matchTolerance(for: box)).get()
        // The edge where the bevel meets the +z side, 6 below the top.
        let sideEdge = SIMD3(topEdge.x, b.max.y - 6, b.max.z)
        let shape = try OCCTKernel.filletResult(
            chamfered, at: [sideEdge], radius: 2,
            tolerance: OCCTKernel.matchTolerance(for: chamfered)).get()
        XCTAssertEqual(cylinderRadii(shape), [2])
        let tol = OCCTKernel.matchTolerance(for: shape)
        // A point on the round: from its axis, out along the bisector of the
        // side's normal (+z) and the 45° bevel's (0, 1, 1)/√2.
        let bisector = simd_normalize(SIMD3(0.0, 1 / 2.0.squareRoot(), 1 + 1 / 2.0.squareRoot()))
        let t = 2 * tan(Double.pi / 8)          // tangent length of a 45° turn, R2
        let axis = SIMD3(topEdge.x, b.max.y - 6 - t, b.max.z - 2)
        let onRound = axis + bisector * 2
        XCTAssertEqual(try XCTUnwrap(OCCTKernel.blendRadius(shape, at: onRound, tolerance: tol)),
                       2, accuracy: 1e-6)
        let before = OCCTKernel.volume(shape)
        var last = before
        for d in [-1.0, -4.0, -8.0] {
            let pushed = try OCCTKernel.offsetFacesResult(shape, at: [onRound], distance: d,
                                                          tolerance: tol).get()
            let v = OCCTKernel.volume(pushed)
            XCTAssertLessThan(v, last, "\(d) removes more")
            last = v
            XCTAssertEqual(cylinderRadii(pushed), d > -2 ? [2 + d] : [], "\(d)")
            XCTAssertEqual(try XCTUnwrap(OCCTKernel.bounds(pushed)).max.z, b.max.z + d,
                           accuracy: 1e-6, "\(d): the side moved")
            XCTAssertEqual(try XCTUnwrap(OCCTKernel.bounds(pushed)).max.y, b.max.y,
                           accuracy: 1e-6, "\(d): the top is not in the chain")
        }
        let pulled = try OCCTKernel.offsetFacesResult(shape, at: [onRound], distance: 5,
                                                      tolerance: tol).get()
        XCTAssertGreaterThan(OCCTKernel.volume(pulled), before)
        XCTAssertEqual(cylinderRadii(pulled), [7])
        let saved = try XCTUnwrap(OCCTKernel.serialize(pulled))
        XCTAssertNotNil(OCCTKernel.deserialize(saved), "the grown round reads back")
    }

    /// The recording's part again, deep enough to push the side right out
    /// (the reference app's video drags it to −150 and back out past +170). Pushed in,
    /// the side is used up and the bevel runs down to the bottom; pulled out,
    /// the growing round uses the bevel up and runs on into the top, which
    /// a fillet can't do (M3DConcentricRoundWedge).
    func testAChamferAndRoundChainUsesUpAFaceEitherWay() throws {
        let box = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 40, depth: 100, height: 20), placement: .identity))
        let b = try XCTUnwrap(OCCTKernel.bounds(box))   // x ±20, y 0…20, z ±50
        let topEdge = SIMD3((b.min.x + b.max.x) / 2, b.max.y, b.max.z)
        let chamfered = try OCCTKernel.chamferResult(
            box, at: [topEdge], distance: 6, tolerance: OCCTKernel.matchTolerance(for: box)).get()
        let shape = try OCCTKernel.filletResult(
            chamfered, at: [SIMD3(topEdge.x, b.max.y - 6, b.max.z)], radius: 2,
            tolerance: OCCTKernel.matchTolerance(for: chamfered)).get()
        let tol = OCCTKernel.matchTolerance(for: shape)
        let onSide = SIMD3(topEdge.x, b.min.y + 3, b.max.z)
        let width = b.max.x - b.min.x
        let root2 = 2.0.squareRoot()

        // In 60: the side (z 50 → −10) is gone; the bevel y + z = 64 − 60√2
        // meets the bottom. Section: a 20-high strip to z = c − 20, then a
        // right triangle of legs 20.
        let pushed = try OCCTKernel.offsetFacesResult(shape, at: [onSide], distance: -60,
                                                      tolerance: tol).get()
        let c = 64 - 60 * root2
        XCTAssertEqual(OCCTKernel.volume(pushed), width * ((c - 20 + 50) * 20 + 200), accuracy: 1e-3)
        XCTAssertEqual(cylinderRadii(pushed), [])

        for d in [8.0, 20, 60] {
            let pulled = try OCCTKernel.offsetFacesResult(shape, at: [onSide], distance: d,
                                                          tolerance: tol).get()
            XCTAssertEqual(cylinderRadii(pulled), [2 + d], "\(d): the round grows concentric")
            let bounds = try XCTUnwrap(OCCTKernel.bounds(pulled))
            XCTAssertEqual(bounds.max.z, b.max.z + d, accuracy: 1e-6, "\(d)")
            XCTAssertEqual(bounds.max.y, b.max.y, accuracy: 1e-6, "\(d): the top stays")
            let saved = try XCTUnwrap(OCCTKernel.serialize(pulled))
            XCTAssertNotNil(OCCTKernel.deserialize(saved), "\(d) reads back")
        }
        // Out 20 by hand: the bevel's line y + z = 64 + 20√2 is above the top
        // at z 70, so it is gone; the box is z −50…70 less what the R22 round
        // (axis y 64 − 2√2 − 48, z 48) takes off below the top.
        let pulled = try OCCTKernel.offsetFacesResult(shape, at: [onSide], distance: 20,
                                                      tolerance: tol).get()
        let r = 22.0, h = 20 - (64 - 2 * root2 - 48)
        let underArc = h / 2 * (r * r - h * h).squareRoot() + r * r / 2 * asin(h / r)
        XCTAssertEqual(OCCTKernel.volume(pulled), width * (120 * 20 - (r * h - underArc)), accuracy: 1e-3)
    }

    /// Radius on the same part (owner's recording: R 0.4 grew to 0.7, then
    /// "the fillet can't take this radius here"). Re-made at R30 the round
    /// is tangent to the side and to the bevel's plane beyond the bevel, so
    /// it uses the bevel up and runs into the top; a fillet can't, the
    /// direct cut can. Smaller radii still go through the fillet.
    func testARoundGrownPastItsBevelRunsIntoTheTop() throws {
        let box = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 40, depth: 100, height: 20), placement: .identity))
        let b = try XCTUnwrap(OCCTKernel.bounds(box))   // x ±20, y 0…20, z ±50
        let topEdge = SIMD3((b.min.x + b.max.x) / 2, b.max.y, b.max.z)
        let chamfered = try OCCTKernel.chamferResult(
            box, at: [topEdge], distance: 6, tolerance: OCCTKernel.matchTolerance(for: box)).get()
        let shape = try OCCTKernel.filletResult(
            chamfered, at: [SIMD3(topEdge.x, b.max.y - 6, b.max.z)], radius: 2,
            tolerance: OCCTKernel.matchTolerance(for: chamfered)).get()
        let tol = OCCTKernel.matchTolerance(for: shape)
        let root2 = 2.0.squareRoot()
        let t = 2 * tan(Double.pi / 8)
        let onRound = SIMD3(topEdge.x, b.max.y - 6 - t, b.max.z - 2)
            + simd_normalize(SIMD3(0.0, 1 / root2, 1 + 1 / root2)) * 2
        for r in [5.0, 30] {
            let grown = try OCCTKernel.reblendResult(shape, at: [onRound], radius: r,
                                                     tolerance: tol).get()
            XCTAssertEqual(cylinderRadii(grown), [r], "R\(r)")
            let bounds = try XCTUnwrap(OCCTKernel.bounds(grown))
            XCTAssertEqual(bounds.max.y, b.max.y, accuracy: 1e-6, "R\(r): the top stays")
            XCTAssertEqual(bounds.max.z, b.max.z, accuracy: 1e-6, "R\(r): the side stays")
            XCTAssertNotNil(OCCTKernel.deserialize(try XCTUnwrap(OCCTKernel.serialize(grown))))
        }
        // R30 by hand. Section (y, z): 100 × 20 less the bevel's 6 × 6 / 2.
        // The axis sits 30 from the side (z 20) and the bevel's plane
        // y + z = 64 (y = 44 − 30√2); the round takes off what lies past the
        // circle, under the top and the bevel, toward the side.
        let grown = try OCCTKernel.reblendResult(shape, at: [onRound], radius: 30,
                                                 tolerance: tol).get()
        let r = 30.0, ay = 44 - 30 * root2
        let steps = 200_000
        let h = (b.max.y - ay) / Double(steps)
        var removed = 0.0
        for k in 0..<steps {
            let yy = (Double(k) + 0.5) * h                   // above the axis
            let arc = 20 + (r * r - yy * yy).squareRoot()
            let limit = min(50, 64 - (ay + yy))
            removed += max(0, limit - arc) * h
        }
        XCTAssertEqual(OCCTKernel.volume(grown), 40 * (100 * 20 - 18 - removed), accuracy: 0.5)
    }

    /// A round on an ACUTE edge (a 50° wedge: the round turns 130°) pushed
    /// past its radius. Its restored edge lies r (1/cos 65° − 1) = 1.37 r
    /// from the round, past the r the matching once allowed, so the offset
    /// was refused (review on PR #37).
    func testARoundOnAnAcuteWedgePushedPastItsRadius() throws {
        let tip = SIMD2(30.0, 0), top = SIMD2(0.0, 30 * tan(50 * Double.pi / 180))
        let wedge = try XCTUnwrap(OCCTKernel.extrudeShape(
            outerLoop: [SIMD2(0, 0), tip, top], holes: [], zMin: 0, zMax: 20,
            origin: .zero, xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0),
            normal: SIMD3(0, 0, 1)))
        let shape = try OCCTKernel.filletResult(
            wedge, at: [SIMD3(tip.x, tip.y, 10)], radius: 2,
            tolerance: OCCTKernel.matchTolerance(for: wedge)).get()
        XCTAssertEqual(cylinderRadii(shape), [2])
        let tol = OCCTKernel.matchTolerance(for: shape)
        // On the bottom face (y = 0), part of the round's chain.
        let pushed = try OCCTKernel.offsetFacesResult(
            shape, at: [SIMD3(10, 0, 10)], distance: -3, tolerance: tol).get()
        XCTAssertEqual(cylinderRadii(pushed), [], "the round is gone")
        // By hand: the bottom moves up to y = 3, the slanted side in by 3,
        // the side at x = 0 stays. A triangle again, with a sharp tip.
        let n = simd_normalize(SIMD2(1 / tip.x, 1 / top.y))
        let c = simd_dot(n, tip) - 3                       // the moved side: n·p = c
        let a = SIMD2(0.0, 3), b = SIMD2((c - n.y * 3) / n.x, 3), t = SIMD2(0.0, c / n.y)
        let area = abs((b.x - a.x) * (t.y - a.y) - (t.x - a.x) * (b.y - a.y)) / 2
        XCTAssertEqual(OCCTKernel.volume(pushed), area * 20, accuracy: 1e-3)
    }

    /// The centre line Offset Face draws through a picked round: the round's
    /// axis, from where it starts to where it stops.
    func testARoundReportsItsCentreLine() throws {
        let box = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 40, depth: 30, height: 20), placement: .identity))
        let b = try XCTUnwrap(OCCTKernel.bounds(box))
        let edge = SIMD3((b.min.x + b.max.x) / 2, b.max.y, b.max.z)
        let shape = try OCCTKernel.filletResult(
            box, at: [edge], radius: 5, tolerance: OCCTKernel.matchTolerance(for: box)).get()
        let tol = OCCTKernel.matchTolerance(for: shape)
        let onRound = SIMD3(edge.x, b.max.y - 5, b.max.z - 5) + simd_normalize(SIMD3(0.0, 1, 1)) * 5
        let axis = try XCTUnwrap(OCCTKernel.blendAxis(shape, at: onRound, tolerance: tol))
        for p in [axis.start, axis.end] {
            XCTAssertEqual(p.y, b.max.y - 5, accuracy: 1e-6)
            XCTAssertEqual(p.z, b.max.z - 5, accuracy: 1e-6)
        }
        XCTAssertEqual(abs(axis.end.x - axis.start.x), b.max.x - b.min.x, accuracy: 1e-6)
        XCTAssertNil(OCCTKernel.blendAxis(shape, at: SIMD3(edge.x, b.min.y + 2, b.max.z),
                                          tolerance: tol), "a flat face has none")
    }

    /// Two rounds of different radii in one chain — R2 between the top and a
    /// chamfer, R4 between the chamfer and the side: each restored edge must
    /// get its own round's radius back (review on PR #37). Pushed in 1 they
    /// are R1 and R3; pushed in 3 the R2 is gone and the R4 is R1.
    func testTwoRoundsInOneChainKeepTheirOwnRadii() throws {
        let box = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 40, depth: 30, height: 20), placement: .identity))
        let b = try XCTUnwrap(OCCTKernel.bounds(box))
        let x = (b.min.x + b.max.x) / 2
        let chamfered = try OCCTKernel.chamferResult(
            box, at: [SIMD3(x, b.max.y, b.max.z)], distance: 6,
            tolerance: OCCTKernel.matchTolerance(for: box)).get()
        let topRound = try OCCTKernel.filletResult(
            chamfered, at: [SIMD3(x, b.max.y, b.max.z - 6)], radius: 2,
            tolerance: OCCTKernel.matchTolerance(for: chamfered)).get()
        let shape = try OCCTKernel.filletResult(
            topRound, at: [SIMD3(x, b.max.y - 6, b.max.z)], radius: 4,
            tolerance: OCCTKernel.matchTolerance(for: topRound)).get()
        XCTAssertEqual(cylinderRadii(shape), [2, 4])
        let tol = OCCTKernel.matchTolerance(for: shape)
        let onSide = SIMD3(x, b.min.y + 5, b.max.z)
        for (d, radii) in [(-1.0, [1.0, 3.0]), (-3.0, [1.0])] {
            let pushed = try OCCTKernel.offsetFacesResult(shape, at: [onSide], distance: d,
                                                          tolerance: tol).get()
            let got = cylinderRadii(pushed)
            XCTAssertEqual(got.count, radii.count, "\(d): \(got)")
            for (g, want) in zip(got, radii) { XCTAssertEqual(g, want, accuracy: 1e-6, "\(d)") }
            let after = try XCTUnwrap(OCCTKernel.bounds(pushed))
            XCTAssertEqual(after.max.z, b.max.z + d, accuracy: 1e-6, "\(d): the side moved")
            XCTAssertEqual(after.max.y, b.max.y + d, accuracy: 1e-6, "\(d): the top moved")
            // Re-rounded, it still reads back from a saved document.
            let data = try XCTUnwrap(OCCTKernel.serialize(pushed), "\(d): serializes")
            XCTAssertNotNil(OCCTKernel.deserialize(data), "\(d): reads back")
        }
    }

    func testARoundReportsItsBlendRadiusAndAFlatFaceDoesNot() throws {
        let (rounded, onRound, b) = try roundedBox()
        let tol = OCCTKernel.matchTolerance(for: rounded)
        XCTAssertEqual(try XCTUnwrap(OCCTKernel.blendRadius(rounded, at: onRound, tolerance: tol)),
                       5, accuracy: 1e-9)
        let top = SIMD3((b.min.x + b.max.x) / 2, b.max.y, b.min.z + 5)
        XCTAssertNil(OCCTKernel.blendRadius(rounded, at: top, tolerance: tol))
    }

    func testAHoleWallIsNotARound() throws {
        let drilled = try XCTUnwrap(evaluate(drilledNodes()).bodies.first)
        let brep = try XCTUnwrap(drilled.brep)
        let target = try holeTarget(in: drilled)
        XCTAssertNil(OCCTKernel.blendRadius(brep, at: target.samplePoint,
                                            tolerance: OCCTKernel.matchTolerance(for: brep)))
    }

    /// Re-making the round keeps it tangent: the box loses (1 − π/4)·r² of
    /// section along the 40 mm edge, whatever r is.
    func testReblendingARoundGivesTheExactVolume() throws {
        let (rounded, onRound, _) = try roundedBox()
        let tol = OCCTKernel.matchTolerance(for: rounded)
        for r in [1.0, 10.0] {
            let made = try OCCTKernel.reblendResult(rounded, at: [onRound], radius: r,
                                                    tolerance: tol).get()
            XCTAssertEqual(OCCTKernel.volume(made), 24000 - (1 - .pi / 4) * r * r * 40,
                           accuracy: 1e-3, "R\(r)")
            XCTAssertEqual(cylinderRadii(made), [r])
        }
        if case .success = OCCTKernel.reblendResult(rounded, at: [onRound], radius: 0,
                                                    tolerance: tol) {
            XCTFail("a round of radius 0 is not a round")
        }
    }

    func testATappedRoundOpensOnItsRadius() throws {
        let (rounded, onRound, _) = try roundedBox()
        let part = try body(rounded)
        var target = try XCTUnwrap(OffsetFaceKit.target(
            in: part.render, seedTriangle: try seed(in: part, near: onRound,
                                                    normal: simd_normalize(SIMD3(0, 1, 1)))))
        target.blendRadius = OCCTKernel.blendRadius(
            rounded, at: target.samplePoint, tolerance: OCCTKernel.matchTolerance(for: rounded))
        XCTAssertEqual(target.defaultDistanceType, .radius)
        XCTAssertEqual(target.distanceTypes, [.offset, .radius, .diameter])
        // The arrow's distance is the change of radius: R5 → R3 is −2.
        XCTAssertEqual(try XCTUnwrap(OffsetFaceKit.offset(for: 3, type: .radius, target: target)),
                       -2, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(OffsetFaceKit.value(for: 0, type: .radius, target: target)),
                       5, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(OffsetFaceKit.value(for: 1, type: .diameter, target: target)),
                       12, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(OffsetFaceKit.blendRadius(for: -4, target: target)),
                       1, accuracy: 1e-9)
    }

    func testABlendRadiusNodeReplaysOnTheRound() throws {
        let boxFeature = FeatureID(), filletFeature = FeatureID(), radiusFeature = FeatureID()
        let bodyID = BodyID()
        let ref = BodyRef(producer: boxFeature, bodyID: bodyID)
        let box = FeatureNode(
            id: boxFeature, name: "Box",
            kind: .primitive(spec: .box(width: 40, depth: 30, height: 20), placement: .identity),
            outputBodyIDs: [bodyID])
        let plain = try XCTUnwrap(evaluate([box]).bodies.first)
        let b = try XCTUnwrap(plain.brep.flatMap(OCCTKernel.bounds))
        let edges = EdgeTopology.selectableEdges(from: plain.render)
        let edgeMid = SIMD3<Float>(Float((b.min.x + b.max.x) / 2), Float(b.max.y), Float(b.max.z))
        let edge = try XCTUnwrap(edges.min { simd_distance($0.midpoint, edgeMid) < simd_distance($1.midpoint, edgeMid) })
        let fillet = FeatureNode(
            id: filletFeature, name: "Fillet",
            kind: .fillet(body: ref, edges: [EdgeRef(body: ref, signature: EdgeTopology.signature(of: edge))],
                          radius: Expr(value: 5)),
            outputBodyIDs: [bodyID])
        let built = evaluate([box, fillet])
        XCTAssertNil(built.errors[filletFeature], "\(String(describing: built.errors[filletFeature]))")
        let filleted = try XCTUnwrap(built.bodies.first)
        XCTAssertEqual(cylinderRadii(try XCTUnwrap(filleted.brep)), [5])
        let k = 5 - 5 / 2.0.squareRoot()
        let onRound = SIMD3((b.min.x + b.max.x) / 2, b.max.y - k, b.max.z - k)
        let seedT = try seed(in: filleted, near: onRound, normal: simd_normalize(SIMD3(0, 1, 1)))
        let target = try XCTUnwrap(OffsetFaceKit.target(in: filleted.render, seedTriangle: seedT))
        let faceRef = FaceRef(body: ref, creator: boxFeature, role: .derived(index: 0),
                              signature: try XCTUnwrap(target.signature))
        let node = FeatureNode(
            id: radiusFeature, name: "Offset Face",
            kind: .blendRadius(body: ref, faces: [faceRef], radius: Expr(value: 10)),
            outputBodyIDs: [bodyID])
        let result = evaluate([box, fillet, node])
        XCTAssertNil(result.errors[radiusFeature])
        let brep = try XCTUnwrap(result.bodies.first?.brep)
        XCTAssertEqual(cylinderRadii(brep), [10])
        XCTAssertEqual(OCCTKernel.volume(brep), 24000 - (1 - .pi / 4) * 100 * 40, accuracy: 1e-2)

        let decoded = try JSONDecoder().decode(FeatureNode.self, from: JSONEncoder().encode(node))
        guard case let .blendRadius(_, faces, radius) = decoded.kind else {
            return XCTFail("decoded as \(decoded.kind)")
        }
        XCTAssertEqual(faces, [faceRef])
        XCTAssertEqual(radius.value, 10)
    }

    // MARK: The feature replays

    func testAnOffsetFaceNodeReplaysOnTheHole() throws {
        let drilled = try XCTUnwrap(evaluate(drilledNodes()).bodies.first)
        let target = try holeTarget(in: drilled)
        let ref = FaceRef(body: boxRef, creator: boxFeature, role: .derived(index: 0),
                          signature: try XCTUnwrap(target.signature))
        var nodes = drilledNodes()
        nodes.append(FeatureNode(
            id: offsetFeature, name: "Offset Face",
            kind: .offsetFace(body: boxRef, faces: [ref], distance: Expr(value: 1)),
            outputBodyIDs: [boxID]))
        let result = evaluate(nodes)
        XCTAssertNil(result.errors[offsetFeature])
        let body = try XCTUnwrap(result.bodies.first { $0.id == boxID })
        let brep = try XCTUnwrap(body.brep)
        XCTAssertEqual(cylinderRadii(brep).first ?? 0, 1, accuracy: 0.05,
                       "+1 adds material: the R2 hole closes to R1")
        XCTAssertEqual(OCCTKernel.volume(brep), 1000 - .pi * 10, accuracy: 2)
    }

    func testTheOffsetFollowsAnUpstreamEdit() throws {
        let drilled = try XCTUnwrap(evaluate(drilledNodes()).bodies.first)
        let target = try holeTarget(in: drilled)
        let ref = FaceRef(body: boxRef, creator: boxFeature, role: .derived(index: 0),
                          signature: try XCTUnwrap(target.signature))
        // The box widens from 10 to 14 after the offset was recorded.
        var nodes = drilledNodes(size: 14)
        nodes.append(FeatureNode(
            id: offsetFeature, name: "Offset Face",
            kind: .offsetFace(body: boxRef, faces: [ref], distance: Expr(value: -1)),
            outputBodyIDs: [boxID]))
        let result = evaluate(nodes)
        XCTAssertNil(result.errors[offsetFeature])
        let brep = try XCTUnwrap(result.bodies.first { $0.id == boxID }?.brep)
        XCTAssertEqual(cylinderRadii(brep).first ?? 0, 3, accuracy: 0.05)
        XCTAssertEqual(OCCTKernel.volume(brep), 14 * 14 * 10 - .pi * 9 * 10, accuracy: 2)
    }

    func testAnEmptyFaceListIsAnError() {
        var nodes = drilledNodes()
        nodes.append(FeatureNode(
            id: offsetFeature, name: "Offset Face",
            kind: .offsetFace(body: boxRef, faces: [], distance: Expr(value: 1)),
            outputBodyIDs: [boxID]))
        XCTAssertNotNil(evaluate(nodes).errors[offsetFeature])
    }

    func testTheKindRoundTripsThroughCodable() throws {
        let ref = FaceRef(body: boxRef, creator: boxFeature, role: .derived(index: 0),
                          signature: FaceSignature(kind: .cylindrical(radius: 2),
                                                   normal: SIMD3(0, 1, 0), centroid: .zero,
                                                   area: 1, planeOffset: 0))
        let node = FeatureNode(name: "Offset Face",
                               kind: .offsetFace(body: boxRef, faces: [ref],
                                                 distance: Expr(value: -1.5)),
                               outputBodyIDs: [boxID])
        let decoded = try JSONDecoder().decode(FeatureNode.self,
                                               from: JSONEncoder().encode(node))
        guard case let .offsetFace(body, faces, distance) = decoded.kind else {
            return XCTFail("decoded as \(decoded.kind)")
        }
        XCTAssertEqual(body, boxRef)
        XCTAssertEqual(faces, [ref])
        XCTAssertEqual(distance.value, -1.5)
        XCTAssertEqual(decoded.consumedBodyIDs, [boxID])
    }

    // MARK: Distance types (pure)

    private func target(_ surface: OffsetFaceKit.Surface, thickness: Double? = nil)
        -> OffsetFaceKit.Target {
        OffsetFaceKit.Target(triangles: [0], samplePoint: .zero, normal: SIMD3(0, 1, 0),
                             surface: surface, signature: nil, thickness: thickness)
    }

    /// The block of Fixtures/Captures/holed-block-wall-past-holes: its front
    /// wall pushed in past the front holes. OCCT built a valid solid out of
    /// the 1.5 mm³ piece between the holes from -1.6 mm on, so the part
    /// vanished mid-drag (2026-12-04). Every step must keep the block — its
    /// back corner at the origin — and lose volume steadily.
    func testAWallPushedPastHolesKeepsTheBody() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Captures/holed-block-wall-past-holes/shape.brep")
        let block = BRepHandle(try XCTUnwrap(OCCTBridge.rawShape(fromSerialized: try Data(contentsOf: url))))
        var previous = OCCTKernel.volume(block)
        for step in 1...9 {
            let distance = -0.2 * Double(step)
            for tangent in [true, false] {
                let moved = try OCCTKernel.offsetFacesResult(
                    block, at: [SIMD3(2.15, 0.4, 4.1)], distance: distance,
                    tolerance: OCCTKernel.matchTolerance(for: block),
                    includeTangent: tangent, capturingFailure: false).get()
                let volume = OCCTKernel.volume(moved)
                // At most the 4.3 × 2.2 slab the wall swept, at least most of it
                // less the holes it opened.
                XCTAssertLessThan(volume, previous + 1e-6, "d = \(distance)")
                XCTAssertGreaterThan(volume, previous - 4.3 * 2.2 * 0.2 - 1e-6,
                                     "d = \(distance): the offset kept the wrong piece")
                if !tangent { previous = volume }
            }
        }
    }

    /// The same block meshed for the screen: OCCT's torus splitter gave each
    /// R0.2 rim round 10,112 triangles (43k for the body), and every preview
    /// frame re-processed them. Tori are meshed first with a minimum
    /// triangle size now — the body stays closed and lands near 16k.
    func testSmallRimRoundsMeshLightly() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Captures/holed-block-wall-past-holes/shape.brep")
        let stored = BRepHandle(try XCTUnwrap(OCCTBridge.rawShape(fromSerialized: try Data(contentsOf: url))))
        // Through serialize, like a reopened document: no triangulation carried.
        let block = try XCTUnwrap(OCCTKernel.deserialize(try XCTUnwrap(OCCTKernel.serialize(stored))))
        let m = OCCTKernel.renderMesh(from: block)
        let mesh = RenderMesh(positions: m.positions, normals: m.normals, indices: m.indices)
        XCTAssertLessThan(mesh.triangleCount, 20_000)
        XCTAssertTrue(EuclidBridge.euclidMesh(from: mesh).isWatertight, "the tori share their neighbours' edges")
    }

    func testDistanceTypesConvertToTheSignedOffset() {
        let hole = target(.cylinder(radius: 4, convex: false))
        let boss = target(.cylinder(radius: 4, convex: true))
        XCTAssertEqual(OffsetFaceKit.offset(for: 5, type: .radius, target: boss), 1)
        XCTAssertEqual(OffsetFaceKit.offset(for: 5, type: .radius, target: hole), -1)
        XCTAssertEqual(OffsetFaceKit.offset(for: 6, type: .diameter, target: hole), 1)
        XCTAssertNil(OffsetFaceKit.offset(for: 0, type: .radius, target: hole),
                     "a radius of zero is not a face")
        let slab = target(.planar, thickness: 10)
        XCTAssertEqual(OffsetFaceKit.offset(for: 12, type: .total, target: slab), 2)
        XCTAssertNil(OffsetFaceKit.offset(for: 12, type: .total, target: target(.planar)))
        XCTAssertNil(OffsetFaceKit.offset(for: 3, type: .radius, target: slab))
        XCTAssertEqual(OffsetFaceKit.offset(for: -2, type: .offset, target: slab), -2)
    }

    func testDisplayValuesInvertTheConversion() {
        let hole = target(.cylinder(radius: 4, convex: false))
        for type in [OffsetFaceKit.DistanceType.offset, .radius, .diameter] {
            let value = OffsetFaceKit.value(for: -1.25, type: type, target: hole)!
            XCTAssertEqual(OffsetFaceKit.offset(for: value, type: type, target: hole)!, -1.25,
                           accuracy: 1e-12, "\(type)")
        }
        XCTAssertEqual(OffsetFaceKit.value(for: 3, type: .total, target: target(.planar, thickness: 10)), 13)
        XCTAssertEqual(target(.planar, thickness: 10).distanceTypes, [.offset, .total])
        XCTAssertEqual(target(.planar).distanceTypes, [.offset])
        XCTAssertEqual(target(.curved).distanceTypes, [.offset])
    }

    // MARK: - Local prism fast path (Step 4)

    func testLocalPrismFastPathMatchesBRepOffsetOnBox() throws {
        #if DEBUG
        OCCTBridge.debugSetOffsetLocalPrismEnabled(true)
        OCCTBridge.debugResetOffsetLocalPrismHitCount()
        defer {
            OCCTBridge.debugSetOffsetLocalPrismEnabled(true)
            OCCTBridge.debugResetOffsetLocalPrismHitCount()
        }
        #endif

        let box = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 20, depth: 10, height: 10), placement: .identity))
        let beforeVolume = OCCTKernel.volume(box)
        let b = try XCTUnwrap(OCCTKernel.bounds(box))
        let topPoint = SIMD3((b.min.x + b.max.x) / 2, b.max.y, (b.min.z + b.max.z) / 2)
        let tol = OCCTKernel.matchTolerance(for: box)

        for d in [-2.0, 2.0] {
            #if DEBUG
            OCCTBridge.debugSetOffsetLocalPrismEnabled(true)
            OCCTBridge.debugResetOffsetLocalPrismHitCount()
            #endif
            let fast = try OCCTKernel.offsetFacesResult(
                box, at: [topPoint], distance: d, tolerance: tol, includeTangent: true).get()
            #if DEBUG
            XCTAssertEqual(OCCTBridge.debugOffsetLocalPrismHitCount, 1, "d = \(d)")
            OCCTBridge.debugSetOffsetLocalPrismEnabled(false)
            let slow = try OCCTKernel.offsetFacesResult(
                box, at: [topPoint], distance: d, tolerance: tol, includeTangent: true).get()
            XCTAssertEqual(OCCTKernel.volume(fast), OCCTKernel.volume(slow), accuracy: 1e-4, "d = \(d)")
            #endif
            XCTAssertTrue(OCCTKernel.healthReport(for: fast).isValid, "d = \(d)")
            XCTAssertEqual(OCCTKernel.volume(box), beforeVolume, accuracy: 1e-9)
            XCTAssertTrue(OCCTKernel.healthReport(for: box).isValid)
        }

        #if DEBUG
        OCCTBridge.debugSetOffsetLocalPrismEnabled(true)
        OCCTBridge.debugResetOffsetLocalPrismHitCount()
        #endif
        let ancestryRes = try OCCTKernel.offsetFacesResultWithAncestry(
            box, at: [topPoint], distance: 2.0, tolerance: tol, includeTangent: true).get()
        #if DEBUG
        XCTAssertEqual(OCCTBridge.debugOffsetLocalPrismHitCount, 1)
        #endif
        let inputTopIndex = try XCTUnwrap(
            OCCTKernel.faceInfo(box).first { $0.normal.y > 0.99 }?.index)
        let movedCap = try XCTUnwrap(
            OCCTKernel.faceInfo(ancestryRes.handle).first { $0.normal.y > 0.99 })
        XCTAssertEqual(movedCap.centroid.y, b.max.y + 2.0, accuracy: 1e-4)
        XCTAssertTrue(ancestryRes.ancestry.rows.contains(ShapeAncestry.Row(
            resultFace: movedCap.index,
            inputOrdinal: 0,
            inputKind: .face,
            inputSubshape: inputTopIndex,
            relation: .modified)))
    }

    func testLocalPrismFastPathMatchesBRepOffsetOnSteppedBlock() throws {
        #if DEBUG
        OCCTBridge.debugSetOffsetLocalPrismEnabled(true)
        OCCTBridge.debugResetOffsetLocalPrismHitCount()
        defer {
            OCCTBridge.debugSetOffsetLocalPrismEnabled(true)
            OCCTBridge.debugResetOffsetLocalPrismHitCount()
        }
        #endif

        let section = Profile(
            loop: [SIMD2(0, 0), SIMD2(20, 0), SIMD2(20, 5), SIMD2(10, 5), SIMD2(10, 12), SIMD2(0, 12)],
            kind: .polygonal, sourceEntityIDs: [])
        let block = try XCTUnwrap(OCCTKernel.extrudeSolid(
            outer: section, holes: [], extras: [], zMin: 0, zMax: 10,
            origin: .zero, xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0), normal: SIMD3(0, 0, 1)))
        let tol = OCCTKernel.matchTolerance(for: block)

        let cases: [(point: SIMD3<Double>, distance: Double, label: String)] = [
            (SIMD3(0, 6, 5), -2.0, "back wall push"),
            (SIMD3(15, 5, 5), 2.0, "lower shelf pull"),
        ]
        for c in cases {
            #if DEBUG
            OCCTBridge.debugSetOffsetLocalPrismEnabled(true)
            OCCTBridge.debugResetOffsetLocalPrismHitCount()
            #endif
            let fast = try OCCTKernel.offsetFacesResult(
                block, at: [c.point], distance: c.distance, tolerance: tol, includeTangent: true).get()
            #if DEBUG
            XCTAssertEqual(OCCTBridge.debugOffsetLocalPrismHitCount, 1, c.label)
            OCCTBridge.debugSetOffsetLocalPrismEnabled(false)
            let slow = try OCCTKernel.offsetFacesResult(
                block, at: [c.point], distance: c.distance, tolerance: tol, includeTangent: true).get()
            XCTAssertEqual(OCCTKernel.volume(fast), OCCTKernel.volume(slow), accuracy: 1e-4, c.label)
            #endif
            XCTAssertTrue(OCCTKernel.healthReport(for: fast).isValid, c.label)
        }
    }

    func testLocalPrismFastPathOnHoledBlockBackWallAndDeclinesFrontWall() throws {
        #if DEBUG
        OCCTBridge.debugSetOffsetLocalPrismEnabled(true)
        OCCTBridge.debugResetOffsetLocalPrismHitCount()
        defer {
            OCCTBridge.debugSetOffsetLocalPrismEnabled(true)
            OCCTBridge.debugResetOffsetLocalPrismHitCount()
        }
        #endif

        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Captures/holed-block-wall-past-holes/shape.brep")
        let block = BRepHandle(try XCTUnwrap(OCCTBridge.rawShape(fromSerialized: try Data(contentsOf: url))))
        let tol = OCCTKernel.matchTolerance(for: block)
        let blockVolume = OCCTKernel.volume(block)
        let blockTol = OCCTBridge.maxTolerance(of: block.shape)

        for d in [-0.2, 0.2] {
            #if DEBUG
            OCCTBridge.debugSetOffsetLocalPrismEnabled(true)
            OCCTBridge.debugResetOffsetLocalPrismHitCount()
            #endif
            let res = try OCCTKernel.offsetFacesResultWithAncestry(
                block, at: [SIMD3(2.15, 1.1, 0.0)], distance: d,
                tolerance: tol, includeTangent: true).get()
            XCTAssertFalse(res.ancestry.rows.isEmpty, "d = \(d): expected non-empty history")
            XCTAssertTrue(OCCTKernel.healthReport(for: res.handle).isValid, "d = \(d)")
            XCTAssertGreaterThan(OCCTKernel.renderMesh(from: res.handle).indices.count / 3, 0, "d = \(d)")
            XCTAssertEqual(OCCTKernel.volume(block), blockVolume, accuracy: 1e-9, "d = \(d): input mutated")
            XCTAssertEqual(OCCTBridge.maxTolerance(of: block.shape), blockTol, accuracy: 1e-12, "d = \(d): input tol mutated")
            XCTAssertTrue(OCCTKernel.healthReport(for: block).isValid, "d = \(d): input invalid")
            #if DEBUG
            XCTAssertEqual(OCCTBridge.debugOffsetLocalPrismHitCount, 1, "d = \(d)")
            OCCTBridge.debugSetOffsetLocalPrismEnabled(false)
            let slow = try OCCTKernel.offsetFacesResult(
                block, at: [SIMD3(2.15, 1.1, 0.0)], distance: d,
                tolerance: tol, includeTangent: true).get()
            XCTAssertEqual(OCCTKernel.volume(res.handle), OCCTKernel.volume(slow), accuracy: 0.01, "d = \(d)")
            #endif
        }

        // Front wall touches the R0.8 cylindrical round: fast path must decline.
        #if DEBUG
        OCCTBridge.debugSetOffsetLocalPrismEnabled(true)
        OCCTBridge.debugResetOffsetLocalPrismHitCount()
        #endif
        let front = try OCCTKernel.offsetFacesResult(
            block, at: [SIMD3(2.15, 0.4, 4.1)], distance: -0.2,
            tolerance: tol, includeTangent: true).get()
        XCTAssertTrue(OCCTKernel.healthReport(for: front).isValid)
        XCTAssertEqual(OCCTKernel.volume(block), blockVolume, accuracy: 1e-9)
        XCTAssertEqual(OCCTBridge.maxTolerance(of: block.shape), blockTol, accuracy: 1e-12)
        XCTAssertTrue(OCCTKernel.healthReport(for: block).isValid)
        #if DEBUG
        XCTAssertEqual(OCCTBridge.debugOffsetLocalPrismHitCount, 0)
        #endif

        // Back wall pushed -1.6 (past the holes): localPrism candidate fails
        // volume check and is rejected, leaving `block` untouched.
        let pastHoles = try OCCTKernel.offsetFacesResult(
            block, at: [SIMD3(2.15, 1.1, 0.0)], distance: -1.6,
            tolerance: tol, includeTangent: true, capturingFailure: false).get()
        XCTAssertTrue(OCCTKernel.healthReport(for: pastHoles).isValid)
        XCTAssertEqual(OCCTKernel.volume(block), blockVolume, accuracy: 1e-9)
        XCTAssertEqual(OCCTBridge.maxTolerance(of: block.shape), blockTol, accuracy: 1e-12)
        XCTAssertTrue(OCCTKernel.healthReport(for: block).isValid)
        #if DEBUG
        XCTAssertEqual(OCCTBridge.debugOffsetLocalPrismHitCount, 0)
        #endif
    }

    func testLocalPrismFastPathDeclinesCurvedAndDraftedNeighbours() throws {
        #if DEBUG
        OCCTBridge.debugSetOffsetLocalPrismEnabled(true)
        OCCTBridge.debugResetOffsetLocalPrismHitCount()
        defer {
            OCCTBridge.debugSetOffsetLocalPrismEnabled(true)
            OCCTBridge.debugResetOffsetLocalPrismHitCount()
        }
        #endif

        // Cylinder cap: curved side neighbour.
        let rod = try XCTUnwrap(OCCTKernel.primitiveShape(
            .cylinder(radius: 5, height: 10), placement: .identity))
        let rodTol = OCCTKernel.matchTolerance(for: rod)
        let pulledRod = try OCCTKernel.offsetFacesResult(
            rod, at: [SIMD3(0, 10, 0)], distance: 2, tolerance: rodTol, includeTangent: true).get()
        XCTAssertEqual(OCCTKernel.volume(pulledRod), Double.pi * 25 * 12, accuracy: 1e-2)
        #if DEBUG
        XCTAssertEqual(OCCTBridge.debugOffsetLocalPrismHitCount, 0)
        #endif

        // Leaning prism top: 45° neighbour.
        let prism = try leaningPrism()
        let prismTol = OCCTKernel.matchTolerance(for: prism)
        let pulledPrism = try OCCTKernel.offsetFacesResult(
            prism, at: [SIMD3(15, 10, 5)], distance: 5, tolerance: prismTol, includeTangent: true).get()
        XCTAssertEqual(OCCTKernel.volume(pulledPrism), 1875, accuracy: 1e-3)
        #if DEBUG
        XCTAssertEqual(OCCTBridge.debugOffsetLocalPrismHitCount, 0)
        #endif
    }

    func testLocalPrismFastPathRejectsPushThroughBodyAndPastHoles() throws {
        #if DEBUG
        OCCTBridge.debugSetOffsetLocalPrismEnabled(true)
        OCCTBridge.debugResetOffsetLocalPrismHitCount()
        defer {
            OCCTBridge.debugSetOffsetLocalPrismEnabled(true)
            OCCTBridge.debugResetOffsetLocalPrismHitCount()
        }
        #endif

        let box = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 10, depth: 10, height: 10), placement: .identity))
        let b = try XCTUnwrap(OCCTKernel.bounds(box))
        let topPoint = SIMD3((b.min.x + b.max.x) / 2, b.max.y, (b.min.z + b.max.z) / 2)
        let through = OCCTKernel.offsetFacesResult(
            box, at: [topPoint], distance: -12, tolerance: OCCTKernel.matchTolerance(for: box),
            includeTangent: true, capturingFailure: false)
        if case .success = through {
            XCTFail("pushing a 10 mm box face by -12 must fail")
        }

        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Captures/holed-block-wall-past-holes/shape.brep")
        let block = BRepHandle(try XCTUnwrap(OCCTBridge.rawShape(fromSerialized: try Data(contentsOf: url))))
        let before = OCCTKernel.volume(block)
        let blockTol = OCCTBridge.maxTolerance(of: block.shape)
        let pushed = try OCCTKernel.offsetFacesResult(
            block, at: [SIMD3(2.15, 1.1, 0.0)], distance: -1.6,
            tolerance: OCCTKernel.matchTolerance(for: block),
            includeTangent: true, capturingFailure: false).get()
        let after = OCCTKernel.volume(pushed)
        XCTAssertGreaterThan(after, 0)
        XCTAssertLessThan(after, before)
        XCTAssertTrue(OCCTKernel.healthReport(for: pushed).isValid)
        // Must keep the body (its front corner at max.z = 4.1).
        let pushedBounds = try XCTUnwrap(OCCTKernel.bounds(pushed))
        XCTAssertEqual(pushedBounds.max.z, try XCTUnwrap(OCCTKernel.bounds(block)).max.z, accuracy: 1e-4)
        XCTAssertEqual(OCCTKernel.volume(block), before, accuracy: 1e-9)
        XCTAssertEqual(OCCTBridge.maxTolerance(of: block.shape), blockTol, accuracy: 1e-12)
        XCTAssertTrue(OCCTKernel.healthReport(for: block).isValid)

        // Expired deadline must return a kernelRefused deadline error cleanly
        // without mutating `block`.
        let timedOut = OCCTKernel.offsetFacesResult(
            block, at: [SIMD3(2.15, 1.1, 0.0)], distance: -0.2,
            tolerance: OCCTKernel.matchTolerance(for: block),
            includeTangent: true, capturingFailure: false,
            deadlineSeconds: 1e-9)
        switch timedOut {
        case .success:
            XCTFail("expected deadline refusal for deadlineSeconds: 1e-9")
        case let .failure(err):
            if case let .kernelRefused(detail) = err {
                XCTAssertTrue(detail.contains("deadline"), "unexpected detail: \(detail)")
            } else {
                XCTFail("expected kernelRefused, got \(err)")
            }
        }
        XCTAssertEqual(OCCTKernel.volume(block), before, accuracy: 1e-9)
        XCTAssertEqual(OCCTBridge.maxTolerance(of: block.shape), blockTol, accuracy: 1e-12)
        XCTAssertTrue(OCCTKernel.healthReport(for: block).isValid)
    }

    // MARK: - Step 7: Local-prism eligibility & fast mesh-drag preview

    func testIsLocalPrismEligibleMatchesFastPathEligibility() throws {
        #if DEBUG
        OCCTBridge.debugSetOffsetLocalPrismEnabled(true)
        defer { OCCTBridge.debugSetOffsetLocalPrismEnabled(true) }
        #endif

        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Captures/holed-block-wall-past-holes/shape.brep")
        let block = BRepHandle(try XCTUnwrap(OCCTBridge.rawShape(fromSerialized: try Data(contentsOf: url))))
        let blockTol = OCCTKernel.matchTolerance(for: block)

        XCTAssertTrue(OCCTKernel.isLocalPrismEligible(
            block, at: [SIMD3(2.15, 1.1, 0.0)], tolerance: blockTol, includeTangent: true))
        XCTAssertFalse(OCCTKernel.isLocalPrismEligible(
            block, at: [SIMD3(2.15, 0.4, 4.1)], tolerance: blockTol, includeTangent: true))

        #if DEBUG
        OCCTBridge.debugSetOffsetLocalPrismEnabled(false)
        XCTAssertFalse(OCCTKernel.isLocalPrismEligible(
            block, at: [SIMD3(2.15, 1.1, 0.0)], tolerance: blockTol, includeTangent: true))
        OCCTBridge.debugSetOffsetLocalPrismEnabled(true)
        #endif

        let rod = try XCTUnwrap(OCCTKernel.primitiveShape(
            .cylinder(radius: 5, height: 10), placement: .identity))
        let rodTol = OCCTKernel.matchTolerance(for: rod)
        XCTAssertFalse(OCCTKernel.isLocalPrismEligible(
            rod, at: [SIMD3(5, 5, 0)], tolerance: rodTol, includeTangent: true))
        XCTAssertFalse(OCCTKernel.isLocalPrismEligible(
            rod, at: [SIMD3(0, 10, 0)], tolerance: rodTol, includeTangent: true))
    }

    func testFastFaceDragPreviewDeformsPlanarAndCylindricalFacesWithoutCracks() throws {
        // 1. Planar round-bordered front wall on the holed block.
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Captures/holed-block-wall-past-holes/shape.brep")
        let block = BRepHandle(try XCTUnwrap(OCCTBridge.rawShape(fromSerialized: try Data(contentsOf: url))))
        let blockBody = try body(block)
        let maxZ = blockBody.render.positions.map(\.z).max() ?? 4.1
        let frontTri = try XCTUnwrap((0..<blockBody.render.triangleCount).first { t in
            guard let tri = OffsetFaceKit.triangle(t, in: blockBody.render) else { return false }
            return tri.normal.z > 0.99 && abs(tri.centroid.z - Double(maxZ)) < 0.05
        })
        let frontTarget = try XCTUnwrap(OffsetFaceKit.target(in: blockBody.render, seedTriangle: frontTri))
        let planarPreview = try XCTUnwrap(FastFaceDragPreview.make(
            render: blockBody.render,
            edges: blockBody.edges,
            targets: [(triangles: frontTarget.triangles, planarNormal: frontTarget.normal)]
        ))

        let delta: Double = -0.2
        let deformed = planarPreview.deformed(localDistance: delta)
        XCTAssertEqual(deformed.render.positions.count, blockBody.render.positions.count)
        XCTAssertEqual(deformed.render.indices, blockBody.render.indices)
        XCTAssertEqual(deformed.edges.segments.count, blockBody.edges.segments.count)

        func key(_ p: SIMD3<Float>) -> SIMD3<Int64> {
            SIMD3(
                MeshQuantize.key64(p.x, inverseQuantum: 1e5),
                MeshQuantize.key64(p.y, inverseQuantum: 1e5),
                MeshQuantize.key64(p.z, inverseQuantum: 1e5)
            )
        }
        var movedKeys = Set<SIMD3<Int64>>()
        for t in frontTarget.triangles {
            for c in 0..<3 {
                let v = Int(blockBody.render.indices[t * 3 + c])
                movedKeys.insert(key(blockBody.render.positions[v]))
            }
        }
        for i in 0..<blockBody.render.positions.count {
            let before = blockBody.render.positions[i]
            let after = deformed.render.positions[i]
            if movedKeys.contains(key(before)) {
                XCTAssertEqual(after.x, before.x, accuracy: 1e-5)
                XCTAssertEqual(after.y, before.y, accuracy: 1e-5)
                XCTAssertEqual(after.z, before.z + Float(delta), accuracy: 1e-5)
            } else {
                XCTAssertEqual(after, before)
            }
        }
        for i in 0..<blockBody.edges.segments.count {
            let before = blockBody.edges.segments[i]
            let after = deformed.edges.segments[i]
            if movedKeys.contains(key(before)) {
                XCTAssertEqual(after.z, before.z + Float(delta), accuracy: 1e-5)
            } else {
                XCTAssertEqual(after, before)
            }
        }

        // 2. Cylindrical curved wall moves radially outward.
        let rod = try XCTUnwrap(OCCTKernel.primitiveShape(
            .cylinder(radius: 5, height: 10), placement: .identity))
        let rodBody = try body(rod)
        let sideTri = try XCTUnwrap((0..<rodBody.render.triangleCount).first { t in
            guard let tri = OffsetFaceKit.triangle(t, in: rodBody.render) else { return false }
            return abs(tri.normal.y) < 0.1
        })
        let sideTarget = try XCTUnwrap(OffsetFaceKit.target(in: rodBody.render, seedTriangle: sideTri))
        let cylPreview = try XCTUnwrap(FastFaceDragPreview.make(
            render: rodBody.render,
            edges: rodBody.edges,
            targets: [(triangles: sideTarget.triangles, planarNormal: nil)]
        ))
        let grown = cylPreview.deformed(localDistance: 1.0)
        for t in sideTarget.triangles {
            for c in 0..<3 {
                let v = Int(grown.render.indices[t * 3 + c])
                let p = grown.render.positions[v]
                XCTAssertEqual(hypot(Double(p.x), Double(p.z)), 6.0, accuracy: 1e-3)
            }
        }
    }

    func testFastFaceDragPreviewDeclinesConflictingAdjacentFaces() throws {
        let box = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 20, depth: 20, height: 20), placement: .identity))
        let boxBody = try body(box)

        let topSeed = try seed(in: boxBody, near: SIMD3(0, 20, 0), normal: SIMD3(0, 1, 0))
        let sideSeed = try seed(in: boxBody, near: SIMD3(10, 10, 0), normal: SIMD3(1, 0, 0))
        let topTarget = try XCTUnwrap(OffsetFaceKit.target(in: boxBody.render, seedTriangle: topSeed))
        let sideTarget = try XCTUnwrap(OffsetFaceKit.target(in: boxBody.render, seedTriangle: sideSeed))

        XCTAssertNotNil(FastFaceDragPreview.make(
            render: boxBody.render,
            edges: boxBody.edges,
            targets: [(triangles: topTarget.triangles, planarNormal: topTarget.normal)]
        ))

        XCTAssertNil(FastFaceDragPreview.make(
            render: boxBody.render,
            edges: boxBody.edges,
            targets: [
                (triangles: topTarget.triangles, planarNormal: topTarget.normal),
                (triangles: sideTarget.triangles, planarNormal: sideTarget.normal),
            ]
        ))
    }

    /// Reproduces the ~3.6 × 3.6 × 1.9 mm holed block with a 45° bevel and R0.6
    /// fillet from the reference recordings (Video 1 vs Video 2):
    /// - Reblending the fillet from R0.1 up to R5.3 must never jump into a 90°
    ///   front-to-top scoop through the holes (MitCAD rolling-ball overflow).
    /// - Offsetting the bevel, front wall, and right wall inward past the holes
    ///   and outward must succeed cleanly.
    func testHoledBlockWithBevelAndFilletMatchesReferenceBehaviour() throws {
        // Box: x in [-1.8, 1.8], y in [0, 1.9], z in [-1.8, 1.8]
        var shape = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 3.6, depth: 3.6, height: 1.9), placement: .identity))
        let b = try XCTUnwrap(OCCTKernel.bounds(shape))

        // 4 blind holes in the top face (y = 1.9 down to 0.5) with R0.1 rim fillets.
        for (hx, hz) in [(-0.85, -0.7), (0.85, -0.7), (-0.85, 0.7), (0.85, 0.7)] {
            let cyl = try XCTUnwrap(OCCTKernel.primitiveShape(
                .cylinder(radius: 0.45, height: 1.4),
                placement: Transform3D(translation: SIMD3(hx, 0.5, hz))))
            shape = try OCCTKernel.booleanResult(shape, cyl, op: 1).get().handle
            let rimEdge = SIMD3(hx + 0.45, b.max.y, hz)
            shape = try OCCTKernel.filletResult(
                shape, at: [rimEdge], radius: 0.1,
                tolerance: OCCTKernel.matchTolerance(for: shape)).get()
        }

        // 45° bevel on the top-front edge (+z = 1.8, y = 1.9), then R0.6 fillet
        // between the front vertical face and the bevel.
        shape = try OCCTKernel.chamferResult(
            shape, at: [SIMD3(0.0, b.max.y, b.max.z)], distance: 0.42,
            tolerance: OCCTKernel.matchTolerance(for: shape)).get()
        shape = try OCCTKernel.filletResult(
            shape, at: [SIMD3(0.0, b.max.y - 0.42, b.max.z)], radius: 0.6,
            tolerance: OCCTKernel.matchTolerance(for: shape)).get()

        let tol = OCCTKernel.matchTolerance(for: shape)
        let root2 = 2.0.squareRoot()
        let t = 0.6 * tan(Double.pi / 8)
        let onFillet = SIMD3(0.0, b.max.y - 0.42 - t, b.max.z - 0.6)
            + simd_normalize(SIMD3(0.0, 1 / root2, 1 + 1 / root2)) * 0.6

        // 1. Fillet reblend across radii spanning before and past the bevel:
        //    volume must strictly decrease (no 90° overflow jump at R2.8/R3.3).
        var previousVolume = Double.infinity
        for r in [0.1, 1.3, 2.0, 2.5, 2.8, 3.3, 4.4, 5.3] {
            switch OCCTKernel.reblendResult(shape, at: [onFillet], radius: r, tolerance: tol) {
            case let .failure(err):
                XCTFail("reblend R\(r) failed: \(err.message)")
            case let .success(reblended):
                let vol = OCCTKernel.volume(reblended)
                XCTAssertLessThan(vol, previousVolume, "R\(r) must remove more material than smaller radius")
                previousVolume = vol
                let bounds = try XCTUnwrap(OCCTKernel.bounds(reblended))
                XCTAssertEqual(bounds.max.y, b.max.y, accuracy: 1e-5, "R\(r): top stays")
                if r <= 3.3 {
                    XCTAssertEqual(bounds.max.z, b.max.z, accuracy: 1e-5, "R\(r): front stays")
                } else {
                    XCTAssertLessThanOrEqual(bounds.max.z, b.max.z + 1e-5, "R\(r): front consumed or stays")
                }
                XCTAssertNotNil(OCCTKernel.deserialize(try XCTUnwrap(OCCTKernel.serialize(reblended))),
                                "R\(r) reads back")
            }
        }

        // 2. Bevel face inward (cutting holes) and outward.
        let onBevel = SIMD3(0.0, b.max.y - 0.1, b.max.z - 0.32)
        for d in [-0.5, -1.2, -2.1, 0.3, 1.5] {
            switch OCCTKernel.offsetFacesResult(shape, at: [onBevel], distance: d, tolerance: tol) {
            case let .failure(err):
                XCTFail("bevel offset \(d) failed: \(err.message)")
            case let .success(moved):
                XCTAssertGreaterThan(OCCTKernel.volume(moved), 0, "bevel offset \(d)")
            }
        }

        // 3. Front vertical face inward (cutting holes) and outward.
        let onFront = SIMD3(0.0, 0.4, b.max.z)
        for d in [-0.5, -1.4, -2.2, -2.8, 0.5, 1.1, 2.0] {
            switch OCCTKernel.offsetFacesResult(shape, at: [onFront], distance: d, tolerance: tol) {
            case let .failure(err):
                XCTFail("front offset \(d) failed: \(err.message)")
            case let .success(moved):
                let bounds = try XCTUnwrap(OCCTKernel.bounds(moved))
                XCTAssertEqual(bounds.max.z, b.max.z + d, accuracy: 1e-4, "front offset \(d)")
            }
        }

        // 4. Right vertical face inward (cutting holes) and outward.
        let onRight = SIMD3(b.max.x, 0.6, 0.0)
        for d in [-0.5, -1.4, -2.2, -3.2, 0.3, 1.1] {
            switch OCCTKernel.offsetFacesResult(shape, at: [onRight], distance: d, tolerance: tol) {
            case let .failure(err):
                XCTFail("right offset \(d) failed: \(err.message)")
            case let .success(moved):
                let bounds = try XCTUnwrap(OCCTKernel.bounds(moved))
                XCTAssertEqual(bounds.max.x, b.max.x + d, accuracy: 1e-4, "right offset \(d)")
            }
        }
    }
}
