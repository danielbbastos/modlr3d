//
//  RevolveValidity.swift
//  modlr3d
//
//  Pure 2D check of a revolve's angle and elevation, before any kernel call.
//  A lifted revolve (a coil) runs into itself when the section overlaps a
//  copy of itself lifted by a whole number of pitches, where the pitch is the
//  lift per full turn. Touching counts as overlap: the solid would be
//  non-manifold along the contact.
//
//  Also refused before any kernel call: a coil whose section reaches the
//  axis, and more than `maxDegrees` of turn.
//
//  Cost: one pass per whole turn k with k * pitch within the section height,
//  each an all-pairs edge distance test filtered by height range, so
//  O(turns * E^2) worst case for E section edges (about 40k cheap segment
//  tests per turn for a 200-point section; well under a millisecond).
//

import Foundation
import simd

nonisolated enum RevolveValidity {

    enum Verdict: Equatable, Sendable {
        case valid
        case zeroAngle
        case selfOverlap
        case tooMuchTurnWithoutElevation
        /// A coil whose section reaches the axis: the swept solid would have
        /// a degenerate wall on the axis.
        case touchesAxis
        /// More than `maxDegrees` of sweep with elevation.
        case tooManyTurns
    }

    /// The most a lifted revolve may turn (100 turns). Checked before the
    /// turn count is turned into an integer, so a huge angle cannot trap.
    static let maxDegrees = 36_000.0

    /// The one source of user text for a verdict; nil when valid.
    static func message(_ verdict: Verdict) -> String? {
        switch verdict {
        case .valid: return nil
        case .zeroAngle: return L("A revolve needs an angle other than 0°.")
        case .selfOverlap:
            return L("The coil runs into itself. Raise the elevation or use a smaller angle.")
        case .touchesAxis: return L("The profile touches the axis, so it can't rise along it.")
        case .tooMuchTurnWithoutElevation: return L("Turning past 360° needs an elevation.")
        case .tooManyTurns: return L("That is too many turns. The most is 100.")
        }
    }

    /// Relative contact tolerance: copies closer than this fraction of the
    /// section size (at least 1e-6 model units) count as touching.
    static let relativeTolerance = 1e-6

    /// Curved sections arrive as polylines (a circle is a 48-gon), and the
    /// true outline bulges past each chord by its sagitta, so a coil that
    /// really overlaps by a hair could pass on the polyline alone. Each edge
    /// gets an allowance of about chord * turn / 8 (the sagitta of an arc
    /// turning `turn` radians over that chord), the larger of its two smooth
    /// ends; edges between two corners stay exact.
    static func check(_ plan: ApproximateRevolve.Plan, angleDegrees: Double,
                      elevation: Double) -> Verdict {
        let loops = plan.loops.filter { $0.points.count >= 3 }
        return check(outer: plan.loops.first?.points ?? [],
                     holes: plan.loops.dropFirst().map(\.points),
                     angleDegrees: angleDegrees, elevation: elevation,
                     sagitta: loops.flatMap(sagittas))
    }

    /// Per-edge sagitta allowance for one loop (edge i runs from point i to
    /// point i + 1).
    static func sagittas(_ loop: ApproximateRevolve.Loop) -> [Double] {
        let pts = loop.points
        let n = pts.count
        guard n >= 3 else { return [] }
        // At a smooth point the curve's chord is the SHORTER of the two edges
        // meeting there: a long straight side running into a rounded corner
        // must not be taken for one flat chord of a huge arc.
        func bulge(_ i: Int) -> Double {
            guard i < loop.smooth.count, loop.smooth[i] else { return 0 }
            let u = pts[i] - pts[(i + n - 1) % n], v = pts[(i + 1) % n] - pts[i]
            let lu = simd_length(u), lv = simd_length(v)
            guard lu > 0, lv > 0 else { return 0 }
            let turn = acos(max(-1, min(1, simd_dot(u, v) / (lu * lv))))
            return min(lu, lv) * turn / 8
        }
        let bulges = (0..<n).map(bulge)
        return (0..<n).map { max(bulges[$0], bulges[($0 + 1) % n]) }
    }

    /// `outer` and `holes` are the section in (radius, height); any winding.
    /// `sagitta`, when given, is a per-edge allowance in loop order (outer
    /// first, then each hole of 3 or more points); missing entries are 0.
    static func check(outer: [SIMD2<Double>], holes: [[SIMD2<Double>]],
                      angleDegrees: Double, elevation: Double,
                      sagitta: [Double] = []) -> Verdict {
        guard angleDegrees.isFinite, elevation.isFinite, abs(angleDegrees) > 1e-6 else {
            return .zeroAngle
        }
        let a = abs(angleDegrees)
        if elevation == 0 {
            return a > 360 + 1e-9 ? .tooMuchTurnWithoutElevation : .valid
        }
        if a > maxDegrees + 1e-9 { return .tooManyTurns }
        let minRadius = (outer + holes.joined()).map { abs($0.x) }.min() ?? .infinity
        if minRadius <= ApproximateRevolve.axisTolerance { return .touchesAxis }
        let turns = Int((a / 360 + 1e-9).rounded(.down))
        guard turns >= 1, outer.count >= 3 else { return .valid }
        let pitch = abs(elevation) * 360 / a

        let loops = [outer] + holes.filter { $0.count >= 3 }
        var lo = outer[0], hi = outer[0]
        for p in outer { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        let height = hi.y - lo.y
        let tol = relativeTolerance * max(1, simd_length(hi - lo))

        // Flat edge list with height ranges, each widened by its allowance.
        var ea = [SIMD2<Double>](), eb = [SIMD2<Double>]()
        var eLo = [Double](), eHi = [Double](), eSag = [Double]()
        for loop in loops {
            let n = loop.count
            for i in 0..<n {
                let p = loop[i], q = loop[(i + 1) % n]
                let s = ea.count < sagitta.count ? max(0, sagitta[ea.count]) : 0
                ea.append(p); eb.append(q); eSag.append(s)
                eLo.append(min(p.y, q.y) - s); eHi.append(max(p.y, q.y) + s)
            }
        }
        let maxSag = eSag.max() ?? 0

        for k in 1...turns {
            let dz = Double(k) * pitch
            if dz > height + tol + 2 * maxSag { break }
            if overlaps(loops: loops, ea: ea, eb: eb, eLo: eLo, eHi: eHi, eSag: eSag,
                        dz: dz, tol: tol) {
                return .selfOverlap
            }
        }
        return .valid
    }

    /// Whether the region and its copy lifted by `dz` overlap or touch.
    private static func overlaps(loops: [[SIMD2<Double>]], ea: [SIMD2<Double>], eb: [SIMD2<Double>],
                                 eLo: [Double], eHi: [Double], eSag: [Double],
                                 dz: Double, tol: Double) -> Bool {
        let shift = SIMD2(0, dz)
        let count = ea.count
        for i in 0..<count {
            // eLo/eHi already carry each edge's own allowance.
            let lo = eLo[i] + dz - tol, hi = eHi[i] + dz + tol
            for j in 0..<count where eHi[j] >= lo && eLo[j] <= hi {
                if segmentDistance(ea[i] + shift, eb[i] + shift, ea[j], eb[j])
                    <= tol + eSag[i] + eSag[j] { return true }
            }
        }
        // No boundary contact: overlap only if one outer loop lies inside the
        // other region's material.
        let outer = loops[0]
        if inMaterial(outer[0] + shift, loops: loops) { return true }
        if inMaterial(outer[0] - shift, loops: loops) { return true }
        return false
    }

    private static func inMaterial(_ p: SIMD2<Double>, loops: [[SIMD2<Double>]]) -> Bool {
        guard contains(p, loops[0]) else { return false }
        for hole in loops.dropFirst() where contains(p, hole) { return false }
        return true
    }

    private static func contains(_ p: SIMD2<Double>, _ loop: [SIMD2<Double>]) -> Bool {
        var inside = false
        var j = loop.count - 1
        for i in 0..<loop.count {
            let a = loop[i], b = loop[j]
            if (a.y > p.y) != (b.y > p.y),
               p.x < (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x {
                inside.toggle()
            }
            j = i
        }
        return inside
    }

    private static func cross(_ a: SIMD2<Double>, _ b: SIMD2<Double>) -> Double {
        a.x * b.y - a.y * b.x
    }

    private static func pointSegment(_ p: SIMD2<Double>, _ a: SIMD2<Double>, _ b: SIMD2<Double>) -> Double {
        let ab = b - a
        let l2 = simd_length_squared(ab)
        let t = l2 > 0 ? max(0, min(1, simd_dot(p - a, ab) / l2)) : 0
        return simd_distance(p, a + t * ab)
    }

    private static func segmentDistance(_ a: SIMD2<Double>, _ b: SIMD2<Double>,
                                        _ c: SIMD2<Double>, _ d: SIMD2<Double>) -> Double {
        let r = b - a, s = d - c
        let denom = cross(r, s)
        if denom != 0 {
            let t = cross(c - a, s) / denom
            let u = cross(c - a, r) / denom
            if t >= 0, t <= 1, u >= 0, u <= 1 { return 0 }
        }
        return min(pointSegment(a, c, d), pointSegment(b, c, d),
                   pointSegment(c, a, b), pointSegment(d, a, b))
    }
}
