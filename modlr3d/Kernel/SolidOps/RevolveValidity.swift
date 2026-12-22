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
    }

    /// Relative contact tolerance: copies closer than this fraction of the
    /// section size (at least 1e-6 model units) count as touching.
    static let relativeTolerance = 1e-6

    static func check(_ plan: ApproximateRevolve.Plan, angleDegrees: Double,
                      elevation: Double) -> Verdict {
        check(outer: plan.loops.first?.points ?? [],
              holes: plan.loops.dropFirst().map(\.points),
              angleDegrees: angleDegrees, elevation: elevation)
    }

    /// `outer` and `holes` are the section in (radius, height); any winding.
    static func check(outer: [SIMD2<Double>], holes: [[SIMD2<Double>]],
                      angleDegrees: Double, elevation: Double) -> Verdict {
        guard angleDegrees.isFinite, elevation.isFinite, abs(angleDegrees) > 1e-6 else {
            return .zeroAngle
        }
        let a = abs(angleDegrees)
        if elevation == 0 {
            return a > 360 + 1e-9 ? .tooMuchTurnWithoutElevation : .valid
        }
        let turns = Int((a / 360 + 1e-9).rounded(.down))
        guard turns >= 1, outer.count >= 3 else { return .valid }
        let pitch = abs(elevation) * 360 / a

        let loops = [outer] + holes.filter { $0.count >= 3 }
        var lo = outer[0], hi = outer[0]
        for p in outer { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        let height = hi.y - lo.y
        let tol = relativeTolerance * max(1, simd_length(hi - lo))

        // Flat edge list with height ranges.
        var ea = [SIMD2<Double>](), eb = [SIMD2<Double>]()
        var eLo = [Double](), eHi = [Double]()
        for loop in loops {
            let n = loop.count
            for i in 0..<n {
                let p = loop[i], q = loop[(i + 1) % n]
                ea.append(p); eb.append(q)
                eLo.append(min(p.y, q.y)); eHi.append(max(p.y, q.y))
            }
        }

        for k in 1...turns {
            let dz = Double(k) * pitch
            if dz > height + tol { break }
            if overlaps(loops: loops, ea: ea, eb: eb, eLo: eLo, eHi: eHi, dz: dz, tol: tol) {
                return .selfOverlap
            }
        }
        return .valid
    }

    /// Whether the region and its copy lifted by `dz` overlap or touch.
    private static func overlaps(loops: [[SIMD2<Double>]], ea: [SIMD2<Double>], eb: [SIMD2<Double>],
                                 eLo: [Double], eHi: [Double], dz: Double, tol: Double) -> Bool {
        let shift = SIMD2(0, dz)
        let count = ea.count
        for i in 0..<count {
            let lo = eLo[i] + dz - tol, hi = eHi[i] + dz + tol
            for j in 0..<count where eHi[j] >= lo && eLo[j] <= hi {
                if segmentDistance(ea[i] + shift, eb[i] + shift, ea[j], eb[j]) <= tol { return true }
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
