//
//  ApproximateResult.swift
//  modlr3d
//
//  The mesh result of an approximate drag preview: the slab (`ApproximatePreview`)
//  cut from or fused to the source body's own mesh, computed off the main actor
//  with Euclid so the drag shows the real shape, holes and all.
//

import Foundation
import simd
import Euclid
import os

nonisolated enum ApproximateResult {
    /// The result mesh in body-local space, with its feature edges.
    struct Output: Sendable {
        let mesh: RenderMesh
        let edges: FeatureEdgeSet
    }

    /// One drag's source body as a Euclid mesh, converted once (on the first
    /// job, off the main actor) and reused by every later tick.
    final class SourceCache: @unchecked Sendable {
        private let lock = NSLock()
        private var cached: (id: BodyID, revision: UInt64, mesh: Euclid.Mesh)?

        func mesh(for body: Body) -> Euclid.Mesh {
            lock.lock()
            defer { lock.unlock() }
            if let cached, cached.id == body.id, cached.revision == body.meshRevision {
                return cached.mesh
            }
            let mesh = body.euclidMesh()
            cached = (body.id, body.meshRevision, mesh)
            return mesh
        }
    }

    /// A flat face pushed into the body: the cut is the moved plane, not the
    /// face's prism, so material beyond the plane that the face's outline does
    /// not cover (a tangent round's sliver) goes too.
    struct PlanarCut: Sendable {
        /// The face's outward unit normal (body-local).
        let normal: SIMD3<Double>
        /// `normal . x` on the face, and on the plane it moves to (smaller).
        let faceW: Double
        let movedW: Double
        /// The face's own triangles (body-local).
        let footprint: [[SIMD3<Double>]]

        init(normal: SIMD3<Double>, faceW: Double, movedW: Double, footprint: [[SIMD3<Double>]]) {
            self.normal = normal
            self.faceW = faceW
            self.movedW = movedW
            self.footprint = footprint
        }

        /// Nil unless the face is flat and moves `distance` (< 0) into the body.
        init?(loop: ApproximatePreview.FaceLoop, distance: Float) {
            guard distance < 0, let first = loop.normals.first, !loop.positions.isEmpty,
                  loop.normals.allSatisfy({ simd_distance($0, first) < 1e-4 }) else { return nil }
            let n = SIMD3<Double>(first)
            normal = n
            faceW = simd_dot(n, SIMD3<Double>(loop.positions[0]))
            movedW = faceW + Double(distance)
            footprint = loop.faceTriangles.map { t in
                [t.x, t.y, t.z].map { SIMD3<Double>(loop.positions[Int($0)]) }
            }
        }
    }

    struct Request: Sendable {
        let source: Body
        let slab: RenderMesh
        let isAdditive: Bool
        /// The drag value the slab was built for (face distance, blend size).
        let value: Double
        let cache: SourceCache
        var planarCut: PlanarCut?
        /// The slab's own edges (moved rim, wall seams, a blend's tangent
        /// lines), drawn where they lie on the result.
        var slabEdges: FeatureEdgeSet?
        /// The source body's edges to draw where they survive; nil means
        /// `source.edges` (a face drag passes them without its vanishing rim).
        var sourceEdges: FeatureEdgeSet?
        /// The slab's pad off the source's faces (body-local mm).
        var pad: Float = 0
        /// The slab in closed pieces that may overlap each other (a blend's
        /// wedge per chain of edges), applied one after another; nil means
        /// `slab` as one piece.
        var slabParts: [RenderMesh]?
    }

    /// Nil when the slab is empty or the CSG leaves nothing (the caller keeps
    /// showing the previous result).
    static func compute(_ request: Request) -> Output? {
        guard request.slab.triangleCount > 0 else { return nil }
        let source = request.cache.mesh(for: request.source)
        var result: Euclid.Mesh?
        if !request.isAdditive, let cut = request.planarCut {
            result = planarCutResult(source, cut)
        }
        if result?.polygons.isEmpty != false {
            // Overlapping pieces in one mesh would not be a valid solid.
            var current = source
            for part in request.slabParts ?? [request.slab] where part.triangleCount > 0 {
                let slab = EuclidBridge.euclidMesh(from: part)
                current = request.isAdditive ? current.union(slab) : current.subtracting(slab)
            }
            result = current
        }
        // `makeWatertight` and `detessellate` (to weld the T-junctions and merge
        // the coplanar pieces CSG leaves) took seconds on these results; the
        // edge extraction below copes with both instead.
        guard let merged = result, !merged.polygons.isEmpty
        else { return nil }
        let render = EuclidBridge.renderMesh(from: merged)
        guard render.triangleCount > 0 else { return nil }
        let edges = resultEdges(
            render: render, sourceEdges: (request.sourceEdges ?? request.source.edges).segments,
            slabEdges: request.slabEdges?.segments ?? [], pad: request.pad)
        return Output(mesh: render, edges: edges)
    }

    private struct PointKey: Hashable {
        let x, y, z: Int64
        init(_ p: Vector) {
            let inv = 1.0 / 1e-5
            x = Int64((p.x * inv).rounded())
            y = Int64((p.y * inv).rounded())
            z = Int64((p.z * inv).rounded())
        }
    }

    /// The source with the material between the moved plane and the original
    /// face removed, but only the pieces connected to the face: a slab spanning
    /// the whole body cuts a tangent round's sliver that the face's outline
    /// prism misses, while a separate boss caught in the slab is kept. Nil when
    /// no piece connected to the face reaches outside its outline, so the
    /// caller's prism cut already gives the same result (and is much cheaper,
    /// since a spanning slab fragments against every wall of the body).
    static func planarCutResult(_ source: Euclid.Mesh, _ cut: PlanarCut) -> Euclid.Mesh? {
        let n = Vector(cut.normal.x, cut.normal.y, cut.normal.z)
        // A thin box over the whole body from the moved plane to just past the
        // face (never coplanar with it), so the CSG only meets what lies near.
        let reach = max(source.bounds.size.length, 1)
        let pad = 0.01 + abs(cut.faceW - cut.movedW) * 0.01
        let helper = abs(n.x) < 0.9 ? Vector(1, 0, 0) : Vector(0, 1, 0)
        let u = n.cross(helper).normalized(), v = n.cross(u)
        var corners = [Vertex]()
        for a in [-1.0, 1.0] {
            for b in [-1.0, 1.0] {
                for w in [cut.movedW, cut.faceW + pad] {
                    corners.append(Vertex(n * w + u * (a * reach) + v * (b * reach), n))
                }
            }
        }
        let slab = Euclid.Mesh.convexHull(of: corners)
        guard !slab.polygons.isEmpty,
              let beyond = source.split(along: Plane(normal: n, pointOnPlane: n * cut.movedW)!).front
        else { return nil }

        // Connected pieces of what lies past the moved plane (an open surface
        // is enough to tell them apart), by shared welded vertices.
        func pieces(_ polygons: [Euclid.Polygon]) -> (roots: [Int], touching: Set<Int>) {
            var parent = Array(0..<polygons.count)
            func find(_ i: Int) -> Int {
                var i = i
                while parent[i] != i { parent[i] = parent[parent[i]]; i = parent[i] }
                return i
            }
            var owner = [PointKey: Int]()
            for (i, polygon) in polygons.enumerated() {
                for vertex in polygon.vertices {
                    if let other = owner[PointKey(vertex.position)] {
                        parent[find(i)] = find(other)
                    } else {
                        owner[PointKey(vertex.position)] = i
                    }
                }
            }
            var touching = Set<Int>()
            for (i, polygon) in polygons.enumerated() where !touching.contains(find(i)) {
                for vertex in polygon.vertices {
                    let p = SIMD3(vertex.position.x, vertex.position.y, vertex.position.z)
                    if abs(simd_dot(cut.normal, p) - cut.faceW) < 1e-3, inFootprint(p, cut.footprint) {
                        touching.insert(find(i))
                        break
                    }
                }
            }
            return (polygons.indices.map(find), touching)
        }
        let open = pieces(beyond.polygons)
        guard !open.touching.isEmpty else { return nil }
        // Only a piece that leaves the face's outline (a round's sliver, a
        // slope) needs more than the prism.
        let leaves = beyond.polygons.indices.contains { i in
            guard open.touching.contains(open.roots[i]) else { return false }
            return beyond.polygons[i].vertices.contains { vertex in
                let p = SIMD3(vertex.position.x, vertex.position.y, vertex.position.z)
                let height = simd_dot(cut.normal, p)
                // On the face's own plane is the face itself.
                guard height < cut.faceW - 1e-3 else { return false }
                return !inFootprint(p + cut.normal * (cut.faceW - height), cut.footprint)
            }
        }
        guard leaves else { return nil }
        let cutAway = source.subtracting(slab)
        if open.roots.allSatisfy({ open.touching.contains($0) }) { return cutAway }

        // Something else stands in the slab: fuse it back, as closed solids.
        let closed = source.intersection(slab).polygons
        let found = pieces(closed)
        let kept = closed.indices.filter { !found.touching.contains(found.roots[$0]) }.map { closed[$0] }
        return kept.isEmpty ? cutAway : cutAway.union(Euclid.Mesh(kept))
    }

    private static func inFootprint(_ p: SIMD3<Double>, _ triangles: [[SIMD3<Double>]]) -> Bool {
        let tolerance = 1e-3
        for t in triangles {
            let v0 = t[1] - t[0], v1 = t[2] - t[0], v2 = p - t[0]
            let d00 = simd_dot(v0, v0), d01 = simd_dot(v0, v1), d11 = simd_dot(v1, v1)
            let d20 = simd_dot(v2, v0), d21 = simd_dot(v2, v1)
            let denominator = d00 * d11 - d01 * d01
            guard abs(denominator) > 1e-12 else { continue }
            let v = (d11 * d20 - d01 * d21) / denominator
            let w = (d00 * d21 - d01 * d20) / denominator
            let u = 1 - v - w
            let slack = tolerance / max(denominator.squareRoot() / 2, 1e-6)
            if u >= -slack, v >= -slack, w >= -slack { return true }
        }
        return false
    }
}
