//
//  LineArcConstruction.swift
//  modlr3d
//
//  Unified Line/Arc sketching modes and pure geometric/gesture helpers:
//  - Automatic / Line / Arc sub-modes
//  - Outward tangent anchor discovery at existing line/arc endpoints
//  - Tangent-arc construction (supporting minor and major arcs, with smooth
//    straight-line flip across the tangent axis)
//  - Exact 3-point circumcircle arc construction
//  - Pencil/finger shake-toggle and curved-stroke detectors
//

import Foundation
import simd

nonisolated enum LineArcMode: String, CaseIterable, Sendable {
    case automatic
    case line
    case arc

    var title: String {
        switch self {
        case .automatic: return L("Automatic")
        case .line: return L("Line")
        case .arc: return L("Arc")
        }
    }

    var instruction: String {
        switch self {
        case .automatic:
            return L("Draw lines or arcs. To toggle between them, shake the pencil while drawing.")
        case .line:
            return L("Draw a straight line.")
        case .arc:
            return L("Draw an arc.")
        }
    }
}

nonisolated enum LineArcConstruction {

    struct TangentAnchor: Equatable, Sendable {
        var entityID: UUID
        var point: SIMD2<Double>
        var tangent: SIMD2<Double>
    }

    /// Finds the nearest line or arc endpoint within `tolerance` of `point`
    /// and returns its outward unit tangent direction leaving the entity.
    static func tangentAnchor(
        at point: SIMD2<Double>,
        in entities: [SketchEntity],
        tolerance: Double
    ) -> TangentAnchor? {
        guard tolerance >= 0 else { return nil }
        var best: (anchor: TangentAnchor, distance: Double)?

        func consider(id: UUID, endpoint: SIMD2<Double>, tangent: SIMD2<Double>) {
            let d = simd_length(point - endpoint)
            guard d <= tolerance else { return }
            let tLen = simd_length(tangent)
            guard tLen > 1e-9 else { return }
            if best == nil || d < best!.distance {
                best = (TangentAnchor(entityID: id, point: endpoint, tangent: tangent / tLen), d)
            }
        }

        for entity in entities {
            switch entity {
            case let .line(id, a, b):
                let ab = b - a
                guard simd_length(ab) > 1e-9 else { continue }
                consider(id: id, endpoint: a, tangent: -ab)
                consider(id: id, endpoint: b, tangent: ab)
            case let .arc(id, center, radius, startAngle, endAngle):
                guard radius > 1e-9 else { continue }
                let startPt = SketchEntity.arcPoint(center: center, radius: radius, angle: startAngle)
                let endPt = SketchEntity.arcPoint(center: center, radius: radius, angle: endAngle)
                // Arc sweeps CCW from startAngle to endAngle:
                // leaving endPt continues CCW (-sin, cos);
                // leaving startPt continues CW (sin, -cos).
                consider(id: id, endpoint: startPt, tangent: SIMD2(sin(startAngle), -cos(startAngle)))
                consider(id: id, endpoint: endPt, tangent: SIMD2(-sin(endAngle), cos(endAngle)))
            default:
                continue
            }
        }
        return best?.anchor
    }

    /// The direction a free arc stroke leaves its start along: from the first
    /// sample to the first later sample at least `minDistance` away (the
    /// pen's initial heading). Nil until the stroke has travelled that far.
    static func initialStrokeTangent(
        samples: [SIMD2<Double>], minDistance: Double
    ) -> SIMD2<Double>? {
        guard let first = samples.first else { return nil }
        for sample in samples.dropFirst() {
            let d = sample - first
            let length = simd_length(d)
            if length >= minDistance, length > 1e-9 { return d / length }
        }
        return nil
    }

    /// Builds a circular arc leaving `start` along `tangent` and ending at `end`.
    /// Supports both minor and major arcs (> 180°) continuously; flips smoothly
    /// to a straight `.line` when `end` lies within `straightAngleDeg` of the
    /// forward tangent ray or when the implied radius is excessively large.
    static func tangentArc(
        id: UUID,
        from start: SIMD2<Double>,
        tangent: SIMD2<Double>,
        to end: SIMD2<Double>,
        straightAngleDeg: Double = 3.0
    ) -> SketchEntity? {
        let tLen = simd_length(tangent)
        guard tLen > 1e-9 else { return nil }
        let t = tangent / tLen
        let d = end - start
        let len = simd_length(d)
        guard len > 1e-3 else { return nil }

        let n = SIMD2(-t.y, t.x)
        let dn = simd_dot(d, n)
        let dt = simd_dot(d, t)
        let straightRad = straightAngleDeg * .pi / 180.0
        // Snap to a straight line only along the forward tangent ray (dt >= 0)
        // so sweeping around a > 180° major arc behind `start` stays an arc.
        if (dt >= 0 && abs(atan2(dn, dt)) < straightRad) || abs(dn) < 1e-6 {
            return .line(id: id, a: start, b: end)
        }

        let signedR = simd_dot(d, d) / (2.0 * dn)
        let maxRadius = max(1e5, len * 500.0)
        guard signedR.isFinite, abs(signedR) <= maxRadius else {
            return .line(id: id, a: start, b: end)
        }

        let center = start + n * signedR
        let radius = abs(signedR)
        let a0 = atan2(start.y - center.y, start.x - center.x)
        let a1 = atan2(end.y - center.y, end.x - center.x)
        if signedR > 0 {
            return .arc(id: id, center: center, radius: radius, startAngle: a0, endAngle: a1)
        } else {
            return .arc(id: id, center: center, radius: radius, startAngle: a1, endAngle: a0)
        }
    }

    /// Exact circular arc through `start`, `mid`, and `end`, oriented CCW so
    /// the swept arc passes through `mid`. Returns `nil` for collinear or
    /// degenerate points.
    static func arcFromThreePoints(
        id: UUID,
        start: SIMD2<Double>,
        through mid: SIMD2<Double>,
        end: SIMD2<Double>
    ) -> SketchEntity? {
        let chord = simd_length(end - start)
        guard chord > 1e-3,
              simd_length(mid - start) > 1e-4,
              simd_length(end - mid) > 1e-4
        else { return nil }

        let denom = 2.0 * (
            start.x * (mid.y - end.y)
            + mid.x * (end.y - start.y)
            + end.x * (start.y - mid.y)
        )
        guard abs(denom) > 1e-9 else { return nil }

        let s2 = simd_length_squared(start)
        let m2 = simd_length_squared(mid)
        let e2 = simd_length_squared(end)
        let ux = (s2 * (mid.y - end.y) + m2 * (end.y - start.y) + e2 * (start.y - mid.y)) / denom
        let uy = (s2 * (end.x - mid.x) + m2 * (start.x - end.x) + e2 * (mid.x - start.x)) / denom
        let center = SIMD2(ux, uy)
        let radius = simd_length(start - center)
        let maxRadius = max(1e5, chord * 500.0)
        guard radius.isFinite, radius > 1e-4, radius <= maxRadius else { return nil }

        let aStart = atan2(start.y - center.y, start.x - center.x)
        let aMid = atan2(mid.y - center.y, mid.x - center.x)
        let aEnd = atan2(end.y - center.y, end.x - center.x)
        let sweepSE = SketchEntity.arcSweep(startAngle: aStart, endAngle: aEnd)
        let sweepSM = SketchEntity.arcSweep(startAngle: aStart, endAngle: aMid)
        if sweepSM <= sweepSE {
            return .arc(id: id, center: center, radius: radius, startAngle: aStart, endAngle: aEnd)
        } else {
            return .arc(id: id, center: center, radius: radius, startAngle: aEnd, endAngle: aStart)
        }
    }

    /// Detects a quick back-and-forth pencil/finger shake (two consecutive
    /// direction reversals across legs of length ≥ `minLegLength`).
    static func detectShakeToggle(
        samples: [SIMD2<Double>],
        minLegLength: Double
    ) -> Bool {
        guard samples.count >= 4, minLegLength > 0 else { return false }
        let legs = directionLegs(samples: samples, minLegLength: minLegLength)
        guard legs.count >= 3 else { return false }
        let n = legs.count
        let u0 = legs[n - 3]
        let u1 = legs[n - 2]
        let u2 = legs[n - 1]
        return simd_dot(u0, u1) < -0.35 && simd_dot(u1, u2) < -0.35
    }

    /// Unit directions of the stroke's legs: a new leg starts once the pen
    /// has moved `minLegLength` from the previous leg's start, so jitter
    /// shorter than that never registers as a turn.
    static func directionLegs(samples: [SIMD2<Double>], minLegLength: Double) -> [SIMD2<Double>] {
        guard let first = samples.first, minLegLength > 0 else { return [] }
        var legs: [SIMD2<Double>] = []
        var anchor = first
        for pt in samples.dropFirst() {
            let delta = pt - anchor
            let len = simd_length(delta)
            if len >= minLegLength {
                legs.append(delta / len)
                anchor = pt
            }
        }
        return legs
    }

    /// True when two consecutive legs point (roughly) opposite ways — the
    /// signature of a back-and-forth shake. A smooth arc only ever turns a
    /// little between consecutive legs, however far it sweeps in total.
    static func containsReversal(samples: [SIMD2<Double>], minLegLength: Double) -> Bool {
        let legs = directionLegs(samples: samples, minLegLength: minLegLength)
        return zip(legs, legs.dropFirst()).contains { simd_dot($0, $1) < -0.35 }
    }

    /// Detects a distinctly curved stroke and returns the sample with maximum
    /// perpendicular bow from the chord `start → end`. A stroke that reverses
    /// (a shake) is not a curve; arcs past 180° (samples beyond the chord's
    /// ends) still are. Reversal legs are at least a tenth of the chord and at
    /// least `minLegLength` (a screen-size floor, so a small pen-down hook or
    /// tremor does not count as a shake and block the arc for the stroke).
    static func detectCurvedStroke(
        samples: [SIMD2<Double>],
        minChord: Double,
        minBowRatio: Double = 0.18,
        minBowDistance: Double,
        minLegLength: Double? = nil
    ) -> SIMD2<Double>? {
        guard samples.count >= 3,
              let start = samples.first,
              let end = samples.last
        else { return nil }
        let chordVec = end - start
        let chord = simd_length(chordVec)
        guard chord >= minChord, chord > 1e-6 else { return nil }
        if containsReversal(samples: samples, minLegLength: max(chord * 0.1, minLegLength ?? 0)) { return nil }
        let dir = chordVec / chord
        let normal = SIMD2(-dir.y, dir.x)

        var bestPoint: SIMD2<Double>?
        var maxPerp: Double = 0
        for sample in samples.dropFirst().dropLast() {
            let rel = sample - start
            let perp = abs(simd_dot(rel, normal))
            if perp > maxPerp {
                maxPerp = perp
                bestPoint = sample
            }
        }
        let threshold = max(minBowDistance, chord * minBowRatio)
        return maxPerp >= threshold ? bestPoint : nil
    }
}
