//
//  CoilSolidTests.swift
//  modlr3dTests
//
//  Revolve with elevation (`OCCTKernel.coilSolid`): a profile in a sketch
//  plane follows an exact screw motion about an axis lying in that plane.
//  Regression suite. The oracle is Pappus for a screw: every area element moves normal to the
//  half-plane through the axis at r·dθ, so V = area · r_centroid · |angle|
//  whatever the elevation, and the end cap is the start cap turned by the
//  angle and lifted by the elevation.
//

import XCTest
import simd
@testable import modlr3d

final class CoilSolidTests: XCTestCase {

    /// Vertical sketch: (u, v) is world (u, v, 0); the axis is world +Y
    /// through the origin, which lies in the plane.
    private let plane = SketchPlane(origin: .zero, xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0))
    private let axisDirection = SIMD3<Double>(0, 1, 0)

    private struct Case {
        let name: String
        let outer: Profile
        let holes: [Profile]
        let area: Double
        let centroid: SIMD2<Double>
    }

    private func profiles(_ entities: [SketchEntity]) -> (outer: Profile, holes: [Profile])? {
        let sketch = Sketch(id: SketchID(), plane: plane, entities: entities)
        let all = ProfileDetector.detectProfiles(in: sketch)
        guard let outer = all.max(by: { abs($0.area) < abs($1.area) }) else { return nil }
        return (outer, ProfileDetector.holes(of: outer, among: all))
    }

    private func cases() throws -> [Case] {
        let circle = try XCTUnwrap(profiles([.circle(id: UUID(), center: SIMD2(10, 0), radius: 2)]))
        let rect = try XCTUnwrap(profiles([.rect(id: UUID(), min: SIMD2(8, -2), max: SIMD2(12, 3))]))
        let holed = try XCTUnwrap(profiles([
            .rect(id: UUID(), min: SIMD2(6, -4), max: SIMD2(14, 4)),
            .circle(id: UUID(), center: SIMD2(10, 0), radius: 2),
        ]))
        XCTAssertEqual(holed.holes.count, 1, "the circle must come back as a hole")
        // Half disc: a chord plus an arc segment.
        let arc = try XCTUnwrap(profiles([
            .line(id: UUID(), a: SIMD2(8, 0), b: SIMD2(12, 0)),
            .arc(id: UUID(), center: SIMD2(10, 0), radius: 2, startAngle: 0, endAngle: .pi),
        ]))
        return [
            Case(name: "circle", outer: circle.outer, holes: [], area: 4 * .pi,
                 centroid: SIMD2(10, 0)),
            Case(name: "rectangle", outer: rect.outer, holes: [], area: 20,
                 centroid: SIMD2(10, 0.5)),
            Case(name: "holed rectangle", outer: holed.outer, holes: holed.holes,
                 area: 64 - 4 * .pi, centroid: SIMD2(10, 0)),
            Case(name: "half disc", outer: arc.outer, holes: [], area: 2 * .pi,
                 centroid: SIMD2(10, 8 / (3 * .pi))),
        ]
    }

    /// Right-handed rotation of `p` about world +Y by `angle`.
    private func turned(_ p: SIMD3<Double>, by angle: Double) -> SIMD3<Double> {
        SIMD3(p.x * cos(angle) + p.z * sin(angle), p.y, -p.x * sin(angle) + p.z * cos(angle))
    }

    private func check(_ c: Case, degrees: Double, elevation: Double,
                       file: StaticString = #filePath, line: UInt = #line) {
        let angle = degrees * .pi / 180
        let label = "\(c.name) \(degrees)° elev \(elevation)"
        guard let brep = OCCTKernel.coilSolid(
            outer: c.outer, holes: c.holes, plane: plane, axisOrigin: .zero,
            axisDirection: axisDirection, angleRadians: angle, elevation: elevation) else {
            XCTFail("\(label): did not build", file: file, line: line); return
        }
        guard case .success(let valid) = OCCTKernel.ensureValid(brep) else {
            XCTFail("\(label): failed the validity check", file: file, line: line); return
        }
        let expected = c.area * c.centroid.x * abs(angle)
        let volume = OCCTKernel.volume(valid)
        XCTAssertEqual(volume, expected, accuracy: expected * 1e-3,
                       "\(label): volume \(volume) vs \(expected)", file: file, line: line)

        // Caps: the planar faces with the profile's area.
        let caps = OCCTKernel.faceInfo(valid).filter {
            if case .planar = $0.signature?.kind { return abs($0.area - c.area) < c.area * 1e-3 }
            return false
        }
        XCTAssertEqual(caps.count, 2, "\(label): two caps", file: file, line: line)
        let start3 = SIMD3(c.centroid.x, c.centroid.y, 0)
        let end3 = turned(start3, by: angle) + axisDirection * elevation
        let startNormal = SIMD3<Double>(0, 0, angle > 0 ? 1 : -1)
        let endNormal = turned(-startNormal, by: angle)
        let tol = 1e-3 * 10
        let startCap = caps.first { simd_distance($0.centroid, start3) < tol }
        let endCap = caps.first { simd_distance($0.centroid, end3) < tol }
        XCTAssertNotNil(startCap, "\(label): start cap at \(start3); caps \(caps.map(\.centroid))",
                        file: file, line: line)
        XCTAssertNotNil(endCap, "\(label): end cap at \(end3); caps \(caps.map(\.centroid))",
                        file: file, line: line)
        if let s = startCap {
            XCTAssertGreaterThan(simd_dot(s.normal, startNormal), 1 - 1e-6, "\(label): start normal \(s.normal)",
                                 file: file, line: line)
        }
        if let e = endCap {
            XCTAssertGreaterThan(simd_dot(e.normal, endNormal), 1 - 1e-6, "\(label): end normal \(e.normal)",
                                 file: file, line: line)
        }
    }

    /// Every profile, angle, and sign combination. Pitch per turn 12 mm
    /// (taller than every profile, so turns never overlap); the 30° case is
    /// steep: 40 mm of lift, several times the profile size.
    func testCoilMatchesTheScrewOracle() throws {
        for c in try cases() {
            for degrees in [30.0, 360, 515, 1800] {
                let lift = degrees == 30 ? 40 : 12 * degrees / 360
                for angleSign in [1.0, -1.0] {
                    for liftSign in [1.0, -1.0] {
                        check(c, degrees: angleSign * degrees, elevation: liftSign * lift)
                    }
                }
            }
        }
    }

    /// Up to the most turns a revolve may make (`RevolveValidity.maxDegrees`).
    /// OCCT approximates along the helix with 30 spans by default, about one a
    /// turn, and past that built a "valid" solid with whole turns missing.
    func testLongCoilsKeepEveryTurn() throws {
        for c in try cases() {
            // Each hole is a boolean cut that takes seconds at this length.
            for turns in c.holes.isEmpty ? [50.0, 100] : [50] {
                check(c, degrees: turns * 360, elevation: turns * 12)
            }
        }
    }

    func testCoilRecordsHistoryForWallsAndCaps() throws {
        let c = try cases()[1]
        let history = OCCTShapeHistory()
        let brep = try XCTUnwrap(OCCTKernel.coilSolid(
            outer: c.outer, holes: [], plane: plane, axisOrigin: .zero,
            axisDirection: axisDirection, angleRadians: 3 * .pi, elevation: 18, history: history))
        let rows: [Int32] = history.rows.withUnsafeBytes { Array($0.bindMemory(to: Int32.self)) }
        var caps = Set<Int32>(), walls = Set<Int32>()
        for r in stride(from: 0, to: rows.count, by: 5) {
            if rows[r + 2] == 0 { caps.insert(rows[r + 3]) } else { walls.insert(rows[r + 3]) }
        }
        XCTAssertEqual(caps, [1, 2], "both caps named")
        XCTAssertEqual(walls, [1, 2, 3, 4], "a wall per rectangle edge")
        XCTAssertEqual(OCCTKernel.faceInfo(brep).count, 6)
    }

    func testZeroElevationIsAPlainRevolveAndRefusesPastOneTurn() throws {
        let c = try cases()[0]
        let quarter = try XCTUnwrap(OCCTKernel.coilSolid(
            outer: c.outer, holes: [], plane: plane, axisOrigin: .zero,
            axisDirection: axisDirection, angleRadians: .pi / 2, elevation: 0))
        XCTAssertEqual(OCCTKernel.volume(quarter), c.area * 10 * .pi / 2, accuracy: 1e-3)
        XCTAssertNil(OCCTKernel.coilSolid(
            outer: c.outer, holes: [], plane: plane, axisOrigin: .zero,
            axisDirection: axisDirection, angleRadians: 3 * .pi, elevation: 0))
    }

    func testAnAxisOutsideTheProfilePlaneIsRefused() throws {
        let c = try cases()[0]
        XCTAssertNil(OCCTKernel.coilSolid(
            outer: c.outer, holes: [], plane: plane, axisOrigin: SIMD3(0, 0, 1),
            axisDirection: axisDirection, angleRadians: .pi, elevation: 10))
        XCTAssertNil(OCCTKernel.coilSolid(
            outer: c.outer, holes: [], plane: plane, axisOrigin: .zero,
            axisDirection: SIMD3(0, 0, 1), angleRadians: .pi, elevation: 10))
    }

    /// A negative revolve angle is the same solid as the positive angle
    /// about the reversed axis, with positive volume.
    func testNegativeRevolveAngleTurnsTheOtherWay() throws {
        let c = try cases()[1]
        let negative = try XCTUnwrap(OCCTKernel.revolveSolid(
            outer: c.outer, holes: [], plane: plane, axisOrigin: .zero,
            axisDirection: axisDirection, angleRadians: -.pi / 2))
        let reversed = try XCTUnwrap(OCCTKernel.revolveSolid(
            outer: c.outer, holes: [], plane: plane, axisOrigin: .zero,
            axisDirection: -axisDirection, angleRadians: .pi / 2))
        let expected = 20 * 10 * Double.pi / 2
        XCTAssertEqual(OCCTKernel.volume(negative), expected, accuracy: expected * 1e-6)
        XCTAssertEqual(OCCTKernel.volume(reversed), expected, accuracy: expected * 1e-6)
        guard case .success = OCCTKernel.ensureValid(negative) else { return XCTFail("invalid") }
        let key: (OCCTKernel.KernelFaceInfo) -> [Double] = { f in
            [f.centroid.x, f.centroid.y, f.centroid.z].map { ($0 * 1000).rounded() / 1000 }
        }
        let a = OCCTKernel.faceInfo(negative).map(key).sorted { $0.lexicographicallyPrecedes($1) }
        let b = OCCTKernel.faceInfo(reversed).map(key).sorted { $0.lexicographicallyPrecedes($1) }
        XCTAssertEqual(a, b, "same faces in the same places")
        // Turned towards +Z: (10, ·, 0) goes to (0, ·, +10) under -90° about +Y.
        XCTAssertTrue(OCCTKernel.faceInfo(negative).contains {
            simd_distance($0.centroid, SIMD3(0, 0.5, 10)) < 1e-3 })
    }

    func testATouchingAxisProfileIsRefused() throws {
        // Rectangle with one edge on the axis.
        let touching = try XCTUnwrap(profiles([.rect(id: UUID(), min: SIMD2(0, -2), max: SIMD2(4, 2))]))
        XCTAssertNil(OCCTKernel.coilSolid(outer: touching.outer, holes: [], plane: plane,
                                          axisOrigin: .zero, axisDirection: axisDirection,
                                          angleRadians: 4 * .pi, elevation: 20),
                     "a profile touching the axis builds an invalid solid: refused")
    }

    /// The kernel builds a coil that runs into itself (5 mm tall section,
    /// 2 mm pitch) without complaint. This is why `RevolveValidity` guards
    /// every caller before the kernel is reached.
    func testTheKernelAcceptsAnOverlappingCoil() throws {
        let c = try cases()[1]
        XCTAssertNotNil(OCCTKernel.coilSolid(outer: c.outer, holes: [], plane: plane,
                                             axisOrigin: .zero, axisDirection: axisDirection,
                                             angleRadians: 4 * .pi, elevation: 4),
                        "if this starts failing, the kernel learned to refuse overlap itself")
    }

    func testCoilSurvivesAStepRoundTrip() throws {
        let c = try cases()[1]
        let h = try XCTUnwrap(OCCTKernel.coilSolid(outer: c.outer, holes: [], plane: plane,
                                                  axisOrigin: .zero, axisDirection: axisDirection,
                                                  angleRadians: 515 * .pi / 180, elevation: 17))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("coil-\(UUID()).step")
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertTrue(OCCTKernel.writeSTEP([h], to: url))
        let back = OCCTKernel.readSTEP(from: url)
        XCTAssertEqual(back.count, 1)
        if let b = back.first {
            XCTAssertEqual(OCCTKernel.volume(b), OCCTKernel.volume(h), accuracy: OCCTKernel.volume(h) * 1e-4)
        }
    }

    /// With a hole, each hole's cut replaces the caps and adds the hole's
    /// wall; the history must follow both, so every face is named once.
    func testHoledCoilHistoryNamesCapsOuterWallsAndHoleWall() throws {
        let c = try cases()[2]
        let history = OCCTShapeHistory()
        let brep = try XCTUnwrap(OCCTKernel.coilSolid(
            outer: c.outer, holes: c.holes, plane: plane, axisOrigin: .zero,
            axisDirection: axisDirection, angleRadians: 3 * .pi, elevation: 18, history: history))
        let rows: [Int32] = history.rows.withUnsafeBytes { Array($0.bindMemory(to: Int32.self)) }
        var caps = Set<Int32>(), outerWalls = Set<Int32>(), holeWalls = Set<Int32>()
        var namesPerFace: [Int32: Set<[Int32]>] = [:]
        for r in stride(from: 0, to: rows.count, by: 5) {
            let (face, ordinal, kind, sub) = (rows[r], rows[r + 1], rows[r + 2], rows[r + 3])
            namesPerFace[face, default: []].insert([ordinal, kind, sub])
            if kind == 0 { caps.insert(sub) } else if ordinal == 0 { outerWalls.insert(sub) } else {
                XCTAssertEqual(ordinal, 1, "the one hole is ordinal 1")
                holeWalls.insert(sub)
            }
        }
        XCTAssertEqual(caps, [1, 2], "both caps named")
        XCTAssertEqual(outerWalls, [1, 2, 3, 4], "a wall per rectangle edge")
        XCTAssertEqual(holeWalls.count, 1, "the circle's wall")
        let faceCount = OCCTKernel.faceInfo(brep).count
        XCTAssertEqual(namesPerFace.count, faceCount, "every face named")
        XCTAssertTrue(namesPerFace.values.allSatisfy { $0.count == 1 }, "no face carries two names")

        // And through the naming layer that reads the rows.
        let names = ElementNaming.extrudeNames(creator: FeatureID(), ancestry: ShapeAncestry(history),
                                               outer: c.outer, holes: c.holes)
        XCTAssertEqual(names.count, faceCount, "every kernel face gets a name")
        XCTAssertEqual(Set(names.values).count, faceCount, "no two faces share a name")
    }
}
