import Foundation
import CoreGraphics
import simd

/// Plane-space dashed arc layout for an angle dimension between two lines.
/// All geometry (intersection, rays, arc samples, extension segments, and label
/// anchor) is computed in the sketch's own 2D plane so projecting through the
/// camera keeps the indicator and dashed arc coplanar with the two lines
/// across every camera orbit.
enum SketchAngleDimensionLayout {
    struct PlaneSegment: Equatable {
        let start: SIMD2<Double>
        let end: SIMD2<Double>
    }

    struct PlaneLayout: Equatable {
        /// Exact intersection of the two infinite lines in sketch-plane coords.
        let intersection: SIMD2<Double>
        /// Sampled polyline along the angle arc (or a 3-point L-shape at 90°).
        let arcPoints: [SIMD2<Double>]
        /// True when the angle between the two segments is 90° (rendered as an L).
        let isRightAngle: Bool
        /// Preferred angle value badge anchor along the bisector in sketch-plane coords.
        let labelAnchor: SIMD2<Double>
        /// Midpoint between the two line segments, used as a stable anchor when
        /// the intersection is outside the visible viewport or behind the camera.
        let fallbackLabelAnchor: SIMD2<Double>
        /// Angle in radians (0...π) between the two real segment directions.
        let angleRadians: Double
        /// Preview extensions for segments that do not reach `intersection`.
        let extensions: [PlaneSegment]
    }

    struct ScreenSegment: Equatable {
        let start: CGPoint
        let end: CGPoint
    }

    /// Compute the exact coplanar angle geometry in sketch-plane coordinates.
    static func makePlane(
        line1: (start: SIMD2<Double>, end: SIMD2<Double>),
        line2: (start: SIMD2<Double>, end: SIMD2<Double>),
        arcRadius: Double,
        extensionBeyond: Double? = nil,
        labelOffset: Double? = nil,
        sampleCount: Int = 24
    ) -> PlaneLayout? {
        guard arcRadius > 1e-6 else { return nil }
        let d1 = line1.end - line1.start
        let d2 = line2.end - line2.start
        let len1 = simd_length(d1)
        let len2 = simd_length(d2)
        guard len1 > 1e-6, len2 > 1e-6 else { return nil }

        let denom = d1.x * d2.y - d1.y * d2.x
        // Parallel or nearly parallel lines have no usable intersection.
        guard abs(denom) > len1 * len2 * 1e-4 else { return nil }

        let diff = line2.start - line1.start
        let t1 = (diff.x * d2.y - diff.y * d2.x) / denom
        let t2 = (diff.x * d1.y - diff.y * d1.x) / denom
        let intersection = line1.start + t1 * d1

        func normalized(_ v: SIMD2<Double>) -> SIMD2<Double> {
            let l = simd_length(v)
            guard l > 1e-9 else { return SIMD2<Double>(1, 0) }
            return v / l
        }

        let mid1 = (line1.start + line1.end) * 0.5
        let mid2 = (line2.start + line2.end) * 0.5
        let toMid1 = mid1 - intersection
        let toMid2 = mid2 - intersection
        // Keep the rays aligned with the two real line segments so the angle
        // indicator sits in the wedge between the actual shapes (0...π).
        let u1 = simd_length(toMid1) > 1e-6 ? normalized(toMid1) : normalized(d1)
        let u2 = simd_length(toMid2) > 1e-6 ? normalized(toMid2) : normalized(d2)

        let extBeyond = extensionBeyond ?? (arcRadius * 0.5)
        let lblOffset = labelOffset ?? (arcRadius * 0.55)

        var extensions: [PlaneSegment] = []
        func appendExtension(start: SIMD2<Double>, end: SIMD2<Double>, t: Double) {
            if t < 0 {
                let dir = normalized(intersection - start)
                extensions.append(PlaneSegment(start: start, end: intersection + dir * extBeyond))
            } else if t > 1 {
                let dir = normalized(intersection - end)
                extensions.append(PlaneSegment(start: end, end: intersection + dir * extBeyond))
            }
        }
        appendExtension(start: line1.start, end: line1.end, t: t1)
        appendExtension(start: line2.start, end: line2.end, t: t2)

        let angle1 = atan2(u1.y, u1.x)
        let angle2 = atan2(u2.y, u2.x)
        var sweep = angle2 - angle1
        while sweep > .pi { sweep -= 2 * .pi }
        while sweep < -.pi { sweep += 2 * .pi }

        let isRightAngle = abs(abs(sweep) - (.pi * 0.5)) < 1e-3
        let arcPoints: [SIMD2<Double>]
        let labelAnchor: SIMD2<Double>
        if isRightAngle {
            // Draw a coplanar L-shape right-angle symbol instead of an arc.
            let corner1 = intersection + u1 * arcRadius
            let corner = intersection + (u1 + u2) * arcRadius
            let corner2 = intersection + u2 * arcRadius
            arcPoints = [corner1, corner, corner2]
            let bisectorDir = normalized(u1 + u2)
            labelAnchor = intersection + bisectorDir * (arcRadius * sqrt(2.0) + lblOffset)
        } else {
            let count = max(sampleCount, 4)
            arcPoints = (0...count).map { i in
                let theta = angle1 + sweep * (Double(i) / Double(count))
                return intersection + SIMD2<Double>(cos(theta), sin(theta)) * arcRadius
            }
            let bisector = angle1 + sweep * 0.5
            labelAnchor = intersection + SIMD2<Double>(cos(bisector), sin(bisector)) * (arcRadius + lblOffset)
        }
        let fallbackLabelAnchor = (mid1 + mid2) * 0.5

        return PlaneLayout(
            intersection: intersection,
            arcPoints: arcPoints,
            isRightAngle: isRightAngle,
            labelAnchor: labelAnchor,
            fallbackLabelAnchor: fallbackLabelAnchor,
            angleRadians: abs(sweep),
            extensions: extensions
        )
    }

    /// Liang-Barsky segment clip to `rect`. Returns `nil` when the segment lies
    /// completely outside `rect`. Prevents off-screen extension lines from
    /// producing extreme coordinates in SwiftUI paths.
    static func clipSegment(start: CGPoint, end: CGPoint, to rect: CGRect) -> ScreenSegment? {
        guard !rect.isEmpty, rect.width > 0, rect.height > 0 else { return nil }
        let dx = end.x - start.x
        let dy = end.y - start.y
        var t0: CGFloat = 0
        var t1: CGFloat = 1

        func clip(_ p: CGFloat, _ q: CGFloat) -> Bool {
            if abs(p) < 1e-9 { return q >= 0 }
            let r = q / p
            if p < 0 {
                if r > t1 { return false }
                if r > t0 { t0 = r }
            } else {
                if r < t0 { return false }
                if r < t1 { t1 = r }
            }
            return true
        }

        guard clip(-dx, start.x - rect.minX),
              clip(dx, rect.maxX - start.x),
              clip(-dy, start.y - rect.minY),
              clip(dy, rect.maxY - start.y) else { return nil }

        return ScreenSegment(
            start: CGPoint(x: start.x + t0 * dx, y: start.y + t0 * dy),
            end: CGPoint(x: start.x + t1 * dx, y: start.y + t1 * dy)
        )
    }

    /// Clamp a badge anchor strictly inside `safeBounds`.
    static func clamp(_ point: CGPoint, to rect: CGRect, inset: CGFloat = 24) -> CGPoint {
        let clampedX = min(inset, max(0, rect.width / 2))
        let clampedY = min(inset, max(0, rect.height / 2))
        let inner = rect.insetBy(dx: clampedX, dy: clampedY)
        guard inner.width >= 0, inner.height >= 0 else { return point }
        return CGPoint(
            x: min(max(point.x, inner.minX), inner.maxX),
            y: min(max(point.y, inner.minY), inner.maxY)
        )
    }
}
