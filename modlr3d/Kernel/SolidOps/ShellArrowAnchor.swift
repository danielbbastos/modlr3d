//
//  ShellArrowAnchor.swift
//  modlr3d
//
//  Where Shell's drag arrow sits on an open face: pure geometry, no session.
//

import simd

nonisolated enum ShellArrowAnchor {
    /// An anchor on a face's outer boundary and the in-plane direction that
    /// points INTO the face there, both in the body's local space.
    struct Anchor: Equatable {
        var point: SIMD3<Double>
        var inward: SIMD3<Double>
    }

    /// The midpoint of the face's longest outline segment (collinear
    /// neighbours merged first) and the inward in-plane unit normal there.
    /// Near-ties go to the segment whose midpoint is highest along `up`
    /// (local space; pass the body's world up brought into local space),
    /// then to the lexicographically smallest midpoint, so the choice is
    /// deterministic. Nil for a degenerate outline.
    static func anchor(for face: PlanarFace, up: SIMD3<Double> = SIMD3(0, 1, 0)) -> Anchor? {
        var pts = face.outline
        if pts.count > 1, simd_distance(pts[0], pts[pts.count - 1]) < 1e-9 { pts.removeLast() }
        // Drop repeated points, then merge collinear runs.
        pts = dedupe(pts)
        var changed = true
        while changed, pts.count > 3 {
            changed = false
            for i in 0..<pts.count {
                let a = pts[(i + pts.count - 1) % pts.count], b = pts[i], c = pts[(i + 1) % pts.count]
                let u = b - a, v = c - b
                let lu = simd_length(u), lv = simd_length(v)
                let cross = u.x * v.y - u.y * v.x
                if abs(cross) <= 1e-6 * lu * lv, simd_dot(u, v) > 0 {
                    pts.remove(at: i)
                    changed = true
                    break
                }
            }
        }
        guard pts.count >= 3 else { return nil }
        // The outline is documented CCW; check, so the left normal is inward
        // on any simple outline, concave included.
        var area2 = 0.0
        for i in 0..<pts.count {
            let p = pts[i], q = pts[(i + 1) % pts.count]
            area2 += p.x * q.y - q.x * p.y
        }
        guard abs(area2) > 1e-12 else { return nil }
        let ccw = area2 > 0

        struct Candidate { var length: Double; var mid: SIMD2<Double>; var inward2: SIMD2<Double>; var height: Double }
        var candidates: [Candidate] = []
        for i in 0..<pts.count {
            let p = pts[i], q = pts[(i + 1) % pts.count]
            let d = q - p
            let length = simd_length(d)
            guard length > 1e-9 else { continue }
            let dir = d / length
            let left = SIMD2(-dir.y, dir.x)
            let mid = (p + q) / 2
            candidates.append(Candidate(
                length: length, mid: mid, inward2: ccw ? left : -left,
                height: simd_dot(toLocal(mid, face), up)))
        }
        guard let longest = candidates.map(\.length).max() else { return nil }
        let tied = candidates.filter { $0.length >= longest * (1 - 1e-3) }
        let best = tied.min { a, b in
            if abs(a.height - b.height) > 1e-6 { return a.height > b.height }
            if abs(a.mid.x - b.mid.x) > 1e-9 { return a.mid.x < b.mid.x }
            return a.mid.y < b.mid.y
        }!
        let inward = face.basisX * best.inward2.x + face.basisY * best.inward2.y
        return Anchor(point: toLocal(best.mid, face), inward: simd_normalize(inward))
    }

    private static func toLocal(_ p: SIMD2<Double>, _ face: PlanarFace) -> SIMD3<Double> {
        face.origin + face.basisX * p.x + face.basisY * p.y
    }

    private static func dedupe(_ pts: [SIMD2<Double>]) -> [SIMD2<Double>] {
        var out: [SIMD2<Double>] = []
        for p in pts where out.last.map({ simd_distance($0, p) > 1e-9 }) ?? true { out.append(p) }
        if out.count > 1, simd_distance(out[0], out[out.count - 1]) <= 1e-9 { out.removeLast() }
        return out
    }
}
