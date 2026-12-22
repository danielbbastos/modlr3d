//
//  ApproximateRevolveTests.swift
//  modlr3dTests
//
//  Kernel-free revolve mesh: volume against the centroid formula,
//  watertightness and winding, caps, edges, and the Euclid mesh that
//  KernelOps.revolve builds from the same plan.
//

import XCTest
import Euclid
import simd
@testable import modlr3d

final class ApproximateRevolveTests: XCTestCase {

    private let xyPlane = SketchPlane(origin: .zero, xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0))
    private let yAxis = RevolveAxis(point: .zero, direction: SIMD2(0, 1))

    // MARK: Profiles

    private func poly(_ pts: [SIMD2<Double>]) -> Profile {
        Profile(loop: pts, kind: .polygonal, sourceEntityIDs: [])
    }

    private func rect(_ x0: Double, _ x1: Double, _ y0: Double, _ y1: Double) -> Profile {
        poly([SIMD2(x0, y0), SIMD2(x1, y0), SIMD2(x1, y1), SIMD2(x0, y1)])
    }

    private func circle(_ c: SIMD2<Double>, _ r: Double, _ n: Int = 48) -> Profile {
        let loop = (0..<n).map { i -> SIMD2<Double> in
            let a = Double(i) / Double(n) * 2 * .pi
            return c + r * SIMD2(cos(a), sin(a))
        }
        return Profile(loop: loop, kind: .circle(center: c, radius: r), sourceEntityIDs: [])
    }

    private func semicircle() -> Profile {
        let loop = (0...24).map { i -> SIMD2<Double> in
            let a = -Double.pi / 2 + Double(i) / 24 * .pi
            return SIMD2(cos(a), sin(a))
        }
        return poly(loop)
    }

    private func mirrored(_ p: Profile) -> Profile {
        poly(p.loop.map { SIMD2(-$0.x, $0.y) }.reversed())
    }

    private struct Case {
        var name: String
        var outer: Profile
        var holes: [Profile] = []
        var onAxis = false
    }

    private var cases: [Case] {
        let concave = poly([SIMD2(1, 0), SIMD2(3, 0), SIMD2(3, 0.5), SIMD2(1.6, 0.5),
                            SIMD2(1.6, 1.5), SIMD2(3, 1.5), SIMD2(3, 2), SIMD2(1, 2)])
        return [
            Case(name: "circle", outer: circle(SIMD2(3, 1), 1)),
            Case(name: "rectangle", outer: rect(1, 2, 0, 0.5)),
            Case(name: "holed", outer: rect(1, 3, 0, 1), holes: [rect(1.5, 2.5, 0.25, 0.75)]),
            Case(name: "concave", outer: concave),
            Case(name: "edge on axis", outer: rect(0, 1, 0, 1), onAxis: true),
            Case(name: "sphere", outer: semicircle(), onAxis: true),
        ]
    }

    // MARK: Helpers

    private struct Key: Hashable {
        let x, y, z: Int64
        init(_ p: SIMD3<Float>) {
            x = Int64((Double(p.x) * 1e4).rounded())
            y = Int64((Double(p.y) * 1e4).rounded())
            z = Int64((Double(p.z) * 1e4).rounded())
        }
    }

    /// Welds by position and checks each directed edge has exactly one
    /// opposite partner (closed, consistently wound, manifold).
    private func assertWatertight(_ mesh: RenderMesh, _ label: String,
                                  file: StaticString = #filePath, line: UInt = #line) {
        var ids: [Key: Int] = [:]
        let weld = mesh.positions.map { p -> Int in
            let k = Key(p)
            if let id = ids[k] { return id }
            ids[k] = ids.count
            return ids.count - 1
        }
        var directed: [SIMD2<Int>: Int] = [:]
        var t = 0
        while t + 2 < mesh.indices.count {
            let v = [weld[Int(mesh.indices[t])], weld[Int(mesh.indices[t + 1])], weld[Int(mesh.indices[t + 2])]]
            for e in 0..<3 {
                let a = v[e], b = v[(e + 1) % 3]
                XCTAssertNotEqual(a, b, "\(label): degenerate triangle", file: file, line: line)
                directed[SIMD2(a, b), default: 0] += 1
            }
            t += 3
        }
        var bad = 0
        for (e, n) in directed where n != 1 || directed[SIMD2(e.y, e.x)] != 1 { bad += 1 }
        XCTAssertEqual(bad, 0, "\(label): \(bad) unpaired directed edges", file: file, line: line)
    }

    private func signedVolume(_ mesh: RenderMesh) -> Double {
        var v = 0.0
        var t = 0
        while t + 2 < mesh.indices.count {
            let a = SIMD3<Double>(mesh.positions[Int(mesh.indices[t])])
            let b = SIMD3<Double>(mesh.positions[Int(mesh.indices[t + 1])])
            let c = SIMD3<Double>(mesh.positions[Int(mesh.indices[t + 2])])
            v += simd_dot(a, simd_cross(b, c)) / 6
            t += 3
        }
        return v
    }

    private func euclidVolume(_ mesh: Euclid.Mesh) -> Double {
        var v = 0.0
        for p in mesh.polygons {
            let vs = p.vertices.map { SIMD3($0.position.x, $0.position.y, $0.position.z) }
            for i in 1..<(vs.count - 1) { v += simd_dot(vs[0], simd_cross(vs[i], vs[i + 1])) / 6 }
        }
        return v
    }

    private func expectedVolume(_ plan: ApproximateRevolve.Plan, angle: Double, elevation: Double) -> Double {
        let a = elevation == 0 ? min(abs(angle), 360) : abs(angle)
        return plan.area * plan.centroid.x * a * .pi / 180
    }

    // MARK: Volume and watertightness

    func testVolumeAndWatertightAcrossShapesSidesAnglesAndElevations() throws {
        let angles: [Double] = [5, 90, 360, -65, -360, 515, 1800]
        // Elevation as a pitch per turn, in section heights.
        let pitches: [Double] = [0, 1.3, -1.45]
        var checked = 0
        for c in cases {
            for flip in [false, true] {
                let outer = flip ? mirrored(c.outer) : c.outer
                let holes = flip ? c.holes.map(mirrored) : c.holes
                let plan = try XCTUnwrap(ApproximateRevolve.plan(profile: outer, holes: holes,
                                                                 plane: xyPlane, axis: yAxis), c.name)
                for angle in angles {
                    for pitch in pitches {
                        if c.onAxis && pitch != 0 { continue }
                        let elevation = pitch * (plan.maxHeight - plan.minHeight) * abs(angle) / 360
                        guard RevolveValidity.check(plan, angleDegrees: angle, elevation: elevation) == .valid
                        else { continue }
                        let label = "\(c.name) flip \(flip) angle \(angle) elev \(elevation)"
                        let built = try XCTUnwrap(ApproximateRevolve.build(plan, angleDegrees: angle,
                                                                           elevation: elevation), label)
                        assertWatertight(built.mesh, label)
                        let expected = expectedVolume(plan, angle: angle, elevation: elevation)
                        let volume = signedVolume(built.mesh)
                        XCTAssertGreaterThan(volume, 0, label)
                        XCTAssertEqual(volume, expected, accuracy: expected * 0.01, label)
                        checked += 1
                    }
                }
            }
        }
        XCTAssertGreaterThan(checked, 80)
    }

    func testVolumeDoesNotDependOnElevation() throws {
        let plan = try XCTUnwrap(ApproximateRevolve.plan(profile: circle(SIMD2(3, 0), 1), holes: [],
                                                         plane: xyPlane, axis: yAxis))
        let flat = try XCTUnwrap(ApproximateRevolve.build(plan, angleDegrees: 300, elevation: 0))
        let coil = try XCTUnwrap(ApproximateRevolve.build(plan, angleDegrees: 300, elevation: 25))
        XCTAssertEqual(signedVolume(coil.mesh), signedVolume(flat.mesh),
                       accuracy: signedVolume(flat.mesh) * 1e-4)
    }

    func testOnAxisSectionWithElevationIsStillClosed() throws {
        let plan = try XCTUnwrap(ApproximateRevolve.plan(profile: rect(0, 1, 0, 1), holes: [],
                                                         plane: xyPlane, axis: yAxis))
        let built = try XCTUnwrap(ApproximateRevolve.build(plan, angleDegrees: 200, elevation: 0.8))
        XCTAssertEqual(signedVolume(built.mesh), expectedVolume(plan, angle: 200, elevation: 0.8),
                       accuracy: 0.01 * expectedVolume(plan, angle: 200, elevation: 0.8))
    }

    // MARK: Caps and direction

    func testStartCapOnSketchPlaneAndEndCapTurnedAndLifted() throws {
        let plane = SketchPlane(origin: SIMD3(5, -2, 1), xAxis: SIMD3(0, 0, 1), yAxis: SIMD3(1, 0, 0))
        let axis = RevolveAxis(point: SIMD2(1, 2), direction: SIMD2(0.6, 0.8))
        let profile = rect(4, 6, 0, 1)
        let plan = try XCTUnwrap(ApproximateRevolve.plan(profile: profile, holes: [], plane: plane, axis: axis))
        for (angle, elevation) in [(90.0, 0.0), (-65.0, 0.0), (515.0, 30.0), (-200.0, -12.0)] {
            let built = try XCTUnwrap(ApproximateRevolve.build(plan, angleDegrees: angle, elevation: elevation))
            let capCount = plan.capVertices.count
            let positions = built.mesh.positions
            let start = positions[(positions.count - 2 * capCount)..<(positions.count - capCount)]
            let end = positions[(positions.count - capCount)...]
            let origin = plane.toWorld(axis.point)
            let dir = simd_normalize(plane.xAxis * 0.6 + plane.yAxis * 0.8)
            let q = simd_quatd(angle: angle * .pi / 180, axis: dir)
            for (s, e) in zip(start, end) {
                let sp = SIMD3<Double>(s)
                XCTAssertEqual(simd_dot(sp - plane.origin, plane.normal), 0, accuracy: 1e-5, "start on plane")
                let expected = origin + q.act(sp - origin) + elevation * dir
                XCTAssertLessThan(simd_distance(SIMD3<Double>(e), expected), 1e-4, "end cap \(angle)")
            }
        }
    }

    func testPositiveAngleIsRightHandedAboutAxis() throws {
        let plan = try XCTUnwrap(ApproximateRevolve.plan(profile: rect(1, 2, 0, 0.5), holes: [],
                                                         plane: xyPlane, axis: yAxis))
        let built = try XCTUnwrap(ApproximateRevolve.build(plan, angleDegrees: 90))
        let zs = built.mesh.positions.map(\.z)
        XCTAssertEqual(Double(zs.min() ?? 0), -2, accuracy: 1e-5)
        XCTAssertEqual(Double(zs.max() ?? 0), 0, accuracy: 1e-5)
    }

    // MARK: Edges and smoothness

    func testEdges() throws {
        let rectPlan = try XCTUnwrap(ApproximateRevolve.plan(profile: rect(1, 2, 0, 1), holes: [],
                                                             plane: xyPlane, axis: yAxis))
        XCTAssertTrue(rectPlan.loops[0].smooth.allSatisfy { !$0 })
        let full = try XCTUnwrap(ApproximateRevolve.build(rectPlan, angleDegrees: 360))
        let rings = 48
        XCTAssertEqual(full.edges.segmentCount, 4 * rings, "four corner circles, no rims")
        let part = try XCTUnwrap(ApproximateRevolve.build(rectPlan, angleDegrees: 90))
        XCTAssertEqual(part.edges.segmentCount, 4 * 12 + 2 * 4, "corner arcs plus two rims")

        let circlePlan = try XCTUnwrap(ApproximateRevolve.plan(profile: circle(SIMD2(3, 0), 1), holes: [],
                                                               plane: xyPlane, axis: yAxis))
        XCTAssertTrue(circlePlan.loops[0].smooth.allSatisfy { $0 })
        let torus = try XCTUnwrap(ApproximateRevolve.build(circlePlan, angleDegrees: 360))
        XCTAssertEqual(torus.edges.segmentCount, 0)

        let spherePlan = try XCTUnwrap(ApproximateRevolve.plan(profile: semicircle(), holes: [],
                                                               plane: xyPlane, axis: yAxis))
        XCTAssertEqual(spherePlan.loops[0].smooth.filter { !$0 }.count, 2, "only the two axis corners")
        let sphere = try XCTUnwrap(ApproximateRevolve.build(spherePlan, angleDegrees: 360))
        XCTAssertEqual(sphere.edges.segmentCount, 0, "axis corners make no sweep path")
    }

    // MARK: Nil cases

    func testNilCases() throws {
        XCTAssertNil(ApproximateRevolve.plan(profile: rect(-1, 1, 0, 1), holes: [], plane: xyPlane, axis: yAxis))
        XCTAssertNil(ApproximateRevolve.plan(profile: poly([SIMD2(0, 0), SIMD2(0, 1), SIMD2(0, 2)]),
                                             holes: [], plane: xyPlane, axis: yAxis))
        XCTAssertNil(ApproximateRevolve.plan(profile: rect(1, 2, 0, 1), holes: [], plane: xyPlane,
                                             axis: RevolveAxis(point: .zero, direction: .zero)))
        let plan = try XCTUnwrap(ApproximateRevolve.plan(profile: rect(1, 2, 0, 1), holes: [],
                                                         plane: xyPlane, axis: yAxis))
        XCTAssertNil(ApproximateRevolve.build(plan, angleDegrees: 0))
        XCTAssertNil(ApproximateRevolve.build(plan, angleDegrees: .nan))
        XCTAssertNil(ApproximateRevolve.build(plan, angleDegrees: 90, elevation: .infinity))
    }

    // MARK: KernelOps.revolve

    func testKernelOpsRevolveHolesPartialNegativeAndElevated() throws {
        let outer = rect(1, 3, 0, 1)
        let hole = rect(1.5, 2.5, 0.25, 0.75)
        let plan = try XCTUnwrap(ApproximateRevolve.plan(profile: outer, holes: [hole], plane: xyPlane, axis: yAxis))
        for (angle, elevation) in [(360.0, 0.0), (120.0, 0.0), (-75.0, 0.0), (515.0, 4.0), (-400.0, -3.0)] {
            let mesh = KernelOps.revolve(profile: outer, holes: [hole], in: xyPlane, axis: yAxis,
                                         angle: angle, elevation: elevation)
            let label = "angle \(angle) elev \(elevation)"
            XCTAssertTrue(mesh.isWatertight, label)
            let expected = expectedVolume(plan, angle: angle, elevation: elevation)
            XCTAssertEqual(euclidVolume(mesh), expected, accuracy: expected * 0.01, label)
        }
    }

    // MARK: Timing

    /// A committed revolve is drawn from `KernelOps.revolve`: it must shade
    /// as smoothly as the preview, not facet by facet.
    func testCommittedMeshShadesSmoothly() throws {
        // Section centre 11 from the axis (sketch y), radius 5: a torus.
        let axis = RevolveAxis(point: .zero, direction: SIMD2(0, 1))
        let along = SketchPlane.ground.yAxis
        for angle in [360.0, 270, -65] {
            let mesh = KernelOps.revolve(profile: circle(SIMD2(11, 0), 5), in: .ground, axis: axis, angle: angle)
            XCTAssertFalse(mesh.polygons.isEmpty)
            for polygon in mesh.polygons {
                let face = SIMD3(polygon.plane.normal.x, polygon.plane.normal.y, polygon.plane.normal.z)
                for v in polygon.vertices {
                    let p = SIMD3(v.position.x, v.position.y, v.position.z)
                    let n = SIMD3(v.normal.x, v.normal.y, v.normal.z)
                    XCTAssertGreaterThan(simd_dot(n, face), 0.98, "outward at \(angle)")
                    let radial = simd_normalize(p - simd_dot(p, along) * along)
                    let onTorus = simd_normalize(p - 11 * radial)
                    let isCap = abs(simd_dot(n, radial)) < 1e-6 && abs(simd_dot(n, along)) < 1e-6
                    if !isCap { XCTAssertGreaterThan(simd_dot(n, onTorus), 0.9999, "smooth at \(angle)") }
                }
            }
        }
    }

    func testBuildTiming() throws {
        let profile = circle(SIMD2(60, 0), 40, 200)
        let plan = try XCTUnwrap(ApproximateRevolve.plan(profile: profile, holes: [], plane: xyPlane, axis: yAxis))
        let clock = ContinuousClock()
        let runs = 20
        var tris = 0
        let time = clock.measure {
            for i in 0..<runs {
                tris += ApproximateRevolve.build(plan, angleDegrees: i.isMultiple(of: 2) ? 360 : 355)?
                    .mesh.triangleCount ?? 0
            }
        }
        print("ApproximateRevolve timing: 200-point section, build \(time / runs) per tick "
              + "(\(tris / runs) triangles)")
        XCTAssertGreaterThan(tris, 0)
    }
}
