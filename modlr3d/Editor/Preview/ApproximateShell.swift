//
//  ApproximateShell.swift
//  modlr3d
//
//  Cheap, kernel-free and CSG-free mesh preview of a shell (a body hollowed
//  to a wall, some planar faces left open), for dragging the wall thickness
//  at frame rate on bodies where the exact kernel is slow.
//
//  Every output vertex is `base + t * offset`, linear in the thickness t, so
//  `plan` does the topology work once per (body, open faces, corner style)
//  and `build` is one linear pass over flat arrays per drag tick.
//

import Foundation
import os
import simd

nonisolated enum ApproximateShell {

    /// Open-plane clamp for a moved inward vertex or edge endpoint: once
    /// `t > tCross`, project back onto the plane `dot(p, normal) = c`.
    struct Stop: Sendable {
        var tCross: Float
        var normal: SIMD3<Float>
        var c: Float
        static let none = Stop(tCross: .infinity, normal: .zero, c: 0)
    }

    /// One sign's output: vertices `base + t * off`, constant normals and
    /// triangles, and feature-edge endpoints that move the same way.
    struct Layout: Sendable {
        var base: [SIMD3<Float>] = []
        var off: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var indices: [UInt32] = []
        var edgeBase: [SIMD3<Float>] = []
        var edgeOff: [SIMD3<Float>] = []
        var vertexStops: [Stop] = []
        var edgeStops: [Stop] = []
    }

    /// The thickness-independent part of a shell preview, built once.
    struct Plan: Sendable {
        /// Used for t > 0: original skin kept, cavity skin moved in (mitred).
        var inward: Layout
        /// Used for t < 0: original skin becomes the cavity, new skin grows out.
        var outward: Layout
        /// Whether `outward` has rounded convex edges and corners (false when
        /// rounding was not asked for or the body fell back to mitres).
        let roundsOutside: Bool
        /// Trust limits: the first |t| (inward, outward) at which a moved
        /// wall triangle turns over (its area vector stops pointing along
        /// its original normal). At or past it the skin folds through
        /// itself and the mesh is garbage, so `build` returns nil.
        var maxInward: Float = .infinity
        var maxOutward: Float = .infinity
    }

    /// Facet normals closer than this (degrees) at a vertex are one smooth
    /// surface: a tessellated cylinder or fillet offsets along its averaged
    /// normal instead of mitring every facet crease.
    static let smoothAngleDegrees: Double = 20
    /// Arc segments per 90° of a rounded edge.
    static let segmentsPerQuarter = 6

    private static let weldQuantum: Float = 1e-5
    /// Mitre blow-up guard (near-parallel planes), in units of thickness.
    private static let maxShift: Double = 8

    private struct Key: Hashable {
        let x, y, z: Int64
        init(_ p: SIMD3<Float>) {
            let inv = 1 / ApproximateShell.weldQuantum
            x = MeshQuantize.key64(p.x, inverseQuantum: inv)
            y = MeshQuantize.key64(p.y, inverseQuantum: inv)
            z = MeshQuantize.key64(p.z, inverseQuantum: inv)
        }
    }

    @inline(__always)
    private static func edgeKey(_ a: Int32, _ b: Int32) -> UInt64 {
        (UInt64(UInt32(bitPattern: a)) << 32) | UInt64(UInt32(bitPattern: b))
    }

    /// A feature edge segment, with the welded vertices of its ends (-1 when
    /// an end is not a mesh vertex).
    private struct Segment {
        var p: SIMD3<Float>
        var q: SIMD3<Float>
        var a: Int32
        var b: Int32
    }

    /// Welded topology shared by the mitred and rounded layouts.
    private struct Topology {
        var wpos: [SIMD3<Float>] = []
        var weld: [Int32] = []
        var tw: [SIMD3<Int32>] = []
        var alive: [Bool] = []
        var facetN: [SIMD3<Double>] = []
        var openFace: [Int32] = []
        var openN: [SIMD3<Double>] = []
        var cornerNormal: [SIMD3<Double>] = []
        var cornerCluster: [Int32] = []
        var clusterNormal: [SIMD3<Double>] = []
        var clusterOpen: [Int32] = []
        var vertexClusterStart: [Int32] = []
        var vertexCornerStart: [Int32] = []
        var vertexCorners: [Int32] = []
        /// Per corner edge (corner k → k+1): the triangle across, or -1.
        var twin: [Int32] = []
        var edgeMap: [UInt64: Int32] = [:]
        var manifold = true
        var displacement: [SIMD3<Double>] = []
        var vertexStops: [Stop] = []
        var segments: [Segment] = []

        var triCount: Int { tw.count }

        func isOpen(_ t: Int) -> Bool { openFace[t] >= 0 }

        func corner(of w: Int32, in t: Int) -> Int {
            let v = tw[t]
            return v[0] == w ? 0 : (v[1] == w ? 1 : 2)
        }

        func tri(_ a: Int32, _ b: Int32) -> Int32 { edgeMap[ApproximateShell.edgeKey(a, b)] ?? -1 }
    }

    // MARK: - Plan

    /// The slow part: welds, solves per-vertex offsets and lays out both
    /// signs' skins, rims and edges. Off the main actor. Nil when the result
    /// could not be trusted (callers fall back to the exact kernel).
    static func plan(mesh: RenderMesh, edges: FeatureEdgeSet?, openFaces: [PlanarFace],
                     roundOutside: Bool) -> Plan? {
        guard var topo = topology(mesh: mesh, openFaces: openFaces) else { return nil }
        topo.segments = segments(edges: edges, topo: topo)
        guard let mitre = mitredLayouts(topo) else { return nil }
        var outward = mitre.outward
        var rounded = false
        if roundOutside, let round = roundedLayout(topo) {
            outward = round
            rounded = true
        }
        return Plan(inward: mitre.inward, outward: outward, roundsOutside: rounded,
                    maxInward: foldLimit(mitre.inward, sign: 1, openNormals: topo.openN),
                    maxOutward: foldLimit(outward, sign: -1))
    }

    /// The smallest s > 0 at which a triangle of `layout`, moved to
    /// t = sign * s, has its area vector reach zero along its original
    /// normal. Per triangle with edges e + t d the area vector is
    /// A0 + t (e1 × d2 + d1 × e2) + t² (d1 × d2), so the dot with n0 is a
    /// quadratic in t. Triangles degenerate at t = 0 (rims, arcs, slivers
    /// under 1e-6 of the largest) have no original normal and are skipped.
    ///
    /// Facets of a CURVED wall (a corner normal off the facet's own) are
    /// skipped too: a wall thicker than a fillet's radius turns that fillet's
    /// thin strip over inside the wall, where it doesn't show, and must not
    /// cost the whole body its preview. The flat walls still bound the rest;
    /// inward, each world axis bounds it by full span when one end is open
    /// (only the opposite wall moves inward) or half span when closed.
    static func foldLimit(_ layout: Layout, sign: Double,
                          openNormals: [SIMD3<Double>] = []) -> Float {
        let idx = layout.indices
        guard idx.count >= 3 else { return .infinity }
        func d(_ v: SIMD3<Float>) -> SIMD3<Double> { SIMD3(Double(v.x), Double(v.y), Double(v.z)) }
        var largest = 0.0
        var i = 0
        while i + 2 < idx.count {
            let p0 = d(layout.base[Int(idx[i])]), p1 = d(layout.base[Int(idx[i + 1])]),
                p2 = d(layout.base[Int(idx[i + 2])])
            largest = max(largest, simd_length(simd_cross(p1 - p0, p2 - p0)))
            i += 3
        }
        guard largest > 0 else { return .infinity }
        let floor = largest * 1e-6
        var limit = Double.infinity
        var hasCurved = false
        i = 0
        while i + 2 < idx.count {
            let a = Int(idx[i]), b = Int(idx[i + 1]), c = Int(idx[i + 2])
            i += 3
            let p0 = d(layout.base[a]), o0 = d(layout.off[a]) * sign
            let e1 = d(layout.base[b]) - p0, e2 = d(layout.base[c]) - p0
            let d1 = d(layout.off[b]) * sign - o0, d2 = d(layout.off[c]) * sign - o0
            let a0 = simd_cross(e1, e2)
            let area = simd_length(a0)
            guard area > floor else { continue }
            let n0 = a0 / area
            // The cavity skin's normals are reversed, hence the abs. Tight
            // (about 0.1°): a finely meshed fillet's facets are only 1-2° apart.
            func offFacet(_ v: Int) -> Bool { abs(simd_dot(d(layout.normals[v]), n0)) < 1 - 1e-6 }
            if offFacet(a) || offFacet(b) || offFacet(c) {
                hasCurved = true
                continue
            }
            let qa = simd_dot(simd_cross(d1, d2), n0)          // s²
            let qb = simd_dot(simd_cross(e1, d2) + simd_cross(d1, e2), n0) // s
            let qc = area                                      // 1
            if let root = firstPositiveRoot(a: qa, b: qb, c: qc), root < limit { limit = root }
        }
        if hasCurved, sign > 0 {
            var lo = layout.base[0], hi = layout.base[0]
            for p in layout.base { lo = simd_min(lo, p); hi = simd_max(hi, p) }
            let span = hi - lo
            let axes: [SIMD3<Double>] = [SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1)]
            var bound = Double.infinity
            for a in 0..<3 {
                let axis = axes[a]
                let hasPosOpen = openNormals.contains { simd_dot($0, axis) > 0.99 }
                let hasNegOpen = openNormals.contains { simd_dot($0, -axis) > 0.99 }
                if hasPosOpen && hasNegOpen { continue }
                let axisBound = (hasPosOpen || hasNegOpen) ? Double(span[a]) : Double(span[a]) / 2
                if axisBound < bound { bound = axisBound }
            }
            if !bound.isFinite || bound <= 0 {
                bound = Double(simd_length(span)) / 2
            }
            if bound > 0 { limit = min(limit, bound) }
        }
        return limit.isFinite ? Float(limit) : .infinity
    }

    /// The smallest root s > 0 of a s² + b s + c (c > 0), or nil.
    private static func firstPositiveRoot(a: Double, b: Double, c: Double) -> Double? {
        let scale = max(abs(b), sqrt(abs(a) * c), 1e-300)
        if abs(a) * c <= 1e-12 * scale * scale {
            return b < 0 ? -c / b : nil
        }
        var disc = b * b - 4 * a * c
        // A face shrinking evenly in both directions touches zero at a
        // DOUBLE root; rounding can push its discriminant a hair negative.
        if disc < 0, disc > -1e-9 * (b * b + 4 * abs(a * c)) { disc = 0 }
        guard disc >= 0 else { return nil }
        let sq = disc.squareRoot()
        // Stable pair: q = -(b + sign(b) sq) / 2; roots q / a and c / q.
        let q = -0.5 * (b + (b >= 0 ? sq : -sq))
        var roots: [Double] = []
        if q != 0 { roots.append(c / q) }
        if a != 0 { roots.append(q / a) }
        return roots.filter { $0 > 0 }.min()
    }

    private static func topology(mesh: RenderMesh, openFaces: [PlanarFace]) -> Topology? {
        let indices = mesh.indices
        let positions = mesh.positions
        let triCount = indices.count / 3
        guard triCount > 0, indices.count % 3 == 0, !positions.isEmpty else { return nil }
        var topo = Topology()

        // Weld by position.
        var keyMap = [Key: Int32](minimumCapacity: positions.count)
        topo.weld = [Int32](repeating: 0, count: positions.count)
        topo.wpos.reserveCapacity(positions.count)
        for i in 0..<positions.count {
            let p = positions[i]
            guard p.x.isFinite, p.y.isFinite, p.z.isFinite else { return nil }
            let k = Key(p)
            if let w = keyMap[k] {
                topo.weld[i] = w
            } else {
                let w = Int32(topo.wpos.count)
                keyMap[k] = w
                topo.wpos.append(p)
                topo.weld[i] = w
            }
        }
        let wCount = topo.wpos.count

        // Open faces.
        topo.openFace = [Int32](repeating: -1, count: triCount)
        topo.openN.reserveCapacity(openFaces.count)
        for (fi, face) in openFaces.enumerated() {
            let n = SIMD3<Double>(face.normal)
            let len = simd_length(n)
            guard len.isFinite, len > 0.5 else { return nil }
            topo.openN.append(n / len)
            for t in face.triangles {
                guard t >= 0, t < triCount else { return nil }
                topo.openFace[t] = Int32(fi)
            }
        }

        // Triangles, facet normals, corner normals and corner weights.
        topo.tw = [SIMD3<Int32>](repeating: .zero, count: triCount)
        topo.alive = [Bool](repeating: false, count: triCount)
        topo.facetN = [SIMD3<Double>](repeating: .zero, count: triCount)
        topo.cornerNormal = [SIMD3<Double>](repeating: .zero, count: triCount * 3)
        var cornerWeight = [Double](repeating: 0, count: triCount * 3)
        let normals = mesh.normals.count == positions.count ? mesh.normals : []
        var cornerCount = [Int32](repeating: 0, count: wCount + 1)
        for t in 0..<triCount {
            var w = SIMD3<Int32>()
            for k in 0..<3 {
                let i = Int(indices[t * 3 + k])
                guard i < positions.count else { return nil }
                w[k] = topo.weld[i]
            }
            topo.tw[t] = w
            guard w[0] != w[1], w[1] != w[2], w[0] != w[2] else { continue }
            let p0 = SIMD3<Double>(topo.wpos[Int(w[0])])
            let p1 = SIMD3<Double>(topo.wpos[Int(w[1])])
            let p2 = SIMD3<Double>(topo.wpos[Int(w[2])])
            let c = simd_cross(p1 - p0, p2 - p0)
            let len = simd_length(c)
            guard len > 1e-14 else { continue }
            let fn = c / len
            topo.facetN[t] = fn
            topo.alive[t] = true
            let ps = [p0, p1, p2]
            for k in 0..<3 {
                let e1 = simd_normalize(ps[(k + 1) % 3] - ps[k])
                let e2 = simd_normalize(ps[(k + 2) % 3] - ps[k])
                cornerWeight[t * 3 + k] = acos(max(-1, min(1, simd_dot(e1, e2))))
                var n = fn
                if topo.openFace[t] >= 0 {
                    n = topo.openN[Int(topo.openFace[t])]
                } else if !normals.isEmpty {
                    let m = SIMD3<Double>(normals[Int(indices[t * 3 + k])])
                    let ml = simd_length(m)
                    if ml.isFinite, ml > 1e-6, simd_dot(m / ml, fn) > 0.5 { n = m / ml }
                }
                topo.cornerNormal[t * 3 + k] = n
                cornerCount[Int(w[k]) + 1] += 1
            }
        }

        // Corners per welded vertex (CSR).
        for i in 0..<wCount { cornerCount[i + 1] += cornerCount[i] }
        topo.vertexCornerStart = cornerCount
        var fill = cornerCount
        topo.vertexCorners = [Int32](repeating: 0, count: Int(cornerCount[wCount]))
        for t in 0..<triCount where topo.alive[t] {
            for k in 0..<3 {
                let w = Int(topo.tw[t][k])
                topo.vertexCorners[Int(fill[w])] = Int32(t * 3 + k)
                fill[w] += 1
            }
        }

        // Normal clusters per vertex: one per open plane, one per smooth wall surface.
        let cosSmooth = cos(smoothAngleDegrees * .pi / 180)
        topo.cornerCluster = [Int32](repeating: -1, count: triCount * 3)
        topo.vertexClusterStart = [Int32](repeating: 0, count: wCount + 1)
        topo.clusterNormal.reserveCapacity(wCount * 2)
        topo.clusterOpen.reserveCapacity(wCount * 2)
        var seeds: [SIMD3<Double>] = []
        var sums: [SIMD3<Double>] = []
        for w in 0..<wCount {
            let start = topo.clusterNormal.count
            topo.vertexClusterStart[w] = Int32(start)
            seeds.removeAll(keepingCapacity: true)
            sums.removeAll(keepingCapacity: true)
            for ci in Int(topo.vertexCornerStart[w])..<Int(topo.vertexCornerStart[w + 1]) {
                let c = Int(topo.vertexCorners[ci])
                let t = c / 3
                let n = topo.cornerNormal[c]
                let open = topo.openFace[t]
                var found = -1
                for j in 0..<seeds.count {
                    let jo = topo.clusterOpen[start + j]
                    if open >= 0 {
                        if jo >= 0, simd_dot(seeds[j], n) > 0.9999 { found = j; break }
                    } else if jo < 0, simd_dot(seeds[j], n) > cosSmooth {
                        found = j; break
                    }
                }
                if found < 0 {
                    found = seeds.count
                    seeds.append(n)
                    sums.append(.zero)
                    topo.clusterNormal.append(n)
                    topo.clusterOpen.append(open)
                }
                sums[found] += n * max(cornerWeight[c], 1e-9)
                topo.cornerCluster[c] = Int32(start + found)
            }
            for j in 0..<seeds.count where topo.clusterOpen[start + j] < 0 {
                let l = simd_length(sums[j])
                topo.clusterNormal[start + j] = l > 1e-12 ? sums[j] / l : seeds[j]
            }
        }
        topo.vertexClusterStart[wCount] = Int32(topo.clusterNormal.count)

        // Directed edges.
        topo.edgeMap.reserveCapacity(triCount * 3)
        var duplicate = Set<UInt64>()
        for t in 0..<triCount where topo.alive[t] {
            let v = topo.tw[t]
            for k in 0..<3 {
                let key = edgeKey(v[k], v[(k + 1) % 3])
                if topo.edgeMap.updateValue(Int32(t), forKey: key) != nil { duplicate.insert(key) }
            }
        }
        topo.twin = [Int32](repeating: -1, count: triCount * 3)
        for t in 0..<triCount where topo.alive[t] {
            let v = topo.tw[t]
            for k in 0..<3 {
                let a = v[k], b = v[(k + 1) % 3]
                let fwd = edgeKey(a, b), back = edgeKey(b, a)
                let bad = duplicate.contains(fwd) || duplicate.contains(back)
                let other = bad ? -1 : (topo.edgeMap[back] ?? -1)
                topo.twin[t * 3 + k] = other
                if other < 0 {
                    topo.manifold = false
                    // An open face's boundary must be clean to place its rim.
                    if topo.openFace[t] >= 0 { return nil }
                }
            }
        }

        // Mitred displacement per unit thickness: n·d = -1 on walls, 0 on open planes.
        topo.displacement = [SIMD3<Double>](repeating: .zero, count: wCount)
        for w in 0..<wCount {
            let lo = Int(topo.vertexClusterStart[w]), hi = Int(topo.vertexClusterStart[w + 1])
            var hasWall = false
            var a = simd_double3x3(diagonal: SIMD3(repeating: 1e-9))
            var b = SIMD3<Double>()
            for c in lo..<hi {
                let n = topo.clusterNormal[c]
                var target = 0.0
                if topo.clusterOpen[c] < 0 {
                    // A wall coplanar with an open plane at this vertex yields to it.
                    var shadowed = false
                    for o in lo..<hi where topo.clusterOpen[o] >= 0 && simd_dot(topo.clusterNormal[o], n) > 0.9999 {
                        shadowed = true
                    }
                    if shadowed { continue }
                    hasWall = true
                    target = -1
                }
                a += simd_double3x3(columns: (n * n.x, n * n.y, n * n.z))
                b += n * target
            }
            guard hasWall else { continue }
            var d = SymmetricSolve.solve(a, b)
            let len = simd_length(d)
            guard len.isFinite else { return nil }
            if len > maxShift { d *= maxShift / len }
            topo.displacement[w] = d
        }

        // Inward open-plane stops: where a moved vertex rises through an open
        // face's own triangles, clamp it onto that plane from tCross onward.
        topo.vertexStops = [Stop](repeating: .none, count: wCount)
        if !openFaces.isEmpty {
            struct OpenPlane2D {
                var n: SIMD3<Double>
                var c: Double
                var u: SIMD3<Double>
                var v: SIMD3<Double>
                var minUV: SIMD2<Double>
                var maxUV: SIMD2<Double>
                var tris: [(SIMD2<Double>, SIMD2<Double>, SIMD2<Double>)]
            }
            var planes: [OpenPlane2D] = []
            planes.reserveCapacity(openFaces.count)
            for (fi, face) in openFaces.enumerated() where !face.triangles.isEmpty {
                let n = topo.openN[fi]
                let ref = abs(n.x) < 0.9 ? SIMD3<Double>(1, 0, 0) : SIMD3<Double>(0, 1, 0)
                let u = simd_normalize(simd_cross(n, ref))
                let v = simd_cross(n, u)
                let firstTri = face.triangles[0]
                let p0 = SIMD3<Double>(topo.wpos[Int(topo.tw[firstTri][0])])
                let c = simd_dot(p0, n)
                var minUV = SIMD2<Double>(repeating: .infinity)
                var maxUV = SIMD2<Double>(repeating: -.infinity)
                var tris: [(SIMD2<Double>, SIMD2<Double>, SIMD2<Double>)] = []
                tris.reserveCapacity(face.triangles.count)
                for t in face.triangles where topo.alive[t] {
                    let wv = topo.tw[t]
                    let a = SIMD3<Double>(topo.wpos[Int(wv[0])])
                    let b = SIMD3<Double>(topo.wpos[Int(wv[1])])
                    let d = SIMD3<Double>(topo.wpos[Int(wv[2])])
                    let a2 = SIMD2(simd_dot(a, u), simd_dot(a, v))
                    let b2 = SIMD2(simd_dot(b, u), simd_dot(b, v))
                    let d2 = SIMD2(simd_dot(d, u), simd_dot(d, v))
                    minUV = simd_min(minUV, simd_min(a2, simd_min(b2, d2)))
                    maxUV = simd_max(maxUV, simd_max(a2, simd_max(b2, d2)))
                    tris.append((a2, b2, d2))
                }
                if !tris.isEmpty {
                    planes.append(OpenPlane2D(n: n, c: c, u: u, v: v, minUV: minUV, maxUV: maxUV, tris: tris))
                }
            }
            @inline(__always)
            func inTriangle(_ p: SIMD2<Double>, _ a: SIMD2<Double>, _ b: SIMD2<Double>, _ c: SIMD2<Double>) -> Bool {
                let s1 = (b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x)
                let s2 = (c.x - b.x) * (p.y - b.y) - (c.y - b.y) * (p.x - b.x)
                let s3 = (a.x - c.x) * (p.y - c.y) - (a.y - c.y) * (p.x - c.x)
                let eps = 1e-6
                let hasNeg = (s1 < -eps) || (s2 < -eps) || (s3 < -eps)
                let hasPos = (s1 > eps) || (s2 > eps) || (s3 > eps)
                return !(hasNeg && hasPos)
            }
            if !planes.isEmpty {
                for w in 0..<wCount {
                    let off = topo.displacement[w]
                    let base = SIMD3<Double>(topo.wpos[w])
                    var best = Stop.none
                    for plane in planes {
                        let rise = simd_dot(off, plane.n)
                        guard rise > 1e-9 else { continue }
                        let depth = plane.c - simd_dot(base, plane.n)
                        guard depth > 1e-5 else { continue }
                        let tCross = depth / rise
                        guard tCross < Double(best.tCross) else { continue }
                        let crossing = base + off * tCross
                        let uv = SIMD2(simd_dot(crossing, plane.u), simd_dot(crossing, plane.v))
                        let pad = 1e-5
                        guard uv.x >= plane.minUV.x - pad, uv.x <= plane.maxUV.x + pad,
                              uv.y >= plane.minUV.y - pad, uv.y <= plane.maxUV.y + pad else { continue }
                        if plane.tris.contains(where: { inTriangle(uv, $0.0, $0.1, $0.2) }) {
                            best = Stop(tCross: Float(tCross), normal: SIMD3<Float>(plane.n), c: Float(plane.c))
                        }
                    }
                    topo.vertexStops[w] = best
                }
            }
        }
        return topo
    }

    /// The feature edges to carry: the given ones, or every crease of the mesh.
    private static func segments(edges: FeatureEdgeSet?, topo: Topology) -> [Segment] {
        var out: [Segment] = []
        if let edges {
            var keyMap = [Key: Int32](minimumCapacity: topo.wpos.count)
            for (i, p) in topo.wpos.enumerated() { keyMap[Key(p)] = Int32(i) }
            out.reserveCapacity(edges.segmentCount)
            var i = 0
            while i + 1 < edges.segments.count {
                let p = edges.segments[i], q = edges.segments[i + 1]
                i += 2
                guard p.x.isFinite, p.y.isFinite, p.z.isFinite,
                      q.x.isFinite, q.y.isFinite, q.z.isFinite else { continue }
                out.append(Segment(p: p, q: q, a: keyMap[Key(p)] ?? -1, b: keyMap[Key(q)] ?? -1))
            }
            return out
        }
        for t in 0..<topo.triCount where topo.alive[t] {
            let v = topo.tw[t]
            for k in 0..<3 {
                let a = v[k], b = v[(k + 1) % 3]
                let t2 = Int(topo.twin[t * 3 + k])
                if t2 >= 0, a > b { continue }
                var crease = t2 < 0
                if t2 >= 0 {
                    let o1 = topo.openFace[t], o2 = topo.openFace[t2]
                    if o1 >= 0, o2 >= 0 {
                        crease = simd_dot(topo.openN[Int(o1)], topo.openN[Int(o2)]) < 0.9999
                    } else if o1 >= 0 || o2 >= 0 {
                        crease = true
                    } else {
                        crease = topo.cornerCluster[t * 3 + k] != topo.cornerCluster[t2 * 3 + topo.corner(of: a, in: t2)]
                            || topo.cornerCluster[t * 3 + (k + 1) % 3] != topo.cornerCluster[t2 * 3 + topo.corner(of: b, in: t2)]
                    }
                }
                if crease {
                    out.append(Segment(p: topo.wpos[Int(a)], q: topo.wpos[Int(b)], a: a, b: b))
                }
            }
        }
        return out
    }

    private static func finite(_ v: SIMD3<Float>) -> Bool { v.x.isFinite && v.y.isFinite && v.z.isFinite }

    // MARK: Mitred layouts

    private static func mitredLayouts(_ topo: Topology) -> (inward: Layout, outward: Layout)? {
        let triCount = topo.triCount
        var base: [SIMD3<Float>] = [], off: [SIMD3<Float>] = []
        var nIn: [SIMD3<Float>] = [], nOut: [SIMD3<Float>] = []
        var iIn: [UInt32] = [], iOut: [UInt32] = []
        var vStops: [Stop] = []
        var hasVertexStop = false
        base.reserveCapacity(triCount * 2)
        off.reserveCapacity(triCount * 2)
        nIn.reserveCapacity(triCount * 2)
        nOut.reserveCapacity(triCount * 2)
        iIn.reserveCapacity(triCount * 6)
        iOut.reserveCapacity(triCount * 6)
        vStops.reserveCapacity(triCount * 2)
        let wCount = topo.wpos.count
        let dispF = topo.displacement.map { SIMD3<Float>($0) }

        // Skins: one vertex per (welded vertex, cluster) on each skin.
        var origOut = [Int32](repeating: -1, count: topo.clusterNormal.count)
        var movedOut = [Int32](repeating: -1, count: topo.clusterNormal.count)
        func skinVertex(_ c: Int, _ w: Int, moved: Bool) -> UInt32 {
            if moved, movedOut[c] >= 0 { return UInt32(movedOut[c]) }
            if !moved, origOut[c] >= 0 { return UInt32(origOut[c]) }
            let idx = Int32(base.count)
            let n = SIMD3<Float>(topo.clusterNormal[c])
            base.append(topo.wpos[w])
            off.append(moved ? dispF[w] : .zero)
            nIn.append(moved ? -n : n)
            nOut.append(moved ? n : -n)
            let stop = moved ? topo.vertexStops[w] : .none
            if stop.tCross.isFinite { hasVertexStop = true }
            vStops.append(stop)
            if moved { movedOut[c] = idx } else { origOut[c] = idx }
            return UInt32(idx)
        }
        for t in 0..<triCount where topo.alive[t] && !topo.isOpen(t) {
            var o = SIMD3<UInt32>(), m = SIMD3<UInt32>()
            for k in 0..<3 {
                let c = Int(topo.cornerCluster[t * 3 + k])
                let w = Int(topo.tw[t][k])
                o[k] = skinVertex(c, w, moved: false)
                m[k] = skinVertex(c, w, moved: true)
            }
            iIn.append(contentsOf: [o[0], o[1], o[2], m[0], m[2], m[1]])
            iOut.append(contentsOf: [o[0], o[2], o[1], m[0], m[1], m[2]])
        }

        // Rim bands on the open planes, along every open/wall boundary edge.
        for t in 0..<triCount where topo.alive[t] && topo.isOpen(t) {
            let n = topo.openN[Int(topo.openFace[t])]
            let nf = SIMD3<Float>(n)
            for k in 0..<3 {
                let t2 = Int(topo.twin[t * 3 + k])
                guard t2 >= 0, !topo.isOpen(t2) else { continue }
                let a = Int(topo.tw[t][k]), b = Int(topo.tw[t][(k + 1) % 3])
                let pa = SIMD3<Double>(topo.wpos[a]), pb = SIMD3<Double>(topo.wpos[b])
                let qa = pa + topo.displacement[a], qb = pb + topo.displacement[b]
                let s = simd_dot(simd_cross(pb - pa, qb - pa) + simd_cross(qb - pa, qa - pa), n)
                let i0 = UInt32(base.count)
                base.append(contentsOf: [topo.wpos[a], topo.wpos[b], topo.wpos[a], topo.wpos[b]])
                off.append(contentsOf: [.zero, .zero, dispF[a], dispF[b]])
                nIn.append(contentsOf: [nf, nf, nf, nf])
                nOut.append(contentsOf: [nf, nf, nf, nf])
                vStops.append(contentsOf: [.none, .none, .none, .none])
                let (A, B, A2, B2) = (i0, i0 + 1, i0 + 2, i0 + 3)
                let left: [UInt32] = [A, B, B2, A, B2, A2]
                let right: [UInt32] = [A, B2, B, A, A2, B2]
                // Positive thickness moves the inner edge to the inside of the face.
                iIn.append(contentsOf: s >= 0 ? left : right)
                iOut.append(contentsOf: s >= 0 ? right : left)
            }
        }

        // Edges: the originals, plus each one's moved copy (none between two open faces).
        var eb: [SIMD3<Float>] = [], eo: [SIMD3<Float>] = [], eStops: [Stop] = []
        var hasEdgeStop = false
        eb.reserveCapacity(topo.segments.count * 4)
        eo.reserveCapacity(topo.segments.count * 4)
        eStops.reserveCapacity(topo.segments.count * 4)
        for s in topo.segments {
            eb.append(contentsOf: [s.p, s.q])
            eo.append(contentsOf: [.zero, .zero])
            eStops.append(contentsOf: [.none, .none])
        }
        for s in topo.segments where s.a >= 0 && s.b >= 0 && s.a < wCount && s.b < wCount {
            let t1 = topo.tri(s.a, s.b), t2 = topo.tri(s.b, s.a)
            if t1 < 0 && t2 < 0 { continue }
            let open1 = t1 < 0 || topo.isOpen(Int(t1)), open2 = t2 < 0 || topo.isOpen(Int(t2))
            if open1 && open2 { continue }
            eb.append(contentsOf: [s.p, s.q])
            eo.append(contentsOf: [dispF[Int(s.a)], dispF[Int(s.b)]])
            let sa = topo.vertexStops[Int(s.a)]
            let sb = topo.vertexStops[Int(s.b)]
            if sa.tCross.isFinite || sb.tCross.isFinite { hasEdgeStop = true }
            eStops.append(contentsOf: [sa, sb])
        }

        guard base.allSatisfy(finite), off.allSatisfy(finite) else { return nil }
        let inward = Layout(
            base: base, off: off, normals: nIn, indices: iIn, edgeBase: eb, edgeOff: eo,
            vertexStops: hasVertexStop ? vStops : [],
            edgeStops: hasEdgeStop ? eStops : [])
        let outward = Layout(base: base, off: off, normals: nOut, indices: iOut, edgeBase: eb, edgeOff: eo)
        return (inward, outward)
    }

    // MARK: Rounded outward layout

    private struct SharpEdge {
        var t1: Int, t2: Int
        var a: Int32, b: Int32
        var gA1: Int32, gA2: Int32, gB1: Int32, gB2: Int32
    }

    /// The grown skin with an arc strip of radius |t| along each sharp convex
    /// edge and a spherical patch at each corner. Nil (mitre instead) on a
    /// concave edge, a non-manifold fan or a vertex it cannot triangulate.
    private static func roundedLayout(_ topo: Topology) -> Layout? {
        guard topo.manifold else { return nil }
        let triCount = topo.triCount
        let wCount = topo.wpos.count
        let clusterCount = topo.clusterNormal.count
        var clusterVertex = [Int32](repeating: 0, count: clusterCount)
        for w in 0..<wCount {
            for c in Int(topo.vertexClusterStart[w])..<Int(topo.vertexClusterStart[w + 1]) {
                clusterVertex[c] = Int32(w)
            }
        }

        // 1. Sharp wall/wall edges: all convex, or no rounding at all.
        var sharp: [SharpEdge] = []
        var maxAngle = 0.0
        for t in 0..<triCount where topo.alive[t] && !topo.isOpen(t) {
            let v = topo.tw[t]
            for k in 0..<3 {
                let a = v[k], b = v[(k + 1) % 3]
                guard a < b else { continue }
                let t2 = Int(topo.twin[t * 3 + k])
                guard t2 >= 0 else { return nil }
                if topo.isOpen(t2) { continue }
                let gA1 = topo.cornerCluster[t * 3 + k], gB1 = topo.cornerCluster[t * 3 + (k + 1) % 3]
                let gA2 = topo.cornerCluster[t2 * 3 + topo.corner(of: a, in: t2)]
                let gB2 = topo.cornerCluster[t2 * 3 + topo.corner(of: b, in: t2)]
                let sameA = gA1 == gA2, sameB = gB1 == gB2
                if sameA && sameB { continue }
                guard !sameA, !sameB else { return nil }
                let v2 = topo.tw[t2]
                let c2 = Int(v2[0] != a && v2[0] != b ? v2[0] : (v2[1] != a && v2[1] != b ? v2[1] : v2[2]))
                let toC = SIMD3<Double>(topo.wpos[c2]) - SIMD3<Double>(topo.wpos[Int(a)])
                let l = simd_length(toC)
                guard l > 0, simd_dot(toC / l, topo.facetN[t]) < -1e-4 else { return nil } // concave
                for (g, h) in [(gA1, gA2), (gB1, gB2)] {
                    let cosA = simd_dot(topo.clusterNormal[Int(g)], topo.clusterNormal[Int(h)])
                    guard cosA > -0.995 else { return nil }
                    maxAngle = max(maxAngle, acos(max(-1, min(1, cosA))))
                }
                sharp.append(SharpEdge(t1: t, t2: t2, a: a, b: b, gA1: gA1, gA2: gA2, gB1: gB1, gB2: gB2))
            }
        }
        let segs = max(1, Int((maxAngle / (.pi / 2 / Double(segmentsPerQuarter)) - 1e-6).rounded(.up)))

        var L = Layout()
        L.base.reserveCapacity(triCount * 2 + sharp.count * segs)
        L.off.reserveCapacity(L.base.capacity)
        L.normals.reserveCapacity(L.base.capacity)
        L.indices.reserveCapacity(triCount * 6 + sharp.count * segs * 6)
        func add(_ w: Int, dir: SIMD3<Double>, normal: SIMD3<Double>) -> UInt32 {
            L.base.append(topo.wpos[w])
            L.off.append(SIMD3<Float>(-dir))   // position = w + |t| dir, t < 0
            L.normals.append(SIMD3<Float>(normal))
            return UInt32(L.base.count - 1)
        }

        // 2. Per wall cluster: the grown point's direction.
        var pDir = [SIMD3<Double>](repeating: .zero, count: clusterCount)
        for w in 0..<wCount {
            let lo = Int(topo.vertexClusterStart[w]), hi = Int(topo.vertexClusterStart[w + 1])
            let opens = (lo..<hi).filter { topo.clusterOpen[$0] >= 0 }
            for g in lo..<hi where topo.clusterOpen[g] < 0 {
                let n = topo.clusterNormal[g]
                if opens.isEmpty { pDir[g] = n; continue }
                var a = simd_double3x3(diagonal: SIMD3(repeating: 1e-9))
                a += simd_double3x3(columns: (n * n.x, n * n.y, n * n.z))
                let b = n
                for o in opens {
                    let m = topo.clusterNormal[o]
                    a += simd_double3x3(columns: (m * m.x, m * m.y, m * m.z))
                }
                let d = SymmetricSolve.solve(a, b)
                let len = simd_length(d)
                guard len.isFinite, len <= maxShift else { return nil }
                pDir[g] = d
            }
        }
        var pOut = [Int32](repeating: -1, count: clusterCount)
        func point(_ g: Int32) -> UInt32 {
            let gi = Int(g)
            if pOut[gi] >= 0 { return UInt32(pOut[gi]) }
            let i = add(Int(clusterVertex[gi]), dir: pDir[gi], normal: topo.clusterNormal[gi])
            pOut[gi] = Int32(i)
            return i
        }

        // 3. Fans: walk each vertex's triangles in order, place arcs and patches.
        var arcs = [UInt64: [UInt32]]()          // (g < h) → k+1 points from g to h
        var arcDirs = [UInt64: [SIMD3<Double>]]()
        var openArcs: [[UInt32]] = []            // cut arcs at open vertices, for edges
        func arc(_ g: Int32, _ h: Int32) -> [UInt32]? {
            guard let a = arcs[edgeKey(min(g, h), max(g, h))] else { return nil }
            return g < h ? a : a.reversed()
        }
        var ring: [Int32] = []
        var runs: [Int32] = []
        var runEdge: [Int32] = []
        for w32 in 0..<Int32(wCount) {
            let w = Int(w32)
            let lo = Int(topo.vertexClusterStart[w]), hi = Int(topo.vertexClusterStart[w + 1])
            var wallCount = 0, openCount = 0
            for c in lo..<hi { if topo.clusterOpen[c] >= 0 { openCount += 1 } else { wallCount += 1 } }
            guard wallCount > 0 else { continue }
            let cs = Int(topo.vertexCornerStart[w]), ce = Int(topo.vertexCornerStart[w + 1])
            let n = ce - cs
            if wallCount == 1 { continue }
            // Walk: tri (w, x, y) → the tri across y→w.
            ring.removeAll(keepingCapacity: true)
            let first = Int(topo.vertexCorners[cs])
            var cur = first
            for step in 0..<n {
                ring.append(Int32(cur))
                let t = cur / 3, k = cur % 3
                let nt = Int(topo.twin[t * 3 + (k + 2) % 3])
                guard nt >= 0 else { return nil }
                cur = nt * 3 + topo.corner(of: w32, in: nt)
                if cur == first { guard step == n - 1 else { return nil }; break }
            }
            guard cur == first, ring.count == n else { return nil }
            if openCount > 0 {
                // Rotate to start just after the open run.
                var transitions = 0
                var startAt = -1
                for i in 0..<n {
                    let o1 = topo.isOpen(Int(ring[i]) / 3), o2 = topo.isOpen(Int(ring[(i + 1) % n]) / 3)
                    if o1 != o2 { transitions += 1; if o1 { startAt = (i + 1) % n } }
                }
                guard transitions == 2, startAt >= 0 else { return nil }
                if openCount >= 2 && wallCount >= 2 { return nil }
                ring = Array(ring[startAt...] + ring[..<startAt])
            }
            // Compress to the cluster sequence, remembering the vertex across each change.
            runs.removeAll(keepingCapacity: true)
            runEdge.removeAll(keepingCapacity: true)
            for c in ring {
                let t = Int(c) / 3
                if topo.isOpen(t) { break }
                let g = topo.cornerCluster[Int(c)]
                if let last = runs.last {
                    if last != g {
                        runs.append(g)
                        runEdge.append(topo.tw[t][(Int(c) % 3 + 1) % 3]) // shared edge w→x of this tri
                    }
                } else {
                    runs.append(g)
                }
            }
            if openCount == 0, runs.count > 1 {
                if runs.first == runs.last {
                    // The walk began inside a run: its two ends are one surface.
                    runs.removeLast()
                } else {
                    // Closing change (last → first), across the first tri's w→x edge.
                    let c0 = Int(ring[0])
                    runEdge.append(topo.tw[c0 / 3][(c0 % 3 + 1) % 3])
                }
            }
            guard Set(runs).count == runs.count else { return nil }
            let m = runs.count
            guard m >= 2 else { continue }
            let openN = openCount > 0
                ? topo.clusterNormal[(lo..<hi).first { topo.clusterOpen[$0] >= 0 }!] : SIMD3<Double>()
            let transitions = openCount > 0 ? m - 1 : m
            for i in 0..<transitions {
                let g = runs[i], h = runs[(i + 1) % m]
                let key = edgeKey(min(g, h), max(g, h))
                if arcs[key] != nil { continue }
                let n1 = topo.clusterNormal[Int(min(g, h))], n2 = topo.clusterNormal[Int(max(g, h))]
                let ang = acos(max(-1, min(1, simd_dot(n1, n2))))
                let sinA = sin(ang)
                guard sinA > 1e-6 else { return nil }
                var pts: [UInt32] = [point(min(g, h))]
                var dirs: [SIMD3<Double>] = [pDir[Int(min(g, h))]]
                var e = SIMD3<Double>()
                if openCount > 0 {
                    e = SIMD3<Double>(topo.wpos[Int(runEdge[i])]) - SIMD3<Double>(topo.wpos[w])
                    e = simd_normalize(e)
                    guard abs(simd_dot(e, openN)) > 0.05 else { return nil }
                }
                for j in 1..<segs {
                    let s = Double(j) / Double(segs)
                    let u = (sin((1 - s) * ang) * n1 + sin(s * ang) * n2) / sinA
                    var dir = u
                    if openCount > 0 { dir += -(simd_dot(u, openN) / simd_dot(e, openN)) * e }
                    pts.append(add(w, dir: dir, normal: u))
                    dirs.append(dir)
                }
                pts.append(point(max(g, h)))
                dirs.append(pDir[Int(max(g, h))])
                arcs[key] = pts
                arcDirs[key] = dirs
            }
            if openCount > 0 {
                // Rim fan in the open plane, between the cut arcs.
                var chainDir: [SIMD3<Double>] = []
                for i in 0..<transitions {
                    let g = runs[i], h = runs[i + 1]
                    guard let a = arc(g, h) else { return nil }
                    let key = edgeKey(min(g, h), max(g, h))
                    let d = g < h ? arcDirs[key]! : arcDirs[key]!.reversed()
                    openArcs.append(a)
                    if chainDir.isEmpty { chainDir.append(d[0]) }
                    chainDir.append(contentsOf: d.dropFirst())
                }
                let nf = openN
                let center = add(w, dir: .zero, normal: nf)
                var copies: [UInt32] = []
                for d in chainDir { copies.append(add(w, dir: d, normal: nf)) }
                for j in 0..<(copies.count - 1) {
                    L.indices.append(contentsOf: [center, copies[j], copies[j + 1]])
                }
            } else if m >= 3 {
                // Spherical patch: fan from the mean direction.
                var boundary: [UInt32] = []
                var sum = SIMD3<Double>()
                for i in 0..<m {
                    let g = runs[i], h = runs[(i + 1) % m]
                    guard let a = arc(g, h) else { return nil }
                    let key = edgeKey(min(g, h), max(g, h))
                    let d = arcDirs[key]!
                    for x in d { sum += x }
                    boundary.append(contentsOf: a.dropLast())
                }
                let l = simd_length(sum)
                guard l > 1e-9 else { return nil }
                let cdir = sum / l
                let center = add(w, dir: cdir, normal: cdir)
                for j in 0..<boundary.count {
                    L.indices.append(contentsOf: [center, boundary[j], boundary[(j + 1) % boundary.count]])
                }
            }
        }

        // 4. Grown wall triangles (outer skin, original winding).
        for t in 0..<triCount where topo.alive[t] && !topo.isOpen(t) {
            L.indices.append(point(topo.cornerCluster[t * 3]))
            L.indices.append(point(topo.cornerCluster[t * 3 + 1]))
            L.indices.append(point(topo.cornerCluster[t * 3 + 2]))
        }

        // 5. Arc strips along sharp edges.
        for e in sharp {
            guard let arcA = arc(e.gA1, e.gA2), let arcB = arc(e.gB1, e.gB2),
                  arcA.count == segs + 1, arcB.count == segs + 1 else { return nil }
            for i in 0..<segs {
                L.indices.append(contentsOf: [arcB[i], arcA[i], arcA[i + 1], arcB[i], arcA[i + 1], arcB[i + 1]])
            }
        }

        // 6. Cavity: the original skin, reversed.
        var origOut = [Int32](repeating: -1, count: clusterCount)
        for t in 0..<triCount where topo.alive[t] && !topo.isOpen(t) {
            var o = [UInt32](repeating: 0, count: 3)
            for k in 0..<3 {
                let c = Int(topo.cornerCluster[t * 3 + k])
                if origOut[c] < 0 {
                    origOut[c] = Int32(add(Int(topo.tw[t][k]), dir: .zero, normal: -topo.clusterNormal[c]))
                }
                o[k] = UInt32(origOut[c])
            }
            L.indices.append(contentsOf: [o[0], o[2], o[1]])
        }

        // 7. Rim quads along open boundary edges.
        for t in 0..<triCount where topo.alive[t] && topo.isOpen(t) {
            let nf = topo.openN[Int(topo.openFace[t])]
            for k in 0..<3 {
                let t2 = Int(topo.twin[t * 3 + k])
                guard t2 >= 0, !topo.isOpen(t2) else { continue }
                let a = topo.tw[t][k], b = topo.tw[t][(k + 1) % 3]
                let gA = Int(topo.cornerCluster[t2 * 3 + topo.corner(of: a, in: t2)])
                let gB = Int(topo.cornerCluster[t2 * 3 + topo.corner(of: b, in: t2)])
                let A = add(Int(a), dir: .zero, normal: nf), B = add(Int(b), dir: .zero, normal: nf)
                let PA = add(Int(a), dir: pDir[gA], normal: nf), PB = add(Int(b), dir: pDir[gB], normal: nf)
                L.indices.append(contentsOf: [PA, PB, B, PA, B, A])
            }
        }

        // 8. Edges: originals; grown tangent lines; cut arcs at open faces.
        for s in topo.segments {
            L.edgeBase.append(contentsOf: [s.p, s.q])
            L.edgeOff.append(contentsOf: [.zero, .zero])
        }
        func grownLine(_ ga: Int, _ gb: Int) {
            L.edgeBase.append(contentsOf: [topo.wpos[Int(clusterVertex[ga])], topo.wpos[Int(clusterVertex[gb])]])
            L.edgeOff.append(contentsOf: [SIMD3<Float>(-pDir[ga]), SIMD3<Float>(-pDir[gb])])
        }
        for s in topo.segments where s.a >= 0 && s.b >= 0 && s.a < wCount && s.b < wCount {
            var seen: [(Int, Int)] = []
            for t in [topo.tri(s.a, s.b), topo.tri(s.b, s.a)] where t >= 0 && !topo.isOpen(Int(t)) {
                let ga = Int(topo.cornerCluster[Int(t) * 3 + topo.corner(of: s.a, in: Int(t))])
                let gb = Int(topo.cornerCluster[Int(t) * 3 + topo.corner(of: s.b, in: Int(t))])
                if seen.contains(where: { $0 == (ga, gb) }) { continue }
                seen.append((ga, gb))
                grownLine(ga, gb)
            }
        }
        for a in openArcs {
            for j in 0..<(a.count - 1) {
                L.edgeBase.append(contentsOf: [L.base[Int(a[j])], L.base[Int(a[j + 1])]])
                L.edgeOff.append(contentsOf: [L.off[Int(a[j])], L.off[Int(a[j + 1])]])
            }
        }

        guard L.base.allSatisfy(finite), L.off.allSatisfy(finite), L.edgeOff.allSatisfy(finite) else { return nil }
        return L
    }

    // MARK: - Build

    /// One drag tick: positions and edges at body-local signed thickness `t`
    /// (positive hollows inward, negative grows outward). Nil for zero or
    /// non-finite thickness.
    static func build(_ plan: Plan, thickness t: Float) -> (mesh: RenderMesh, edges: FeatureEdgeSet)? {
        guard t.isFinite, t != 0 else { return nil }
        // Past the fold the moved skin turns inside out: not a preview.
        guard t > 0 ? t < plan.maxInward : -t < plan.maxOutward else { return nil }
        #if DEBUG
        Debug.recordBuild()
        #endif
        let layout = t > 0 ? plan.inward : plan.outward
        var positions = affine(layout.base, layout.off, t)
        var normals = layout.normals
        var edgePoints = affine(layout.edgeBase, layout.edgeOff, t)
        if t > 0 {
            if !layout.vertexStops.isEmpty {
                for i in 0..<positions.count {
                    let stop = layout.vertexStops[i]
                    if t > stop.tCross {
                        var p = positions[i]
                        p -= stop.normal * (simd_dot(p, stop.normal) - stop.c)
                        positions[i] = p
                        normals[i] = stop.normal
                    }
                }
            }
            if !layout.edgeStops.isEmpty {
                for i in 0..<edgePoints.count {
                    let stop = layout.edgeStops[i]
                    if t > stop.tCross {
                        var p = edgePoints[i]
                        p -= stop.normal * (simd_dot(p, stop.normal) - stop.c)
                        edgePoints[i] = p
                    }
                }
            }
        }
        let mesh = RenderMesh(positions: positions, normals: normals, indices: layout.indices)
        return (mesh, FeatureEdgeSet(segments: edgePoints))
    }

    private static func affine(_ base: [SIMD3<Float>], _ off: [SIMD3<Float>], _ t: Float) -> [SIMD3<Float>] {
        let n = base.count
        return [SIMD3<Float>](unsafeUninitializedCapacity: n) { buffer, count in
            base.withUnsafeBufferPointer { b in
                off.withUnsafeBufferPointer { o in
                    for i in 0..<n { buffer[i] = b[i] + t * o[i] }
                }
            }
            count = n
        }
    }

    #if DEBUG
    enum Debug {
        private static let countLock = OSAllocatedUnfairLock(initialState: 0)
        static var buildCount: Int { countLock.withLock { $0 } }
        static func recordBuild() { countLock.withLock { $0 += 1 } }
        static func reset() { countLock.withLock { $0 = 0 } }
    }
    #endif
}
