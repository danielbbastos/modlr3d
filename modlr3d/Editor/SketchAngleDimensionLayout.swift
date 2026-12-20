import Foundation
import CoreGraphics

/// Screen-space dashed arc layout for an angle dimension between two lines.
/// Draws the smallest (acute/right) angle near their infinite-line
/// intersection, adds extension previews when the segments do not reach that
/// intersection, and clamps the arc + label inside `safeBounds` when the
/// intersection lies outside the visible canvas.
enum SketchAngleDimensionLayout {
    struct Segment: Equatable {
        let start: CGPoint
        let end: CGPoint
    }

    struct Layout: Equatable {
        /// True intersection of the two infinite lines in screen space.
        let intersection: CGPoint
        /// Center used to draw the arc (`intersection`, or clamped inside `safeBounds`).
        let arcCenter: CGPoint
        /// Sampled polyline along the smallest angle arc.
        let arcPoints: [CGPoint]
        /// Position for the angle value badge.
        let labelAnchor: CGPoint
        /// Angle in radians (0...π/2).
        let angleRadians: Double
        /// Preview extensions for segments that do not reach `intersection`.
        let extensions: [Segment]
        /// True when `intersection` fell outside `safeBounds` and the arc was clamped.
        let isClamped: Bool
    }

    static func make(
        line1: (start: CGPoint, end: CGPoint),
        line2: (start: CGPoint, end: CGPoint),
        safeBounds: CGRect,
        arcRadius: CGFloat = 40,
        extensionBeyond: CGFloat = 20,
        labelOffset: CGFloat = 20,
        sampleCount: Int = 24
    ) -> Layout? {
        let d1 = CGPoint(x: line1.end.x - line1.start.x, y: line1.end.y - line1.start.y)
        let d2 = CGPoint(x: line2.end.x - line2.start.x, y: line2.end.y - line2.start.y)
        let len1 = hypot(d1.x, d1.y)
        let len2 = hypot(d2.x, d2.y)
        guard len1 > 1, len2 > 1 else { return nil }

        let denom = d1.x * d2.y - d1.y * d2.x
        // Parallel or nearly parallel lines have no usable intersection.
        guard abs(denom) > len1 * len2 * 1e-4 else { return nil }

        let diff = CGPoint(x: line2.start.x - line1.start.x, y: line2.start.y - line1.start.y)
        let t1 = (diff.x * d2.y - diff.y * d2.x) / denom
        let t2 = (diff.x * d1.y - diff.y * d1.x) / denom
        let intersection = CGPoint(
            x: line1.start.x + t1 * d1.x,
            y: line1.start.y + t1 * d1.y
        )

        func normalized(_ v: CGPoint) -> CGPoint {
            let l = hypot(v.x, v.y)
            guard l > 1e-6 else { return CGPoint(x: 1, y: 0) }
            return CGPoint(x: v.x / l, y: v.y / l)
        }

        func dot(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
            a.x * b.x + a.y * b.y
        }

        // Initial ray directions point from the intersection toward each segment's midpoint.
        let mid1 = CGPoint(x: (line1.start.x + line1.end.x) / 2, y: (line1.start.y + line1.end.y) / 2)
        let mid2 = CGPoint(x: (line2.start.x + line2.end.x) / 2, y: (line2.start.y + line2.end.y) / 2)
        let toMid1 = CGPoint(x: mid1.x - intersection.x, y: mid1.y - intersection.y)
        let toMid2 = CGPoint(x: mid2.x - intersection.x, y: mid2.y - intersection.y)
        var u1 = hypot(toMid1.x, toMid1.y) > 1e-3 ? normalized(toMid1) : normalized(d1)
        var u2 = hypot(toMid2.x, toMid2.y) > 1e-3 ? normalized(toMid2) : normalized(d2)

        // Ensure the smallest angle (≤ 90°). If obtuse, flip one ray while preferring
        // to keep the ray aligned with the drawn segment that is closest to the intersection.
        if dot(u1, u2) < 0 {
            let dist1 = hypot(toMid1.x, toMid1.y)
            let dist2 = hypot(toMid2.x, toMid2.y)
            if dist1 < dist2 {
                u2 = CGPoint(x: -u2.x, y: -u2.y)
            } else {
                u1 = CGPoint(x: -u1.x, y: -u1.y)
            }
        }

        // Build extension preview segments when the intersection lies outside a drawn segment.
        var extensions: [Segment] = []
        func appendExtension(start: CGPoint, end: CGPoint, t: CGFloat) {
            if t < 0 {
                let dir = normalized(CGPoint(x: intersection.x - start.x, y: intersection.y - start.y))
                let beyond = CGPoint(
                    x: intersection.x + dir.x * extensionBeyond,
                    y: intersection.y + dir.y * extensionBeyond
                )
                extensions.append(Segment(start: start, end: beyond))
            } else if t > 1 {
                let dir = normalized(CGPoint(x: intersection.x - end.x, y: intersection.y - end.y))
                let beyond = CGPoint(
                    x: intersection.x + dir.x * extensionBeyond,
                    y: intersection.y + dir.y * extensionBeyond
                )
                extensions.append(Segment(start: end, end: beyond))
            }
        }
        appendExtension(start: line1.start, end: line1.end, t: t1)
        appendExtension(start: line2.start, end: line2.end, t: t2)

        // Clamp the arc center inside `safeBounds` when the intersection is off-screen
        // or under surrounding chrome, keeping the arc and badge visible near the edge.
        let margin = arcRadius + labelOffset
        let arcBounds = insetBounds(safeBounds, by: margin)
        let isClamped = !arcBounds.contains(intersection)
        let arcCenter = clamp(intersection, to: arcBounds)

        let angle1 = atan2(Double(u1.y), Double(u1.x))
        let angle2 = atan2(Double(u2.y), Double(u2.x))
        var sweep = angle2 - angle1
        while sweep > .pi { sweep -= 2 * .pi }
        while sweep < -.pi { sweep += 2 * .pi }

        let count = max(sampleCount, 4)
        let arcPoints: [CGPoint] = (0...count).map { i in
            let theta = angle1 + sweep * (Double(i) / Double(count))
            return CGPoint(
                x: arcCenter.x + CGFloat(cos(theta)) * arcRadius,
                y: arcCenter.y + CGFloat(sin(theta)) * arcRadius
            )
        }

        let bisector = angle1 + sweep / 2
        let rawLabel = CGPoint(
            x: arcCenter.x + CGFloat(cos(bisector)) * (arcRadius + labelOffset),
            y: arcCenter.y + CGFloat(sin(bisector)) * (arcRadius + labelOffset)
        )
        let labelBounds = insetBounds(safeBounds, by: 24)
        let labelAnchor = clamp(rawLabel, to: labelBounds)

        return Layout(
            intersection: intersection,
            arcCenter: arcCenter,
            arcPoints: arcPoints,
            labelAnchor: labelAnchor,
            angleRadians: abs(sweep),
            extensions: extensions,
            isClamped: isClamped
        )
    }

    private static func insetBounds(_ rect: CGRect, by inset: CGFloat) -> CGRect {
        let clampedX = min(inset, max(0, rect.width / 2))
        let clampedY = min(inset, max(0, rect.height / 2))
        return rect.insetBy(dx: clampedX, dy: clampedY)
    }

    private static func clamp(_ point: CGPoint, to rect: CGRect) -> CGPoint {
        guard rect.width >= 0, rect.height >= 0 else { return point }
        return CGPoint(
            x: min(max(point.x, rect.minX), rect.maxX),
            y: min(max(point.y, rect.minY), rect.maxY)
        )
    }
}
