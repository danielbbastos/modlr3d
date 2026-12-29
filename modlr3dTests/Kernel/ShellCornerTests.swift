//
//  ShellCornerTests.swift
//  modlr3dTests
//
//  Shell's Sharp / Round corners on the OCCT kernel, and where its drag
//  arrow sits on an open face. Pure values over OCCTKernel.
//
//  20 mm cube, top open, 1 mm OUTWARD: sharp corners make a 22 × 22 × 21
//  outer box (10164 − 8000 = 2164); round corners make the offset's arc
//  joins: five 20 × 20 × 1 slabs (2000), eight quarter cylinders r 1 × 20
//  (40π) and four eighth-spheres (2π/3). Closed outward: 22³ − 8000 = 2648
//  sharp; 2400 + 60π + 4π/3 round.
//

import XCTest
import simd
@testable import modlr3d

final class ShellCornerTests: XCTestCase {

    private func cube20() throws -> BRepHandle {
        try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 20, depth: 20, height: 20), placement: .identity))
    }

    private let top = SIMD3<Double>(0, 20, 0)

    private func shellVolume(_ body: BRepHandle, _ points: [SIMD3<Double>], _ t: Double,
                             _ corner: ShellCorner) throws -> Double {
        let out = try OCCTKernel.shellResult(body, openingAt: points, thickness: t,
                                             tolerance: 0.5, corner: corner).get()
        XCTAssertTrue(OCCTKernel.healthReport(for: out).isValid)
        return OCCTKernel.volume(out)
    }

    // MARK: Outward walls

    func testOutwardOpenCubeSharpAndRound() throws {
        let cube = try cube20()
        XCTAssertEqual(try shellVolume(cube, [top], -1, .sharp), 22 * 22 * 21 - 8000, accuracy: 0.05)
        XCTAssertEqual(try shellVolume(cube, [top], -1, .round),
                       2000 + 40 * .pi + 2 * .pi / 3, accuracy: 0.05)
    }

    func testOutwardClosedCubeSharpAndRound() throws {
        let cube = try cube20()
        XCTAssertEqual(try shellVolume(cube, [], -1, .sharp), 22 * 22 * 22 - 8000, accuracy: 0.05)
        XCTAssertEqual(try shellVolume(cube, [], -1, .round),
                       2400 + 60 * .pi + 4 * .pi / 3, accuracy: 0.05)
    }

    /// The default keeps today's (round) result.
    func testDefaultCornerIsRound() throws {
        let cube = try cube20()
        let plain = try OCCTKernel.shellResult(cube, openingAt: [top], thickness: -1, tolerance: 0.5).get()
        XCTAssertEqual(OCCTKernel.volume(plain), 2000 + 40 * .pi + 2 * .pi / 3, accuracy: 0.05)
    }

    // MARK: Inward walls

    /// Inward on a box there is nothing to round: both corners agree.
    func testInwardBoxCornersAgree() throws {
        let cube = try cube20()
        let expected = 8000.0 - 18 * 18 * 19
        XCTAssertEqual(try shellVolume(cube, [top], 1, .sharp), expected, accuracy: 0.05)
        XCTAssertEqual(try shellVolume(cube, [top], 1, .round), expected, accuracy: 0.05)
    }

    /// An L-section prism (20 × 10 plus 10 × 10, 10 tall), top open, 1 mm
    /// in. The cavity is the L eroded by 1 (area 18·8 + 8·10 = 224) over a
    /// 9 mm depth. At the re-entrant edge sharp mitres the cavity (corner
    /// at (9, 9)); round leaves the 1 − π/4 sliver between the mitre and a
    /// radius-1 arc about the edge in the cavity. Body 3000:
    /// sharp 3000 − 9·224 = 984; round 3000 − 9·(225 − π/4).
    func testInwardLShapeMitresTheReentrantEdgeWhenSharp() throws {
        let section = Profile(loop: [SIMD2(0, 0), SIMD2(20, 0), SIMD2(20, 10), SIMD2(10, 10),
                                     SIMD2(10, 20), SIMD2(0, 20)],
                              kind: .polygonal, sourceEntityIDs: [])
        let lPrism = try XCTUnwrap(OCCTKernel.extrudeSolid(
            outer: section, holes: [], extras: [], zMin: 0, zMax: 10,
            origin: .zero, xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0),
            normal: SIMD3(0, 0, 1)))
        XCTAssertEqual(OCCTKernel.volume(lPrism), 3000, accuracy: 1e-6)
        let open = [SIMD3<Double>(5, 5, 10)]
        XCTAssertEqual(try shellVolume(lPrism, open, 1, .sharp), 984, accuracy: 0.05)
        XCTAssertEqual(try shellVolume(lPrism, open, 1, .round),
                       3000 - 9 * (225 - .pi / 4), accuracy: 0.05)
    }

    // MARK: Plan path and fallback

    func testPlanAndDirectPathsAgreeForBothCorners() throws {
        let cube = try cube20()
        for corner in ShellCorner.allCases {
            for (points, t) in [([top], -1.0), ([], -1.0), ([top], 1.0)] {
                let plan = try OCCTKernel.prepareShellPlan(cube, openingAt: points, tolerance: 0.5).get()
                let viaPlan = try OCCTKernel.shellResult(with: plan, thickness: t, corner: corner).get()
                let direct = try OCCTKernel.shellResult(cube, openingAt: points, thickness: t,
                                                        tolerance: 0.5, corner: corner).get()
                XCTAssertEqual(OCCTKernel.volume(viaPlan), OCCTKernel.volume(direct), accuracy: 1e-6,
                               "\(corner) \(points.count) open, \(t)")
            }
        }
    }

    /// The filleted pipe junction needs the C0-split retry (see
    /// ShellOverFilletTests), which only the round path has.
    private func pipeJunctionShell(_ corner: ShellCorner) throws
        -> (body: BRepHandle, shell: () -> Result<BRepHandle, OCCTOpError>) {
        let bundle = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Captures/filleted-pipe-junction-shell-c0", isDirectory: true)
        let blob = try Data(contentsOf: bundle.appendingPathComponent("shape.brep"))
        let body = BRepHandle(try XCTUnwrap(OCCTBridge.rawShape(fromSerialized: blob)))
        let params = try XCTUnwrap(KernelCaptureReplay.manifest(bundleAt: bundle)["params"] as? [String: Any])
        let points = try XCTUnwrap(params["points"] as? [[Double]]).map { SIMD3($0[0], $0[1], $0[2]) }
        let thickness = try XCTUnwrap(params["thickness"] as? Double)
        let tolerance = try XCTUnwrap(params["tolerance"] as? Double)
        return (body, { OCCTKernel.shellResult(body, openingAt: points, thickness: thickness,
                                               tolerance: tolerance, corner: corner) })
    }

    /// Asking for sharp inward still shells a body only round can build.
    func testSharpInwardFallsBackOnABodyThatNeedsTheSplit() throws {
        let (body, shell) = try pipeJunctionShell(.sharp)
        let sharp = try shell().get()
        XCTAssertTrue(OCCTKernel.healthReport(for: sharp).isValid)
        XCTAssertLessThan(OCCTKernel.volume(sharp), OCCTKernel.volume(body))
    }

    /// Once cancelled, a failed sharp attempt does not start the round one:
    /// whoever cancelled may be waiting for the kernel.
    func testACancelledSharpInwardShellDoesNotFallBackToRound() throws {
        let (_, shell) = try pipeJunctionShell(.sharp)
        let token = OCCTCancelToken()
        token.cancel()
        let result = OCCTKernel.withCancelToken(token) { shell() }
        guard case .failure(.timedOut) = result else {
            return XCTFail("expected .timedOut, got \(result)")
        }
    }

    /// A cancelled outward shell is not a refusal: it says nothing about
    /// whether sharp corners can be built.
    func testACancelledSharpOutwardShellIsNotARefusal() throws {
        let cube = try cube20()
        let token = OCCTCancelToken()
        token.cancel()
        let result = OCCTKernel.withCancelToken(token) {
            OCCTKernel.shellResult(cube, openingAt: [], thickness: -1, tolerance: 0.5, corner: .sharp)
        }
        guard case .failure(.timedOut) = result else {
            return XCTFail("expected .timedOut, got \(result)")
        }
    }

    // MARK: Arrow anchor

    private func face(_ outline: [SIMD2<Double>],
                      basisX: SIMD3<Double> = SIMD3(1, 0, 0),
                      basisY: SIMD3<Double> = SIMD3(0, 1, 0)) -> PlanarFace {
        let n = simd_cross(basisX, basisY)
        return PlanarFace(triangles: [], normal: SIMD3(Float(n.x), Float(n.y), Float(n.z)),
                          origin: .zero, basisX: basisX, basisY: basisY,
                          outline: outline, holes: [])
    }

    private func assertClose(_ a: SIMD3<Double>, _ b: SIMD3<Double>, _ accuracy: Double = 1e-9,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertLessThan(simd_distance(a, b), accuracy, "\(a) vs \(b)", file: file, line: line)
    }

    /// Two longest sides tie; the higher one wins. A collinear split of the
    /// bottom edge does not change the choice.
    func testArrowAnchorOnARectanglePicksTheHigherLongSide() throws {
        let rect = face([SIMD2(0, 0), SIMD2(5, 0), SIMD2(20, 0), SIMD2(20, 10), SIMD2(0, 10)])
        let a = try XCTUnwrap(ShellArrowAnchor.anchor(for: rect, up: SIMD3(0, 1, 0)))
        assertClose(a.point, SIMD3(10, 10, 0))
        assertClose(a.inward, SIMD3(0, -1, 0))
        // Up pointing the other way picks the other long side.
        let b = try XCTUnwrap(ShellArrowAnchor.anchor(for: rect, up: SIMD3(0, -1, 0)))
        assertClose(b.point, SIMD3(10, 0, 0))
        assertClose(b.inward, SIMD3(0, 1, 0))
    }

    /// A rectangle turned 30° in its plane, on a face whose basis is not the
    /// world's: the anchor is a long side's midpoint, the direction is
    /// perpendicular to it and points at the centre.
    func testArrowAnchorOnARotatedRectangle() throws {
        let c = cos(Double.pi / 6), s = sin(Double.pi / 6)
        let rotate = { (p: SIMD2<Double>) in SIMD2(c * p.x - s * p.y, s * p.x + c * p.y) }
        let corners = [SIMD2<Double>(-10, -5), SIMD2(10, -5), SIMD2(10, 5), SIMD2(-10, 5)].map(rotate)
        let basisX = SIMD3<Double>(0, 0, 1), basisY = SIMD3<Double>(1, 0, 0)
        let f = face(corners, basisX: basisX, basisY: basisY)
        let a = try XCTUnwrap(ShellArrowAnchor.anchor(for: f, up: SIMD3(1, 0, 0)))
        let expected2 = rotate(SIMD2(0, 5))
        assertClose(a.point, basisX * expected2.x + basisY * expected2.y)
        assertClose(a.inward, -simd_normalize(a.point))
    }

    /// An L outline: its two 20 mm sides tie; the left one is higher. The
    /// left normal of a CCW outline points inside even on a concave face,
    /// and a clockwise copy of the outline gives the same answer.
    func testArrowAnchorOnAConcaveOutline() throws {
        let ccw: [SIMD2<Double>] = [SIMD2(0, 0), SIMD2(20, 0), SIMD2(20, 10), SIMD2(10, 10),
                                    SIMD2(10, 20), SIMD2(0, 20)]
        for outline in [ccw, Array(ccw.reversed())] {
            let a = try XCTUnwrap(ShellArrowAnchor.anchor(for: face(outline), up: SIMD3(0, 1, 0)))
            assertClose(a.point, SIMD3(0, 10, 0))
            assertClose(a.inward, SIMD3(1, 0, 0))
        }
    }

    /// A 64-gon cap: every side ties, so the topmost wins, pointing down.
    func testArrowAnchorOnACircleLikeCap() throws {
        let n = 64
        let ring = (0..<n).map { i -> SIMD2<Double> in
            let t = 2 * Double.pi * (Double(i) + 0.5) / Double(n)
            return SIMD2(10 * cos(t), 10 * sin(t))
        }
        let a = try XCTUnwrap(ShellArrowAnchor.anchor(for: face(ring), up: SIMD3(0, 1, 0)))
        XCTAssertEqual(a.point.y, 10 * cos(Double.pi / Double(n)), accuracy: 1e-6)
        XCTAssertEqual(a.inward.y, -1, accuracy: 0.01)
        XCTAssertEqual(simd_length(a.inward), 1, accuracy: 1e-9)
    }

    // MARK: Closed anchor

    private func renderMesh(_ handle: BRepHandle) -> RenderMesh {
        let raw = OCCTKernel.renderMesh(from: handle)
        return RenderMesh(positions: raw.positions, normals: raw.normals, indices: raw.indices)
    }

    func testClosedAnchorOnABox() throws {
        let mesh = renderMesh(try cube20())
        let a = try XCTUnwrap(ShellArrowAnchor.closedAnchor(mesh: mesh, up: SIMD3(0, 1, 0)))
        assertClose(a.point, SIMD3(0, 20, 0), 1e-4)
        assertClose(a.inward, SIMD3(0, -1, 0), 1e-4)

        let b = try XCTUnwrap(ShellArrowAnchor.closedAnchor(mesh: mesh, up: SIMD3(0, -1, 0)))
        assertClose(b.point, SIMD3(0, 0, 0), 1e-4)
        assertClose(b.inward, SIMD3(0, 1, 0), 1e-4)
    }

    func testClosedAnchorOnASphere() throws {
        let sphere = try XCTUnwrap(OCCTKernel.primitiveShape(.sphere(radius: 10), placement: .identity))
        let mesh = renderMesh(sphere)
        let bounds = mesh.localAABB
        let a = try XCTUnwrap(ShellArrowAnchor.closedAnchor(mesh: mesh, up: SIMD3(0, 1, 0)))
        XCTAssertEqual(a.point.y, Double(bounds.max.y), accuracy: 0.2)
        XCTAssertLessThan(a.inward.y, -0.95)
        XCTAssertEqual(simd_length(a.inward), 1, accuracy: 1e-9)
    }

    func testClosedAnchorOnARingWithOpenCentre() throws {
        let outer = try XCTUnwrap(OCCTKernel.primitiveShape(.cylinder(radius: 10, height: 10), placement: .identity))
        let inner = try XCTUnwrap(OCCTKernel.primitiveShape(
            .cylinder(radius: 5, height: 20), placement: Transform3D(translation: [0, -5, 0])))
        let ring = try XCTUnwrap(OCCTKernel.boolean(outer, inner, op: OCCTKernel.booleanOp(.subtract)))
        let mesh = renderMesh(ring)
        let bounds = mesh.localAABB
        let a = try XCTUnwrap(ShellArrowAnchor.closedAnchor(mesh: mesh, up: SIMD3(0, 1, 0)))
        let r = hypot(a.point.x, a.point.z)
        XCTAssertEqual(a.point.y, Double(bounds.max.y), accuracy: 1e-3)
        XCTAssertGreaterThanOrEqual(r, 5 - 1e-3)
        XCTAssertLessThanOrEqual(r, 10 + 1e-3)
        assertClose(a.inward, SIMD3(0, -1, 0), 1e-4)
    }

    func testClosedAnchorOnEmptyMeshIsNil() {
        let empty = RenderMesh(positions: [], normals: [], indices: [])
        XCTAssertNil(ShellArrowAnchor.closedAnchor(mesh: empty, up: SIMD3(0, 1, 0)))
    }

    // MARK: Inward shell lip trim

    /// The user's bowl: a loft from circle r = 16.30695915222168 at y = 0
    /// to circle r = 47 at y = 27, start positional mag 1, end normal mag 1.
    private func makeBowl() throws -> BRepHandle {
        func circle(_ r: Double) -> Profile {
            let loop = (0..<64).map { k -> SIMD2<Double> in
                let a = Double(k) / 64 * 2 * Double.pi
                return r * SIMD2(cos(a), sin(a))
            }
            return Profile(loop: loop, kind: .circle(center: .zero, radius: r), sourceEntityIDs: [])
        }
        let bottom = SketchPlane(origin: SIMD3(0, 0, 0), xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 0, 1))
        let topPlane = SketchPlane(origin: SIMD3(0, 27, 0), xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 0, 1))
        let design = LoftDesign(
            sections: [],
            periodic: false,
            start: LoftEnd(continuity: .positional, magnitude: Expr(value: 1)),
            end: LoftEnd(continuity: .normal, magnitude: Expr(value: 1))
        )
        let sections = [
            LoftSectionInput(profile: circle(16.30695915222168), holes: [], plane: bottom),
            LoftSectionInput(profile: circle(47), holes: [], plane: topPlane),
        ]
        guard case let .exact(solid, _, _) = LoftSolidKit.build(design: design, sections: sections) else {
            XCTFail("bowl loft exact build failed")
            throw NSError(domain: "ShellCornerTests", code: 1)
        }
        return solid
    }

    func testBowlShellNeverRisesAboveOpenFaceAndMatchesVolumes() throws {
        let bowl = try makeBowl()
        let openTop = [SIMD3<Double>(0, 27, 0)]
        let tol = OCCTKernel.matchTolerance(for: bowl)
        let thicknesses: [Double] = [15, 16.8, 17, 17.8, 18, 18.1, 19, 21, 24]
        let expectedVolumes: [Double: Double] = [
            15: 102198,
            18: 112394,
            21: 119686,
            24: 124128,
        ]
        for t in thicknesses {
            let out = try OCCTKernel.shellResult(bowl, openingAt: openTop, thickness: t,
                                                 tolerance: tol, corner: .sharp).get()
            let report = OCCTKernel.healthReport(for: out)
            XCTAssertTrue(report.isValid, "t=\(t) must be valid")
            let mesh = renderMesh(out)
            let maxY = Double(mesh.localAABB.max.y)
            XCTAssertLessThanOrEqual(maxY, 27.001, "t=\(t) rose above open face: maxY=\(maxY)")
            if let expected = expectedVolumes[t] {
                XCTAssertEqual(OCCTKernel.volume(out), expected, accuracy: expected * 0.005,
                               "t=\(t) volume mismatch")
            }
        }
    }

    func testBowlShellAt21mmPreservesInnerFaceHistory() throws {
        let bowl = try makeBowl()
        let openTop = [SIMD3<Double>(0, 27, 0)]
        let tol = OCCTKernel.matchTolerance(for: bowl)
        let (out, ancestry) = try OCCTKernel.shellResultWithAncestry(
            bowl, openingAt: openTop, thickness: 21, tolerance: tol, corner: .sharp).get()
        XCTAssertTrue(OCCTKernel.healthReport(for: out).isValid)
        let mesh = renderMesh(out)
        XCTAssertLessThanOrEqual(Double(mesh.localAABB.max.y), 27.001,
                                 "21mm bowl must be trimmed below open plane")
        // Verify inner faces have history rows tracing back to the input's wall face.
        let innerFaces = ancestry.rows.filter {
            $0.inputKind == .face && ($0.relation == .modified || $0.relation == .generated)
        }
        XCTAssertFalse(innerFaces.isEmpty, "expected history rows for trimmed bowl shell")
        let sources = Set(innerFaces.map(\.inputSubshape))
        XCTAssertGreaterThanOrEqual(sources.count, 1, "inner faces should trace back to input wall face")
    }

    func testSteppedBodyWithMaterialAboveOpenFaceUnchanged() throws {
        // L-section extruded along Z so y is height: step rises to y = 20 on x in -10..0,
        // lower shelf sits at y = 10 on x in 0..10.
        let section = Profile(
            loop: [SIMD2(-10, 0), SIMD2(10, 0), SIMD2(10, 10),
                   SIMD2(0, 10), SIMD2(0, 20), SIMD2(-10, 20)],
            kind: .polygonal, sourceEntityIDs: [])
        let stepped = try XCTUnwrap(OCCTKernel.extrudeSolid(
            outer: section, holes: [], extras: [], zMin: -10, zMax: 10,
            origin: .zero, xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0),
            normal: SIMD3(0, 0, 1)))
        let openFaces = [SIMD3<Double>(5, 10, 0), SIMD3<Double>(0, 15, 0)]
        let tol = OCCTKernel.matchTolerance(for: stepped)
        let res = OCCTKernel.shellResult(stepped, openingAt: openFaces, thickness: 1,
                                         tolerance: tol, corner: .sharp)
        guard case let .success(out) = res else {
            return XCTFail("stepped shell failed: \(res)")
        }
        XCTAssertTrue(OCCTKernel.healthReport(for: out).isValid)
        let maxY = Double(renderMesh(out).localAABB.max.y)
        XCTAssertEqual(maxY, 20, accuracy: 1e-3, "step above open face must remain")
    }

    func testCylinderOpenTopUnchanged() throws {
        let cyl = try XCTUnwrap(OCCTKernel.primitiveShape(
            .cylinder(radius: 10, height: 20), placement: .identity))
        let tol = OCCTKernel.matchTolerance(for: cyl)
        let out = try OCCTKernel.shellResult(cyl, openingAt: [SIMD3(0, 20, 0)], thickness: 2,
                                             tolerance: tol, corner: .sharp).get()
        XCTAssertTrue(OCCTKernel.healthReport(for: out).isValid)
        let expected = Double.pi * (10 * 10 * 20 - 8 * 8 * 18)
        XCTAssertEqual(OCCTKernel.volume(out), expected, accuracy: 1.0)
    }
}
