//
//  RevolveAxisPicker.swift
//  modlr3d
//
//  Which line a tap picks as Revolve's axis, as pure values. Candidates are
//  measured by their distance from the tap ray in 3D, so a line out of the
//  sketch's plane can be hit too (and then refused with a reason, rather
//  than the tap doing nothing). In priority order: construction axes, lines
//  of the profile's own sketch, rectangle and polygon sides included
//  (construction lines before regular ones),
//  straight edges of visible bodies, and the world X, Y and Z axes.
//
//  A candidate is usable only when it lies in the sketch plane. Among the
//  usable hits the best by priority, then by distance, wins. Body edges
//  behind a nearer surface are not hit.
//

import Foundation
import simd

nonisolated enum RevolveAxisPicker {

    enum Kind: Int, Comparable, Sendable {
        case constructionAxis
        case constructionLine
        case sketchLine
        case bodyEdge
        case worldAxis

        static func < (lhs: Kind, rhs: Kind) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    struct Candidate: Equatable, Sendable {
        var kind: Kind
        /// World space. For an unbounded line (a world axis) any two
        /// distinct points on it.
        var start: SIMD3<Double>
        var end: SIMD3<Double>
        var bounded = true
        /// What the options' Axis chip calls it.
        var label = ""
    }

    enum Outcome: Equatable {
        case picked(Candidate)
        /// Only lines outside the sketch plane were under the tap.
        case notInPlane
        case miss
    }

    /// The world axes through the origin, unbounded.
    static var worldAxes: [Candidate] {
        [(SIMD3<Double>(1, 0, 0), "X"), (SIMD3<Double>(0, 1, 0), "Y"), (SIMD3<Double>(0, 0, 1), "Z")]
            .map { Candidate(kind: .worldAxis, start: .zero, end: $0.0, bounded: false,
                             label: $0.1) }
    }

    /// Pick from `candidates` for a tap ray. `tolerance` is world units at
    /// the tap (screen-sized); `occlusionDepth` is the ray parameter of the
    /// nearest opaque surface under the tap, if any (body edges past it are
    /// hidden).
    static func pick(rayOrigin: SIMD3<Double>, rayDirection: SIMD3<Double>,
                     candidates: [Candidate], plane: SketchPlane, tolerance: Double,
                     occlusionDepth: Double? = nil) -> Outcome {
        let dir = simd_normalize(rayDirection)
        var best: (candidate: Candidate, distance: Double)?
        var hitAny = false
        for candidate in candidates {
            guard let hit = rayDistance(origin: rayOrigin, direction: dir,
                                        start: candidate.start, end: candidate.end,
                                        bounded: candidate.bounded),
                  hit.distance <= tolerance else { continue }
            if candidate.kind == .bodyEdge, let depth = occlusionDepth,
               hit.rayT > depth + max(tolerance, 1e-3 * max(depth, 1)) { continue }
            hitAny = true
            guard liesIn(plane, candidate) else { continue }
            if let current = best {
                if candidate.kind > current.candidate.kind { continue }
                if candidate.kind == current.candidate.kind, hit.distance >= current.distance { continue }
            }
            best = (candidate, hit.distance)
        }
        if let best { return .picked(best.candidate) }
        return hitAny ? .notInPlane : .miss
    }

    /// The straight sides of a sketch entity, sketch-local: a line itself,
    /// or each side of a rectangle or polygon.
    static func straightSides(of entity: SketchEntity) -> [(SIMD2<Double>, SIMD2<Double>)] {
        let corners: [SIMD2<Double>]
        switch entity {
        case let .line(_, a, b):
            return [(a, b)]
        case let .rect(_, lo, hi):
            corners = [lo, SIMD2(hi.x, lo.y), hi, SIMD2(lo.x, hi.y)]
        case let .polygon(_, center, radius, sides, rotation):
            corners = SketchEntity.polygonPoints(center: center, radius: radius,
                                                 sides: sides, rotation: rotation)
        case .circle, .arc, .ellipse, .spline:
            return []
        }
        return corners.indices.map { (corners[$0], corners[($0 + 1) % corners.count]) }
    }

    /// The candidate as a sketch-local axis on `plane`.
    static func axis(of candidate: Candidate, in plane: SketchPlane) -> RevolveAxis {
        let a = plane.toLocal(candidate.start)
        let b = plane.toLocal(candidate.end)
        return RevolveAxis(point: a, direction: b - a)
    }

    /// Whether the (whole, infinite) line through the candidate lies in the
    /// plane, within a tolerance for float-built edges.
    static func liesIn(_ plane: SketchPlane, _ candidate: Candidate) -> Bool {
        let n = simd_normalize(plane.normal)
        let length = simd_length(candidate.end - candidate.start)
        guard length > 1e-9 else { return false }
        let magnitude = max(simd_length(candidate.start), simd_length(candidate.end),
                            simd_length(plane.origin), 1)
        let tol = max(1e-4, 1e-6 * magnitude)
        let d0 = simd_dot(candidate.start - plane.origin, n)
        let d1 = simd_dot(candidate.end - plane.origin, n)
        guard abs(d0) <= tol, abs(d1) <= tol else { return false }
        // Short edges: also require the direction to lie in the plane.
        return abs(simd_dot((candidate.end - candidate.start) / length, n)) <= 1e-4
    }

    /// Shortest distance between a ray (t >= 0) and a segment (or line),
    /// with the ray parameter of the closest point.
    static func rayDistance(origin o: SIMD3<Double>, direction u: SIMD3<Double>,
                            start a: SIMD3<Double>, end b: SIMD3<Double>,
                            bounded: Bool) -> (distance: Double, rayT: Double)? {
        let v = b - a
        let c = simd_dot(v, v)
        guard c > 1e-18 else { return nil }
        let w = o - a
        let bb = simd_dot(u, v)
        let d = simd_dot(u, w)
        let e = simd_dot(v, w)
        let den = c - bb * bb   // |u| = 1
        func clampS(_ s: Double) -> Double { bounded ? min(max(s, 0), 1) : s }
        var s = den > 1e-12 * c ? clampS((e - bb * d) / den) : clampS(e / c)
        var t = max(0, simd_dot(a + v * s - o, u))
        // One refinement after the clamps.
        s = clampS(simd_dot(o + u * t - a, v) / c)
        t = max(0, simd_dot(a + v * s - o, u))
        let distance = simd_length(o + u * t - (a + v * s))
        return distance.isFinite ? (distance, t) : nil
    }

    /// The straight edges of a body, world space: kernel edges whose
    /// segments all lie on one line (one candidate per edge), or, for a
    /// mesh body without kernel edges, each feature-edge segment.
    static func straightEdges(kernelSegments: [SIMD3<Float>]?, kernelIDs: [UInt32]?,
                              meshSegments: [SIMD3<Float>],
                              transform: simd_float4x4) -> [(SIMD3<Double>, SIMD3<Double>)] {
        func world(_ p: SIMD3<Float>) -> SIMD3<Double> {
            let q = transform * SIMD4(p, 1)
            return SIMD3(Double(q.x), Double(q.y), Double(q.z))
        }
        guard let segs = kernelSegments, let ids = kernelIDs,
              !ids.isEmpty, ids.count * 2 == segs.count else {
            var out: [(SIMD3<Double>, SIMD3<Double>)] = []
            var i = 0
            while i + 1 < meshSegments.count {
                out.append((world(meshSegments[i]), world(meshSegments[i + 1])))
                i += 2
            }
            return out
        }
        var grouped: [UInt32: [SIMD3<Double>]] = [:]
        var order: [UInt32] = []
        for (k, id) in ids.enumerated() {
            if grouped[id] == nil { order.append(id) }
            grouped[id, default: []].append(world(segs[2 * k]))
            grouped[id, default: []].append(world(segs[2 * k + 1]))
        }
        var out: [(SIMD3<Double>, SIMD3<Double>)] = []
        for id in order {
            guard let pts = grouped[id], let first = pts.first else { continue }
            // The farthest point from the first fixes the line.
            guard let far = pts.max(by: { simd_length($0 - first) < simd_length($1 - first) })
            else { continue }
            let length = simd_length(far - first)
            guard length > 1e-9 else { continue }
            let dir = (far - first) / length
            let tol = max(1e-5, 1e-4 * length)
            var lo = 0.0, hi = 0.0
            var straight = true
            for p in pts {
                let r = p - first
                let along = simd_dot(r, dir)
                if simd_length(r - dir * along) > tol { straight = false; break }
                lo = min(lo, along); hi = max(hi, along)
            }
            if straight { out.append((first + dir * lo, first + dir * hi)) }
        }
        return out
    }
}
