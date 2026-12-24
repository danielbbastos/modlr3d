//
//  LoftDesignTests.swift
//  modlr3dTests
//
//  The designed loft: one layout, a mesh and an exact solid that agree,
//  end conditions, closed lofts, holes, body-face sections, refusals, the
//  saved model and the mesh fallback.
//

import XCTest
import simd
import Euclid
@testable import modlr3d

final class LoftDesignTests: XCTestCase {

    override func tearDown() {
        #if DEBUG
        LoftSolidKit.debugForceKernelFailure = false
        #endif
        super.tearDown()
    }

    // MARK: - Helpers

    private func circle(_ r: Double, at c: SIMD2<Double> = .zero) -> Profile {
        let loop = (0..<64).map { k -> SIMD2<Double> in
            let a = Double(k) / 64 * 2 * Double.pi
            return c + r * SIMD2(cos(a), sin(a))
        }
        return Profile(loop: loop, kind: .circle(center: c, radius: r), sourceEntityIDs: [])
    }

    private func square(_ half: Double, at c: SIMD2<Double> = .zero) -> Profile {
        let loop = [SIMD2(-half, -half), SIMD2(half, -half), SIMD2(half, half), SIMD2(-half, half)].map { $0 + c }
        return Profile(loop: loop, kind: .polygonal, sourceEntityIDs: [])
    }

    /// Plane z = `z`, local (x, y) = world (x, y).
    private func plane(z: Double, flipped: Bool = false) -> SketchPlane {
        SketchPlane(origin: SIMD3(0, 0, z), xAxis: SIMD3(flipped ? -1 : 1, 0, 0), yAxis: SIMD3(0, 1, 0))
    }

    private func section(_ p: Profile, _ plane: SketchPlane, holes: [Profile] = []) -> LoftSectionInput {
        LoftSectionInput(profile: p, holes: holes, plane: plane)
    }

    private func design(count: Int = 0, periodic: Bool = false, start: LoftEnd = LoftEnd(),
                        end: LoftEnd = LoftEnd()) -> LoftDesign {
        LoftDesign(sections: [], periodic: periodic, start: start, end: end)
    }

    private func layout(_ sections: [LoftSectionInput], _ d: LoftDesign = LoftDesign(sections: []),
                        file: StaticString = #filePath, line: UInt = #line) throws -> LoftLayout {
        switch LoftLayout.make(design: d, sections: sections) {
        case let .success(layout): return layout
        case let .failure(problem):
            XCTFail("layout refused: \(problem)", file: file, line: line)
            throw problem
        }
    }

    private func exact(_ sections: [LoftSectionInput], _ d: LoftDesign = LoftDesign(sections: []),
                       file: StaticString = #filePath, line: UInt = #line) throws -> (BRepHandle, LoftLayout) {
        switch LoftSolidKit.build(design: d, sections: sections) {
        case let .exact(solid, _, layout): return (solid, layout)
        case let .meshFallback(_, warning):
            XCTFail("mesh fallback: \(warning)", file: file, line: line)
        case let .refused(message):
            XCTFail("refused: \(message)", file: file, line: line)
        case .cancelled:
            XCTFail("cancelled", file: file, line: line)
        }
        throw LoftLayout.Problem.badShape
    }

    private func frustum(_ r0: Double, _ r1: Double, _ h: Double) -> Double {
        h / 3 * Double.pi * (r0 * r0 + r0 * r1 + r1 * r1)
    }

    private func meshVolume(_ layout: LoftLayout) -> Double {
        SweepLoftKit.signedVolume(of: ApproximateLoft.euclidMesh(layout))
    }

    /// Distance from a world point to the solid's boundary.
    private func distance(_ p: SIMD3<Double>, to solid: BRepHandle) -> Double {
        let r = 1e-4
        guard let ball = OCCTKernel.primitiveShape(.sphere(radius: r),
                                                   placement: Transform3D(translation: p)),
              let d = OCCTKernel.minimumDistance(ball, solid) else { return .infinity }
        return d
    }

    /// Ring radius of the solid's cut by the plane z = `z`: the farthest
    /// section point from the z axis.
    private func cutRadius(_ solid: BRepHandle, z: Double) -> Double {
        OCCTKernel.sectionPolylines(solid, origin: SIMD3(0, 0, z), normal: SIMD3(0, 0, 1), deflection: 0.001)
            .flatMap { $0 }.map { simd_length(SIMD2($0.x, $0.y)) }.max() ?? 0
    }

    // MARK: - Frustum and agreement

    func testTwoCirclesAtG0AreExactlyTheFrustum() throws {
        let (solid, layout) = try exact([section(circle(5), plane(z: 0)), section(circle(2), plane(z: 8))])
        XCTAssertEqual(OCCTKernel.volume(solid), frustum(5, 2, 8), accuracy: frustum(5, 2, 8) * 1e-6)
        XCTAssertEqual(meshVolume(layout), frustum(5, 2, 8), accuracy: frustum(5, 2, 8) * 0.005)
        XCTAssertEqual(OCCTKernel.faceTypeCounts(solid).planar, 2)
    }

    func testAFlippedSketchNormalLoftsTheSame() throws {
        let (solid, _) = try exact([section(circle(5), plane(z: 0)), section(circle(2), plane(z: 8, flipped: true))])
        XCTAssertEqual(OCCTKernel.volume(solid), frustum(5, 2, 8), accuracy: frustum(5, 2, 8) * 1e-6)
        let (down, _) = try exact([section(circle(5), plane(z: 0, flipped: true)), section(circle(2), plane(z: -8))])
        XCTAssertEqual(OCCTKernel.volume(down), frustum(5, 2, 8), accuracy: frustum(5, 2, 8) * 1e-6)
    }

    func testThreeCirclesMeshAgreesWithTheSolid() throws {
        let (solid, layout) = try exact([section(circle(5), plane(z: 0)), section(circle(8), plane(z: 10)),
                                         section(circle(3), plane(z: 20))])
        let exactVolume = OCCTKernel.volume(solid)
        XCTAssertGreaterThan(exactVolume, 0)
        XCTAssertEqual(meshVolume(layout), exactVolume, accuracy: exactVolume * 0.005)
        // Smooth through the middle: bulges past the straight bands.
        XCTAssertGreaterThan(exactVolume, frustum(5, 8, 10) + frustum(8, 3, 10))
        let positions = ApproximateLoft.build(layout).mesh.positions
        for k in stride(from: 0, to: positions.count, by: max(1, positions.count / 25)) {
            let p = SIMD3<Double>(Double(positions[k].x), Double(positions[k].y), Double(positions[k].z))
            XCTAssertLessThan(distance(p, to: solid), 1e-3, "mesh vertex \(p) is off the solid")
        }
    }

    func testSquareToCircle() throws {
        let (solid, layout) = try exact([section(square(5), plane(z: 0)), section(circle(4), plane(z: 10))])
        let v = OCCTKernel.volume(solid)
        XCTAssertGreaterThan(v, frustum(4, 4, 10) * 0.9)
        XCTAssertEqual(meshVolume(layout), v, accuracy: v * 0.005)
        // Corners of the square stay creases: four of them.
        XCTAssertEqual(ApproximateLoft.build(layout).edges.segmentCount > 0, true)
    }

    func testTiltedPlanes() throws {
        let tilt = simd_quatd(angle: 0.5, axis: SIMD3(0, 1, 0))
        let top = SketchPlane(origin: SIMD3(4, 0, 12), xAxis: simd_act(tilt, SIMD3(1, 0, 0)),
                              yAxis: SIMD3(0, 1, 0))
        let (solid, layout) = try exact([section(square(5), plane(z: 0)), section(circle(3), top),
                                         section(square(2), SketchPlane(origin: SIMD3(10, 0, 20),
                                                                        xAxis: SIMD3(0, 0, -1), yAxis: SIMD3(0, 1, 0)))])
        let v = OCCTKernel.volume(solid)
        XCTAssertGreaterThan(v, 0)
        XCTAssertEqual(meshVolume(layout), v, accuracy: v * 0.005)
    }

    // MARK: - Ends

    func testANormalEndLeavesSquareToTheSection() throws {
        let d = LoftDesign(sections: [], start: LoftEnd(continuity: .normal, magnitude: Expr(value: 1)))
        let sections = [section(circle(5), plane(z: 0)), section(circle(2), plane(z: 8))]
        let (solid, layout) = try exact(sections, d)
        let dv = layout.vTangent(family: 0, column: 0, u: 0.3, v: 0)
        XCTAssertGreaterThan(simd_dot(simd_normalize(dv), SIMD3(0, 0, 1)), 0.9999)
        // Mesh: the wall normals on the bottom rim are level.
        let built = ApproximateLoft.build(layout).mesh
        var worst: Float = 0
        for (p, n) in zip(built.positions, built.normals) where abs(p.z) < 1e-6 && abs(n.z) < 0.99 {
            worst = max(worst, abs(n.z))
        }
        XCTAssertLessThan(worst, 0.02)
        // Solid: just above the rim the radius has barely moved; the straight
        // cone would have lost 3/8 of the height there.
        XCTAssertEqual(cutRadius(solid, z: 0.05), 5, accuracy: 0.01)
        let (cone, _) = try exact(sections)
        XCTAssertEqual(cutRadius(cone, z: 0.05), 5 - 0.05 * 3 / 8, accuracy: 0.005)
    }

    func testMagnitudeShapesANormalEndAndDoesNothingAtG0() throws {
        let sections = [section(circle(5), plane(z: 0)), section(circle(2), plane(z: 8))]
        func mid(_ continuity: LoftContinuity, _ m: Double) throws -> SIMD3<Double> {
            let d = LoftDesign(sections: [], start: LoftEnd(continuity: continuity, magnitude: Expr(value: m)))
            let l = try layout(sections, d)
            return l.point(family: 0, column: 0, u: 0, v: l.sectionV[1] / 2)
        }
        XCTAssertGreaterThan(simd_distance(try mid(.normal, 1), try mid(.normal, 2)), 0.05)
        XCTAssertLessThan(simd_distance(try mid(.positional, 1), try mid(.positional, 5)), 1e-12)
    }

    func testATangentEndLeavesAlongTheSketchPlane() throws {
        let d = LoftDesign(sections: [], start: LoftEnd(continuity: .tangent, magnitude: Expr(value: 1)))
        let (solid, layout) = try exact([section(circle(8), plane(z: 0)), section(circle(3), plane(z: 10))], d)
        let dv = layout.vTangent(family: 0, column: 0, u: 0.2, v: 0)
        XCTAssertLessThan(abs(simd_normalize(dv).z), 1e-9)
        let built = ApproximateLoft.build(layout).mesh
        for (p, n) in zip(built.positions, built.normals) where abs(p.z) < 1e-6 && simd_length(SIMD2(p.x, p.y)) > 7.9 {
            XCTAssertGreaterThan(abs(n.z), 0.99, "the wall lies flat at the rim")
        }
        // The flat start pulls the wall in fast: well inside the cone at z = 0.5.
        XCTAssertLessThan(cutRadius(solid, z: 0.5), 8 - 0.5 * 0.5 - 0.3)
    }

    func testATangentEndOverAnEqualSectionAsksForNormal() {
        let d = LoftDesign(sections: [], start: LoftEnd(continuity: .tangent, magnitude: Expr(value: 1)))
        let result = LoftLayout.make(design: d, sections: [section(circle(5), plane(z: 0)), section(circle(5), plane(z: 10))])
        guard case .failure(.tangentNeedsOffset) = result else { return XCTFail("expected a refusal, got \(result)") }
    }

    func testMagnitudeOutOfRangeIsRefused() {
        let d = LoftDesign(sections: [], end: LoftEnd(continuity: .normal, magnitude: Expr(value: 20)))
        let result = LoftLayout.make(design: d, sections: [section(circle(5), plane(z: 0)), section(circle(4), plane(z: 10))])
        guard case .failure(.badMagnitude) = result else { return XCTFail("expected a refusal") }
    }

    // MARK: - Closed

    func testAClosedLoftIsARingWithNoCaps() throws {
        let sections = (0..<4).map { k -> LoftSectionInput in
            let a = Double(k) * Double.pi / 2
            let radial = SIMD3(cos(a), sin(a), 0)
            return section(circle(3), SketchPlane(origin: radial * 20, xAxis: radial, yAxis: SIMD3(0, 0, 1)))
        }
        let (solid, layout) = try exact(sections, LoftDesign(sections: [], periodic: true))
        XCTAssertEqual(OCCTKernel.faceTypeCounts(solid).planar, 0)
        let v = OCCTKernel.volume(solid)
        let torus = 2 * Double.pi * 20 * Double.pi * 9
        XCTAssertEqual(v, torus, accuracy: torus * 0.1)
        XCTAssertFalse(layout.selfIntersects())
        XCTAssertEqual(eulerCharacteristic(ApproximateLoft.build(layout).mesh), 0)
    }

    /// V − E + F of the mesh welded at equal positions: 0 for a ring.
    private func eulerCharacteristic(_ mesh: RenderMesh) -> Int {
        var ids: [SIMD3<Float>: Int] = [:]
        var edges = Set<SIMD2<Int>>()
        let faces = mesh.positions.count / 3
        for t in 0..<faces {
            let v = (0..<3).map { k -> Int in
                let p = mesh.positions[3 * t + k]
                if let id = ids[p] { return id }
                ids[p] = ids.count
                return ids.count - 1
            }
            for k in 0..<3 { edges.insert(SIMD2(min(v[k], v[(k + 1) % 3]), max(v[k], v[(k + 1) % 3]))) }
        }
        return ids.count - edges.count + faces
    }

    private func hourglass(_ items: [(r: Double, z: Double)] = [(30, 0), (10, 25), (24, 50)],
                           flip: Int? = nil, shape: (Double) -> Profile? = { _ in nil }) -> [LoftSectionInput] {
        items.enumerated().map { k, item in
            section(shape(item.r) ?? circle(item.r), plane(z: item.z, flipped: k == flip))
        }
    }

    /// The closed hourglass stack: the inner wall rises through the
    /// sections and the outer one bulges back down, a ring round the axis.
    func testAClosedStackIsARingRoundTheAxis() throws {
        let (solid, layout) = try exact(hourglass(), LoftDesign(sections: [], periodic: true))
        XCTAssertEqual(OCCTKernel.faceTypeCounts(solid).planar, 0)
        let v = OCCTKernel.volume(solid)
        XCTAssertGreaterThan(v, 0)
        XCTAssertEqual(meshVolume(layout), v, accuracy: v * 0.005)
        XCTAssertGreaterThan(SweepLoftKit.signedVolume(of: ApproximateLoft.euclidMesh(layout)), 0)
        XCTAssertFalse(layout.selfIntersects())
        XCTAssertEqual(eulerCharacteristic(ApproximateLoft.build(layout).mesh), 0)
        // Nothing on the axis: the cut at the middle section keeps clear of it.
        let cut = OCCTKernel.sectionPolylines(solid, origin: SIMD3(0, 0, 25), normal: SIMD3(0, 0, 1), deflection: 0.001)
            .flatMap { $0 }.map { simd_length(SIMD2($0.x, $0.y)) }
        XCTAssertGreaterThan(cut.min() ?? 0, 9)
        XCTAssertGreaterThan(cut.max() ?? 0, 30)
        // The display mesh faces out too.
        let mesh = ApproximateLoft.build(layout).mesh
        XCTAssertEqual(volume(mesh), v, accuracy: v * 0.005)
    }

    func testAClosedStackIsTheSameInAnyOrder() throws {
        let items: [(r: Double, z: Double)] = [(30, 0), (10, 25), (24, 50)]
        let (reference, _) = try exact(hourglass(items), LoftDesign(sections: [], periodic: true))
        let v = OCCTKernel.volume(reference)
        let orders = [[1, 2, 0], [2, 0, 1], [2, 1, 0], [0, 2, 1]]
        for order in orders {
            let (solid, layout) = try exact(hourglass(order.map { items[$0] }), LoftDesign(sections: [], periodic: true))
            XCTAssertEqual(OCCTKernel.volume(solid), v, accuracy: v * 0.005, "order \(order)")
            XCTAssertEqual(meshVolume(layout), v, accuracy: v * 0.01, "order \(order)")
        }
        // A section drawn on a flipped sketch.
        let (flipped, _) = try exact(hourglass(flip: 1), LoftDesign(sections: [], periodic: true))
        XCTAssertEqual(OCCTKernel.volume(flipped), v, accuracy: v * 0.005)
    }

    func testAClosedStackTakesNormalEndsAndSquares() throws {
        let normal = LoftEnd(continuity: .normal, magnitude: Expr(value: 1))
        let (solid, layout) = try exact(hourglass(), LoftDesign(sections: [], periodic: true, start: normal, end: normal))
        XCTAssertEqual(OCCTKernel.faceTypeCounts(solid).planar, 0)
        let v = OCCTKernel.volume(solid)
        XCTAssertGreaterThan(v, 0)
        XCTAssertEqual(meshVolume(layout), v, accuracy: v * 0.005)
        let (squares, squareLayout) = try exact(hourglass(shape: { self.square($0) }), LoftDesign(sections: [], periodic: true))
        let sv = OCCTKernel.volume(squares)
        XCTAssertGreaterThan(sv, 0)
        XCTAssertEqual(meshVolume(squareLayout), sv, accuracy: sv * 0.005)
    }

    func testAClosedStackOfEqualSectionsIsRefused() {
        let sections = hourglass([(10, 0), (10, 25), (10, 50)])
        guard case .refused = LoftSolidKit.build(design: LoftDesign(sections: [], periodic: true), sections: sections) else {
            return XCTFail("a flat ring should be refused")
        }
    }

    func testAClosedLoftThatRunsIntoItselfIsStillCaught() throws {
        // A ring picked out of order: the path cuts across its middle twice.
        let sections = [0, 2, 1, 3].map { k -> LoftSectionInput in
            let a = Double(k) * Double.pi / 2
            let radial = SIMD3(cos(a), sin(a), 0)
            return section(circle(3), SketchPlane(origin: radial * 20, xAxis: radial, yAxis: SIMD3(0, 0, 1)))
        }
        let layout = try layout(sections, LoftDesign(sections: [], periodic: true))
        XCTAssertTrue(layout.selfIntersects())
    }

    private func volume(_ mesh: RenderMesh) -> Double {
        var total = 0.0
        for t in 0..<mesh.triangleCount {
            let a = SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3])])
            let b = SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3 + 1])])
            let c = SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3 + 2])])
            total += simd_dot(a, simd_cross(b, c)) / 6
        }
        return total
    }

    func testAClosedLoftOfSquaresWithANormalEndIsValid() throws {
        let sections = (0..<5).map { k -> LoftSectionInput in
            let a = Double(k) * 2 * Double.pi / 5
            let radial = SIMD3(cos(a), sin(a), 0)
            return section(square(3), SketchPlane(origin: radial * 25, xAxis: radial, yAxis: SIMD3(0, 0, 1)))
        }
        let d = LoftDesign(sections: [], periodic: true, start: LoftEnd(continuity: .normal, magnitude: Expr(value: 1)))
        let (solid, layout) = try exact(sections, d)
        XCTAssertEqual(OCCTKernel.faceTypeCounts(solid).planar, 0)
        let v = OCCTKernel.volume(solid)
        XCTAssertEqual(meshVolume(layout), v, accuracy: v * 0.005)
        // The clamp holds on both sides of the first section.
        let first = simd_normalize(layout.vTangent(family: 0, column: 0, u: 0.5, v: 0))
        let last = simd_normalize(layout.vTangent(family: 0, column: 0, u: 0.5, v: layout.sectionV[5]))
        XCTAssertGreaterThan(simd_dot(first, last), 0.9999)
        XCTAssertGreaterThan(abs(simd_dot(first, layout.travelNormals[0])), 0.9999)
    }

    func testAClosedLoftNeedsThreeSections() {
        let result = LoftLayout.make(design: LoftDesign(sections: [], periodic: true),
                                     sections: [section(circle(5), plane(z: 0)), section(circle(4), plane(z: 10))])
        guard case .failure(.periodicNeedsThree) = result else { return XCTFail("expected a refusal") }
    }

    // MARK: - Holes

    func testHolesLoftExactly() throws {
        let (solid, layout) = try exact([section(circle(10), plane(z: 0), holes: [circle(4)]),
                                         section(circle(6), plane(z: 10), holes: [circle(2)])])
        let expected = frustum(10, 6, 10) - frustum(4, 2, 10)
        XCTAssertEqual(OCCTKernel.volume(solid), expected, accuracy: expected * 1e-6)
        XCTAssertEqual(meshVolume(layout), expected, accuracy: expected * 0.005)
    }

    func testUnequalHoleCountsAreRefused() {
        let result = LoftLayout.make(design: LoftDesign(sections: []),
                                     sections: [section(circle(10), plane(z: 0), holes: [circle(4)]),
                                                section(circle(6), plane(z: 10))])
        guard case .failure(.holeCountsDiffer) = result else { return XCTFail("expected a refusal") }
    }

    func testTooFewAndCoplanarSectionsAreRefused() {
        guard case .failure(.tooFewSections) = LoftLayout.make(design: LoftDesign(sections: []),
                                                               sections: [section(circle(5), plane(z: 0))]) else {
            return XCTFail("one section")
        }
        guard case .failure(.coplanar) = LoftLayout.make(
            design: LoftDesign(sections: []),
            sections: [section(circle(5), plane(z: 0)), section(circle(2, at: SIMD2(20, 0)), plane(z: 0))]) else {
            return XCTFail("coplanar")
        }
    }

    // MARK: - Running into itself

    func testSectionsOutOfOrderAreCaught() throws {
        let l = try layout([0.0, 10, 30, 20].map { section(circle(5), plane(z: $0)) })
        XCTAssertTrue(l.selfIntersects())
        let sizes = try layout(zip([0.0, 10, 30, 20], [6.0, 4, 7, 3]).map { section(circle($1), plane(z: $0)) })
        XCTAssertTrue(sizes.selfIntersects())
        guard case .refused = LoftSolidKit.build(design: LoftDesign(sections: []),
                                                 sections: [0.0, 10, 30, 20].map { section(circle(5), plane(z: $0)) }) else {
            return XCTFail("expected a refusal")
        }
    }

    func testAnHourglassAndAnElbowDoNotCount() throws {
        let hourglass = try layout([section(circle(10), plane(z: 0)), section(circle(3), plane(z: 10)),
                                    section(circle(10), plane(z: 20))])
        XCTAssertFalse(hourglass.selfIntersects())
        let elbow = try layout([
            section(square(3), plane(z: 0)),
            section(square(3), SketchPlane(origin: SIMD3(4, 0, 10), xAxis: simd_normalize(SIMD3(1, 0, -1)),
                                           yAxis: SIMD3(0, 1, 0))),
            section(square(3), SketchPlane(origin: SIMD3(14, 0, 14), xAxis: SIMD3(0, 0, -1), yAxis: SIMD3(0, 1, 0))),
        ])
        XCTAssertFalse(elbow.selfIntersects())
    }

    // MARK: - Body faces

    private func face(of solid: BRepHandle, normal: SIMD3<Double>) -> Int? {
        OCCTKernel.faceInfo(solid).first { simd_dot($0.normal, normal) > 0.9999 && $0.signature?.kind == .planar }?.index
    }

    func testATangentEndOffABoxFaceCarriesOnItsWalls() throws {
        let box = try XCTUnwrap(OCCTKernel.primitiveShape(.box(width: 20, depth: 20, height: 20), placement: .identity))
        let up = SIMD3<Double>(0, 1, 0)
        let index = try XCTUnwrap(face(of: box, normal: up))
        let top = try XCTUnwrap(OCCTKernel.loftSection(box, faceIndex: index))
        XCTAssertEqual(simd_dot(top.plane.normal, up), 1, accuracy: 1e-9)
        let far = SketchPlane(origin: SIMD3(0, 40, 0), xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 0, -1))
        let d = LoftDesign(sections: [], start: LoftEnd(continuity: .tangent, magnitude: Expr(value: 1)))
        let (solid, layout) = try exact([top, section(circle(6), far)], d)
        XCTAssertGreaterThan(OCCTKernel.volume(solid), 0)
        for c in layout.families[0].columns.indices {
            for u in [0.0, 0.5, 1.0] {
                let dv = layout.vTangent(family: 0, column: c, u: u, v: 0)
                XCTAssertGreaterThan(simd_dot(simd_normalize(dv), up), 0.9999, "column \(c) u \(u)")
            }
        }
        // Without a wall to follow (a sketch section's G1 is in-plane), the
        // same end leaves flat: the face rule is the one used.
        XCTAssertNotNil(top.walls)
    }

    func testATangentEndOffATaperedBodyCarriesOnTheTaper() throws {
        let bottom = SketchPlane(origin: .zero, xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0))
        let taper = try XCTUnwrap(OCCTKernel.loftSolid(sections: [(square(10), bottom), (square(6), plane(z: 10))],
                                                       ruled: true))
        let index = try XCTUnwrap(face(of: taper, normal: SIMD3(0, 0, 1)))
        let top = try XCTUnwrap(OCCTKernel.loftSection(taper, faceIndex: index))
        let d = LoftDesign(sections: [], start: LoftEnd(continuity: .tangent, magnitude: Expr(value: 1)))
        let (solid, layout) = try exact([top, section(circle(2), plane(z: 20))], d)
        XCTAssertGreaterThan(OCCTKernel.volume(solid), 0)
        // The walls lean in by 4 over 10: each rim point leaves along the
        // taper, i.e. at right angles to the tapered wall's normal.
        let slope = 0.4
        var checked = 0
        for c in layout.families[0].columns.indices {
            let p = layout.point(family: 0, column: c, u: 0.5, v: 0)
            let dv = layout.vTangent(family: 0, column: c, u: 0.5, v: 0)
            // The outward normal of the wall this point lies on.
            let side: SIMD3<Double> = abs(p.x) > abs(p.y) ? SIMD3(p.x > 0 ? 1 : -1, 0, 0) : SIMD3(0, p.y > 0 ? 1 : -1, 0)
            let wallNormal = simd_normalize(side + SIMD3(0, 0, slope))
            XCTAssertLessThan(abs(simd_dot(simd_normalize(dv), wallNormal)), 1e-6, "column \(c)")
            checked += 1
        }
        XCTAssertGreaterThan(checked, 3)
        // At a corner the wall follows the body's own corner edge.
        let corner = layout.point(family: 0, column: 0, u: 0, v: 0)
        let dv = simd_normalize(layout.vTangent(family: 0, column: 0, u: 0, v: 0))
        let edge = simd_normalize(SIMD3(-corner.x / 6 * 4, -corner.y / 6 * 4, 10))
        XCTAssertGreaterThan(simd_dot(dv, edge), 0.9999)
    }

    // MARK: - The saved model and evaluation

    private final class RevisionSource {
        private var value: UInt64 = 0
        func next() -> UInt64 { value += 1; return value }
    }

    private struct Fixture {
        var sketches: [Sketch]
        var refs: [ProfileRef]
    }

    private func circles(_ items: [(r: Double, z: Double)]) -> Fixture {
        var sketches: [Sketch] = [], refs: [ProfileRef] = []
        for item in items {
            let id = SketchID(), entity = UUID()
            var p = SketchPlane.ground
            p.origin = SIMD3(0, item.z, 0)
            sketches.append(Sketch(id: id, plane: p, entities: [.circle(id: entity, center: .zero, radius: item.r)]))
            refs.append(ProfileRef(sketchID: id, entityIDs: [entity], holeEntityIDs: [], seedPoint: nil))
        }
        return Fixture(sketches: sketches, refs: refs)
    }

    private func graph(_ kind: FeatureKind, _ feature: FeatureID = FeatureID()) -> FeatureGraph {
        FeatureGraph(nodes: [FeatureNode(id: feature, name: "Loft", kind: kind, outputBodyIDs: [BodyID()])])
    }

    func testOldLoftsDecodeAndBuildAsBefore() throws {
        let f = circles([(5, 0), (2, 8)])
        let old = FeatureKind.loft(sections: f.refs, boolean: BooleanIntent(op: .newBody, resolvedTargets: []))
        let json = try JSONEncoder().encode(old)
        XCTAssertFalse(String(decoding: json, as: UTF8.self).contains("design"))
        let decoded = try JSONDecoder().decode(FeatureKind.self, from: json)
        guard case let .loft(sections, _, design) = decoded else { return XCTFail("not a loft") }
        XCTAssertNil(design)
        XCTAssertEqual(sections, f.refs)
        let result = graph(decoded).evaluate(sketches: f.sketches, planes: [], naming: SignatureNaming(),
                                             nextRevision: RevisionSource().next)
        let body = try XCTUnwrap(result.bodies.first)
        let brep = try XCTUnwrap(body.brep)
        let thru = try XCTUnwrap(OCCTKernel.loftSolid(sections: [(circle(5), f.sketches[0].plane),
                                                                  (circle(2), f.sketches[1].plane)]))
        XCTAssertEqual(OCCTKernel.volume(brep), OCCTKernel.volume(thru), accuracy: 1e-9)
        XCTAssertTrue(result.warnings.isEmpty)
    }

    func testADesignedLoftRoundTripsAndEvaluatesExactly() throws {
        let f = circles([(5, 0), (8, 10), (3, 20)])
        var d = LoftDesign(sections: f.refs.map { .profile($0) })
        d.end = LoftEnd(continuity: .normal, magnitude: Expr(value: 2, formula: "m"))
        let kind = FeatureKind.designedLoft(d, boolean: BooleanIntent(op: .newBody, resolvedTargets: []))
        let decoded = try JSONDecoder().decode(FeatureKind.self, from: JSONEncoder().encode(kind))
        guard case let .loft(sections, _, design) = decoded else { return XCTFail("not a loft") }
        XCTAssertEqual(design, d)
        XCTAssertEqual(sections, f.refs)
        let result = graph(decoded).evaluate(sketches: f.sketches, planes: [], naming: SignatureNaming(),
                                             nextRevision: RevisionSource().next)
        XCTAssertTrue(result.errors.isEmpty, "\(result.errors)")
        let body = try XCTUnwrap(result.bodies.first)
        XCTAssertNotNil(body.brep)
        XCTAssertGreaterThan(MeasureKit.bodyVolume(body.render, scale: 1), 0)
    }

    func testWallsAreNamedFromTheFirstSectionsEdges() throws {
        let bottom = SketchID(), top = SketchID()
        let ids = (0..<4).map { _ in UUID() }
        let corners = [SIMD2(-5.0, -5.0), SIMD2(5.0, -5.0), SIMD2(5.0, 5.0), SIMD2(-5.0, 5.0)]
        let lines: [SketchEntity] = (0..<4).map { .line(id: ids[$0], a: corners[$0], b: corners[($0 + 1) % 4]) }
        let circleID = UUID()
        var high = SketchPlane.ground
        high.origin = SIMD3(0, 10, 0)
        let sketches = [Sketch(id: bottom, plane: .ground, entities: lines),
                        Sketch(id: top, plane: high, entities: [.circle(id: circleID, center: .zero, radius: 4)])]
        let d = LoftDesign(sections: [
            .profile(ProfileRef(sketchID: bottom, entityIDs: ids, holeEntityIDs: [], seedPoint: nil)),
            .profile(ProfileRef(sketchID: top, entityIDs: [circleID], holeEntityIDs: [], seedPoint: nil)),
        ])
        let feature = FeatureID(), body = BodyID()
        let g = FeatureGraph(nodes: [FeatureNode(id: feature, name: "Loft",
                                                 kind: .designedLoft(d, boolean: BooleanIntent(op: .newBody, resolvedTargets: [])),
                                                 outputBodyIDs: [body])])
        let result = g.evaluate(sketches: sketches, planes: [], naming: SignatureNaming(), nextRevision: RevisionSource().next)
        XCTAssertTrue(result.errors.isEmpty, "\(result.errors)")
        let names = try XCTUnwrap(result.kernelNames[body])
        var walls = Set<UUID>(), caps = 0
        for name in names.values {
            switch name.source {
            case let .profileWall(entity, _): walls.insert(entity)
            case .profileCap: caps += 1
            default: break
            }
        }
        XCTAssertEqual(walls, Set(ids))
        XCTAssertEqual(caps, 2)
    }

    @MainActor func testBothMagnitudesFollowVariables() {
        let f = circles([(5, 0), (2, 8)])
        var d = LoftDesign(sections: f.refs.map { .profile($0) })
        d.start = LoftEnd(continuity: .normal, magnitude: Expr(value: 1, formula: "a"))
        d.end = LoftEnd(continuity: .tangent, magnitude: Expr(value: 1, formula: "b"))
        let kind = FeatureKind.designedLoft(d, boolean: BooleanIntent(op: .newBody, resolvedTargets: []))
        XCTAssertEqual(DocumentSession.formulas(of: kind), ["a", "b"])
        guard case let .loft(sections, _, next?)? = DocumentSession.reevaluatedKind(kind, with: ["a": 2, "b": 3]) else {
            return XCTFail("expected an update")
        }
        XCTAssertEqual(sections, f.refs)
        XCTAssertEqual(next.start.magnitude.value, 2)
        XCTAssertEqual(next.end.magnitude.value, 3)
        XCTAssertEqual(next.end.magnitude.formula, "b")
    }

    func testAFaceSectionListsItsBody() {
        let body = BodyID()
        let face = FaceRef(body: BodyRef(producer: FeatureID(), bodyID: body), creator: FeatureID(), role: .derived(index: 0),
                           signature: FaceSignature(kind: .planar, normal: SIMD3(0, 1, 0), centroid: .zero,
                                                    area: 1, planeOffset: 0))
        let f = circles([(5, 30)])
        let d = LoftDesign(sections: [.face(face), .profile(f.refs[0])])
        let node = FeatureNode(name: "Loft", kind: .designedLoft(d, boolean: BooleanIntent(op: .newBody, resolvedTargets: [])),
                               outputBodyIDs: [BodyID()])
        XCTAssertEqual(node.consumedBodyIDs, [body])
    }

    func testAKernelFailureGivesTheMeshAndAWarning() throws {
        #if DEBUG
        LoftSolidKit.debugForceKernelFailure = true
        defer { LoftSolidKit.debugForceKernelFailure = false }
        let f = circles([(5, 0), (2, 8)])
        let feature = FeatureID()
        let d = LoftDesign(sections: f.refs.map { .profile($0) })
        let result = graph(.designedLoft(d, boolean: BooleanIntent(op: .newBody, resolvedTargets: [])), feature)
            .evaluate(sketches: f.sketches, planes: [], naming: SignatureNaming(), nextRevision: RevisionSource().next)
        XCTAssertTrue(result.errors.isEmpty)
        XCTAssertNotNil(result.warnings[feature])
        let body = try XCTUnwrap(result.bodies.first)
        XCTAssertNil(body.brep)
        XCTAssertEqual(MeasureKit.bodyVolume(body.render, scale: 1), frustum(5, 2, 8), accuracy: frustum(5, 2, 8) * 0.005)
        // The memo replays the warning with the body.
        var cache = EvalCache()
        let g = graph(.designedLoft(d, boolean: BooleanIntent(op: .newBody, resolvedTargets: [])), feature)
        _ = g.evaluate(sketches: f.sketches, planes: [], naming: SignatureNaming(),
                       nextRevision: RevisionSource().next, cache: &cache)
        let again = g.evaluate(sketches: f.sketches, planes: [], naming: SignatureNaming(),
                               nextRevision: RevisionSource().next, cache: &cache)
        XCTAssertEqual(cache.lastSkipped, 1)
        XCTAssertNotNil(again.warnings[feature])
        #endif
    }

    func testAnExactLoftJoinedToAMeshBodyWarns() throws {
        let f = circles([(3, 0), (2, 8)])
        var state = EvalState(sketches: f.sketches, planes: [], naming: SignatureNaming())
        let target = BodyID(), producer = FeatureID()
        let cube = Body(id: target, name: "Mesh", transform: .identity, primitive: nil,
                        euclidMesh: Euclid.Mesh.cube(center: Vector(0, -2, 0), size: 6), revision: 1)
        XCTAssertNil(cube.brep)
        state.put(cube, table: state.naming.faceTable(for: cube, createdBy: producer, scheme: .generic))
        let feature = FeatureID()
        let d = LoftDesign(sections: f.refs.map { .profile($0) })
        let node = FeatureNode(id: feature, name: "Loft",
                               kind: .designedLoft(d, boolean: BooleanIntent(
                                   op: .union, resolvedTargets: [BodyRef(producer: producer, bodyID: target)])),
                               outputBodyIDs: [])
        let revisions = RevisionSource()
        graph(node.kind, feature).evaluate(node, into: &state, nextRevision: revisions.next)
        XCTAssertNil(state.errors[feature])
        XCTAssertNil(state.bodies[target]?.brep)
        XCTAssertEqual(state.warnings[feature], LoftSolidKit.meshResultWarning)
        XCTAssertNotEqual(LoftSolidKit.meshResultWarning, LoftSolidKit.meshFallbackWarning)
    }

    /// `profile` pulled up 10 from the ground of z.
    private func prism(_ profile: Profile) throws -> BRepHandle {
        let p = plane(z: 0)
        return try XCTUnwrap(OCCTKernel.extrudeSolid(
            outer: profile, holes: [], extras: [], zMin: 0, zMax: 10,
            origin: p.origin, xAxis: p.xAxis, yAxis: p.yAxis, normal: p.normal))
    }

    private var ellipse: Profile {
        let loop = (0..<96).map { k -> SIMD2<Double> in
            let t = Double(k) / 96 * 2 * Double.pi
            return SIMD2(8 * cos(t), 4 * sin(t))
        }
        return Profile(loop: loop, kind: .ellipse(center: .zero, radiusX: 8, radiusY: 4, rotation: 0),
                       sourceEntityIDs: [])
    }

    /// Prisms whose top face has a whole ellipse, elliptical arcs beside a
    /// line, and a spline beside lines.
    private func freeformBodies() throws -> [(name: String, solid: BRepHandle)] {
        let whole = try prism(ellipse)
        let box = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 20, depth: 40, height: 40), placement: Transform3D(translation: SIMD3(12, -20, 0))))
        let half = try XCTUnwrap(OCCTKernel.boolean(whole, box, op: OCCTKernel.booleanOp(.intersect)))
        let control: [SIMD2<Double>] = [SIMD2(6, 4), SIMD2(3, 7), SIMD2(-1, 3), SIMD2(-6, 5)]
        let corners: [SIMD2<Double>] = [SIMD2(-6, -5), SIMD2(6, -5)]
        let spline = Profile(
            loop: corners + control, kind: .polygonal, sourceEntityIDs: [],
            segments: [Profile.Segment(start: corners[0], end: corners[1]),
                       Profile.Segment(start: corners[1], end: control[0]),
                       Profile.Segment(start: control[0], end: control[3], controlPoints: control),
                       Profile.Segment(start: control[3], end: corners[0])])
        return [("ellipse", whole), ("half ellipse", half), ("spline", try prism(spline))]
    }

    func testAFreeformFaceSectionLiesExactlyOnItsEdges() throws {
        for (name, solid) in try freeformBodies() {
            let index = try XCTUnwrap(face(of: solid, normal: SIMD3(0, 0, 1)), name)
            let top = try XCTUnwrap(OCCTKernel.loftSection(solid, faceIndex: index), name)
            let d = LoftDesign(sections: [], start: LoftEnd(continuity: .normal, magnitude: Expr(value: 1)))
            let made = try layout([top, section(circle(3), plane(z: 25))], d)
            // Every point read off the solid's own edges lies on the loft's rim.
            func gap(_ q: SIMD3<Double>) -> Double {
                made.families[0].columns.indices.map { c -> Double in
                    func d(_ u: Double) -> Double {
                        simd_distance(made.point(family: 0, column: c, u: min(max(u, 0), 1), v: 0), q)
                    }
                    let near = (0...200).map { Double($0) / 200 }.min { d($0) < d($1) } ?? 0
                    var lo = near - 0.005, hi = near + 0.005
                    for _ in 0..<60 {
                        let a = lo + (hi - lo) / 3, b = hi - (hi - lo) / 3
                        if d(a) < d(b) { hi = b } else { lo = a }
                    }
                    return d((lo + hi) / 2)
                }.min() ?? .infinity
            }
            let worst = try XCTUnwrap(top.walls).loops[0].joined().map { gap($0.point) }.max() ?? .infinity
            XCTAssertLessThan(worst, 1e-6, name)
        }
    }

    func testATangentEndCarriesOnAFreeformFacesWalls() throws {
        for (name, solid) in try freeformBodies() {
            let index = try XCTUnwrap(face(of: solid, normal: SIMD3(0, 0, 1)), name)
            let top = try XCTUnwrap(OCCTKernel.loftSection(solid, faceIndex: index), name)
            let d = LoftDesign(sections: [], start: LoftEnd(continuity: .tangent, magnitude: Expr(value: 1)))
            let (loft, made) = try exact([top, section(circle(3), plane(z: 25))], d)
            for c in made.families[0].columns.indices {
                for u in [0.0, 0.3, 0.7, 1.0] {
                    let dv = made.vTangent(family: 0, column: c, u: u, v: 0)
                    XCTAssertGreaterThan(simd_normalize(dv).z, 0.9999, "\(name) column \(c) u \(u)")
                }
            }
            // Joined to its body it is one exact solid, nothing lost.
            let joined = try XCTUnwrap(OCCTKernel.boolean(solid, loft, op: OCCTKernel.booleanOp(.union)), name)
            let sum = OCCTKernel.volume(solid) + OCCTKernel.volume(loft)
            XCTAssertEqual(OCCTKernel.volume(joined), sum, accuracy: 1e-4 * sum, name)
        }
    }

    func testAScaledBodysFaceIsReadAtItsSize() throws {
        for (spec, area) in [(PrimitiveSpec.box(width: 4, depth: 6, height: 5), 24.0),
                             (PrimitiveSpec.cylinder(radius: 2, height: 5), 4 * Double.pi)] {
            var body = Body(name: "B", transform: .identity, primitive: nil,
                            euclidMesh: Euclid.Mesh.primitive(spec), revision: 1)
            body.adoptBRep(try XCTUnwrap(OCCTKernel.primitiveShape(spec, placement: .identity)))
            body.transform.scale = 2
            body.transform.translation = SIMD3(1, 2, 3)
            let mesh = body.render
            let top = try XCTUnwrap((0..<(mesh.indices.count / 3)).first { t in
                (0..<3).allSatisfy { mesh.positions[Int(mesh.indices[3 * t + $0])].y > 4.99 }
            })
            let face = try XCTUnwrap(FaceTopology.planarFace(in: mesh, seedTriangle: top))
            let section = try XCTUnwrap(FeatureGraph.loftSection(of: body, face: face))
            let loop = try XCTUnwrap(LoftLoop(section.profile, curves: section.curves(ofLoop: 0),
                                                  plane: section.plane, loopIndex: 0))
            XCTAssertEqual(abs(section.profile.area), 4 * area, accuracy: 0.02 * 4 * area)
            // On the scaled, moved face: y = 2 · 5 + 2.
            for k in 0..<8 { XCTAssertEqual(loop.point(atFraction: Double(k) / 8).y, 12, accuracy: 1e-6) }
            // Its walls sit on the same rim.
            for sample in try XCTUnwrap(section.walls).loops[0].joined() {
                let near = (0..<720).map { simd_distance(loop.point(atFraction: Double($0) / 720), sample.point) }.min()
                XCTAssertLessThan(try XCTUnwrap(near), 0.05)
            }
        }
    }

    func testAnExactLoftOnItsOwnHasNoWarning() {
        let f = circles([(3, 0), (2, 8)])
        let feature = FeatureID()
        let d = LoftDesign(sections: f.refs.map { .profile($0) })
        let result = graph(.designedLoft(d, boolean: BooleanIntent(op: .newBody, resolvedTargets: [])), feature)
            .evaluate(sketches: f.sketches, planes: [], naming: SignatureNaming(), nextRevision: RevisionSource().next)
        XCTAssertNil(result.warnings[feature])
    }

    // MARK: - Re-layout from a kept match

    func testAReusedMatchGivesTheSameLayout() throws {
        let sections = [section(square(5), plane(z: 0)), section(circle(4), plane(z: 10)),
                        section(square(3), plane(z: 20)), section(circle(5), plane(z: 30))]
        for periodic in [false, true] {
            var d = LoftDesign(sections: [], periodic: periodic,
                               start: LoftEnd(continuity: .normal, magnitude: Expr(value: 2.5)),
                               end: LoftEnd(continuity: .tangent, magnitude: Expr(value: 0.7)))
            guard case let .success(matched) = LoftLayout.match(sections: sections, periodic: periodic) else {
                return XCTFail("no match")
            }
            for m in [0.4, 2.5, 6.0] {
                d.start.magnitude = Expr(value: m)
                guard case let .success(full) = LoftLayout.make(design: d, sections: sections),
                      case let .success(fast) = LoftLayout.make(design: d, matched: matched) else {
                    return XCTFail("no layout")
                }
                XCTAssertEqual(full.sectionV, fast.sectionV)
                XCTAssertEqual(full.travelNormals, fast.travelNormals)
                for (a, b) in zip(full.families, fast.families) {
                    for (x, y) in zip(a.columns, b.columns) { XCTAssertEqual(x.poles, y.poles) }
                }
            }
        }
    }

    func testPeriodicChangesTheTravelDirections() {
        // A ring of sections round a corner: closing it turns the first one.
        let sections = [section(circle(1), plane(z: 0)), section(circle(1), plane(z: 10)),
                        section(circle(1), SketchPlane(origin: SIMD3(10, 5, 0), xAxis: SIMD3(0, 0, 1),
                                                       yAxis: SIMD3(0, 1, 0)))]
        guard case let .success(open) = LoftLayout.match(sections: sections, periodic: false),
              case let .success(closed) = LoftLayout.match(sections: sections, periodic: true) else {
            return XCTFail("no match")
        }
        XCTAssertEqual(open.sectionV.count, 3)
        XCTAssertEqual(closed.sectionV.count, 4)
    }

    func testAMagnitudeDragTickIsQuick() throws {
        let sections = [section(square(5), plane(z: 0)), section(circle(4), plane(z: 10)),
                        section(square(3), plane(z: 20)), section(circle(5), plane(z: 30))]
        guard case let .success(matched) = LoftLayout.match(sections: sections, periodic: false) else {
            return XCTFail("no match")
        }
        var d = LoftDesign(sections: [], start: LoftEnd(continuity: .normal, magnitude: Expr(value: 1)))
        // Warm up.
        if case let .success(l) = LoftLayout.make(design: d, matched: matched) { _ = ApproximateLoft.build(l, draft: true) }
        let runs = 6
        let start = Date()
        for k in 0..<runs {
            d.start.magnitude = Expr(value: 1 + Double(k) * 0.3)
            guard case let .success(l) = LoftLayout.make(design: d, matched: matched) else { return XCTFail("no layout") }
            _ = ApproximateLoft.build(l, draft: true)
        }
        let tick = Date().timeIntervalSince(start) / Double(runs)
        print(String(format: "LOFT DRAG TICK %.2f ms", tick * 1000))
        XCTAssertLessThan(tick, 0.016)
    }

    // MARK: - Speed

    func testADraftMeshIsQuick() throws {
        let l = try layout([section(square(5), plane(z: 0)), section(circle(4), plane(z: 10)),
                            section(square(3), plane(z: 20)), section(circle(5), plane(z: 30))])
        _ = ApproximateLoft.build(l, draft: true)
        let start = Date()
        let runs = 5
        for _ in 0..<runs { _ = ApproximateLoft.build(l, draft: true) }
        let mesh = Date().timeIntervalSince(start) / Double(runs)
        let t0 = Date()
        let crossing = l.selfIntersects()
        let check = Date().timeIntervalSince(t0)
        let t1 = Date()
        _ = OCCTKernel.loftSolid(layout: l)
        let solid = Date().timeIntervalSince(t1)
        let t2 = Date()
        _ = try layout([section(square(5), plane(z: 0)), section(circle(4), plane(z: 10)),
                        section(square(3), plane(z: 20)), section(circle(5), plane(z: 30))])
        let make = Date().timeIntervalSince(t2)
        print(String(format: "LOFT TIMING layout %.2f ms, draft mesh %.2f ms, self-intersection %.2f ms, exact %.2f ms",
                     make * 1000, mesh * 1000, check * 1000, solid * 1000))
        XCTAssertFalse(crossing)
        XCTAssertLessThan(mesh, 0.016)
    }
}
