//
//  EdgeTopology.swift
//  modlr3d
//
//  Enumerates SELECTABLE straight edges from a triangle mesh, retaining the
//  two adjacent face normals and endpoints that a chamfer/fillet needs. This is
//  the richer sibling of `FeatureEdgeExtractor` (which throws adjacency away and
//  returns bare segments for display). Crease edges that are collinear, share an
//  endpoint, and border the SAME pair of faces are merged into one maximal
//  straight edge, so a box edge subdivided by an upstream boolean still reads as
//  a single pickable edge.
//
//  All geometry is in the mesh's LOCAL space (the same space `RenderMesh`
//  positions live in); callers transform by the body matrix for world picking.
//

import Foundation
import simd

/// One pickable straight edge: two endpoints plus the outward normals of the
/// two faces it borders. `isConvex` is true when the solid fills the wedge
/// between the faces (an external edge) — only convex edges chamfer/fillet by
/// material removal in the mesh kernel.
nonisolated struct SelectableEdge: Equatable, Sendable {
    var start: SIMD3<Float>
    var end: SIMD3<Float>
    var normalA: SIMD3<Float>
    var normalB: SIMD3<Float>
    var isConvex: Bool
    var kernelEdge: Int? = nil

    var midpoint: SIMD3<Float> { (start + end) / 2 }
    var length: Float { simd_length(end - start) }
    var direction: SIMD3<Float> {
        let d = end - start
        let l = simd_length(d)
        return l > 1e-9 ? d / l : SIMD3<Float>(0, 0, 1)
    }
}

nonisolated enum EdgeTopology {
    /// The weld key `selectableEdges` uses, for code that must agree with it.
    static func weldKey(_ p: SIMD3<Float>) -> SIMD3<Int64> {
        let k = PositionKey(p)
        return SIMD3(k.x, k.y, k.z)
    }

    /// Position welding quantum (matches FeatureEdgeExtractor).
    private static let quantum: Float = 1e-5

    private struct PositionKey: Hashable {
        let x, y, z: Int64
        init(_ p: SIMD3<Float>) {
            let inv = 1 / EdgeTopology.quantum
            // key64: a raw Int32/Int64(_: Float) traps on NaN, and an Int32
            // key at this quantum saturates at ±21 m — which silently WELDED
            // far-apart vertices together instead. Int64 + NaN guard.
            x = MeshQuantize.key64(p.x, inverseQuantum: inv)
            y = MeshQuantize.key64(p.y, inverseQuantum: inv)
            z = MeshQuantize.key64(p.z, inverseQuantum: inv)
        }
    }

    private struct EdgeKey: Hashable {
        let a, b: Int
        init(_ i: Int, _ j: Int) { if i < j { a = i; b = j } else { a = j; b = i } }
    }

    /// A crease edge with resolved geometry before merging.
    private struct RawEdge {
        var a: Int          // topo vertex id
        var b: Int          // topo vertex id
        var normalA: SIMD3<Float>
        var normalB: SIMD3<Float>
        var isConvex: Bool
        var kernelEdge: Int?
    }

    /// One triangle's side of an edge: its outward normal, and whether its
    /// winding walks the edge from the lower topo id to the higher.
    private struct EdgeSide {
        var normal: SIMD3<Float>
        var forward: Bool
    }

    static func selectableEdges(
        from mesh: RenderMesh,
        angleThresholdDegrees: Float = 20
    ) -> [SelectableEdge] {
        // The default table is asked for on every body tap and edge pick:
        // worked out once per mesh.
        guard angleThresholdDegrees == 20 else {
            return buildSelectableEdges(from: mesh, angleThresholdDegrees: angleThresholdDegrees)
        }
        return mesh.derivedMemo.value { DefaultEdges(edges: buildSelectableEdges(from: mesh, angleThresholdDegrees: 20)) }.edges
    }

    /// `selectableEdges`' memo slot (its own type, so it never meets another table).
    private struct DefaultEdges { var edges: [SelectableEdge] }

    private static func buildSelectableEdges(
        from mesh: RenderMesh,
        angleThresholdDegrees: Float
    ) -> [SelectableEdge] {
        guard mesh.triangleCount > 0 else { return [] }

        // 1. Weld positions into topological vertex ids.
        var topoID = [Int](repeating: 0, count: mesh.positions.count)
        var lookup = [PositionKey: Int]()
        var topoPositions = [SIMD3<Float>]()
        for (i, p) in mesh.positions.enumerated() {
            let key = PositionKey(p)
            if let existing = lookup[key] {
                topoID[i] = existing
            } else {
                let id = topoPositions.count
                lookup[key] = id
                topoPositions.append(p)
                topoID[i] = id
            }
        }

        // 2. Map each undirected topo edge → its adjacent faces.
        var edgeFaces = [EdgeKey: [EdgeSide]]()
        // As `FeatureEdgeExtractor`: what is drawn is what can be picked.
        let regions = mesh.kernelEdgeSegments == nil ? mesh.validFaceRegions : nil
        var edgeRegions = [EdgeKey: [RegionSide]]()
        var triangle = 0
        while triangle < mesh.triangleCount {
            let i0 = Int(mesh.indices[triangle * 3])
            let i1 = Int(mesh.indices[triangle * 3 + 1])
            let i2 = Int(mesh.indices[triangle * 3 + 2])
            triangle += 1
            let p0 = mesh.positions[i0], p1 = mesh.positions[i1], p2 = mesh.positions[i2]
            let cross = simd_cross(p1 - p0, p2 - p0)
            let area = simd_length(cross)
            guard area > 1e-12 else { continue }
            let normal = cross / area
            let t0 = topoID[i0], t1 = topoID[i1], t2 = topoID[i2]
            guard t0 != t1, t1 != t2, t2 != t0 else { continue }
            edgeFaces[EdgeKey(t0, t1), default: []].append(EdgeSide(normal: normal, forward: t0 < t1))
            edgeFaces[EdgeKey(t1, t2), default: []].append(EdgeSide(normal: normal, forward: t1 < t2))
            edgeFaces[EdgeKey(t2, t0), default: []].append(EdgeSide(normal: normal, forward: t2 < t0))
            if let regions {
                for (s, t, i, j) in [(t0, t1, i0, i1), (t1, t2, i1, i2), (t2, t0, i2, i0)] {
                    edgeRegions[EdgeKey(s, t), default: []].append(RegionSide(
                        region: regions[triangle - 1], a: UInt32(s < t ? i : j), b: UInt32(s < t ? j : i)))
                }
            }
        }

        // 3. Keep manifold edges (exactly 2 faces) that are real edges.
        //    Boundary / non-manifold edges aren't chamfer-able. On a body
        //    tessellated from a B-rep the kernel says which: its edges,
        //    tangent ones included, and no bends inside one curved face.
        //    Otherwise an edge is a crease past the threshold.
        var kernelMap: [EdgeKey: Int]?
        if let segments = mesh.kernelEdgeSegments {
            let ids = mesh.kernelEdgeIDs
            let hasIDs = (ids?.count ?? -1) * 2 == segments.count
            var map = [EdgeKey: Int]()
            var i = 0
            while i + 1 < segments.count {
                if let a = lookup[PositionKey(segments[i])],
                   let b = lookup[PositionKey(segments[i + 1])], a != b {
                    map[EdgeKey(a, b)] = hasIDs ? Int(ids![i / 2]) : 0
                }
                i += 2
            }
            kernelMap = map
        }
        let cosThreshold = cos(angleThresholdDegrees * .pi / 180)
        let centroid = topoPositions.reduce(SIMD3<Float>(repeating: 0), +)
            / Float(max(topoPositions.count, 1))
        var raw = [RawEdge]()
        for (edge, sides) in edgeFaces where sides.count == 2 {
            let kernelEdge: Int?
            if let kernelMap {
                guard let rawID = kernelMap[edge] else { continue }
                kernelEdge = rawID > 0 ? rawID : nil
            } else {
                let crease = simd_dot(sides[0].normal, sides[1].normal) < cosThreshold
                if let sides = edgeRegions[edge], sides.count == 2 {
                    guard RegionSide.isEdge(sides[0], sides[1], crease: crease) else { continue }
                } else {
                    guard crease else { continue }
                }
                kernelEdge = nil
            }
            raw.append(RawEdge(
                a: edge.a, b: edge.b,
                normalA: sides[0].normal, normalB: sides[1].normal,
                isConvex: isConvexEdge(
                    from: topoPositions[edge.a], to: topoPositions[edge.b],
                    sideA: sides[0], sideB: sides[1],
                    centroid: centroid),
                kernelEdge: kernelEdge))
        }

        // 4. Merge collinear, connected, same-face-pair crease edges into
        //    maximal straight edges.
        let merged = mergeCollinear(raw, positions: topoPositions)

        // 5. Finalize: classify convexity.
        return merged.map { edge in
            let start = topoPositions[edge.a]
            let end = topoPositions[edge.b]
            return SelectableEdge(
                start: start,
                end: end,
                normalA: edge.normalA,
                normalB: edge.normalB,
                isConvex: edge.isConvex,
                kernelEdge: edge.kernelEdge
            )
        }
    }

    // MARK: - Merging

    /// Group raw crease edges by (line, face-pair, convexity) and stitch
    /// touching / overlapping collinear segments into maximal spans.
    private static func mergeCollinear(
        _ raw: [RawEdge], positions: [SIMD3<Float>]
    ) -> [RawEdge] {
        // Bucket by a quantized line key + sorted normal-pair key. The key is
        // STRUCTURAL (every quantized component compared), not a scalar hash —
        // XOR-folded hashes collide for antipodal segments (negating the inputs
        // can preserve the fold), which used to weld opposite sides of a
        // cylinder rim into bogus diameter-length "edges".
        struct QVec: Hashable, Comparable {
            let x, y, z: Int64
            static func < (l: QVec, r: QVec) -> Bool {
                (l.x, l.y, l.z) < (r.x, r.y, r.z)
            }
        }
        func q(_ v: Float, _ s: Float) -> Int64 { MeshQuantize.key64(v, inverseQuantum: s) }
        func qv(_ v: SIMD3<Float>, _ s: Float) -> QVec {
            QVec(x: q(v.x, s), y: q(v.y, s), z: q(v.z, s))
        }
        struct BucketKey: Hashable {
            let line: QVec; let dir: QVec; let na: QVec; let nb: QVec
            // Never merge a convex piece into a concave one: the span takes
            // one flag, and a blend applies it to the whole length.
            let convex: Bool
            // Never merge distinct kernel edges that happen to be collinear.
            let kernelEdge: Int?
        }

        var buckets = [BucketKey: [RawEdge]]()
        for e in raw {
            let pa = positions[e.a], pb = positions[e.b]
            var d = pb - pa
            let len = simd_length(d)
            guard len > 1e-9 else { continue }
            d /= len
            // Canonical direction (flip so the dominant component is positive).
            var cd = d
            let ax = abs(cd.x), ay = abs(cd.y), az = abs(cd.z)
            let dominant: Float = ax >= ay && ax >= az ? cd.x : (ay >= az ? cd.y : cd.z)
            if dominant < 0 { cd = -cd }
            // Line anchor: point on the line closest to origin, quantized.
            let anchor = pa - cd * simd_dot(pa, cd)
            // Face-pair key (order-independent).
            let n0 = qv(e.normalA, 1e3), n1 = qv(e.normalB, 1e3)
            let key = BucketKey(line: qv(anchor, 1e4), dir: qv(cd, 1e3),
                                na: min(n0, n1), nb: max(n0, n1), convex: e.isConvex,
                                kernelEdge: e.kernelEdge)
            buckets[key, default: []].append(e)
        }

        var result = [RawEdge]()
        for (_, group) in buckets {
            // Project every segment onto the shared direction and stitch the
            // ones that touch or overlap into spans. A bucket is one line and
            // one face pair, but not one edge: a T-beam's two bar-underside
            // edges share both, with the stem between them, and taking the
            // bucket's extremes made one 30 mm "edge" across the junction
            // (EdgeConvexityTests).
            let first = group[0]
            var d = positions[first.b] - positions[first.a]
            let l = simd_length(d)
            guard l > 1e-9 else { result.append(first); continue }
            d /= l
            struct Interval { var lo: Float; var hi: Float; var loV: Int; var hiV: Int }
            let intervals = group.map { e -> Interval in
                let ta = simd_dot(positions[e.a], d), tb = simd_dot(positions[e.b], d)
                return ta <= tb
                    ? Interval(lo: ta, hi: tb, loV: e.a, hiV: e.b)
                    : Interval(lo: tb, hi: ta, loV: e.b, hiV: e.a)
            }.sorted { $0.lo < $1.lo }
            // Touching segments share a welded vertex, so their projections
            // agree to float precision; the slack is far below any real gap.
            let touch = max(EdgeTopology.quantum * 10, 1e-5 * max(abs(intervals[0].lo), 1))
            func emit(_ span: Interval) {
                result.append(RawEdge(a: span.loV, b: span.hiV,
                                      normalA: first.normalA, normalB: first.normalB,
                                      isConvex: first.isConvex,
                                      kernelEdge: first.kernelEdge))
            }
            var span = intervals[0]
            for next in intervals.dropFirst() {
                if next.lo <= span.hi + touch {
                    if next.hi > span.hi { span.hi = next.hi; span.hiV = next.hiV }
                } else {
                    emit(span)
                    span = next
                }
            }
            emit(span)
        }
        return result
    }

    // MARK: - Smooth chains

    /// Expand `seed` to the maximal tangent-continuous chain of edges it belongs
    /// to. A tessellated curved rim (cylinder top, rounded slot) is many short
    /// straight segments, each bordering a DIFFERENT side facet, so
    /// `mergeCollinear` can never join them; walking endpoint-to-endpoint while
    /// both the edge direction and the adjacent-face normals turn less than
    /// `maxTurnDegrees` per step recovers the whole rim. A genuinely sharp
    /// corner (box edges meet at 90°) fails the turn test, so straight feature
    /// edges stay individually selectable.
    static func smoothChain(
        containing seed: SelectableEdge,
        in edges: [SelectableEdge],
        maxTurnDegrees: Float = 35
    ) -> [SelectableEdge] {
        guard let seedIndex = edges.firstIndex(where: {
            simd_length($0.midpoint - seed.midpoint) < 1e-4
        }) else { return [seed] }
        let cosTurn = cos(maxTurnDegrees * .pi / 180)

        var byEndpoint = [PositionKey: [Int]]()
        var byKernelEdge = [Int: [Int]]()
        for (i, e) in edges.enumerated() {
            byEndpoint[PositionKey(e.start), default: []].append(i)
            byEndpoint[PositionKey(e.end), default: []].append(i)
            if let k = e.kernelEdge {
                byKernelEdge[k, default: []].append(i)
            }
        }

        func continues(_ a: SelectableEdge, _ b: SelectableEdge) -> Bool {
            continuesSmoothly(a, b, cosTurn: cosTurn)
        }

        let initial: [Int]
        if let k = seed.kernelEdge, let group = byKernelEdge[k], !group.isEmpty {
            initial = group
        } else {
            initial = [seedIndex]
        }
        var visited = Set(initial)
        var queue = initial
        while let i = queue.popLast() {
            let e = edges[i]
            for key in [PositionKey(e.start), PositionKey(e.end)] {
                for j in byEndpoint[key] ?? [] where !visited.contains(j) {
                    if continues(e, edges[j]) {
                        if let nextID = edges[j].kernelEdge, let group = byKernelEdge[nextID] {
                            for idx in group where visited.insert(idx).inserted {
                                queue.append(idx)
                            }
                        } else {
                            visited.insert(j)
                            queue.append(j)
                        }
                    }
                }
            }
        }
        return visited.sorted().map { edges[$0] }
    }

    /// Two segments continue each other when the edge direction stays within
    /// the turn threshold AND their face pairs match up side-for-side (the
    /// cap normal tracks the cap, the wall normal tracks the wall).
    private static func continuesSmoothly(_ a: SelectableEdge, _ b: SelectableEdge,
                                          cosTurn: Float) -> Bool {
        guard abs(simd_dot(a.direction, b.direction)) >= cosTurn else { return false }
        let direct = min(simd_dot(a.normalA, b.normalA), simd_dot(a.normalB, b.normalB))
        let swapped = min(simd_dot(a.normalA, b.normalB), simd_dot(a.normalB, b.normalA))
        return max(direct, swapped) >= cosTurn
    }

    /// How many edges a person sees in `edges`: each tangent-continuous chain
    /// of tessellation segments (`smoothChain`'s rule) counts once, so four
    /// picked hole rims read "4 edges", not the ~600 segments they mesh into.
    static func smoothChainCount(_ edges: [SelectableEdge], maxTurnDegrees: Float = 35) -> Int {
        let cosTurn = cos(maxTurnDegrees * .pi / 180)
        var byEndpoint = [PositionKey: [Int]]()
        for (i, e) in edges.enumerated() {
            byEndpoint[PositionKey(e.start), default: []].append(i)
            byEndpoint[PositionKey(e.end), default: []].append(i)
        }
        var visited = Set<Int>()
        var chains = 0
        for seed in edges.indices where !visited.contains(seed) {
            chains += 1
            visited.insert(seed)
            var queue = [seed]
            while let i = queue.popLast() {
                let e = edges[i]
                for key in [PositionKey(e.start), PositionKey(e.end)] {
                    for j in byEndpoint[key] ?? [] where !visited.contains(j)
                        && continuesSmoothly(e, edges[j], cosTurn: cosTurn) {
                        visited.insert(j)
                        queue.append(j)
                    }
                }
            }
        }
        return chains
    }

    /// Distinct edges in `edges`: kernel edges count once per `kernelEdge` ID,
    /// while mesh-only edges (`kernelEdge == nil`) fall back to `smoothChainCount`.
    static func distinctEdgeCount(_ edges: [SelectableEdge], maxTurnDegrees: Float = 35) -> Int {
        let kernelCount = Set(edges.compactMap(\.kernelEdge)).count
        let meshOnly = edges.filter { $0.kernelEdge == nil }
        guard !meshOnly.isEmpty else { return kernelCount }
        return kernelCount + smoothChainCount(meshOnly, maxTurnDegrees: maxTurnDegrees)
    }

    /// Order-preserving, deduplicated 1-based kernel edge IDs when `kernelEdges`
    /// is non-empty and every entry carries an ID; `nil` otherwise.
    static func uniformKernelEdgeIDs(from kernelEdges: [Int?]) -> [Int]? {
        guard !kernelEdges.isEmpty else { return nil }
        var seen = Set<Int>()
        var unique: [Int] = []
        unique.reserveCapacity(kernelEdges.count)
        for maybeID in kernelEdges {
            guard let id = maybeID else { return nil }
            if seen.insert(id).inserted { unique.append(id) }
        }
        return unique
    }

    // MARK: - Signature / resolution

    /// Fingerprint a pickable edge for persistence (Double model space).
    static func signature(of edge: SelectableEdge) -> EdgeSignature {
        func d(_ v: SIMD3<Float>) -> SIMD3<Double> { SIMD3(Double(v.x), Double(v.y), Double(v.z)) }
        return EdgeSignature(
            midpoint: d(edge.midpoint),
            direction: d(edge.direction),
            length: Double(edge.length),
            normalA: d(edge.normalA),
            normalB: d(edge.normalB))
    }

    /// Re-find the edge a persisted `EdgeSignature` names among a rebuilt body's
    /// `edges`. The adjacent-face-normal PAIR dominates (an edge is "the crease
    /// between these two faces"); direction, midpoint and length break ties. The
    /// `sizeScale` normalizes midpoint distance so the threshold is scale-free.
    static func resolve(
        _ sig: EdgeSignature,
        in edges: [SelectableEdge],
        sizeScale: Double,
        threshold: Double = 0.55
    ) -> SelectableEdge? {
        func f(_ v: SIMD3<Double>) -> SIMD3<Float> { SIMD3(Float(v.x), Float(v.y), Float(v.z)) }
        let refDir = f(sig.direction)
        let refNA = f(sig.normalA), refNB = f(sig.normalB)
        let refMid = f(sig.midpoint)
        let scale = Float(max(sizeScale, 1e-3))

        var best: SelectableEdge?
        var bestScore: Float = -1
        for e in edges {
            // Normal-pair alignment (either pairing).
            let direct = (simd_dot(refNA, e.normalA) + simd_dot(refNB, e.normalB)) / 2
            let swapped = (simd_dot(refNA, e.normalB) + simd_dot(refNB, e.normalA)) / 2
            let normalScore = max(direct, swapped)                     // [-1, 1]
            let dirScore = abs(simd_dot(refDir, e.direction))          // [0, 1], undirected
            let midDist = simd_length(refMid - e.midpoint) / scale
            let midScore = max(0, 1 - midDist)                         // [0, 1]
            let lenScore = 1 - min(1, abs(Float(sig.length) - e.length) / scale)

            let score = 0.5 * normalScore + 0.2 * dirScore
                + 0.2 * midScore + 0.1 * lenScore
            if score > bestScore { bestScore = score; best = e }
        }
        return bestScore >= Float(threshold) ? best : nil
    }

    // MARK: - Convexity

    /// A crease edge is convex when the solid fills the wedge between its two
    /// faces. Decided locally, from the winding: with outward normals and
    /// counter-clockwise triangles, face A walks a convex edge along
    /// `nA × nB` and a concave one against it. (A box's top face, +z, walks
    /// its front edge, where the front face is −y, in +x = z × −y.)
    ///
    /// This replaced a GLOBAL test, whether the outward bisector pointed away
    /// from the mesh's vertex centroid, which only holds for convex solids: a
    /// T-beam's inside corners came back convex and a pocket's rim concave
    /// (EdgeConvexityTests). That test survives only as the fallback for an
    /// inconsistently wound edge, where both triangles walk the same way and
    /// the winding says nothing.
    private static func isConvexEdge(
        from a: SIMD3<Float>, to b: SIMD3<Float>,
        sideA: EdgeSide, sideB: EdgeSide,
        centroid: SIMD3<Float>
    ) -> Bool {
        let d = b - a
        if sideA.forward != sideB.forward {
            let walkA = sideA.forward ? d : -d
            return simd_dot(simd_cross(sideA.normal, sideB.normal), walkA) > 0
        }
        let mid = (a + b) / 2
        return simd_dot(sideA.normal + sideB.normal, mid - centroid) > 0
    }
}

// MARK: - Kernel edges on a render mesh

nonisolated extension RenderMesh {
    /// `segments` when they describe this mesh: nearly every endpoint is one
    /// of its vertices (welded at `EdgeTopology`'s quantum). A triangulation
    /// the mesh wasn't built from, or no segments, gives nil, and the mesh
    /// keeps the crease test.
    static func matchingKernelEdges(_ segments: [SIMD3<Float>]?, on mesh: RenderMesh) -> [SIMD3<Float>]? {
        guard let segments, !segments.isEmpty, segments.count % 2 == 0 else { return nil }
        let vertices = Set(mesh.positions.map(EdgeTopology.weldKey))
        let found = segments.reduce(0) { $0 + (vertices.contains(EdgeTopology.weldKey($1)) ? 1 : 0) }
        return Double(found) >= 0.99 * Double(segments.count) ? segments : nil
    }

    /// Parallel `(segments, ids)` when the segments lie on `mesh` and `ids` has
    /// one entry per segment pair.
    static func matchingKernelEdgeData(
        _ data: (segments: [SIMD3<Float>], ids: [UInt32])?,
        on mesh: RenderMesh
    ) -> (segments: [SIMD3<Float>], ids: [UInt32])? {
        guard let data,
              data.ids.count * 2 == data.segments.count,
              matchingKernelEdges(data.segments, on: mesh) != nil else { return nil }
        return data
    }
}
