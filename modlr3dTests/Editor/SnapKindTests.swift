//
//  SnapKindTests.swift
//  modlr3dTests
//
//  Named snaps. The app tells you WHICH snap caught the pointer while you
//  draw, so the tests pin the two things that makes possible: the snap knows
//  what it latched onto, and when several are in range the one a user would
//  expect wins.
//

import XCTest
import simd
@testable import modlr3d

final class SnapKindTests: XCTestCase {

    private func sketch(_ entities: [SketchEntity]) -> Sketch {
        Sketch(plane: .ground, entities: entities)
    }

    private let line = SketchEntity.line(
        id: UUID(), a: SIMD2(0, 0), b: SIMD2(10, 0))

    func testAcquisitionRadiusIsStableAcrossZoomAndGuidepointCategories() {
        for scale in [0.001, 0.01, 0.1, 1.0] {
            let endpoint = SIMD2<Double>(0, 0)
            let entity = SketchEntity.line(id: UUID(), a: endpoint, b: SIMD2(100 * scale, 0))
            let options = SnapOptions(grid: false, sketchGuidepoints: true, faceGuidepoints: false)
            let tolerance = SnapEngine.screenPointTolerance(worldUnitsPerPoint: scale)
            XCTAssertEqual(SnapEngine.snap(SIMD2(0, 5 * scale), in: sketch([entity]),
                options: options, tolerance: tolerance).kind, .endpoint)
            XCTAssertEqual(SnapEngine.snap(SIMD2(0, 20 * scale), in: sketch([entity]),
                options: options, tolerance: tolerance).kind, .free)
            XCTAssertEqual(SnapEngine.snap(SIMD2(50 * scale, 5 * scale), in: sketch([entity]),
                options: options, tolerance: tolerance).kind, .midpoint)
            let off = SnapOptions(grid: false, sketchGuidepoints: false, faceGuidepoints: false)
            XCTAssertEqual(SnapEngine.snap(SIMD2(0, 5 * scale), in: sketch([entity]),
                options: off, tolerance: tolerance).point, SIMD2(0, 5 * scale))
        }
    }

    // MARK: What the snap latched onto

    func testAnEndpointSnapIsNamedAsOne() {
        let result = SnapEngine.snap(SIMD2(10.05, 0.05), in: sketch([line]))
        XCTAssertEqual(result.kind, .endpoint)
        XCTAssertEqual(result.point, SIMD2(10, 0))
        XCTAssertTrue(result.snappedToPoint)
    }

    func testAMidpointSnapIsNamedAsOne() {
        let result = SnapEngine.snap(SIMD2(5.05, 0.05), in: sketch([line]))
        XCTAssertEqual(result.kind, .midpoint)
        XCTAssertEqual(result.point, SIMD2(5, 0))
    }

    func testACircleCentreSnapIsNamedAsOne() {
        let circle = SketchEntity.circle(id: UUID(), center: SIMD2(3, 4), radius: 2)
        let result = SnapEngine.snap(SIMD2(3.05, 4.05), in: sketch([circle]))
        XCTAssertEqual(result.kind, .center)
        XCTAssertEqual(result.point, SIMD2(3, 4))
    }

    func testFallingBackToTheGridIsNotAPointSnap() {
        let result = SnapEngine.snap(SIMD2(7.3, 9.1), in: sketch([line]))
        XCTAssertEqual(result.kind, .grid)
        XCTAssertFalse(result.snappedToPoint)
    }

    // MARK: Priority when several are in range

    func testAnEndpointBeatsAMidpointInRange() {
        // A very short line: its midpoint and endpoint are both within the
        // tolerance of the same probe. The endpoint is the harder commitment.
        let short = SketchEntity.line(id: UUID(), a: SIMD2(0, 0), b: SIMD2(0.4, 0))
        let result = SnapEngine.snap(SIMD2(0.12, 0), in: sketch([short]))
        XCTAssertEqual(result.kind, .endpoint)
        XCTAssertEqual(result.point, SIMD2(0, 0))
    }

    func testAMidpointBeatsACentreInRange() {
        // Rect edge midpoint at (5, 0) and… place a circle centre just inside
        // tolerance of the same probe.
        let rect = SketchEntity.rect(id: UUID(), min: SIMD2(0, 0), max: SIMD2(10, 6))
        let circle = SketchEntity.circle(id: UUID(), center: SIMD2(5.2, 0), radius: 1)
        let result = SnapEngine.snap(SIMD2(5.1, 0), in: sketch([rect, circle]))
        XCTAssertEqual(result.kind, .midpoint,
                       "a midpoint is a stronger intent than a centre")
    }

    func testTheNearerOfTwoEqualRankSnapsWins() {
        let a = SketchEntity.line(id: UUID(), a: SIMD2(0, 0), b: SIMD2(10, 0))
        let b = SketchEntity.line(id: UUID(), a: SIMD2(0.3, 0), b: SIMD2(10, 5))
        let result = SnapEngine.snap(SIMD2(0.05, 0), in: sketch([a, b]))
        XCTAssertEqual(result.point, SIMD2(0, 0))
    }

    // MARK: Rectangle gains edge midpoints

    func testRectangleEdgeMidpointsAreSnappable() {
        let rect = SketchEntity.rect(id: UUID(), min: SIMD2(0, 0), max: SIMD2(10, 6))
        let bottom = SnapEngine.snap(SIMD2(5.05, 0.02), in: sketch([rect]))
        XCTAssertEqual(bottom.kind, .midpoint)
        XCTAssertEqual(bottom.point, SIMD2(5, 0))

        let left = SnapEngine.snap(SIMD2(0.02, 3.05), in: sketch([rect]))
        XCTAssertEqual(left.kind, .midpoint)
        XCTAssertEqual(left.point, SIMD2(0, 3))
    }

    func testRectangleCornersAreEndpoints() {
        let rect = SketchEntity.rect(id: UUID(), min: SIMD2(0, 0), max: SIMD2(10, 6))
        for corner in [SIMD2<Double>(0, 0), SIMD2(10, 0), SIMD2(10, 6), SIMD2(0, 6)] {
            let result = SnapEngine.snap(corner + SIMD2(0.02, 0.02), in: sketch([rect]))
            XCTAssertEqual(result.kind, .endpoint, "corner \(corner)")
            XCTAssertEqual(result.point, corner)
        }
    }

    func testRectangleCentreIsSnappable() {
        let rect = SketchEntity.rect(id: UUID(), min: SIMD2(0, 0), max: SIMD2(10, 6))
        let result = SnapEngine.snap(SIMD2(5.02, 3.02), in: sketch([rect]))
        XCTAssertEqual(result.kind, .center)
        XCTAssertEqual(result.point, SIMD2(5, 3))
    }

    func testArcMidpointIsSnappable() {
        let arc = SketchEntity.arc(id: UUID(), center: .zero, radius: 10,
                                   startAngle: 0, endAngle: .pi / 2)
        let mid = SIMD2(10 * cos(Double.pi / 4), 10 * sin(Double.pi / 4))
        let result = SnapEngine.snap(mid + SIMD2(0.02, 0.02), in: sketch([arc]))
        XCTAssertEqual(result.kind, .midpoint)
    }

    // MARK: Labels

    func testOnlyMeaningfulSnapsAreNamed() {
        XCTAssertEqual(SnapKind.endpoint.label, "Endpoint")
        XCTAssertEqual(SnapKind.midpoint.label, "Midpoint")
        XCTAssertEqual(SnapKind.center.label, "Center")
        XCTAssertNil(SnapKind.grid.label, "the grid is always on — naming it is noise")
        XCTAssertNil(SnapKind.free.label)
    }

    func testEveryNamedKindIsAPointSnap() {
        for kind in SnapKind.allCases where kind.label != nil {
            XCTAssertTrue(SnapResult(point: .zero, kind: kind).snappedToPoint,
                          "\(kind) is named, so it must count as a point snap")
        }
    }

    /// Drawing snaps to the grid size on screen, not a fixed 0.5 mm.
    func testGridSnapFollowsTheGridSize() {
        var coarse = SnapOptions(sketchGuidepoints: false, faceGuidepoints: false, distantEdges: false)
        coarse.gridSpacing = 10
        let far = SnapEngine.snap(SIMD2(37.3, 12.8), in: nil, options: coarse)
        XCTAssertEqual(far.kind, .grid)
        XCTAssertEqual(far.point, SIMD2(40, 10), "10 mm grid → whole 10 mm steps")

        var fine = coarse
        fine.gridSpacing = 0.05
        let near = SnapEngine.snap(SIMD2(1.234, 0.871), in: nil, options: fine)
        XCTAssertEqual(near.point.x, 1.25, accuracy: 1e-12)
        XCTAssertEqual(near.point.y, 0.85, accuracy: 1e-12)

        // Sliding along an edge steps from the nearer corner in grid steps.
        let onEdge = SnapEngine.gridAlongEdge(SIMD2(23, 0), SIMD2(0, 0), SIMD2(100, 0), step: 10)
        XCTAssertEqual(onEdge.x, 20, accuracy: 1e-12)
    }

    // MARK: - Where the axes meet

    func testTheOriginSnapsInAnEmptySketch() {
        var options = SnapOptions()
        options.origin = .zero
        let near = SnapEngine.snap(SIMD2(0.2, -0.15), in: nil, options: options, tolerance: 0.35)
        XCTAssertEqual(near.kind, .origin)
        XCTAssertEqual(near.point, .zero)
        let far = SnapEngine.snap(SIMD2(3.1, 0), in: nil, options: options, tolerance: 0.35)
        XCTAssertEqual(far.kind, .grid)
        options.grid = false
        options.sketchGuidepoints = false
        XCTAssertEqual(SnapEngine.snap(SIMD2(0.2, 0), in: nil, options: options, tolerance: 0.35).kind, .origin,
                       "with every other snap off")
    }

    func testTheNearerOfAnEndpointAndTheOriginWins() {
        var options = SnapOptions()
        options.origin = .zero
        let sketch = Sketch(name: "S", plane: .ground, entities: [
            .line(id: UUID(), a: SIMD2(0.3, 0), b: SIMD2(5, 0))])
        XCTAssertEqual(SnapEngine.snap(SIMD2(0.05, 0), in: sketch, options: options, tolerance: 0.35).kind, .origin)
        XCTAssertEqual(SnapEngine.snap(SIMD2(0.28, 0), in: sketch, options: options, tolerance: 0.35).kind, .endpoint)
    }

    func testRectanglesStartFromTheCenterByDefault() {
        XCTAssertEqual(RectangleType.allCases, [.center, .diagonal, .threePoint])
    }
}
