//
//  FacePullPreview.swift
//  openshape3d
//
//  The live preview of pulling a flat face OUT of a body, built directly
//  instead of with a mesh boolean. Pulling a planar face outward by `d`
//  adds a prism of the face's own shape on top of it; when nothing of the
//  body stands in that prism, the union is just: the body without the face,
//  the face moved out by `d`, and walls along every boundary loop (the
//  outline and each hole). That is exact, and costs a pass over the polygons
//  instead of two BSP booleans per drag frame (a filleted block with two
//  holes took seconds a frame in Debug: the prism minus its holes, then the
//  union with the whole body).
//
//  Nil means "use the boolean": the face was not found on the plane, or
//  some of the body lies where the prism would go (an L-bracket's inner
//  face pulled toward the other leg). The committed result never comes from
//  here; the kernel builds that.
//

import Euclid
import Foundation
import simd

nonisolated enum FacePullPreview {
    /// `worldBody`: the source body in world space. `profile` / `holes`: the
    /// face's boundary loops in `plane` coordinates, `plane.normal` pointing
    /// out of the body. `distance` > 0.
    static func pulled(
        _ worldBody: Euclid.Mesh,
        profile: Profile,
        holes: [Profile],
        in plane: SketchPlane,
        distance: Double
    ) -> Euclid.Mesh? {
        guard distance > 1e-6, profile.loop.count >= 3 else { return nil }
        let origin = plane.origin
        let x = simd_normalize(plane.xAxis)
        let y = simd_normalize(plane.yAxis)
        let n = simd_normalize(plane.normal)
        let tolerance = 1e-4 + 1e-6 * distance

        func local(_ v: Vector) -> SIMD3<Double> {
            let d = SIMD3(v.x, v.y, v.z) - origin
            return SIMD3(simd_dot(d, x), simd_dot(d, y), simd_dot(d, n))
        }
        // In the face: its sample point is inside the outline, and it is not
        // wholly inside a hole. A boolean leaves slivers along a hole's rim
        // whose sample point can fall a hair inside the hole's polygon; only
        // a polygon with every corner in the hole (an island) is the hole's.
        func inFace(_ p: SIMD2<Double>, _ corners: [SIMD2<Double>]) -> Bool {
            guard KernelOps.pointInLoopInclusive(p, profile.loop) else { return false }
            return !holes.contains { hole in
                KernelOps.pointStrictlyInLoop(p, hole.loop)
                    && corners.allSatisfy { KernelOps.pointInLoopInclusive($0, hole.loop) }
            }
        }

        var lo = SIMD2(Double.infinity, .infinity), hi = -lo
        for p in profile.loop { lo = simd_min(lo, p); hi = simd_max(hi, p) }

        var kept: [Euclid.Polygon] = []
        var face: [Euclid.Polygon] = []
        kept.reserveCapacity(worldBody.polygons.count)
        for polygon in worldBody.polygons {
            let pts = polygon.vertices.map { local($0.position) }
            var pLo = SIMD3(Double.infinity, .infinity, .infinity), pHi = -pLo
            for p in pts { pLo = simd_min(pLo, p); pHi = simd_max(pHi, p) }

            if pHi.z > tolerance {
                // Above the face plane: refuse if it could be inside the
                // prism (conservative: bounding boxes, in the plane and along
                // the normal).
                let overlaps = pLo.z < distance - tolerance
                    && pLo.x < hi.x - tolerance && pHi.x > lo.x + tolerance
                    && pLo.y < hi.y - tolerance && pHi.y > lo.y + tolerance
                if overlaps { return nil }
                kept.append(polygon)
                continue
            }
            let pn = polygon.plane.normal
            if pLo.z > -tolerance, simd_dot(SIMD3(pn.x, pn.y, pn.z), n) > 0.999,
               let sample = interiorPoint(of: polygon).map(local),
               inFace(SIMD2(sample.x, sample.y), pts.map { SIMD2($0.x, $0.y) }) {
                face.append(polygon)
            } else {
                kept.append(polygon)
            }
        }
        guard !face.isEmpty else { return nil }

        let shift = Vector(n.x * distance, n.y * distance, n.z * distance)
        var result = kept
        result.reserveCapacity(kept.count + face.count * 2)
        for polygon in face { result.append(polygon.translated(by: shift)) }

        func world(_ p: SIMD2<Double>, _ h: Double) -> Vector {
            let w = origin + x * p.x + y * p.y + n * h
            return Vector(w.x, w.y, w.z)
        }
        // Walls: the outline counter-clockwise, holes clockwise, seen from
        // +normal, so each wall faces out of the solid.
        func addWalls(_ loop: [SIMD2<Double>], counterClockwise: Bool) {
            var ring = loop
            if (Profile.signedArea(ring) > 0) != counterClockwise { ring.reverse() }
            for i in 0..<ring.count {
                let a = ring[i], b = ring[(i + 1) % ring.count]
                guard simd_distance(a, b) > 1e-9 else { continue }
                if let quad = Euclid.Polygon([world(a, 0), world(b, 0), world(b, distance), world(a, distance)]) {
                    result.append(quad)
                }
            }
        }
        addWalls(profile.loop, counterClockwise: true)
        for hole in holes where hole.loop.count >= 3 { addWalls(hole.loop, counterClockwise: false) }
        return Euclid.Mesh(result)
    }

    /// The live preview of pushing a flat face IN: the body cut at the face's
    /// new plane, keeping the side behind it (`-outward`), with the cut
    /// capped. A clip is one pass over the polygons; the cap is the section
    /// the plane cuts through the body, chained into loops and filled. This
    /// replaces two half-space booleans per drag frame, and Euclid's own
    /// capped clip, which builds a BSP tree of the whole body every frame.
    /// Nil when the section does not close into loops (use the boolean).
    static func pushed(
        _ worldBody: Euclid.Mesh,
        planeOrigin: SIMD3<Double>,
        outward: SIMD3<Double>
    ) -> Euclid.Mesh? {
        let n = simd_normalize(outward)
        guard let keep = Euclid.Plane(
            normal: Vector(-n.x, -n.y, -n.z),
            pointOnPlane: Vector(planeOrigin.x, planeOrigin.y, planeOrigin.z))
        else { return nil }
        let clipped = worldBody.clipped(to: keep)
        guard !clipped.polygons.isEmpty else { return nil }
        let segments = worldBody.edges(intersecting: keep)
        guard !segments.isEmpty else { return clipped }

        // Chain the section's segments into closed loops.
        struct Key: Hashable { let x, y, z: Int64 }
        func key(_ v: Vector) -> Key {
            Key(x: MeshQuantize.key64(v.x, quantum: 1e-5),
                y: MeshQuantize.key64(v.y, quantum: 1e-5),
                z: MeshQuantize.key64(v.z, quantum: 1e-5))
        }
        var next = [Key: [Vector]]()
        for s in segments where key(s.start) != key(s.end) {
            next[key(s.start), default: []].append(s.end)
            next[key(s.end), default: []].append(s.start)
        }
        var loops: [[Vector]] = []
        while let (startKey, ends) = next.first(where: { !$0.value.isEmpty }) {
            guard let firstEnd = ends.first, let startPoint = segments.lazy
                .flatMap({ [$0.start, $0.end] }).first(where: { key($0) == startKey })
            else { return nil }
            var points = [startPoint]
            var previous = startKey
            var current = firstEnd
            func unlink(_ a: Key, _ b: Vector) {
                if let i = next[a]?.firstIndex(where: { key($0) == key(b) }) { next[a]?.remove(at: i) }
            }
            unlink(startKey, firstEnd)
            unlink(key(firstEnd), startPoint)
            while key(current) != startKey {
                points.append(current)
                guard points.count <= segments.count + 1,
                      let step = next[key(current)]?.first(where: { key($0) != previous })
                        ?? next[key(current)]?.first
                else { return nil } // open section: let the boolean cap it
                unlink(key(current), step)
                unlink(key(step), current)
                previous = key(current)
                current = step
            }
            next = next.filter { !$0.value.isEmpty }
            guard points.count >= 3 else { continue }
            loops.append(points)
        }
        guard !loops.isEmpty else { return nil }

        // Fill in the plane's own 2D frame with the ear clipper (Euclid's
        // even-odd fill took seconds a frame on a section with two holes).
        // A loop inside an even number of others is an outline; its holes
        // are the loops one level deeper inside it.
        var u = simd_cross(n, SIMD3(0, 1, 0))
        if simd_length(u) < 1e-6 { u = simd_cross(n, SIMD3(1, 0, 0)) }
        u = simd_normalize(u)
        let v = simd_cross(n, u) // (u, v, n) right-handed: CCW in 2D faces +n
        let flat: [[SIMD2<Double>]] = loops.map { loop in
            loop.map { p in
                let d = SIMD3(p.x, p.y, p.z) - planeOrigin
                return SIMD2(simd_dot(d, u), simd_dot(d, v))
            }
        }
        func inside(_ a: Int, _ b: Int) -> Bool {
            a != b && KernelOps.pointStrictlyInLoop(flat[a][0], flat[b])
        }
        let depth = flat.indices.map { a in flat.indices.filter { inside(a, $0) }.count }
        let material = worldBody.polygons.first?.material
        var capPolygons: [Euclid.Polygon] = []
        for outer in flat.indices where depth[outer].isMultiple(of: 2) {
            let holes = flat.indices
                .filter { depth[$0] == depth[outer] + 1 && inside($0, outer) }
                .map { flat[$0] }
            let (points, triangles) = PolygonTriangulator.triangulate(outer: flat[outer], holes: holes)
            func world(_ i: Int) -> Vector {
                let w = planeOrigin + u * points[i].x + v * points[i].y
                return Vector(w.x, w.y, w.z)
            }
            var t = 0
            while t + 2 < triangles.count {
                if let tri = Euclid.Polygon([world(triangles[t]), world(triangles[t + 1]),
                                             world(triangles[t + 2])], material: material) {
                    capPolygons.append(tri)
                }
                t += 3
            }
        }
        guard !capPolygons.isEmpty else { return nil }
        return Euclid.Mesh(clipped.polygons + capPolygons)
    }

    /// A point strictly inside `polygon` (the centroid of its first
    /// triangle; a concave polygon's vertex average can fall outside it).
    private static func interiorPoint(of polygon: Euclid.Polygon) -> Vector? {
        let v = polygon.vertices
        guard v.count >= 3 else { return nil }
        if polygon.isConvex {
            return (v[0].position + v[1].position + v[2].position) / 3
        }
        guard let t = polygon.triangulate().first, t.vertices.count == 3 else { return nil }
        let tv = t.vertices
        return (tv[0].position + tv[1].position + tv[2].position) / 3
    }
}
