//
//  SketchOffsetHandle.swift
//  modlr3d
//
//  Pure geometry behind the Offset Edge tool's distance arrow: whether a set
//  of picks forms one chain, where the arrow sits on the source, which way a
//  positive distance moves the offset there, and how a drag maps to a signed
//  distance. Kept free of the view model so it is unit-testable as values.
//

import Foundation
import simd

nonisolated enum SketchOffsetHandle {

    /// Where the arrow is planted on the source, and the unit direction a
    /// POSITIVE offset distance moves the offset curve there (sketch-local).
    struct Placement: Equatable, Sendable {
        var anchor: SIMD2<Double>
        var normal: SIMD2<Double>

        /// The arrow's tip for a signed distance: on the offset curve.
        func tip(distance: Double) -> SIMD2<Double> { anchor + normal * distance }
    }

    /// Half the drawn double arrow's on-screen length, in points: the overlay
    /// draws tip ± this along the normal, and the hit test grabs the same span.
    static let arrowHalfLengthPoints: Double = 30

    /// The drawn double arrow in sketch-local space: the extrude pull arrow's
    /// outline, `2 * arrowHalfLengthPoints` long, centred on `tip` and lying
    /// along `normal`.
    static func arrowOutline(tip: SIMD2<Double>, normal: SIMD2<Double>,
                             worldPerPoint: Double) -> [SIMD2<Double>] {
        GizmoSlab.pullArrowOutline2D(
            centre: CGPoint(x: tip.x, y: tip.y), direction: CGVector(dx: normal.x, dy: normal.y),
            length: CGFloat(2 * arrowHalfLengthPoints * worldPerPoint)
        ).map { SIMD2(Double($0.x), Double($0.y)) }
    }

    /// Sketch-local distance from `point` to the arrow as drawn: the dotted
    /// guide from the anchor to the tip, plus the filled double arrow centred
    /// on the tip (zero inside it, converted with `worldPerPoint`).
    static func hitDistance(from point: SIMD2<Double>, placement: Placement,
                            distance: Double, worldPerPoint: Double) -> Double {
        let tip = placement.tip(distance: distance)
        let shaft = SketchHitTester.distanceToSegment(point, a: placement.anchor, b: tip)
        let outline = arrowOutline(tip: tip, normal: placement.normal, worldPerPoint: worldPerPoint)
        guard outline.count >= 3 else { return shaft }
        var inside = false
        var edge = Double.infinity
        var j = outline.count - 1
        for i in 0..<outline.count {
            let p = outline[i], q = outline[j]
            if (p.y > point.y) != (q.y > point.y),
               point.x < (q.x - p.x) * (point.y - p.y) / (q.y - p.y) + p.x {
                inside.toggle()
            }
            edge = min(edge, SketchHitTester.distanceToSegment(point, a: p, b: q))
            j = i
        }
        return min(shaft, inside ? 0 : edge)
    }

    /// True when every id is in the same endpoint-connected chain.
    static func formsSingleChain(_ ids: Set<UUID>, in entities: [SketchEntity]) -> Bool {
        guard let first = ids.first else { return false }
        var chain = ProfileDetector.connectedEntityIDs(from: first, in: entities)
        chain.insert(first)
        return ids.isSubset(of: chain)
    }

    /// The point on `entity` nearest `p`.
    static func nearestPoint(on entity: SketchEntity, to p: SIMD2<Double>) -> SIMD2<Double> {
        switch entity {
        case let .line(_, a, b):
            let d = b - a
            let len2 = simd_length_squared(d)
            guard len2 > 1e-18 else { return a }
            let t = min(max(simd_dot(p - a, d) / len2, 0), 1)
            return a + d * t
        case let .circle(_, center, radius):
            let v = p - center
            let len = simd_length(v)
            return center + (len > 1e-12 ? v / len : SIMD2(1, 0)) * radius
        case let .arc(_, center, radius, startAngle, endAngle):
            let v = p - center
            var angle = atan2(v.y, v.x) - startAngle
            angle = angle.truncatingRemainder(dividingBy: 2 * .pi)
            if angle < 0 { angle += 2 * .pi }
            let sweep = SketchEntity.arcSweep(startAngle: startAngle, endAngle: endAngle)
            if angle <= sweep {
                return SketchEntity.arcPoint(center: center, radius: radius, angle: startAngle + angle)
            }
            let s = SketchEntity.arcPoint(center: center, radius: radius, angle: startAngle)
            let e = SketchEntity.arcPoint(center: center, radius: radius, angle: endAngle)
            return simd_distance(s, p) <= simd_distance(e, p) ? s : e
        default:
            // Everything else: walk down the distance field a few times.
            var q = p
            for _ in 0..<6 {
                let d = SketchHitTester.distance(from: q, to: entity)
                guard d > 1e-9 else { break }
                let g = gradient(at: q, step: max(d * 1e-3, 1e-7)) {
                    SketchHitTester.distance(from: $0, to: entity)
                }
                guard simd_length(g) > 1e-9 else { break }
                q -= simd_normalize(g) * d
            }
            return q
        }
    }

    /// A representative point on the sources for a preselection: the middle
    /// of the first line or arc in sketch order, else a point on the first.
    static func midpoint(of sources: [SketchEntity]) -> SIMD2<Double>? {
        for entity in sources {
            switch entity {
            case let .line(_, a, b): return (a + b) / 2
            case let .arc(_, center, radius, startAngle, endAngle):
                let sweep = SketchEntity.arcSweep(startAngle: startAngle, endAngle: endAngle)
                return SketchEntity.arcPoint(center: center, radius: radius, angle: startAngle + sweep / 2)
            default: continue
            }
        }
        guard let first = sources.first else { return nil }
        switch first {
        case let .circle(_, center, radius): return center + SIMD2(radius, 0)
        case let .rect(_, lo, hi): return SIMD2((lo.x + hi.x) / 2, lo.y)
        case let .ellipse(_, center, radiusX, _, rotation):
            return center + SIMD2(cos(rotation), sin(rotation)) * radiusX
        case let .polygon(_, center, radius, sides, rotation):
            let step = 2 * Double.pi / Double(max(sides, 3))
            let a = SketchEntity.arcPoint(center: center, radius: radius, angle: rotation)
            let b = SketchEntity.arcPoint(center: center, radius: radius, angle: rotation + step)
            return (a + b) / 2
        case let .spline(_, points, _):
            return points.isEmpty ? nil : nearestPoint(on: first, to: points[points.count / 2])
        default: return nil
        }
    }

    /// The arrow for `sources` near `point` (a tap, or `midpoint`). The
    /// normal is read off the kernel's own offset (a tiny positive offset,
    /// then which way it moved), so the arrow's sign always matches what
    /// `SketchOffset.offset` will build — open-chain walk direction, arcs,
    /// closed loops alike.
    static func placement(for sources: [SketchEntity], near point: SIMD2<Double>) -> Placement? {
        guard let nearest = sources.min(by: {
            SketchHitTester.distance(from: point, to: $0) < SketchHitTester.distance(from: point, to: $1)
        }) else { return nil }
        let anchor = nearestPoint(on: nearest, to: point)
        let extent = sources.reduce(0.0) { acc, e in
            max(acc, SketchHitTester.modelPoints(of: e).map { simd_length($0.point - anchor) }.max() ?? 0)
        }
        let h = max(extent, 1) * 1e-3
        var probe = SketchOffset.offset(entities: sources, by: h)
        var sign = 1.0
        if probe.isEmpty {
            probe = SketchOffset.offset(entities: sources, by: -h)
            sign = -1
        }
        guard !probe.isEmpty else { return nil }
        let field: (SIMD2<Double>) -> Double = { q in
            probe.map { SketchHitTester.distance(from: q, to: $0) }.min() ?? .infinity
        }
        // The anchor sits `h` off the probe curve; the field grows away from
        // it, so the offset lies down the gradient.
        let g = gradient(at: anchor, step: h * 0.25, field)
        guard simd_length(g) > 1e-9 else { return nil }
        return Placement(anchor: anchor, normal: -simd_normalize(g) * sign)
    }

    /// Signed distance for a drag of the arrow: the distance when the drag
    /// began plus the drag's projection on the normal, then `snap`ped.
    /// Crossing the source flips the side (the sign).
    static func draggedDistance(start: Double, grab: SIMD2<Double>, current: SIMD2<Double>,
                                placement: Placement, snap: (Double) -> Double) -> Double {
        snap(start + simd_dot(current - grab, placement.normal))
    }

    private static func gradient(at p: SIMD2<Double>, step: Double,
                                 _ f: (SIMD2<Double>) -> Double) -> SIMD2<Double> {
        let dx = SIMD2(step, 0), dy = SIMD2(0, step)
        return SIMD2((f(p + dx) - f(p - dx)) / (2 * step),
                     (f(p + dy) - f(p - dy)) / (2 * step))
    }
}
