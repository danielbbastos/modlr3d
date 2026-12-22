//
//  RevolveAxisPickerTests.swift
//  modlr3dTests
//
//  Which line a tap picks as Revolve's axis: each candidate kind, their
//  priority, lines outside the sketch plane, a miss, and body edges hidden
//  behind a nearer surface.
//

import XCTest
import simd
@testable import modlr3d

final class RevolveAxisPickerTests: XCTestCase {

    /// The XY plane through the origin (normal +Z); taps come from +Z.
    private let plane = SketchPlane(origin: .zero, xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0))

    private func tap(_ x: Double, _ y: Double, candidates: [RevolveAxisPicker.Candidate],
                     occlusion: Double? = nil) -> RevolveAxisPicker.Outcome {
        RevolveAxisPicker.pick(rayOrigin: SIMD3(x, y, 10), rayDirection: SIMD3(0, 0, -1),
                               candidates: candidates, plane: plane, tolerance: 0.5,
                               occlusionDepth: occlusion)
    }

    private func vertical(_ kind: RevolveAxisPicker.Kind, x: Double, z: Double = 0) -> RevolveAxisPicker.Candidate {
        .init(kind: kind, start: SIMD3(x, -10, z), end: SIMD3(x, 10, z))
    }

    private func picked(_ outcome: RevolveAxisPicker.Outcome) -> RevolveAxisPicker.Candidate? {
        if case .picked(let c) = outcome { return c }
        return nil
    }

    func testEachKindCanBePicked() {
        for kind in [RevolveAxisPicker.Kind.constructionAxis, .constructionLine, .sketchLine, .bodyEdge] {
            XCTAssertEqual(picked(tap(5.2, 0, candidates: [vertical(kind, x: 5)]))?.kind, kind)
        }
        let world = tap(0.1, 3, candidates: RevolveAxisPicker.worldAxes)
        XCTAssertEqual(picked(world)?.kind, .worldAxis)
        XCTAssertEqual(picked(world)?.label, "Y", "the world Y axis, unbounded")
        XCTAssertEqual(picked(tap(40, 0.2, candidates: RevolveAxisPicker.worldAxes))?.label, "X",
                       "far along an unbounded axis")
    }

    func testPriorityBeatsDistance() {
        let all = [vertical(.worldAxis, x: 5.0), vertical(.bodyEdge, x: 5.1),
                   vertical(.sketchLine, x: 5.2), vertical(.constructionLine, x: 5.3),
                   vertical(.constructionAxis, x: 5.4)]
        XCTAssertEqual(picked(tap(5.0, 0, candidates: all))?.kind, .constructionAxis)
        XCTAssertEqual(picked(tap(5.0, 0, candidates: Array(all.prefix(4))))?.kind, .constructionLine)
        XCTAssertEqual(picked(tap(5.0, 0, candidates: Array(all.prefix(3))))?.kind, .sketchLine)
        XCTAssertEqual(picked(tap(5.0, 0, candidates: Array(all.prefix(2))))?.kind, .bodyEdge)
        // Within one kind, the nearer wins.
        let two = [vertical(.sketchLine, x: 5.3), vertical(.sketchLine, x: 5.1)]
        XCTAssertEqual(picked(tap(5.0, 0, candidates: two))?.start.x ?? 0, 5.1, accuracy: 1e-12)
    }

    func testALineOutOfThePlaneIsRefusedButAnInPlaneOneStillWins() {
        // Along the tap ray itself: distance 0, but square to the plane.
        let skew = RevolveAxisPicker.Candidate(kind: .constructionAxis, start: SIMD3(2, 2, -5), end: SIMD3(2, 2, 5))
        XCTAssertEqual(tap(2, 2, candidates: [skew]), .notInPlane)
        // Parallel to the plane but off it.
        let lifted = vertical(.constructionAxis, x: 2, z: 3)
        XCTAssertEqual(tap(2, 0, candidates: [lifted]), .notInPlane)
        // Out-of-plane hits don't block a usable one of lower priority.
        XCTAssertEqual(picked(tap(2, 0, candidates: [lifted, vertical(.sketchLine, x: 2.1)]))?.kind, .sketchLine)
    }

    func testAMissPicksNothing() {
        XCTAssertEqual(tap(20, 0, candidates: [vertical(.sketchLine, x: 5)]), .miss)
        XCTAssertEqual(tap(5, 30, candidates: [vertical(.sketchLine, x: 5)]), .miss, "past the segment's end")
    }

    func testABodyEdgeBehindANearerSurfaceIsNotHit() {
        let edge = vertical(.bodyEdge, x: 5)
        // The edge is 10 along the ray; a face 4 along it hides it.
        XCTAssertEqual(tap(5, 0, candidates: [edge], occlusion: 4), .miss)
        XCTAssertEqual(picked(tap(5, 0, candidates: [edge], occlusion: 10))?.kind, .bodyEdge,
                       "an edge on the surface it bounds is visible")
        // Occlusion only applies to body edges.
        XCTAssertEqual(picked(tap(5, 0, candidates: [vertical(.sketchLine, x: 5)], occlusion: 4))?.kind, .sketchLine)
    }

    func testTheAxisIsSketchLocal() {
        let ground = SketchPlane.ground
        let c = RevolveAxisPicker.Candidate(kind: .worldAxis, start: .zero, end: SIMD3(0, 0, 1), bounded: false)
        XCTAssertTrue(RevolveAxisPicker.liesIn(ground, c))
        let axis = RevolveAxisPicker.axis(of: c, in: ground)
        XCTAssertEqual(axis.point, SIMD2(0, 0))
        XCTAssertEqual(axis.direction, SIMD2(0, -1), "world +Z is the ground sketch's -v")
        XCTAssertFalse(RevolveAxisPicker.liesIn(ground, RevolveAxisPicker.worldAxes[1]), "world Y stands off the ground")
    }

    func testRectangleAndPolygonSidesAreCandidatesAndCurvesAreNot() {
        let id = UUID()
        let rect = RevolveAxisPicker.straightSides(of: .rect(id: id, min: SIMD2(1, 2), max: SIMD2(4, 6)))
        XCTAssertEqual(rect.map(\.0), [SIMD2(1, 2), SIMD2(4, 2), SIMD2(4, 6), SIMD2(1, 6)])
        XCTAssertEqual(rect.map(\.1), [SIMD2(4, 2), SIMD2(4, 6), SIMD2(1, 6), SIMD2(1, 2)])
        let hexagon = RevolveAxisPicker.straightSides(
            of: .polygon(id: id, center: .zero, radius: 2, sides: 6, rotation: 0))
        XCTAssertEqual(hexagon.count, 6)
        for side in hexagon { XCTAssertEqual(simd_length(side.1 - side.0), 2, accuracy: 1e-9) }
        XCTAssertEqual(RevolveAxisPicker.straightSides(of: .line(id: id, a: .zero, b: SIMD2(1, 0))).count, 1)
        XCTAssertTrue(RevolveAxisPicker.straightSides(of: .circle(id: id, center: .zero, radius: 1)).isEmpty)
    }

    func testStraightKernelEdgesAreJoinedAndCurvedOnesDropped() {
        let f = { (x: Float, y: Float, z: Float) in SIMD3<Float>(x, y, z) }
        // Edge 1: a straight edge in two pieces; edge 2: a quarter arc.
        var segments = [f(0, 0, 0), f(1, 0, 0), f(1, 0, 0), f(3, 0, 0)]
        var ids: [UInt32] = [1, 1]
        let n = 8
        for i in 0..<n {
            let a0 = Float(i) / Float(n) * .pi / 2, a1 = Float(i + 1) / Float(n) * .pi / 2
            segments += [f(cos(a0), sin(a0), 0), f(cos(a1), sin(a1), 0)]
            ids.append(2)
        }
        var shift = matrix_identity_float4x4
        shift.columns.3 = SIMD4(0, 5, 0, 1)
        let edges = RevolveAxisPicker.straightEdges(kernelSegments: segments, kernelIDs: ids,
                                                     meshSegments: [], transform: shift)
        XCTAssertEqual(edges.count, 1)
        XCTAssertEqual(edges.first?.0 ?? .zero, SIMD3(0, 5, 0))
        XCTAssertEqual(edges.first?.1 ?? .zero, SIMD3(3, 5, 0))
        // A mesh body without kernel edges offers each feature segment.
        let mesh = RevolveAxisPicker.straightEdges(kernelSegments: nil, kernelIDs: nil,
                                                    meshSegments: [f(0, 0, 0), f(0, 1, 0)],
                                                    transform: matrix_identity_float4x4)
        XCTAssertEqual(mesh.count, 1)
    }
}
