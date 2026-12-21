//
//  ApproximatePreview.swift
//  modlr3d
//
//  Pure mesh-only approximate drag previews: builds per-drag face loops and
//  closed prisms for face tools, and analytic chamfer/fillet strips for edge
//  blends linearly per frame without touching OCCT or Euclid CSG.
//

import Foundation
import os
import simd

nonisolated enum ApproximatePreview {
    /// Distance-independent topology of the picked face(s), built once per drag.
    struct FaceLoop: Sendable {
        var faceTriangles: [SIMD3<UInt32>]   // indices into `positions`, original winding
        var positions: [SIMD3<Float>]        // face vertices, compacted (body-local)
        var normals: [SIMD3<Float>]          // per-vertex offset direction (unit)
        var boundary: [(a: UInt32, b: UInt32)] // boundary edges, directed as in face winding
        /// Per boundary edge: whether the face's old rim stays an edge of the
        /// result once the face moves (the neighbour across it is not a wall
        /// along the drag: a coplanar surrounding face, a slope, a chamfer).
        /// False when the neighbour is a wall the move just extends or trims.
        var oldRimStays: [Bool] = []
        /// Boundary vertices where the rim turns by more than `cornerAngle`:
        /// the wall seams. `inBody` says whether the rim stays on both sides
        /// of the corner (a pocket corner), as opposed to a flush carve's
        /// corner, which lies in removed space. `rising` says a wall the move
        /// trims meets the corner from the face's front (+normal) side, like a
        /// pocket floor's or a step deck's walls: pushing the face in extends
        /// that wall's corner down (a seam), pulling it out buries it (none).
        var corners: [(vertex: UInt32, inBody: Bool, rising: Bool)] = []
        /// Diagonal of the face's bounding box (body-local mm).
        var extent: Float = 0
        /// The source body's own edges without the face's vanishing rim (old
        /// rim stretches the move just extends or trims), for the mesh
        /// result's edges. Nil unless `faceLoop` was given the body's edges.
        var sourceEdges: FeatureEdgeSet?
    }

    /// The rim turn (degrees) past which a boundary vertex has a wall seam.
    static let cornerAngle: Float = 20

    private static let weldQuantum: Float = 1e-5

    private struct PositionKey: Hashable {
        let x, y, z: Int64

        init(_ p: SIMD3<Float>) {
            let inv = 1 / ApproximatePreview.weldQuantum
            x = MeshQuantize.key64(p.x, inverseQuantum: inv)
            y = MeshQuantize.key64(p.y, inverseQuantum: inv)
            z = MeshQuantize.key64(p.z, inverseQuantum: inv)
        }
    }

    private struct EdgeKey: Hashable {
        let lo, hi: UInt32

        init(_ a: UInt32, _ b: UInt32) {
            if a <= b {
                lo = a
                hi = b
            } else {
                lo = b
                hi = a
            }
        }
    }

    /// `triangles`: triangle indices into `mesh`. `planarNormal` non-nil → every vertex
    /// moves along it (push/pull, planar offset); nil → along the mesh vertex normals (curved offset).
    /// `sourceEdges` (the body's B-rep edges) adds a wall seam where a
    /// neighbouring edge arrives at a smooth turn of the rim (a round's
    /// tangent line meeting the face), and fills `FaceLoop.sourceEdges`.
    static func faceLoop(in mesh: RenderMesh, triangles: [Int], planarNormal: SIMD3<Float>?,
                         sourceEdges: FeatureEdgeSet? = nil) -> FaceLoop? {
        guard !triangles.isEmpty else { return nil }

        let fixedNormal: SIMD3<Float>?
        if let planarNormal {
            let len = simd_length(planarNormal)
            guard len.isFinite, len > 1e-6 else { return nil }
            fixedNormal = planarNormal / len
        } else {
            fixedNormal = nil
        }

        var positions: [SIMD3<Float>] = []
        var normalSums: [SIMD3<Float>] = []
        var keyToIndex: [PositionKey: UInt32] = [:]
        var faceTriangles: [SIMD3<UInt32>] = []
        faceTriangles.reserveCapacity(triangles.count)

        var seenTriangles = Set<Int>()
        seenTriangles.reserveCapacity(triangles.count)

        var edgeOrder: [EdgeKey] = []
        var edgeEntries: [EdgeKey: (count: Int, directed: (UInt32, UInt32))] = [:]
        edgeEntries.reserveCapacity(triangles.count * 2)

        func compactedIndex(for rawIndex: Int, fallbackNormal: SIMD3<Float>) -> UInt32 {
            let p = mesh.positions[rawIndex]
            let key = PositionKey(p)
            let index: UInt32
            if let existing = keyToIndex[key] {
                index = existing
            } else {
                index = UInt32(positions.count)
                keyToIndex[key] = index
                positions.append(p)
                normalSums.append(.zero)
            }
            if fixedNormal == nil {
                let vn = rawIndex < mesh.normals.count ? mesh.normals[rawIndex] : fallbackNormal
                normalSums[Int(index)] += vn
            }
            return index
        }

        func recordEdge(_ a: UInt32, _ b: UInt32) {
            let key = EdgeKey(a, b)
            if var entry = edgeEntries[key] {
                entry.count += 1
                edgeEntries[key] = entry
            } else {
                edgeOrder.append(key)
                edgeEntries[key] = (count: 1, directed: (a, b))
            }
        }

        for tri in triangles {
            guard tri >= 0, tri < mesh.triangleCount, seenTriangles.insert(tri).inserted else { continue }
            let i0 = Int(mesh.indices[tri * 3])
            let i1 = Int(mesh.indices[tri * 3 + 1])
            let i2 = Int(mesh.indices[tri * 3 + 2])
            guard i0 < mesh.positions.count, i1 < mesh.positions.count, i2 < mesh.positions.count else { continue }

            let p0 = mesh.positions[i0]
            let p1 = mesh.positions[i1]
            let p2 = mesh.positions[i2]
            let cross = simd_cross(p1 - p0, p2 - p0)
            let crossLen = simd_length(cross)
            let triNormal = crossLen > 1e-12 ? cross / crossLen : SIMD3<Float>(0, 0, 1)

            let v0 = compactedIndex(for: i0, fallbackNormal: triNormal)
            let v1 = compactedIndex(for: i1, fallbackNormal: triNormal)
            let v2 = compactedIndex(for: i2, fallbackNormal: triNormal)
            guard v0 != v1, v1 != v2, v2 != v0 else { continue }

            faceTriangles.append(SIMD3<UInt32>(v0, v1, v2))
            recordEdge(v0, v1)
            recordEdge(v1, v2)
            recordEdge(v2, v0)
        }

        guard !faceTriangles.isEmpty else { return nil }

        var boundary: [(a: UInt32, b: UInt32)] = []
        for key in edgeOrder {
            if let entry = edgeEntries[key], entry.count == 1 {
                boundary.append(entry.directed)
            }
        }
        guard !boundary.isEmpty else { return nil }

        let normals: [SIMD3<Float>]
        if let fixedNormal {
            normals = Array(repeating: fixedNormal, count: positions.count)
        } else {
            normals = normalSums.map { sum in
                let len = simd_length(sum)
                return len.isFinite && len > 1e-6 ? sum / len : SIMD3<Float>(0, 0, 1)
            }
        }

        var loop = FaceLoop(
            faceTriangles: faceTriangles,
            positions: positions,
            normals: normals,
            boundary: boundary
        )
        classifyRim(&loop, in: mesh, faceTriangles: triangles, sourceEdges: sourceEdges)
        if let sourceEdges {
            loop.sourceEdges = removing(vanishingRim(loop), from: sourceEdges,
                                        tolerance: max(1e-4 * loop.extent, 1e-5)) ?? sourceEdges
        }
        return loop
    }

    /// Outward in the face plane at each boundary vertex: the sum of its
    /// boundary edges' outward unit directions (a miter, so each wall moves by
    /// exactly `pad`). For a boundary edge directed as in the face winding,
    /// outward is (direction x normal).
    private static func lateralSums(_ loop: FaceLoop) -> [SIMD3<Float>] {
        var lateral = [SIMD3<Float>](repeating: .zero, count: loop.positions.count)
        for edge in loop.boundary {
            let a = Int(edge.a), b = Int(edge.b)
            let d = loop.positions[b] - loop.positions[a]
            let out = simd_cross(d, loop.normals[a])
            let len = simd_length(out)
            guard len > 1e-9 else { continue }
            lateral[a] += out / len
            lateral[b] += out / len
        }
        return lateral
    }

    /// How near to the drag direction a neighbour's plane must lie (sine of
    /// the angle to it) for the wall to just extend or shorten.
    private static let wallSine: Float = sin(5 * .pi / 180)

    private struct QuantKey: Hashable {
        let x, y, z: Int64
        init(_ p: SIMD3<Float>, _ inv: Float) {
            x = MeshQuantize.key64(p.x, inverseQuantum: inv)
            y = MeshQuantize.key64(p.y, inverseQuantum: inv)
            z = MeshQuantize.key64(p.z, inverseQuantum: inv)
        }
        var order: (Int64, Int64, Int64) { (x, y, z) }
        private init(x: Int64, y: Int64, z: Int64) { self.x = x; self.y = y; self.z = z }
        func offset(_ dx: Int64, _ dy: Int64, _ dz: Int64) -> QuantKey {
            QuantKey(x: x &+ dx, y: y &+ dy, z: z &+ dz)
        }
    }

    private struct QuantEdge: Hashable {
        let a, b: QuantKey
        init(_ p: QuantKey, _ q: QuantKey) {
            if p.order <= q.order { a = p; b = q } else { a = q; b = p }
        }
    }

    /// Fills `oldRimStays`, `corners` and `extent`, once per drag, from the
    /// neighbours across the rim: only source triangles with a vertex near the
    /// face are looked at (one linear pass over the positions), matched to the
    /// boundary edges by quantized endpoints. A neighbour whose plane holds the
    /// drag direction (a wall, flush or rising) is just extended or trimmed, so
    /// the old rim goes; anything else (a coplanar surrounding face, a slope,
    /// a chamfer) keeps it, as does no neighbour at all.
    private static func classifyRim(_ loop: inout FaceLoop, in mesh: RenderMesh,
                                    faceTriangles: [Int], sourceEdges: FeatureEdgeSet? = nil) {
        var low = SIMD3<Float>(repeating: .infinity), high = SIMD3<Float>(repeating: -.infinity)
        for p in loop.positions { low = simd_min(low, p); high = simd_max(high, p) }
        loop.extent = simd_length(high - low)
        let margin = SIMD3<Float>(repeating: max(1e-3 * loop.extent, 1e-4))
        low -= margin
        high += margin
        let inv = 1 / max(1e-4 * loop.extent, 1e-6)

        var edgeIndex: [QuantEdge: Int] = [:]
        for (i, e) in loop.boundary.enumerated() {
            edgeIndex[QuantEdge(QuantKey(loop.positions[Int(e.a)], inv),
                                QuantKey(loop.positions[Int(e.b)], inv))] = i
        }
        var touching = [Bool](repeating: false, count: loop.boundary.count)
        var parallel = [Bool](repeating: true, count: loop.boundary.count)
        var rises = [Bool](repeating: false, count: loop.boundary.count)
        #if DEBUG
        var classified = 0
        defer { Debug.recordClassified(classified) }
        #endif
        let ownTriangles = Set(faceTriangles)
        let positions = mesh.positions
        func near(_ i: Int) -> Bool {
            let p = positions[i]
            return p.x >= low.x && p.y >= low.y && p.z >= low.z
                && p.x <= high.x && p.y <= high.y && p.z <= high.z
        }
        for t in 0..<mesh.triangleCount where !ownTriangles.contains(t) {
            let i0 = Int(mesh.indices[t * 3]), i1 = Int(mesh.indices[t * 3 + 1]), i2 = Int(mesh.indices[t * 3 + 2])
            guard i0 < positions.count, i1 < positions.count, i2 < positions.count,
                  near(i0) || near(i1) || near(i2) else { continue }
            #if DEBUG
            classified += 1
            #endif
            let c = [positions[i0], positions[i1], positions[i2]]
            let keys = c.map { QuantKey($0, inv) }
            let cross = simd_cross(c[1] - c[0], c[2] - c[0])
            let len = simd_length(cross)
            guard len > 1e-12 else { continue }
            let m = cross / len
            for k in 0..<3 {
                guard let i = edgeIndex[QuantEdge(keys[k], keys[(k + 1) % 3])] else { continue }
                let e = loop.boundary[i]
                let n = simd_normalize(loop.normals[Int(e.a)] + loop.normals[Int(e.b)])
                touching[i] = true
                if !(abs(simd_dot(m, n)) < wallSine) {
                    parallel[i] = false
                } else {
                    // A wall: which side of the face it stands on.
                    let centroid = (c[0] + c[1] + c[2]) / 3
                    let mid = (loop.positions[Int(e.a)] + loop.positions[Int(e.b)]) / 2
                    if simd_dot(centroid - mid, n) > 0 { rises[i] = true }
                }
            }
        }
        // No neighbour found: stays.
        loop.oldRimStays = (0..<loop.boundary.count).map { !touching[$0] || !parallel[$0] }

        var incident: [UInt32: [Int]] = [:]
        for (i, edge) in loop.boundary.enumerated() {
            incident[edge.a, default: []].append(i)
            incident[edge.b, default: []].append(i)
        }
        let cosLimit = cos(cornerAngle * .pi / 180)
        func isCorner(_ v: UInt32, _ edges: [Int]) -> Bool {
            guard edges.count == 2 else { return true }
            func away(_ i: Int) -> SIMD3<Float> {
                let e = loop.boundary[i]
                let d = loop.positions[Int(e.a == v ? e.b : e.a)] - loop.positions[Int(v)]
                let len = simd_length(d)
                return len > 1e-9 ? d / len : .zero
            }
            return -simd_dot(away(edges[0]), away(edges[1])) < cosLimit
        }
        let tangent = sourceEdges.map { tangentSeamVertices(loop, incident: incident, edges: $0) } ?? []
        // A seam survives a carve where the rim on both sides stays, or where
        // a rising wall the carve extends meets the corner.
        loop.corners = incident.keys.sorted().compactMap { v -> (vertex: UInt32, inBody: Bool, rising: Bool)? in
            let edges = incident[v] ?? []
            guard tangent.contains(v) || isCorner(v, edges) else { return nil }
            return (v, edges.allSatisfy { loop.oldRimStays[$0] },
                    edges.contains { !loop.oldRimStays[$0] && rises[$0] })
        }
    }

    /// Rim vertices where another of the body's edges arrives (an endpoint of
    /// a source segment that does not run along the rim): a round's tangent
    /// line meeting the face, whose wall seam continues it along the move.
    private static func tangentSeamVertices(_ loop: FaceLoop, incident: [UInt32: [Int]],
                                            edges: FeatureEdgeSet) -> Set<UInt32> {
        let q = max(1e-4 * loop.extent, 1e-5)
        let inv = 1 / q
        var byKey: [QuantKey: [UInt32]] = [:]
        for v in incident.keys { byKey[QuantKey(loop.positions[Int(v)], inv), default: []].append(v) }
        let alongLimit = cos(cornerAngle * .pi / 180)
        var found = Set<UInt32>()
        func check(_ p: SIMD3<Float>, _ other: SIMD3<Float>) {
            let d = other - p
            let len = simd_length(d)
            guard len > 1e-9 else { return }
            let dir = d / len
            let key = QuantKey(p, inv)
            for dx: Int64 in -1...1 { for dy: Int64 in -1...1 { for dz: Int64 in -1...1 {
                guard let vs = byKey[key.offset(dx, dy, dz)] else { continue }
                for v in vs where !found.contains(v) && simd_distance(loop.positions[Int(v)], p) <= q {
                    // Along the rim: parallel to one of its edges at v.
                    let along = (incident[v] ?? []).contains { i in
                        let e = loop.boundary[i]
                        let w = loop.positions[Int(e.a == v ? e.b : e.a)] - loop.positions[Int(v)]
                        let wl = simd_length(w)
                        return wl > 1e-9 && simd_dot(w / wl, dir) > alongLimit
                    }
                    if !along { found.insert(v) }
                }
            } } }
        }
        let s = edges.segments
        var i = 0
        while i + 1 < s.count {
            check(s[i], s[i + 1])
            check(s[i + 1], s[i])
            i += 2
        }
        return found
    }

    /// Closed prism between the face and the face moved `distance` (body-local mm):
    /// moved cap + walls along each boundary edge + the original face reversed as the base.
    /// Outward-facing for either sign of `distance`.
    ///
    /// `pad` (body-local mm, >= 0) makes the prism safe to combine with the
    /// source body in the renderer: the base moves `pad` off the face so it no
    /// longer shares the body's face (a depth tie). A carving prism (`carves`,
    /// material removed) moves it OUT of the body along the face normal and
    /// grows its walls `pad` outward in the face plane, off the neighbouring
    /// faces; a growing one sinks the base INTO the body. The side follows
    /// the role, not the sign of `distance`: an op can push its slab either
    /// way. 0 gives the exact prism.
    static func prism(_ loop: FaceLoop, distance: Float, pad: Float = 0,
                      carves: Bool = false) -> RenderMesh {
        guard distance.isFinite else {
            return RenderMesh(positions: [], normals: [], indices: [])
        }
        #if DEBUG
        Debug.recordPrism()
        #endif

        let vertexCount = loop.positions.count
        let padding = pad.isFinite && pad > 0 ? pad : 0
        let lateral = padding > 0 && carves ? lateralSums(loop) : []
        // Face normals point out of the body.
        let behind: Float = carves ? 1 : -1
        // When the role and the drag disagree (a subtract pulled out, a union
        // pushed in) the base moves TOWARD the cap: keep it short of the cap
        // so the prism never turns inside out on a tiny drag.
        let baseOffset = behind * (behind * distance > 0 ? min(padding, abs(distance) / 2) : padding)
        var baseP: [SIMD3<Float>] = []
        var moved: [SIMD3<Float>] = []
        baseP.reserveCapacity(vertexCount)
        moved.reserveCapacity(vertexCount)
        for i in 0..<vertexCount {
            var p = loop.positions[i]
            if !lateral.isEmpty { p += lateral[i] * padding }
            moved.append(p + loop.normals[i] * distance)
            baseP.append(p + loop.normals[i] * baseOffset)
        }

        let totalTriangles = loop.faceTriangles.count * 2 + loop.boundary.count * 2
        var positions: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var indices: [UInt32] = []
        positions.reserveCapacity(totalTriangles * 3)
        normals.reserveCapacity(totalTriangles * 3)
        indices.reserveCapacity(totalTriangles * 3)

        let flip = distance < 0

        func appendTriangle(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>) {
            let p0 = a
            let p1 = flip ? c : b
            let p2 = flip ? b : c
            let cross = simd_cross(p1 - p0, p2 - p0)
            let len = simd_length(cross)
            let n = len > 1e-9 ? cross / len : SIMD3<Float>(0, 0, 1)
            let base = UInt32(positions.count)
            positions.append(p0)
            positions.append(p1)
            positions.append(p2)
            normals.append(n)
            normals.append(n)
            normals.append(n)
            indices.append(base)
            indices.append(base + 1)
            indices.append(base + 2)
        }

        // Cap (moved face).
        for tri in loop.faceTriangles {
            appendTriangle(moved[Int(tri.x)], moved[Int(tri.y)], moved[Int(tri.z)])
        }

        // Base (original face, reversed).
        for tri in loop.faceTriangles {
            appendTriangle(baseP[Int(tri.x)], baseP[Int(tri.z)], baseP[Int(tri.y)])
        }

        // Side walls along each directed boundary edge.
        for edge in loop.boundary {
            let a = Int(edge.a)
            let b = Int(edge.b)
            let pa = baseP[a]
            let pb = baseP[b]
            let pa1 = moved[a]
            let pb1 = moved[b]
            appendTriangle(pa, pb, pb1)
            appendTriangle(pa, pb1, pa1)
        }

        return RenderMesh(positions: positions, normals: normals, indices: indices)
    }

    /// The result's own edges for a face drag of `distance` (same arguments as
    /// `prism`), as line segments in the loop's body-local space, from the
    /// loop's cached classification: the moved face's rim, the old rim where
    /// it stays a crease, and the wall seams at the rim's corners (always for
    /// a growing slab; for a carving one only where the corner lies in the
    /// body, since a flush carve's seams lie in removed space).
    static func prismEdges(_ loop: FaceLoop, distance: Float, pad: Float = 0,
                           carves: Bool = false) -> FeatureEdgeSet {
        guard distance.isFinite, abs(distance) > max(1e-5, 1e-4 * loop.extent),
              loop.oldRimStays.count == loop.boundary.count else {
            return FeatureEdgeSet(segments: [])
        }
        let padding = pad.isFinite && pad > 0 && carves ? pad : 0
        let lateral = padding > 0 ? lateralSums(loop) : []
        func base(_ i: Int) -> SIMD3<Float> {
            lateral.isEmpty ? loop.positions[i] : loop.positions[i] + lateral[i] * padding
        }
        func moved(_ i: Int) -> SIMD3<Float> { base(i) + loop.normals[i] * distance }

        var segments: [SIMD3<Float>] = []
        segments.reserveCapacity((loop.boundary.count * 2 + loop.corners.count) * 2)
        for (i, edge) in loop.boundary.enumerated() {
            let a = Int(edge.a), b = Int(edge.b)
            segments.append(moved(a))
            segments.append(moved(b))
            if loop.oldRimStays[i] {
                segments.append(base(a))
                segments.append(base(b))
            }
        }
        // Growing: every seam but one buried in a rising wall. Carving: a
        // pocket corner, or a rising wall's corner carried down.
        for corner in loop.corners where carves ? (corner.inBody || corner.rising) : !corner.rising {
            let v = Int(corner.vertex)
            segments.append(base(v))
            segments.append(moved(v))
        }
        return FeatureEdgeSet(segments: segments)
    }

    /// The face's old rim edges that disappear from the result (flush
    /// neighbours), as body-local segments, to be filtered out of the source
    /// body's edges when the slab grows.
    static func vanishingRim(_ loop: FaceLoop) -> [(SIMD3<Float>, SIMD3<Float>)] {
        guard loop.oldRimStays.count == loop.boundary.count else { return [] }
        return loop.boundary.enumerated().compactMap { i, edge in
            loop.oldRimStays[i] ? nil : (loop.positions[Int(edge.a)], loop.positions[Int(edge.b)])
        }
    }

    /// `edges` without the stretches that lie on any of `lines` (within
    /// `tolerance`): a source segment collinear with a line loses the part
    /// that overlaps it. Returns nil when nothing was removed. Not per frame.
    static func removing(_ lines: [(SIMD3<Float>, SIMD3<Float>)], from edges: FeatureEdgeSet,
                         tolerance: Float) -> FeatureEdgeSet? {
        guard !lines.isEmpty, !edges.segments.isEmpty else { return nil }
        func distance(_ p: SIMD3<Float>, toLineThrough a: SIMD3<Float>, _ dir: SIMD3<Float>) -> Float {
            simd_length(p - a - simd_dot(p - a, dir) * dir)
        }
        var out: [SIMD3<Float>] = []
        out.reserveCapacity(edges.segments.count)
        var removedAny = false
        var i = 0
        while i + 1 < edges.segments.count {
            let s0 = edges.segments[i], s1 = edges.segments[i + 1]
            i += 2
            let d = s1 - s0
            let length = simd_length(d)
            guard length > 1e-9 else { out.append(s0); out.append(s1); continue }
            let dir = d / length
            var cut: [(Float, Float)] = []
            for (a, b) in lines {
                guard distance(a, toLineThrough: s0, dir) < tolerance,
                      distance(b, toLineThrough: s0, dir) < tolerance else { continue }
                let ta = simd_dot(a - s0, dir), tb = simd_dot(b - s0, dir)
                let lo = max(0, min(ta, tb)), hi = min(length, max(ta, tb))
                if hi - lo > tolerance { cut.append((lo, hi)) }
            }
            guard !cut.isEmpty else { out.append(s0); out.append(s1); continue }
            removedAny = true
            cut.sort { $0.0 < $1.0 }
            var cursor: Float = 0
            for (lo, hi) in cut {
                if lo - cursor > tolerance {
                    out.append(s0 + dir * cursor)
                    out.append(s0 + dir * lo)
                }
                cursor = max(cursor, hi)
            }
            if length - cursor > tolerance {
                out.append(s0 + dir * cursor)
                out.append(s1)
            }
        }
        return removedAny ? FeatureEdgeSet(segments: out) : nil
    }

    /// Distance-independent frame of one selected edge segment for blend strips.
    struct BlendEdge: Sendable {
        var start: SIMD3<Float>
        var end: SIMD3<Float>
        var normalA: SIMD3<Float>   // unit, perpendicular to edge direction
        var normalB: SIMD3<Float>   // unit, perpendicular to edge direction
        var tangentA: SIMD3<Float>  // unit, in face A, pointing away from edge
        var tangentB: SIMD3<Float>  // unit, in face B, pointing away from edge
        var bisector: SIMD3<Float>  // unit outward bisector of normalA + normalB
        var halfAngle: Float        // alpha in (0, pi/2)
        var isConvex: Bool
    }

    /// Build distance-independent frames once per drag for the selected edges.
    static func blendEdges(from edges: [SelectableEdge]) -> [BlendEdge] {
        var result: [BlendEdge] = []
        result.reserveCapacity(edges.count)
        for edge in edges {
            let d = edge.end - edge.start
            let len = simd_length(d)
            guard len.isFinite, len > 1e-6 else { continue }
            let t = d / len

            let nARaw = edge.normalA - simd_dot(edge.normalA, t) * t
            let nALen = simd_length(nARaw)
            guard nALen.isFinite, nALen > 1e-6 else { continue }
            let nA = nARaw / nALen

            let nBRaw = edge.normalB - simd_dot(edge.normalB, t) * t
            let nBLen = simd_length(nBRaw)
            guard nBLen.isFinite, nBLen > 1e-6 else { continue }
            let nB = nBRaw / nBLen

            let dotAB = simd_clamp(simd_dot(nA, nB), -1, 1)
            guard dotAB <= 0.9995 else { continue }

            let bisRaw = nA + nB
            let bisLen = simd_length(bisRaw)
            guard bisLen.isFinite, bisLen > 1e-5 else { continue }
            let bisector = bisRaw / bisLen

            let cosAlpha = simd_clamp(simd_dot(bisector, nA), 0.15, 0.9999)
            let halfAngle = acos(cosAlpha)

            let s: Float = edge.isConvex ? -1 : 1
            let uARaw = nB - simd_dot(nB, nA) * nA
            let uALen = simd_length(uARaw)
            guard uALen.isFinite, uALen > 1e-6 else { continue }
            let tangentA = s * (uARaw / uALen)

            let uBRaw = nA - simd_dot(nA, nB) * nB
            let uBLen = simd_length(uBRaw)
            guard uBLen.isFinite, uBLen > 1e-6 else { continue }
            let tangentB = s * (uBRaw / uBLen)

            result.append(BlendEdge(
                start: edge.start,
                end: edge.end,
                normalA: nA,
                normalB: nB,
                tangentA: tangentA,
                tangentB: tangentB,
                bisector: bisector,
                halfAngle: halfAngle,
                isConvex: edge.isConvex
            ))
        }
        return result
    }

    /// Analytic bevel (chamfer) or rolling-ball arc (fillet) strip mesh along
    /// precomputed `BlendEdge` segments (body-local mm).
    static func blendStrip(
        _ edges: [BlendEdge],
        kind: BlendKind,
        size: Float,
        filletSegments: Int = 6
    ) -> RenderMesh {
        guard size.isFinite, size > 1e-6, !edges.isEmpty else {
            return RenderMesh(positions: [], normals: [], indices: [])
        }
        #if DEBUG
        Debug.recordBlendStrip()
        #endif

        var positions: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var indices: [UInt32] = []

        switch kind {
        case .chamfer:
            positions.reserveCapacity(edges.count * 4)
            normals.reserveCapacity(edges.count * 4)
            indices.reserveCapacity(edges.count * 6)

            for e in edges {
                let offA = e.tangentA * size
                let offB = e.tangentB * size
                let pA0 = e.start + offA
                let pB0 = e.start + offB
                let pB1 = e.end + offB
                let pA1 = e.end + offA

                let base = UInt32(positions.count)
                positions.append(pA0)
                positions.append(pB0)
                positions.append(pB1)
                positions.append(pA1)
                normals.append(e.bisector)
                normals.append(e.bisector)
                normals.append(e.bisector)
                normals.append(e.bisector)

                let forward = simd_dot(simd_cross(pB0 - pA0, pA1 - pA0), e.bisector) >= 0
                if forward {
                    indices.append(contentsOf: [base, base + 1, base + 2, base, base + 2, base + 3])
                } else {
                    indices.append(contentsOf: [base, base + 2, base + 1, base, base + 3, base + 2])
                }
            }

        case .fillet:
            let n = max(2, filletSegments)
            positions.reserveCapacity(edges.count * (n + 1) * 2)
            normals.reserveCapacity(edges.count * (n + 1) * 2)
            indices.reserveCapacity(edges.count * n * 6)

            var arcNormals: [SIMD3<Float>] = []
            var arcOffsets: [SIMD3<Float>] = []
            arcNormals.reserveCapacity(n + 1)
            arcOffsets.reserveCapacity(n + 1)

            for e in edges {
                arcNormals.removeAll(keepingCapacity: true)
                arcOffsets.removeAll(keepingCapacity: true)

                let s: Float = e.isConvex ? -1 : 1
                let cosAlpha = max(cos(e.halfAngle), 0.15)
                let centerOffset = e.bisector * (s * size / cosAlpha)
                let twoAlpha = 2 * e.halfAngle
                let sinTwoAlpha = sin(twoAlpha)

                for k in 0...n {
                    let u = Float(k) / Float(n)
                    let mk: SIMD3<Float>
                    if sinTwoAlpha > 1e-5 {
                        mk = (sin((1 - u) * twoAlpha) * e.normalA + sin(u * twoAlpha) * e.normalB) / sinTwoAlpha
                    } else {
                        mk = simd_normalize((1 - u) * e.normalA + u * e.normalB)
                    }
                    arcNormals.append(mk)
                    arcOffsets.append(centerOffset - mk * (s * size))
                }

                let base = UInt32(positions.count)
                for k in 0...n {
                    positions.append(e.start + arcOffsets[k])
                    positions.append(e.end + arcOffsets[k])
                    normals.append(arcNormals[k])
                    normals.append(arcNormals[k])
                }

                for k in 0..<n {
                    let i00 = base + UInt32(k * 2)
                    let i01 = i00 + 1
                    let i10 = i00 + 2
                    let i11 = i00 + 3

                    let p00 = positions[Int(i00)]
                    let p01 = positions[Int(i01)]
                    let p10 = positions[Int(i10)]
                    let midNormal = simd_normalize(arcNormals[k] + arcNormals[k + 1])

                    if simd_dot(simd_cross(p10 - p00, p01 - p00), midNormal) >= 0 {
                        indices.append(contentsOf: [i00, i10, i11, i00, i11, i01])
                    } else {
                        indices.append(contentsOf: [i00, i11, i10, i00, i01, i11])
                    }
                }
            }
        }

        return RenderMesh(positions: positions, normals: normals, indices: indices)
    }

    /// One edge's blend cross-section: offsets from the edge point (the first
    /// is the edge point itself, the next and the last are where the blend
    /// meets faces A and B) with the outward direction each is padded along,
    /// and the smooth-shading normals of the blend surface (one per point
    /// after the first).
    private static func blendSection(
        _ e: BlendEdge, kind: BlendKind, size: Float, segments n: Int
    ) -> (section: [(offset: SIMD3<Float>, out: SIMD3<Float>)], surfaceNormals: [SIMD3<Float>]) {
        let s: Float = e.isConvex ? -1 : 1
        var section: [(offset: SIMD3<Float>, out: SIMD3<Float>)] = [(.zero, e.normalA + e.normalB)]
        var surfaceNormals: [SIMD3<Float>] = []
        switch kind {
        case .chamfer:
            section.append((e.tangentA * size, e.normalA))
            section.append((e.tangentB * size, e.normalB))
            surfaceNormals = [e.bisector, e.bisector]
        case .fillet:
            let cosAlpha = max(cos(e.halfAngle), 0.15)
            let centerOffset = e.bisector * (s * size / cosAlpha)
            let twoAlpha = 2 * e.halfAngle
            let sinTwoAlpha = sin(twoAlpha)
            for k in 0...n {
                let u = Float(k) / Float(n)
                let mk: SIMD3<Float>
                if sinTwoAlpha > 1e-5 {
                    mk = (sin((1 - u) * twoAlpha) * e.normalA + sin(u * twoAlpha) * e.normalB) / sinTwoAlpha
                } else {
                    mk = simd_normalize((1 - u) * e.normalA + u * e.normalB)
                }
                section.append((centerOffset - mk * (s * size), mk))
                surfaceNormals.append(mk)
            }
        }
        return (section, surfaceNormals)
    }

    /// The result's edges for a blend of `size`: the two tangent lines where
    /// the blend meets faces A and B, swept along each edge (body-local mm).
    /// The original sharp edge is not among them.
    static func blendTangentEdges(_ edges: [BlendEdge], kind: BlendKind, size: Float,
                                  filletSegments: Int = 6) -> FeatureEdgeSet {
        guard size.isFinite, size > 1e-6 else { return FeatureEdgeSet(segments: []) }
        var segments: [SIMD3<Float>] = []
        segments.reserveCapacity(edges.count * 4)
        for e in edges {
            let section = blendSection(e, kind: kind, size: size, segments: max(2, filletSegments)).section
            guard let first = section.dropFirst().first, let last = section.last else { continue }
            for offset in [first.offset, last.offset] {
                segments.append(e.start + offset)
                segments.append(e.end + offset)
            }
        }
        return FeatureEdgeSet(segments: segments)
    }

    /// The selected edges as segments, for `removing(_:from:tolerance:)`.
    static func blendLines(_ edges: [BlendEdge]) -> [(SIMD3<Float>, SIMD3<Float>)] {
        edges.map { ($0.start, $0.end) }
    }

    /// The volume a blend adds or removes along each edge, as a CLOSED,
    /// outward-wound prism per edge: the cross-section (the edge point, then
    /// the chamfer's two end points or the fillet's arc) swept along the edge.
    /// For a convex edge it is the wedge of material the blend removes; for a
    /// concave edge, the fill it adds. `blendStrip` is only the blend surface;
    /// this is its solid, for the renderer's carve and the opaque grown look.
    ///
    /// `pad` (body-local mm) displaces the section away from the faces it
    /// touches so the wedge no longer shares them with the source body (a
    /// depth tie): positive grows it OUT of the body (a carving wedge contains
    /// the faces' corner strictly), negative sinks it INTO the body (an added
    /// fill hides its contact faces). The ends extend by |pad| along the edge.
    static func blendWedge(
        _ edges: [BlendEdge],
        kind: BlendKind,
        size: Float,
        filletSegments: Int = 6,
        pad: Float = 0
    ) -> RenderMesh {
        guard size.isFinite, size > 1e-6, !edges.isEmpty else {
            return RenderMesh(positions: [], normals: [], indices: [])
        }
        #if DEBUG
        Debug.recordBlendStrip()
        #endif
        let padding = pad.isFinite ? pad : 0
        let n = max(2, filletSegments)

        var positions: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var indices: [UInt32] = []

        for e in edges {
            let (section, surfaceNormals) = blendSection(e, kind: kind, size: size, segments: n)

            let axis = e.end - e.start
            let axisLen = simd_length(axis)
            let along = axisLen > 1e-9 ? axis / axisLen : .zero
            let a0 = e.start - along * abs(padding)
            let a1 = e.end + along * abs(padding)
            let ring = section.map { entry -> SIMD3<Float> in
                entry.offset + (padding == 0 ? .zero : entry.out * padding)
            }

            // Orient by the signed volume of this edge's prism (divergence
            // theorem over its triangles) so every wedge is outward-wound
            // whichever side of the edge its section falls.
            struct Tri { var a, b, c: SIMD3<Float>; var shading: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)? }
            var tris: [Tri] = []
            let m = ring.count
            // Caps, fanned from the edge point.
            for k in 1..<(m - 1) {
                tris.append(Tri(a: a0 + ring[0], b: a0 + ring[k], c: a0 + ring[k + 1], shading: nil))
                tris.append(Tri(a: a1 + ring[0], b: a1 + ring[k + 1], c: a1 + ring[k], shading: nil))
            }
            // Sides between consecutive section points; the closing side
            // (last point back to the edge point) and the first are the two
            // face contacts, the rest is the blend surface.
            for k in 0..<m {
                let j = (k + 1) % m
                var shade: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)?
                if k >= 1 && k < m - 1 {
                    let nk = surfaceNormals[k - 1], nj = surfaceNormals[k]
                    shade = (nk, nk, nj)
                }
                tris.append(Tri(a: a0 + ring[k], b: a1 + ring[k], c: a1 + ring[j], shading: shade))
                var shade2: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)?
                if let shade { shade2 = (shade.0, shade.2, surfaceNormals[k]) }
                tris.append(Tri(a: a0 + ring[k], b: a1 + ring[j], c: a0 + ring[j], shading: shade2))
            }
            var volume: Float = 0
            for t in tris { volume += simd_dot(t.a, simd_cross(t.b, t.c)) }
            let flip = volume < 0

            for t in tris {
                let p0 = t.a, p1 = flip ? t.c : t.b, p2 = flip ? t.b : t.c
                let cross = simd_cross(p1 - p0, p2 - p0)
                let len = simd_length(cross)
                let flat = len > 1e-12 ? cross / len : SIMD3<Float>(0, 0, 1)
                let base = UInt32(positions.count)
                positions.append(contentsOf: [p0, p1, p2])
                if let shading = t.shading {
                    // The blend surface keeps its analytic normals, signed to
                    // agree with the winding.
                    var triNormals = flip ? [shading.0, shading.2, shading.1] : [shading.0, shading.1, shading.2]
                    for i in 0..<3 where simd_dot(triNormals[i], flat) < 0 { triNormals[i] = -triNormals[i] }
                    normals.append(contentsOf: triNormals)
                } else {
                    normals.append(contentsOf: [flat, flat, flat])
                }
                indices.append(contentsOf: [base, base + 1, base + 2])
            }
        }

        return RenderMesh(positions: positions, normals: normals, indices: indices)
    }

    #if DEBUG
    enum Debug {
        private static let countLock = OSAllocatedUnfairLock(initialState: (prism: 0, blendStrip: 0, classified: 0))
        static var prismCount: Int { countLock.withLock { $0.prism } }
        static var blendStripCount: Int { countLock.withLock { $0.blendStrip } }
        static var classifiedCount: Int { countLock.withLock { $0.classified } }
        static func recordClassified(_ n: Int) { countLock.withLock { $0.classified += n } }
        static func recordPrism() { countLock.withLock { $0.prism += 1 } }
        static func recordBlendStrip() { countLock.withLock { $0.blendStrip += 1 } }
        static func reset() { countLock.withLock { $0 = (0, 0, 0) } }
    }
    #endif
}
