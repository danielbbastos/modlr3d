//
//  SketchOnFaceThroughCutTests.swift
//  modlr3dTests
//
//  A Ø1 circle sketched ON the top face of a 2 mm plate and extruded −2.1
//  (Auto → subtract) must open a clean through-hole. The analytic (OCCT) cut
//  used the EXACT prism, its start cap on the sketch plane: when the picked
//  plane sits a float-rounding hair below the face, the boolean keeps a
//  sub-micron membrane — a flush disk "skin" over the hole. The cut tool now
//  overshoots its start side a little (never the requested depth).
//

import XCTest
import simd
@testable import modlr3d

final class SketchOnFaceThroughCutTests: XCTestCase {

    private let plateTop = 2.0 // 10 × 10 × 2 box on the ground: y ∈ [0, 2]

    private func evaluate(planeY: Double, distance: Double, op: BooleanIntent.Op,
                          radius: Double = 0.5) throws -> Body {
        let boxFeature = FeatureID(), cutFeature = FeatureID(), boxID = BodyID()
        let sketchID = SketchID(), circle = UUID()
        // The top face as a pick produces it: normal +Y (xAxis × yAxis).
        let plane = SketchPlane(origin: SIMD3(2, planeY, 2),
                                xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 0, -1))
        let sketch = Sketch(id: sketchID, name: "S", plane: plane,
                            entities: [.circle(id: circle, center: .zero, radius: radius)])
        let graph = FeatureGraph(nodes: [
            FeatureNode(id: boxFeature, name: "Plate",
                        kind: .primitive(spec: .box(width: 10, depth: 10, height: 2),
                                         placement: .identity),
                        outputBodyIDs: [boxID]),
            FeatureNode(id: cutFeature, name: "Extrude",
                        kind: .extrude(
                            profile: ProfileRef(sketchID: sketchID, entityIDs: [circle],
                                                holeEntityIDs: [], seedPoint: .zero),
                            plane: PlaneRef(source: .sketch(sketchID)),
                            distance: Expr(value: distance), symmetric: false,
                            boolean: BooleanIntent(
                                op: op,
                                resolvedTargets: [BodyRef(producer: boxFeature, bodyID: boxID)]),
                            extraProfiles: []),
                        outputBodyIDs: []),
        ])
        var rev: UInt64 = 0
        let result = graph.evaluate(sketches: [sketch], planes: [], naming: SignatureNaming(),
                                    nextRevision: { rev += 1; return rev })
        XCTAssertTrue(result.errors.isEmpty, "\(result.errors)")
        return try XCTUnwrap(result.bodies.first { $0.id == boxID })
    }

    /// Render triangles lying flat on y = `y` whose centroid is inside the hole.
    private func flatTrianglesInsideHole(_ body: Body, y: Double, centre: SIMD2<Double>,
                                         radius: Double) -> Int {
        let render = body.render
        var count = 0
        for t in 0..<render.triangleCount {
            let p = (0..<3).map { render.positions[Int(render.indices[t * 3 + $0])] }
            guard p.allSatisfy({ abs(Double($0.y) - y) < 1e-3 }) else { continue }
            let c = (p[0] + p[1] + p[2]) / 3
            if simd_length(SIMD2(Double(c.x), Double(c.z)) - centre) < radius * 0.9 { count += 1 }
        }
        return count
    }

    private func assertThroughHole(planeY: Double, file: StaticString = #filePath, line: UInt = #line) throws {
        let body = try evaluate(planeY: planeY, distance: -2.1, op: .subtract)
        XCTAssertNotNil(body.brep, "the cut stays analytic", file: file, line: line)
        let want = 10 * 10 * 2 - Double.pi * 0.25 * 2
        XCTAssertEqual(MeasureKit.volume(of: body), want, accuracy: 1e-3, file: file, line: line)
        XCTAssertEqual(flatTrianglesInsideHole(body, y: plateTop, centre: SIMD2(2, 2), radius: 0.5), 0,
                       "no skin left over the hole on the top face", file: file, line: line)
        XCTAssertEqual(flatTrianglesInsideHole(body, y: plateTop - 1, centre: SIMD2(2, 2), radius: 0.5), 0,
                       "open at the bottom too", file: file, line: line)
    }

    func testThroughCutFromExactTopFacePlane() throws {
        try assertThroughHole(planeY: plateTop)
    }

    /// The pick's plane origin carries float rounding: a hair below the face.
    func testThroughCutFromPlaneJustBelowTopFace() throws {
        try assertThroughHole(planeY: plateTop - 2e-7)
        try assertThroughHole(planeY: plateTop - 5e-6)
    }

    func testThroughCutFromPlaneJustAboveTopFace() throws {
        try assertThroughHole(planeY: plateTop + 2e-7)
    }

    /// The overshoot is on the start side only: a blind −1 cut is exactly 1 deep.
    func testBlindCutKeepsExactDepth() throws {
        let body = try evaluate(planeY: plateTop, distance: -1, op: .subtract)
        let want = 200 - Double.pi * 0.25 * 1
        XCTAssertEqual(MeasureKit.volume(of: body), want, accuracy: 1e-6)
        XCTAssertGreaterThan(flatTrianglesInsideHole(body, y: plateTop - 1, centre: SIMD2(2, 2), radius: 0.5), 0,
                             "the pocket floor sits exactly 1 below the top")
    }

    /// A union boss from the face is unchanged by the cut fix.
    func testUnionBossKeepsExactDimensions() throws {
        let body = try evaluate(planeY: plateTop, distance: 3, op: .union)
        let want = 200 + Double.pi * 0.25 * 3
        XCTAssertEqual(MeasureKit.volume(of: body), want, accuracy: 1e-6)
        let maxY = body.render.positions.map { Double($0.y) }.max() ?? 0
        XCTAssertEqual(maxY, plateTop + 3, accuracy: 1e-5)
    }

    /// The shared kernel z-span helper: only the start side moves, only for cuts.
    func testCutZRangeOvershootsStartSideOnly() {
        let down = OCCTKernel.extrudeZRange(distance: -2.1, symmetric: false, cut: true)
        XCTAssertEqual(down.zMin, -2.1)
        XCTAssertGreaterThan(down.zMax, 0)
        let up = OCCTKernel.extrudeZRange(distance: 3, symmetric: false, cut: true)
        XCTAssertEqual(up.zMax, 3)
        XCTAssertLessThan(up.zMin, 0)
        let plain = OCCTKernel.extrudeZRange(distance: -2.1, symmetric: false)
        XCTAssertEqual(plain.zMax, 0)
        let sym = OCCTKernel.extrudeZRange(distance: 2, symmetric: true, cut: true)
        XCTAssertEqual(sym.zMin, -2); XCTAssertEqual(sym.zMax, 2)
    }
}
