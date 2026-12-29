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

    /// Anchor for a closed shell (no open face), in body-local space.
    /// Casts a ray along `-up` through the bounding-box centre and takes the
    /// highest hit along `up` (including shared triangle edges). If nothing is
    /// hit (e.g. a ring with an open centre), falls back to the centroid of
    /// the highest triangle whose normal faces `up`, breaking ties by larger
    /// area then lower triangle index. `inward` is the negated outward normal
    /// (interpolated from mesh normals when valid, else the facet normal).
    static func closedAnchor(mesh: RenderMesh, up: SIMD3<Double>) -> Anchor? {
        let positions = mesh.positions
        let indices = mesh.indices
        let triCount = indices.count / 3
        guard !positions.isEmpty, triCount > 0 else { return nil }
        let upLen = simd_length(up)
        guard upLen.isFinite, upLen > 1e-12 else { return nil }
        let u = up / upLen

        let aabb = mesh.localAABB
        let lo = SIMD3<Double>(Double(aabb.min.x), Double(aabb.min.y), Double(aabb.min.z))
        let hi = SIMD3<Double>(Double(aabb.max.x), Double(aabb.max.y), Double(aabb.max.z))
        let center = (lo + hi) * 0.5
        let diag = simd_length(hi - lo)
        guard diag.isFinite, diag > 1e-12 else { return nil }

        let hasNormals = mesh.normals.count == positions.count
        let origin = center + u * (diag + 1.0)
        let dir = -u

        func dbl(_ v: SIMD3<Float>) -> SIMD3<Double> { SIMD3(Double(v.x), Double(v.y), Double(v.z)) }
        func finiteVec(_ v: SIMD3<Double>) -> Bool { v.x.isFinite && v.y.isFinite && v.z.isFinite }

        var bestHit: (height: Double, dotUp: Double, index: Int, point: SIMD3<Double>, outward: SIMD3<Double>)?
        var bestFallback: (height: Double, area2: Double, index: Int, point: SIMD3<Double>, outward: SIMD3<Double>)?

        for t in 0..<triCount {
            let i0 = Int(indices[t * 3]), i1 = Int(indices[t * 3 + 1]), i2 = Int(indices[t * 3 + 2])
            guard i0 < positions.count, i1 < positions.count, i2 < positions.count else { continue }
            let a = dbl(positions[i0]), b = dbl(positions[i1]), c = dbl(positions[i2])
            let e1 = b - a, e2 = c - a
            let cross = simd_cross(e1, e2)
            let area2 = simd_length(cross)
            guard area2.isFinite, area2 > 1e-14 else { continue }
            let facetN = cross / area2

            // Möller–Trumbore with inclusive edge tolerance so shared edges hit.
            let p = simd_cross(dir, e2)
            let det = simd_dot(e1, p)
            if abs(det) > 1e-12 {
                let inv = 1 / det
                let s = origin - a
                let bu = simd_dot(s, p) * inv
                if bu >= -1e-9 && bu <= 1 + 1e-9 {
                    let q = simd_cross(s, e1)
                    let bv = simd_dot(dir, q) * inv
                    if bv >= -1e-9 && bu + bv <= 1 + 1e-9 {
                        let rayT = simd_dot(e2, q) * inv
                        if rayT > 0 {
                            let hitPoint = origin + dir * rayT
                            let height = simd_dot(hitPoint, u)
                            var outward = facetN
                            if hasNormals {
                                let w1 = min(1.0, max(0.0, bu))
                                let w2 = min(1.0, max(0.0, bv))
                                let w0 = max(0.0, 1.0 - w1 - w2)
                                let interp = dbl(mesh.normals[i0]) * w0
                                    + dbl(mesh.normals[i1]) * w1
                                    + dbl(mesh.normals[i2]) * w2
                                let ilen = simd_length(interp)
                                if finiteVec(interp), ilen > 1e-6 { outward = interp / ilen }
                            }
                            let dotUp = simd_dot(outward, u)
                            let better: Bool
                            if let cur = bestHit {
                                if abs(height - cur.height) > 1e-9 {
                                    better = height > cur.height
                                } else if abs(dotUp - cur.dotUp) > 1e-9 {
                                    better = dotUp > cur.dotUp
                                } else {
                                    better = t < cur.index
                                }
                            } else {
                                better = true
                            }
                            if better {
                                bestHit = (height, dotUp, t, hitPoint, outward)
                            }
                        }
                    }
                }
            }

            // Fallback candidate: triangle facing `up`.
            if simd_dot(facetN, u) > 0 {
                let centroid = (a + b + c) / 3.0
                let height = simd_dot(centroid, u)
                let better: Bool
                if let cur = bestFallback {
                    if abs(height - cur.height) > 1e-9 {
                        better = height > cur.height
                    } else if abs(area2 - cur.area2) > 1e-9 {
                        better = area2 > cur.area2
                    } else {
                        better = t < cur.index
                    }
                } else {
                    better = true
                }
                if better {
                    var outward = facetN
                    if hasNormals {
                        let avg = dbl(mesh.normals[i0]) + dbl(mesh.normals[i1]) + dbl(mesh.normals[i2])
                        let alen = simd_length(avg)
                        if finiteVec(avg), alen > 1e-6 { outward = avg / alen }
                    }
                    bestFallback = (height, area2, t, centroid, outward)
                }
            }
        }

        if let hit = bestHit {
            return Anchor(point: hit.point, inward: simd_normalize(-hit.outward))
        }
        if let fb = bestFallback {
            return Anchor(point: fb.point, inward: simd_normalize(-fb.outward))
        }
        return nil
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
