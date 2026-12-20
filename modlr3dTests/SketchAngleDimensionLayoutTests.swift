import XCTest
@testable import modlr3d

final class SketchAngleDimensionLayoutTests: XCTestCase {
    private let safeBounds = CGRect(x: 96, y: 140, width: 800, height: 600)

    func testIntersectingPerpendicularLinesNoExtensions() throws {
        let layout = try XCTUnwrap(SketchAngleDimensionLayout.make(
            line1: (start: CGPoint(x: 200, y: 400), end: CGPoint(x: 400, y: 400)),
            line2: (start: CGPoint(x: 300, y: 300), end: CGPoint(x: 300, y: 500)),
            safeBounds: safeBounds,
            arcRadius: 40
        ))
        XCTAssertEqual(layout.intersection.x, 300, accuracy: 1e-3)
        XCTAssertEqual(layout.intersection.y, 400, accuracy: 1e-3)
        XCTAssertFalse(layout.isClamped)
        XCTAssertTrue(layout.extensions.isEmpty)
        XCTAssertEqual(layout.angleRadians, .pi / 2, accuracy: 1e-3)
        XCTAssertGreaterThanOrEqual(layout.arcPoints.count, 5)
        for point in layout.arcPoints {
            XCTAssertEqual(hypot(point.x - 300, point.y - 400), 40, accuracy: 1e-3)
        }
    }

    func testNonIntersectingSegmentsProduceExtensionPreviews() throws {
        let layout = try XCTUnwrap(SketchAngleDimensionLayout.make(
            line1: (start: CGPoint(x: 200, y: 400), end: CGPoint(x: 300, y: 400)),
            line2: (start: CGPoint(x: 400, y: 200), end: CGPoint(x: 400, y: 300)),
            safeBounds: safeBounds,
            arcRadius: 36,
            extensionBeyond: 20
        ))
        XCTAssertEqual(layout.intersection.x, 400, accuracy: 1e-3)
        XCTAssertEqual(layout.intersection.y, 400, accuracy: 1e-3)
        XCTAssertEqual(layout.extensions.count, 2)
        // Line 1 extends past x = 400 to x = 420; line 2 extends past y = 400 to y = 420.
        XCTAssertEqual(layout.extensions[0].start, CGPoint(x: 300, y: 400))
        XCTAssertEqual(layout.extensions[0].end.x, 420, accuracy: 1e-3)
        XCTAssertEqual(layout.extensions[1].start, CGPoint(x: 400, y: 300))
        XCTAssertEqual(layout.extensions[1].end.y, 420, accuracy: 1e-3)
    }

    func testOffscreenIntersectionClampsArcAndLabelInsideSafeBounds() throws {
        let layout = try XCTUnwrap(SketchAngleDimensionLayout.make(
            line1: (start: CGPoint(x: 200, y: 400), end: CGPoint(x: 500, y: 400)),
            line2: (start: CGPoint(x: 200, y: 200), end: CGPoint(x: 500, y: 250)),
            safeBounds: safeBounds,
            arcRadius: 40,
            labelOffset: 20
        ))
        XCTAssertGreaterThan(layout.intersection.x, safeBounds.maxX)
        XCTAssertTrue(layout.isClamped)
        XCTAssertTrue(safeBounds.contains(layout.arcCenter))
        XCTAssertTrue(safeBounds.contains(layout.labelAnchor))
        XCTAssertLessThanOrEqual(layout.angleRadians, .pi / 2 + 1e-3)
    }

    func testObtuseSegmentOrientationUsesSmallestAngle() throws {
        let layout = try XCTUnwrap(SketchAngleDimensionLayout.make(
            line1: (start: CGPoint(x: 300, y: 400), end: CGPoint(x: 500, y: 400)),
            line2: (start: CGPoint(x: 300, y: 400), end: CGPoint(x: 200, y: 400 - 100 * sqrt(3))),
            safeBounds: safeBounds
        ))
        XCTAssertEqual(layout.angleRadians, .pi / 3, accuracy: 1e-3)
    }

    func testParallelLinesReturnNil() {
        XCTAssertNil(SketchAngleDimensionLayout.make(
            line1: (start: CGPoint(x: 100, y: 200), end: CGPoint(x: 400, y: 200)),
            line2: (start: CGPoint(x: 100, y: 300), end: CGPoint(x: 400, y: 300)),
            safeBounds: safeBounds
        ))
    }
}
