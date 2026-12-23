//
//  LoftLayout+Sampling.swift
//  modlr3d
//
//  Points on the loft's exact surfaces, the shared sample grid the preview
//  mesh and the self-intersection check are made from, and that check.
//

import Foundation
import simd

// MARK: - Evaluation

nonisolated extension LoftLayout.Surface {
    /// The v-control curves at `u`, and their u-derivatives.
    func controls(atU u: Double) -> (values: [SIMD4<Double>], du: [SIMD4<Double>]) {
        let spans = uBreaks.count - 1
        var k = 0
        while k < spans - 1, u > uBreaks[k + 1] { k += 1 }
        let a = uBreaks[k], b = uBreaks[k + 1]
        let t = b - a > 1e-15 ? min(max((u - a) / (b - a), 0), 1) : 0
        let first = k * uDegree
        var values: [SIMD4<Double>] = [], du: [SIMD4<Double>] = []
        values.reserveCapacity(poles.count)
        du.reserveCapacity(poles.count)
        for row in poles {
            let (p, d) = LoftLoop.homogeneous(Array(row[first...(first + uDegree)]), t)
            values.append(p)
            du.append(d / max(b - a, 1e-15))
        }
        return (values, du)
    }
}

nonisolated extension LoftLayout {
    /// Basis values and first derivatives at `v`, shared by every surface.
    struct VBasis {
        var values: [Double]
        var d1: [Double]
    }

    func vBasis(at v: Double) -> VBasis {
        guard let surface = families.first?.columns.first else { return VBasis(values: [], d1: []) }
        let count = surface.poles.count
        let ders = BSplineBasis.derivatives(
            knots: surface.vKnots, degree: surface.vDegree,
            span: BSplineBasis.span(knots: surface.vKnots, degree: surface.vDegree, at: v, count: count),
            at: v, upTo: 1)
        let i = BSplineBasis.span(knots: surface.vKnots, degree: surface.vDegree, at: v, count: count)
        var values = Array(repeating: 0.0, count: count), d1 = values
        for r in 0...surface.vDegree {
            values[i - surface.vDegree + r] = ders[0][r]
            d1[i - surface.vDegree + r] = ders[1][r]
        }
        return VBasis(values: values, d1: d1)
    }

    /// Point and unnormalised normal (u-tangent × v-tangent).
    static func sample(_ controls: (values: [SIMD4<Double>], du: [SIMD4<Double>]),
                       _ basis: VBasis) -> (point: SIMD3<Double>, du: SIMD3<Double>, dv: SIMD3<Double>) {
        var s = SIMD4<Double>.zero, su = SIMD4<Double>.zero, sv = SIMD4<Double>.zero
        for j in controls.values.indices {
            let n = basis.values[j], d = basis.d1[j]
            if n != 0 { s += n * controls.values[j]; su += n * controls.du[j] }
            if d != 0 { sv += d * controls.values[j] }
        }
        let p = SIMD3(s.x, s.y, s.z) / s.w
        let du = (SIMD3(su.x, su.y, su.z) - p * su.w) / s.w
        let dv = (SIMD3(sv.x, sv.y, sv.z) - p * sv.w) / s.w
        return (p, du, dv)
    }

    func point(family f: Int, column c: Int, u: Double, v: Double) -> SIMD3<Double> {
        let surface = families[f].columns[c]
        return LoftLayout.sample(surface.controls(atU: u), vBasis(at: v)).point
    }

    /// The surface derivative along v at a point.
    func vTangent(family f: Int, column c: Int, u: Double, v: Double) -> SIMD3<Double> {
        let surface = families[f].columns[c]
        return LoftLayout.sample(surface.controls(atU: u), vBasis(at: v)).dv
    }
}

// MARK: - Sample grid

nonisolated extension LoftLayout {
    /// Where the surfaces are sampled: the same v rows for every column (so
    /// neighbouring columns share their seam points), each column's own u.
    struct Grid {
        var v: [Double]
        /// Per family, per column, u values from 0 to 1.
        var u: [[[Double]]]
        /// Per family, per ring point: the column it starts (or -1 inside one).
        var corner: [[Int]]

        var triangleCount: Int {
            let around = u.reduce(0) { $0 + $1.reduce(0) { $0 + $1.count - 1 } }
            return 2 * around * (v.count - 1)
        }
    }

    /// `maxTurn` radians per facet, at most about `budget` wall triangles.
    func grid(maxTurn: Double, budget: Int, minRowsPerSpan: Int = 1) -> Grid {
        // u: the turn of each column's section curves and of its normal.
        var uCounts: [[Int]] = []
        let probeV = sectionV + zip(sectionV, sectionV.dropFirst()).map { ($0 + $1) / 2 }
        let bases = probeV.map(vBasis)
        for family in families {
            uCounts.append(family.columns.map { surface in
                var turn = 0.0
                for poles in surface.sectionPoles {
                    let points = poles.map(LoftLoop.project)
                    for i in 1..<max(1, points.count - 1) where points.count > 2 {
                        turn += LoftLayout.angle(points[i] - points[i - 1], points[i + 1] - points[i])
                    }
                }
                turn /= Double(max(1, surface.sectionPoles.count))
                var twist = 0.0
                let probes = [0.0, 0.25, 0.5, 0.75, 1.0].map { surface.controls(atU: $0) }
                for basis in bases {
                    let normals = probes.map { c -> SIMD3<Double> in
                        let s = LoftLayout.sample(c, basis)
                        return simd_cross(s.du, s.dv)
                    }
                    var t = 0.0
                    for k in 1..<normals.count { t += LoftLayout.angle(normals[k - 1], normals[k]) }
                    twist = max(twist, t)
                }
                let pieces = surface.uBreaks.count - 1
                return max(pieces, Int((max(turn, twist) / maxTurn).rounded(.up)), 1)
            })
        }
        // v: the turn along each span between sections.
        var vCounts: [Int] = []
        let spanCount = sectionV.count - 1
        for k in 0..<spanCount {
            let a = sectionV[k], b = sectionV[k + 1]
            let steps = 12
            let rowBases = (0...steps).map { vBasis(at: a + (b - a) * Double($0) / Double(steps)) }
            var worst = 0.0
            for family in families {
                for surface in family.columns {
                    for u in [0.0, 0.5, 1.0] {
                        let c = surface.controls(atU: u)
                        let samples = rowBases.map { LoftLayout.sample(c, $0) }
                        var t = 0.0, n = 0.0
                        for s in 1..<samples.count {
                            t += LoftLayout.angle(samples[s - 1].dv, samples[s].dv)
                            n += LoftLayout.angle(simd_cross(samples[s - 1].du, samples[s - 1].dv),
                                                  simd_cross(samples[s].du, samples[s].dv))
                        }
                        worst = max(worst, t, n)
                    }
                }
            }
            let linear = families.first?.columns.first?.vDegree == 1
            // Rows twice as fine: a bulge between sections loses volume fast.
            vCounts.append(max(minRowsPerSpan, linear ? 1 : 2, Int((2 * worst / maxTurn).rounded(.up))))
        }
        // Budget: thin both ways evenly.
        let around = uCounts.reduce(0) { $0 + $1.reduce(0, +) }
        let rows = vCounts.reduce(0, +)
        let estimate = 2 * around * rows
        if estimate > budget {
            let f = sqrt(Double(budget) / Double(estimate))
            for i in uCounts.indices {
                for j in uCounts[i].indices {
                    let surface = families[i].columns[j]
                    uCounts[i][j] = max(surface.uBreaks.count - 1, Int((Double(uCounts[i][j]) * f).rounded(.down)), 1)
                }
            }
            vCounts = vCounts.map { max(minRowsPerSpan, 1, Int((Double($0) * f).rounded(.down))) }
        }
        var v: [Double] = []
        for k in 0..<spanCount {
            let a = sectionV[k], b = sectionV[k + 1]
            for s in 0..<vCounts[k] { v.append(a + (b - a) * Double(s) / Double(vCounts[k])) }
        }
        v.append(sectionV[spanCount])
        var u: [[[Double]]] = [], corner: [[Int]] = []
        for (f, family) in families.enumerated() {
            var columns: [[Double]] = [], marks: [Int] = []
            for (c, surface) in family.columns.enumerated() {
                // Every span break of the column is a sample, so the facets
                // follow the exact pieces.
                let breaks = surface.uBreaks
                let n = uCounts[f][c]
                var values: [Double] = []
                let pieces = breaks.count - 1
                for k in 0..<pieces {
                    let share = max(1, Int((Double(n) * (breaks[k + 1] - breaks[k])).rounded()))
                    for s in 0..<share { values.append(breaks[k] + (breaks[k + 1] - breaks[k]) * Double(s) / Double(share)) }
                }
                values.append(1)
                columns.append(values)
                marks.append(c)
                marks += Array(repeating: -1, count: values.count - 2)
            }
            u.append(columns)
            corner.append(marks)
        }
        return Grid(v: v, u: u, corner: corner)
    }

    static func angle(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Double {
        let la = simd_length(a), lb = simd_length(b)
        guard la > 1e-15, lb > 1e-15 else { return 0 }
        return acos(max(-1, min(1, simd_dot(a, b) / (la * lb))))
    }

    /// The grid's points and normals: per family, per v row, per ring point.
    /// Each ring point carries the normals of the column arriving at it and
    /// the column leaving it (the same where the surface is smooth there).
    struct Rings {
        var points: [[[SIMD3<Double>]]]
        var arriving: [[[SIMD3<Double>]]]
        var leaving: [[[SIMD3<Double>]]]
        /// Ring point indices where a sharp corner runs along v.
        var creases: [[Int]]
        /// Rows where the walls fold back on themselves along v.
        var folds: Bool
    }

    func rings(_ grid: Grid) -> Rings {
        let bases = grid.v.map(vBasis)
        var points: [[[SIMD3<Double>]]] = [], arriving = points, leaving = points
        var creases: [[Int]] = []
        var folds = false
        for (f, family) in families.enumerated() {
            let columns = family.columns
            let ringCount = grid.u[f].reduce(0) { $0 + $1.count - 1 }
            var p = Array(repeating: Array(repeating: SIMD3<Double>.zero, count: ringCount), count: grid.v.count)
            var nIn = p, nOut = p
            var crease: [Int] = []
            var start = 0
            for (c, surface) in columns.enumerated() {
                let us = grid.u[f][c]
                for (k, u) in us.enumerated() {
                    let controls = surface.controls(atU: u)
                    var previous: SIMD3<Double>? = nil
                    for (r, basis) in bases.enumerated() {
                        let s = LoftLayout.sample(controls, basis)
                        var n = simd_cross(s.du, s.dv)
                        if simd_length(n) < 1e-12 * size * size {
                            // A degenerate tangent: look just beside it.
                            let shifted = LoftLayout.sample(surface.controls(atU: min(max(u + (u < 0.5 ? 1e-4 : -1e-4), 0), 1)), basis)
                            n = simd_cross(shifted.du, shifted.dv)
                        }
                        let l = simd_length(n)
                        n = l > 0 ? n / l : .zero
                        if let previous, simd_dot(previous, n) < 0 { folds = true }
                        previous = n
                        if k == us.count - 1 {
                            let index = (start + k) % ringCount
                            nIn[r][index] = n
                        } else {
                            let index = start + k
                            p[r][index] = s.point
                            if k == 0 {
                                nOut[r][index] = n
                            } else {
                                nIn[r][index] = n
                                nOut[r][index] = n
                            }
                        }
                    }
                }
                start += us.count - 1
            }
            // Column seams: smooth ones share one normal.
            start = 0
            for (c, _) in columns.enumerated() {
                let previousColumn = (c + columns.count - 1) % columns.count
                if family.smoothAfter[previousColumn] {
                    for r in 0..<grid.v.count {
                        let m = nIn[r][start] + nOut[r][start]
                        let l = simd_length(m)
                        let n = l > 1e-12 ? m / l : nOut[r][start]
                        nIn[r][start] = n
                        nOut[r][start] = n
                    }
                } else {
                    crease.append(start)
                }
                start += grid.u[f][c].count - 1
            }
            // A closed loft's last row is its first.
            if isPeriodic {
                p[grid.v.count - 1] = p[0]
                for r in [0, grid.v.count - 1] {
                    for i in 0..<ringCount {
                        let a = nIn[0][i] + nIn[grid.v.count - 1][i]
                        let b = nOut[0][i] + nOut[grid.v.count - 1][i]
                        nIn[r][i] = simd_length(a) > 1e-12 ? simd_normalize(a) : nIn[r][i]
                        nOut[r][i] = simd_length(b) > 1e-12 ? simd_normalize(b) : nOut[r][i]
                    }
                }
            }
            points.append(p)
            arriving.append(nIn)
            leaving.append(nOut)
            creases.append(crease)
        }
        return Rings(points: points, arriving: arriving, leaving: leaving, creases: creases, folds: folds)
    }

    /// Cap triangles over a section's rings (outer, then holes): indices into
    /// the concatenated ring points, counter-clockwise about `facing`.
    func capTriangles(_ rings: [[SIMD3<Double>]], section s: Int, facing: SIMD3<Double>) -> [Int] {
        let plane = planes[s]
        let local = rings.map { $0.map(plane.toLocal) }
        var lookup: [SIMD2<UInt64>: Int] = [:]
        var offset = 0
        for ring in local {
            for (i, q) in ring.enumerated() { lookup[SIMD2(q.x.bitPattern, q.y.bitPattern)] = offset + i }
            offset += ring.count
        }
        let (vertices, triangles) = PolygonTriangulator.triangulate(outer: local[0], holes: Array(local.dropFirst()))
        let flip = simd_dot(plane.normal, facing) < 0
        var out: [Int] = []
        out.reserveCapacity(triangles.count)
        for t in stride(from: 0, to: triangles.count - 2, by: 3) {
            let ids = [triangles[t], triangles[t + 1], triangles[t + 2]].compactMap { k -> Int? in
                let q = vertices[k]
                return lookup[SIMD2(q.x.bitPattern, q.y.bitPattern)]
            }
            guard ids.count == 3, Set(ids).count == 3 else { continue }
            out += flip ? [ids[0], ids[2], ids[1]] : ids
        }
        return out
    }
}

// MARK: - Self-intersection

nonisolated extension LoftLayout {
    /// Whether the walls and caps run into each other: a fold along v (the
    /// sections out of order) or two facets of a coarse sampling crossing.
    func selfIntersects() -> Bool {
        let grid = self.grid(maxTurn: 20 * Double.pi / 180, budget: 6_000, minRowsPerSpan: 4)
        let rings = self.rings(grid)
        if rings.folds { return true }
        var points: [SIMD3<Double>] = []
        var triangles: [SIMD3<Int32>] = []
        let rows = grid.v.count
        var rowStart: [[Int]] = []
        for family in rings.points {
            var starts: [Int] = []
            for r in 0..<rows {
                if isPeriodic, r == rows - 1 { starts.append(starts[0]); continue }
                starts.append(points.count)
                points += family[r]
            }
            rowStart.append(starts)
        }
        for (f, family) in rings.points.enumerated() {
            let n = family[0].count
            for r in 0..<(rows - 1) {
                let a = rowStart[f][r], b = rowStart[f][r + 1]
                for i in 0..<n {
                    let j = (i + 1) % n
                    triangles.append(SIMD3(Int32(a + i), Int32(a + j), Int32(b + j)))
                    triangles.append(SIMD3(Int32(a + i), Int32(b + j), Int32(b + i)))
                }
            }
        }
        if !isPeriodic {
            for (s, r) in [(0, 0), (planes.count - 1, rows - 1)] {
                var offsets: [Int] = []
                for f in rings.points.indices { offsets.append(rowStart[f][r]) }
                let rs = rings.points.map { $0[r] }
                var cumulative: [Int] = [0]
                for ring in rs { cumulative.append(cumulative[cumulative.count - 1] + ring.count) }
                let tri = capTriangles(rs, section: s, facing: travelNormals[s])
                func global(_ k: Int) -> Int32 {
                    var f = 0
                    while k >= cumulative[f + 1] { f += 1 }
                    return Int32(offsets[f] + k - cumulative[f])
                }
                for t in stride(from: 0, to: tri.count - 2, by: 3) {
                    triangles.append(SIMD3(global(tri[t]), global(tri[t + 1]), global(tri[t + 2])))
                }
            }
        }
        return LoftLayout.anyCrossing(points: points, triangles: triangles, size: size)
    }

    /// Triangle pairs that share no vertex and properly cross.
    static func anyCrossing(points: [SIMD3<Double>], triangles: [SIMD3<Int32>], size: Double) -> Bool {
        guard !triangles.isEmpty else { return false }
        struct Tri {
            var a, b, c: SIMD3<Double>
            var ids: SIMD3<Int32>
            var lo, hi: SIMD3<Double>
        }
        var lo = points[0], hi = points[0]
        for p in points { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        // Cells about a facet across: each lands in a few.
        var spans: [Double] = triangles.map { ids in
            let a = points[Int(ids.x)], b = points[Int(ids.y)], c = points[Int(ids.z)]
            let e = simd_max(a, simd_max(b, c)) - simd_min(a, simd_min(b, c))
            return max(e.x, e.y, e.z)
        }
        spans.sort()
        let extent = hi - lo
        let cell = max(spans[spans.count / 2], max(extent.x, extent.y, extent.z) / 256, 1e-9)
        let eps = 1e-7 * max(1, size)
        var tris: [Tri] = []
        tris.reserveCapacity(triangles.count)
        var buckets: [SIMD3<Int32>: [Int32]] = [:]
        for ids in triangles {
            let a = points[Int(ids.x)], b = points[Int(ids.y)], c = points[Int(ids.z)]
            let bl = simd_min(a, simd_min(b, c)), bh = simd_max(a, simd_max(b, c))
            let t = Int32(tris.count)
            tris.append(Tri(a: a, b: b, c: c, ids: ids, lo: bl - eps, hi: bh + eps))
            let l = SIMD3<Int32>((bl - lo) / cell), h = SIMD3<Int32>((bh - lo) / cell)
            guard (h.x - l.x + 1) * (h.y - l.y + 1) * (h.z - l.z + 1) < 4096 else { continue }
            for x in l.x...h.x { for y in l.y...h.y { for z in l.z...h.z {
                buckets[SIMD3(x, y, z), default: []].append(t)
            } } }
        }
        for (key, list) in buckets where list.count > 1 {
            for i in 0..<(list.count - 1) {
                let s = tris[Int(list[i])]
                for j in (i + 1)..<list.count {
                    let t = tris[Int(list[j])]
                    if any(s.hi .< t.lo) || any(t.hi .< s.lo) { continue }
                    // Each pair once: in the cell where their overlap starts.
                    if SIMD3<Int32>((simd_max(s.lo, t.lo) + eps - lo) / cell) != key { continue }
                    let shared = any(s.ids .== SIMD3(repeating: t.ids.x)) || any(s.ids .== SIMD3(repeating: t.ids.y))
                        || any(s.ids .== SIMD3(repeating: t.ids.z))
                    if shared { continue }
                    if crosses(s.a, s.b, s.c, t.a, t.b, t.c, eps: eps) { return true }
                }
            }
        }
        return false
    }

    /// Two triangles cross through each other's interiors (touching and
    /// coplanar overlap do not count).
    static func crosses(_ a0: SIMD3<Double>, _ a1: SIMD3<Double>, _ a2: SIMD3<Double>,
                        _ b0: SIMD3<Double>, _ b1: SIMD3<Double>, _ b2: SIMD3<Double>, eps: Double) -> Bool {
        let na = simd_cross(a1 - a0, a2 - a0), nb = simd_cross(b1 - b0, b2 - b0)
        let la = simd_length(na), lb = simd_length(nb)
        guard la > 1e-18, lb > 1e-18 else { return false }
        let ua = na / la, ub = nb / lb
        let db = SIMD3(simd_dot(b0 - a0, ua), simd_dot(b1 - a0, ua), simd_dot(b2 - a0, ua))
        if all(db .> -eps) || all(db .< eps) { return false }
        let da = SIMD3(simd_dot(a0 - b0, ub), simd_dot(a1 - b0, ub), simd_dot(a2 - b0, ub))
        if all(da .> -eps) || all(da .< eps) { return false }
        let line = simd_cross(ua, ub)
        let ll = simd_length(line)
        guard ll > 1e-12 else { return false }
        // Where each triangle's edges cross the other's plane, projected on
        // the line: plain scalars, this runs for every nearby pair.
        @inline(__always) func edge(_ p: SIMD3<Double>, _ q: SIMD3<Double>, _ vp: Double, _ vq: Double,
                                    _ lo: inout Double, _ hi: inout Double) {
            guard (vp > 0) != (vq > 0), abs(vp - vq) > 1e-18 else { return }
            let t = vp / (vp - vq)
            let x = simd_dot(p + (q - p) * t, line)
            if x < lo { lo = x }
            if x > hi { hi = x }
        }
        func interval(_ p0: SIMD3<Double>, _ p1: SIMD3<Double>, _ p2: SIMD3<Double>,
                      _ d: SIMD3<Double>) -> (Double, Double)? {
            var lo = Double.infinity, hi = -Double.infinity
            edge(p0, p1, d.x, d.y, &lo, &hi)
            edge(p1, p2, d.y, d.z, &lo, &hi)
            edge(p2, p0, d.z, d.x, &lo, &hi)
            return lo <= hi ? (lo, hi) : nil
        }
        guard let ia = interval(a0, a1, a2, da), let ib = interval(b0, b1, b2, db) else { return false }
        return min(ia.1, ib.1) - max(ia.0, ib.0) > eps * ll
    }
}
