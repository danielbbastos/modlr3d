//
//  FeatureEdges.swift
//  modlr3d
//
//  Extracts CAD-style feature edges from a triangle mesh: edges whose two
//  adjacent faces meet at more than a threshold dihedral angle (plus any
//  boundary edges, defensively — solids shouldn't have them).
//

import Foundation
import simd

nonisolated enum FeatureEdgeExtractor {
    /// Position welding quantum. Coarser than render welding — here we only
    /// care about topology, not normals.
    private static let quantum: Float = 1e-5

    private struct PositionKey: Hashable {
        let x, y, z: Int64
        init(_ p: SIMD3<Float>) {
            let inv = 1 / FeatureEdgeExtractor.quantum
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
        init(_ i: Int, _ j: Int) {
            if i < j { a = i; b = j } else { a = j; b = i }
        }
    }

    static func edges(from mesh: RenderMesh, angleThresholdDegrees: Float = 20) -> FeatureEdgeSet {
        guard mesh.triangleCount > 0 else { return FeatureEdgeSet(segments: []) }
        // A B-rep body draws its own edges: tangent ones included, and no
        // lines between the triangles of one curved face.
        if let kernel = mesh.kernelEdgeSegments { return FeatureEdgeSet(segments: kernel) }

        // 1. Weld positions into topological vertex IDs (render vertices are
        //    split along hard edges, which would hide adjacency).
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

        // 2. Map each undirected edge to its adjacent face normals.
        var edgeFaces = [EdgeKey: [SIMD3<Float>]]()
        // With face regions (an imprint, a sweep's walls) the edges are where
        // one face meets another, coplanar or tangent ones included, and not
        // the facets inside one.
        let regions = mesh.validFaceRegions
        var edgeRegions = [EdgeKey: [RegionSide]]()
        var triangle = 0
        while triangle < mesh.triangleCount {
            let i0 = Int(mesh.indices[triangle * 3])
            let i1 = Int(mesh.indices[triangle * 3 + 1])
            let i2 = Int(mesh.indices[triangle * 3 + 2])
            triangle += 1

            let p0 = mesh.positions[i0]
            let p1 = mesh.positions[i1]
            let p2 = mesh.positions[i2]
            let cross = simd_cross(p1 - p0, p2 - p0)
            let area = simd_length(cross)
            guard area > 1e-12 else { continue } // skip degenerate slivers
            let normal = cross / area

            let t0 = topoID[i0]
            let t1 = topoID[i1]
            let t2 = topoID[i2]
            guard t0 != t1, t1 != t2, t2 != t0 else { continue }
            edgeFaces[EdgeKey(t0, t1), default: []].append(normal)
            edgeFaces[EdgeKey(t1, t2), default: []].append(normal)
            edgeFaces[EdgeKey(t2, t0), default: []].append(normal)
            if let regions {
                let r = regions[triangle - 1]
                for (s, t, i, j) in [(t0, t1, i0, i1), (t1, t2, i1, i2), (t2, t0, i2, i0)] {
                    edgeRegions[EdgeKey(s, t), default: []].append(RegionSide(
                        region: r, a: UInt32(s < t ? i : j), b: UInt32(s < t ? j : i)))
                }
            }
        }

        // 3. Emit feature edges. Coplanar triangulation diagonals (dot ≈ 1)
        //    stay hidden; creases and boundaries show.
        let cosThreshold = cos(angleThresholdDegrees * .pi / 180)
        var segments = [SIMD3<Float>]()
        for (edge, normals) in edgeFaces {
            let isFeature: Bool
            switch normals.count {
            case 1:
                isFeature = true // boundary edge
            case 2:
                let crease = simd_dot(normals[0], normals[1]) < cosThreshold
                if let sides = edgeRegions[edge], sides.count == 2 {
                    isFeature = RegionSide.isEdge(sides[0], sides[1], crease: crease)
                } else {
                    isFeature = crease
                }
            default:
                isFeature = true // non-manifold — always show
            }
            if isFeature {
                segments.append(topoPositions[edge.a])
                segments.append(topoPositions[edge.b])
            }
        }
        return FeatureEdgeSet(segments: segments)
    }

    /// Feature edges of a raw CSG result, for the approximate drag preview.
    /// CSG leaves T-junctions and coplanar pieces that do not share edges, which
    /// `edges(from:)` reads as open or non-manifold edges and draws as stray
    /// diagonals. Here each edge is first split at every vertex lying on it, so
    /// the two sides of a seam pair up; an edge is a feature only where its two
    /// sides differ by more than the threshold, and an unpaired one is dropped.
    static func previewEdges(from mesh: RenderMesh, angleThresholdDegrees: Float = 20) -> FeatureEdgeSet {
        guard mesh.triangleCount > 0 else { return FeatureEdgeSet(segments: []) }
        var topoID = [Int](repeating: 0, count: mesh.positions.count)
        var lookup = [PositionKey: Int]()
        var points = [SIMD3<Float>]()
        for (i, p) in mesh.positions.enumerated() {
            let key = PositionKey(p)
            if let existing = lookup[key] {
                topoID[i] = existing
            } else {
                lookup[key] = points.count
                topoID[i] = points.count
                points.append(p)
            }
        }
        let byX = points.indices.sorted { points[$0].x < points[$1].x }
        let xs = byX.map { points[$0].x }
        let tolerance: Float = 2e-4

        // The vertices strictly inside edge (a, b), in order from a to b.
        var splits = [EdgeKey: [Int]]()
        func chain(_ a: Int, _ b: Int) -> [Int] {
            let key = EdgeKey(a, b)
            let (lo, hi) = (key.a, key.b)
            let inside: [Int]
            if let cached = splits[key] {
                inside = cached
            } else {
                let p = points[lo], q = points[hi], d = q - p
                let length2 = simd_dot(d, d)
                var found = [(t: Float, id: Int)]()
                if length2 > 1e-12 {
                    var (low, high) = (0, xs.count)
                    let from = min(p.x, q.x) - tolerance
                    while low < high {
                        let mid = (low + high) / 2
                        if xs[mid] < from { low = mid + 1 } else { high = mid }
                    }
                    var i = low
                    while i < xs.count, xs[i] <= max(p.x, q.x) + tolerance {
                        let v = byX[i]
                        i += 1
                        guard v != lo, v != hi else { continue }
                        let t = simd_dot(points[v] - p, d) / length2
                        guard t > 0, t < 1, simd_length(points[v] - (p + d * t)) < tolerance else { continue }
                        found.append((t, v))
                    }
                }
                inside = found.sorted { $0.t < $1.t }.map(\.id)
                splits[key] = inside
            }
            let ordered = [lo] + inside + [hi]
            return a == lo ? ordered : Array(ordered.reversed())
        }

        var sides = [EdgeKey: [SIMD3<Float>]]()
        for t in 0..<mesh.triangleCount {
            let i0 = Int(mesh.indices[t * 3]), i1 = Int(mesh.indices[t * 3 + 1]), i2 = Int(mesh.indices[t * 3 + 2])
            let cross = simd_cross(mesh.positions[i1] - mesh.positions[i0], mesh.positions[i2] - mesh.positions[i0])
            let area = simd_length(cross)
            let (a, b, c) = (topoID[i0], topoID[i1], topoID[i2])
            guard area > 1e-12, a != b, b != c, c != a else { continue }
            let normal = cross / area
            for (u, v) in [(a, b), (b, c), (c, a)] {
                let ids = chain(u, v)
                for k in 0..<(ids.count - 1) {
                    sides[EdgeKey(ids[k], ids[k + 1]), default: []].append(normal)
                }
            }
        }
        let cosThreshold = cos(angleThresholdDegrees * .pi / 180)
        var segments = [SIMD3<Float>]()
        for (edge, normals) in sides where normals.count > 1 {
            guard normals.dropFirst().contains(where: { simd_dot(normals[0], $0) < cosThreshold }) else { continue }
            segments.append(points[edge.a])
            segments.append(points[edge.b])
        }
        return FeatureEdgeSet(segments: segments)
    }
}
