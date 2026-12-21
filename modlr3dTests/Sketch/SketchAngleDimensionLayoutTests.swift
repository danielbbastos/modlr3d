import XCTest
import simd
@testable import modlr3d

final class SketchAngleDimensionLayoutTests: XCTestCase {
    private let safeBounds = CGRect(x: 96, y: 140, width: 800, height: 600)

    func testIntersectingPerpendicularLinesInPlaneNoExtensions() throws {
        let layout = try XCTUnwrap(SketchAngleDimensionLayout.makePlane(
            line1: (start: SIMD2<Double>(-10, 0), end: SIMD2<Double>(10, 0)),
            line2: (start: SIMD2<Double>(0, -10), end: SIMD2<Double>(0, 10)),
            arcRadius: 4
        ))
        XCTAssertEqual(layout.intersection.x, 0, accuracy: 1e-6)
        XCTAssertEqual(layout.intersection.y, 0, accuracy: 1e-6)
        XCTAssertTrue(layout.extensions.isEmpty)
        XCTAssertTrue(layout.isRightAngle)
        XCTAssertEqual(layout.angleRadians, .pi / 2, accuracy: 1e-6)
        XCTAssertEqual(layout.arcPoints.count, 3, "Right angles must render as a 3-point L-shape")
        XCTAssertEqual(simd_distance(layout.arcPoints[1], layout.intersection), 4 * sqrt(2), accuracy: 1e-6)
    }

    func testNonIntersectingSegmentsProducePlaneExtensions() throws {
        let layout = try XCTUnwrap(SketchAngleDimensionLayout.makePlane(
            line1: (start: SIMD2<Double>(0, 0), end: SIMD2<Double>(10, 0)),
            line2: (start: SIMD2<Double>(20, -20), end: SIMD2<Double>(20, -10)),
            arcRadius: 4,
            extensionBeyond: 2
        ))
        XCTAssertEqual(layout.intersection.x, 20, accuracy: 1e-6)
        XCTAssertEqual(layout.intersection.y, 0, accuracy: 1e-6)
        XCTAssertEqual(layout.extensions.count, 2)
        // Line 1 extends past x = 20 to x = 22; line 2 extends past y = 0 to y = 2.
        XCTAssertEqual(layout.extensions[0].start.x, 10, accuracy: 1e-6)
        XCTAssertEqual(layout.extensions[0].end.x, 22, accuracy: 1e-6)
        XCTAssertEqual(layout.extensions[1].start.y, -10, accuracy: 1e-6)
        XCTAssertEqual(layout.extensions[1].end.y, 2, accuracy: 1e-6)
    }

    func testObtuseSegmentOrientationMeasuresRealWedgeAngle() throws {
        let layout = try XCTUnwrap(SketchAngleDimensionLayout.makePlane(
            line1: (start: SIMD2<Double>(0, 0), end: SIMD2<Double>(10, 0)),
            line2: (start: SIMD2<Double>(0, 0), end: SIMD2<Double>(-5, 5 * sqrt(3))),
            arcRadius: 3
        ))
        XCTAssertFalse(layout.isRightAngle)
        XCTAssertEqual(layout.angleRadians, 2 * .pi / 3, accuracy: 1e-6)
    }

    func testParallelLinesReturnNil() {
        XCTAssertNil(SketchAngleDimensionLayout.makePlane(
            line1: (start: SIMD2<Double>(0, 0), end: SIMD2<Double>(10, 0)),
            line2: (start: SIMD2<Double>(0, 5), end: SIMD2<Double>(10, 5)),
            arcRadius: 3
        ))
    }

    func testFallbackLabelAnchorIsBetweenSegmentMidpoints() throws {
        let layout = try XCTUnwrap(SketchAngleDimensionLayout.makePlane(
            line1: (start: SIMD2<Double>(0, 0), end: SIMD2<Double>(10, 0)),
            line2: (start: SIMD2<Double>(0, 4), end: SIMD2<Double>(10, 6)),
            arcRadius: 2
        ))
        XCTAssertEqual(layout.fallbackLabelAnchor.x, 5, accuracy: 1e-6)
        XCTAssertEqual(layout.fallbackLabelAnchor.y, 2.5, accuracy: 1e-6)
    }

    func testClipSegmentTrimsOffscreenSegmentToViewport() throws {
        let rect = CGRect(x: 0, y: 0, width: 100, height: 100)
        let clipped = try XCTUnwrap(SketchAngleDimensionLayout.clipSegment(
            start: CGPoint(x: -50, y: 50),
            end: CGPoint(x: 150, y: 50),
            to: rect
        ))
        XCTAssertEqual(clipped.start.x, 0, accuracy: 1e-4)
        XCTAssertEqual(clipped.start.y, 50, accuracy: 1e-4)
        XCTAssertEqual(clipped.end.x, 100, accuracy: 1e-4)
        XCTAssertEqual(clipped.end.y, 50, accuracy: 1e-4)
    }

    func testClipSegmentCompletelyOutsideReturnsNil() {
        let rect = CGRect(x: 0, y: 0, width: 100, height: 100)
        XCTAssertNil(SketchAngleDimensionLayout.clipSegment(
            start: CGPoint(x: 120, y: 20),
            end: CGPoint(x: 200, y: 80),
            to: rect
        ))
    }

    func testClampKeepsBadgeInsideSafeBounds() {
        let clamped = SketchAngleDimensionLayout.clamp(
            CGPoint(x: 2000, y: -50),
            to: safeBounds,
            inset: 24
        )
        XCTAssertTrue(safeBounds.contains(clamped))
        XCTAssertEqual(clamped.x, safeBounds.maxX - 24, accuracy: 1e-4)
        XCTAssertEqual(clamped.y, safeBounds.minY + 24, accuracy: 1e-4)
    }

    func testLineOffsetPositionOffsetsPerpendicularlyAndClearsAvoidRect() {
        let anchor = CGPoint(x: 100, y: 100)
        let lineStart = CGPoint(x: 0, y: 100)
        let lineEnd = CGPoint(x: 200, y: 100)

        let unblocked = SketchConstraintOverlay.lineOffsetPosition(
            anchor: anchor,
            lineStart: lineStart,
            lineEnd: lineEnd,
            kind: .horizontal,
            slotOffset: 0,
            avoid: []
        )
        XCTAssertEqual(unblocked.x, anchor.x, accuracy: 1e-4)
        XCTAssertEqual(unblocked.y, 64, accuracy: 1e-4)

        // Blocking the preferred side flips the badge to the opposite side of the line.
        let preferredSideRect = CGRect(x: 75, y: 45, width: 50, height: 40)
        let flipped = SketchConstraintOverlay.lineOffsetPosition(
            anchor: anchor,
            lineStart: lineStart,
            lineEnd: lineEnd,
            kind: .horizontal,
            slotOffset: 0,
            avoid: [preferredSideRect]
        )
        XCTAssertEqual(flipped.x, anchor.x, accuracy: 1e-4)
        XCTAssertEqual(flipped.y, 136, accuracy: 1e-4)
        let flippedBox = CGRect(
            x: flipped.x - SketchConstraintOverlay.badgeFootprint.width / 2,
            y: flipped.y - SketchConstraintOverlay.badgeFootprint.height / 2,
            width: SketchConstraintOverlay.badgeFootprint.width,
            height: SketchConstraintOverlay.badgeFootprint.height
        )
        XCTAssertFalse(preferredSideRect.intersects(flippedBox))

        // Blocking both sides at the anchor shifts the badge along the line tangent.
        let bothSidesRect = CGRect(x: 75, y: 45, width: 50, height: 115)
        let shifted = SketchConstraintOverlay.lineOffsetPosition(
            anchor: anchor,
            lineStart: lineStart,
            lineEnd: lineEnd,
            kind: .horizontal,
            slotOffset: 0,
            avoid: [bothSidesRect]
        )
        XCTAssertEqual(shifted.x, 144, accuracy: 1e-4)
        XCTAssertEqual(shifted.y, 64, accuracy: 1e-4)
        let shiftedBox = CGRect(
            x: shifted.x - SketchConstraintOverlay.badgeFootprint.width / 2,
            y: shifted.y - SketchConstraintOverlay.badgeFootprint.height / 2,
            width: SketchConstraintOverlay.badgeFootprint.width,
            height: SketchConstraintOverlay.badgeFootprint.height
        )
        XCTAssertFalse(bothSidesRect.intersects(shiftedBox))
    }

    func testPickFreePositionSkipsIntersectingCandidates() {
        let first = CGPoint(x: 100, y: 100)
        let second = CGPoint(x: 200, y: 100)
        let avoid = [CGRect(x: 80, y: 80, width: 40, height: 40)]

        let chosen = SketchConstraintOverlay.pickFreePosition(
            candidates: [first, second],
            avoid: avoid
        )
        XCTAssertEqual(chosen, second)

        // When every candidate intersects an avoid rect, falls back to the first candidate.
        let fallback = SketchConstraintOverlay.pickFreePosition(
            candidates: [first, second],
            avoid: [CGRect(x: 0, y: 0, width: 300, height: 300)]
        )
        XCTAssertEqual(fallback, first)
    }
}
