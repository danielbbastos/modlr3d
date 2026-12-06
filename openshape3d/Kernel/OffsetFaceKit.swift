//
//  OffsetFaceKit.swift
//  openshape3d
//
//  Offset Face (spec §4.2) — the reference app's default tool for a picked face. The
//  face moves along its own normal and the faces around it extend or trim to
//  meet it; there is no Boolean, so it never makes a new body or cuts
//  through. Planar and curved faces alike: a hole's wall changes its radius,
//  a boss's wall its radius, a fillet its radius. Faces tangent to the pick
//  are carried along (the kernel finds that chain).
//
//  This kit is the pure half, as `DeleteFaceKit` is for Delete Face: it
//  turns a PICKED face into what the kernel and the feature graph need (a
//  body-local point ON the face, its outward normal there, a `FaceSignature`
//  when the surface kind has one), and converts the bar's distance types
//  (Total, Radius, Diameter) into the one signed offset the kernel takes.
//
//  The offset itself is `OCCTKernel.offsetFacesResultWithAncestry`; the
//  parametric replay is `FeatureGraph.evalOffsetFace`.
//

import Foundation
import simd

nonisolated enum OffsetFaceKit {

    /// What kind of surface was picked — decides which distance types the bar
    /// offers and how Radius / Diameter map onto the signed offset.
    nonisolated enum Surface: Equatable, Sendable {
        case planar
        /// `convex`: a boss (the solid is inside the cylinder), so a positive
        /// offset grows the radius. A hole's wall is concave: a positive
        /// offset (adding material) shrinks it.
        case cylinder(radius: Double, convex: Bool)
        /// Any other curved face (a cone, a sphere, a blend, a B-spline wall).
        case curved
    }

    /// How the bar's number is read (the reference app's Offset Face distance types).
    nonisolated enum DistanceType: String, CaseIterable, Sendable {
        /// The signed offset along the face normal — the default, and the only
        /// type for several faces at once.
        case offset = "Offset"
        /// The body's whole thickness across the face, to the opposite
        /// parallel face.
        case total = "Total"
        /// The new radius of a cylindrical face.
        case radius = "Radius"
        /// The new diameter of a cylindrical face.
        case diameter = "Diameter"
    }

    /// A face picked for offsetting, reduced to what the kernel and the
    /// feature graph each need. Everything is body-LOCAL, because `Body.brep`
    /// is: a world point handed to OCCT for a moved body would miss.
    nonisolated struct Target: Equatable, Sendable {
        /// The face's triangles in the body's render mesh (highlight).
        var triangles: [Int]
        /// A point ON the face. Never a centroid of the whole face: on a
        /// curved or L-shaped face that can lie off it.
        var samplePoint: SIMD3<Double>
        /// Unit outward normal at `samplePoint` — the arrow's direction.
        var normal: SIMD3<Double>
        var surface: Surface
        /// Nil for surface kinds `FaceSignature` cannot express (cone, sphere,
        /// torus, B-spline): the offset applies, but cannot be recorded as a
        /// parametric feature.
        var signature: FaceSignature?
        /// Planar faces: the solid's thickness across the face, to the nearest
        /// antiparallel face behind it. Nil when there is none.
        var thickness: Double?
        /// The face is a ROUND (a fillet's blend, body-local radius): Radius and
        /// Diameter then re-make the round at that size, still tangent to the
        /// faces it rounds, instead of moving the surface on a fixed axis.
        /// Set by the caller from the kernel (`OCCTKernel.blendRadius`).
        var blendRadius: Double? = nil

        /// The distance type the bar opens with: a round opens on its radius
        /// (the reference app shows "R 5 mm" on a tapped fillet), anything else on Offset.
        var defaultDistanceType: DistanceType { blendRadius != nil ? .radius : .offset }

        /// The distance types the bar offers for this face.
        var distanceTypes: [DistanceType] {
            if blendRadius != nil { return [.offset, .radius, .diameter] }
            switch surface {
            case .planar: return thickness != nil ? [.offset, .total] : [.offset]
            case .cylinder: return [.offset, .radius, .diameter]
            case .curved: return [.offset]
            }
        }
    }

    // MARK: - Picking

    /// The face under a tap on `mesh` (body-local render mesh). A cylinder
    /// wins over the coplanar sliver `planarFace` would return for it; any
    /// other curved surface is picked whole as its smooth region.
    static func target(in mesh: RenderMesh, seedTriangle: Int) -> Target? {
        guard seedTriangle >= 0, seedTriangle < mesh.triangleCount,
              let tri = triangle(seedTriangle, in: mesh) else { return nil }
        if let cyl = FaceTopology.cylindricalFace(in: mesh, seedTriangle: seedTriangle),
           let target = target(cylinder: cyl, seed: tri) {
            return target
        }
        let planar = FaceTopology.planarFace(in: mesh, seedTriangle: seedTriangle)
        if let smooth = FaceTopology.smoothRegion(in: mesh, seedTriangle: seedTriangle),
           smooth.isCurved,
           planar.map({ $0.triangles.count < smooth.triangles.count }) ?? true {
            return Target(triangles: smooth.triangles, samplePoint: tri.centroid,
                          normal: tri.normal, surface: .curved, signature: nil,
                          thickness: nil)
        }
        guard let planar else { return nil }
        let n = simd_normalize(SIMD3<Double>(planar.normal))
        // The tapped triangle's centroid lies exactly on the plane, inside the
        // face whatever its outline (the outline centroid can fall in a hole
        // or outside an L).
        return Target(triangles: planar.triangles, samplePoint: tri.centroid, normal: n,
                      surface: .planar, signature: SignatureNaming.signature(planar: planar),
                      thickness: thickness(behind: planar, at: tri.centroid, in: mesh))
    }

    /// A cylindrical face picked at `seed`: the sample point is the seed's
    /// centroid pushed out onto the true surface, so it is ON the face even
    /// for a partial cylinder (a fillet, a slot end) where an arbitrary
    /// radial direction would miss it.
    static func target(cylinder cyl: FaceTopology.CylindricalFace,
                       seed: (centroid: SIMD3<Double>, normal: SIMD3<Double>)) -> Target? {
        guard cyl.radius > 1e-9, !cyl.triangles.isEmpty,
              let (point, radial) = projected(seed.centroid, onto: cyl) else { return nil }
        // The mesh is wound outward: a facet facing away from the axis means
        // the solid is inside the cylinder (a boss).
        let convex = simd_dot(seed.normal, radial) >= 0
        return Target(triangles: cyl.triangles, samplePoint: point,
                      normal: convex ? radial : -radial,
                      surface: .cylinder(radius: cyl.radius, convex: convex),
                      signature: SignatureNaming.signature(cylinder: cyl), thickness: nil)
    }

    /// A point on a face a `FaceRef` resolved to, in `mesh`'s (body-local)
    /// space — what replay hands the kernel. Built from one of the face's own
    /// triangles, so it is on the face whatever its shape.
    static func samplePoint(on face: ResolvedFace, in mesh: RenderMesh) -> SIMD3<Double>? {
        if let cyl = face.cylinder, let seed = cyl.triangles.first,
           let tri = triangle(seed, in: mesh) {
            return projected(tri.centroid, onto: cyl)?.point
        }
        if let planar = face.planar, let seed = planar.triangles.first,
           let tri = triangle(seed, in: mesh) {
            return tri.centroid
        }
        return nil
    }

    // MARK: - Distance types

    /// The signed offset that gives the face the value typed for `type`.
    /// Nil when the type does not apply to this face or the value is not
    /// one it can reach (a radius of zero or less, a negative thickness).
    static func offset(for value: Double, type: DistanceType, target: Target) -> Double? {
        guard value.isFinite else { return nil }
        switch type {
        case .offset:
            return value
        case .total:
            guard let thickness = target.thickness, value > 0 else { return nil }
            return value - thickness
        case .radius, .diameter:
            let newRadius = type == .radius ? value : value / 2
            guard newRadius > 0 else { return nil }
            // A round: the arrow's distance is the change of radius (dragging
            // out makes the round bigger, as the handle sits R from it).
            if let blend = target.blendRadius { return newRadius - blend }
            guard case let .cylinder(radius, convex) = target.surface else { return nil }
            return convex ? newRadius - radius : radius - newRadius
        }
    }

    /// The radius a round is re-made at for the arrow's `distance` (Radius
    /// and Diameter on a blend), or nil when the target is not a round.
    static func blendRadius(for distance: Double, target: Target) -> Double? {
        target.blendRadius.map { $0 + distance }
    }

    /// The value the bar shows for `type` once the face is offset by `offset`
    /// — the inverse of `offset(for:type:target:)`.
    static func value(for offset: Double, type: DistanceType, target: Target) -> Double? {
        switch type {
        case .offset:
            return offset
        case .total:
            return target.thickness.map { $0 + offset }
        case .radius, .diameter:
            let newRadius: Double
            if let blend = target.blendRadius {
                newRadius = blend + offset
            } else {
                guard case let .cylinder(radius, convex) = target.surface else { return nil }
                newRadius = convex ? radius + offset : radius - offset
            }
            return type == .radius ? newRadius : newRadius * 2
        }
    }

    /// The picked face as it stands in a RESULT mesh (the live preview), for
    /// the blue highlight to follow the face rather than float where it was.
    /// The facet facing the way the face faces (`normal`, body-local) nearest
    /// `expected` — where the face should now be: the picked point moved by
    /// the offset, or the old point for a re-made round, whose middle stays
    /// on its bisector — seeds it; the rest of the face is the region around
    /// that facet. A line test alone missed a face that shrank away from the
    /// picked point (a pulled top whose leaning side trims it). Empty when no
    /// facet faces that way.
    static func faceTriangles(in mesh: RenderMesh, near expected: SIMD3<Double>,
                              normal: SIMD3<Double>) -> [Int] {
        let n = simd_normalize(normal)
        var best: (t: Int, distance: Double)?
        for t in 0..<mesh.triangleCount {
            guard let tri = triangle(t, in: mesh), simd_dot(tri.normal, n) > 0.95 else { continue }
            let a = SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3])])
            let b = SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3 + 1])])
            let c = SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3 + 2])])
            let distance = min(simd_distance(tri.centroid, expected),
                               simd_distance(a, expected), simd_distance(b, expected),
                               simd_distance(c, expected))
            if best.map({ distance < $0.distance }) ?? true { best = (t, distance) }
        }
        guard let seed = best?.t else { return [] }
        if let smooth = FaceTopology.smoothRegion(in: mesh, seedTriangle: seed), smooth.isCurved {
            return smooth.triangles
        }
        return FaceTopology.planarFace(in: mesh, seedTriangle: seed)?.triangles ?? [seed]
    }

    // MARK: - Helpers

    /// The solid's thickness across a planar face, measured UNDER the face:
    /// a ray from `point` (on the face) straight into the solid, along −n,
    /// to the first facet it leaves through. That facet must face the
    /// opposite way (an antiparallel face) for "Total" to mean anything; a
    /// slanted or curved exit gives nil. Looking only under the face keeps an
    /// unrelated ledge or underside elsewhere on a stepped body out of it.
    static func thickness(behind face: FaceTopology.PlanarFace, at point: SIMD3<Double>,
                          in mesh: RenderMesh) -> Double? {
        let n = simd_normalize(SIMD3<Double>(face.normal))
        let direction = -n
        let own = Set(face.triangles)
        var nearest: (depth: Double, normal: SIMD3<Double>)?
        for t in 0..<mesh.triangleCount where !own.contains(t) {
            let a = SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3])])
            let b = SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3 + 1])])
            let c = SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3 + 2])])
            guard let depth = rayHit(origin: point, direction: direction, a, b, c),
                  depth > 1e-6, nearest.map({ depth < $0.depth }) ?? true,
                  let tri = triangle(t, in: mesh) else { continue }
            nearest = (depth, tri.normal)
        }
        guard let nearest, simd_dot(nearest.normal, n) < -0.9999 else { return nil }
        return nearest.depth
    }

    /// Möller–Trumbore: the distance along `direction` (unit) at which the
    /// ray meets triangle abc, edges included.
    private static func rayHit(origin: SIMD3<Double>, direction: SIMD3<Double>,
                               _ a: SIMD3<Double>, _ b: SIMD3<Double>,
                               _ c: SIMD3<Double>) -> Double? {
        let e1 = b - a, e2 = c - a
        let p = simd_cross(direction, e2)
        let det = simd_dot(e1, p)
        guard abs(det) > 1e-12 else { return nil }
        let s = origin - a
        let u = simd_dot(s, p) / det
        guard u >= -1e-9, u <= 1 + 1e-9 else { return nil }
        let q = simd_cross(s, e1)
        let v = simd_dot(direction, q) / det
        guard v >= -1e-9, u + v <= 1 + 1e-9 else { return nil }
        return simd_dot(e2, q) / det
    }

    /// Triangle `t`'s centroid and unit (outward, by winding) normal.
    static func triangle(_ t: Int, in mesh: RenderMesh)
        -> (centroid: SIMD3<Double>, normal: SIMD3<Double>)? {
        guard t >= 0, t < mesh.triangleCount else { return nil }
        let a = SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3])])
        let b = SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3 + 1])])
        let c = SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3 + 2])])
        let cross = simd_cross(b - a, c - a)
        let length = simd_length(cross)
        guard length > 1e-12 else { return nil }
        return ((a + b + c) / 3, cross / length)
    }

    /// `p` moved radially onto `cyl`'s surface, with the unit radial
    /// direction there. Nil when `p` is on the axis.
    private static func projected(_ p: SIMD3<Double>, onto cyl: FaceTopology.CylindricalFace)
        -> (point: SIMD3<Double>, radial: SIMD3<Double>)? {
        let axis = simd_normalize(cyl.axisDir)
        let onAxis = cyl.axisPoint + axis * simd_dot(p - cyl.axisPoint, axis)
        let out = p - onAxis
        let length = simd_length(out)
        guard length > 1e-9 else { return nil }
        let radial = out / length
        return (onAxis + radial * cyl.radius, radial)
    }
}

/// Pure local render-mesh deformer for interactive face drags where the fast
/// `BRepFeat_MakePrism` kernel path declines and OCCT would otherwise fall back
/// to ~100+ ms `BRepOffset`. Shifts the picked face(s)'s vertices and any
/// adjacent side-wall / round-boundary vertices sharing those quantized 3D
/// positions, keeping side walls stretched seamlessly and wireframe edges in
/// lockstep in well under 2 ms/frame. The exact OCCT op runs on drag release.
nonisolated struct FastFaceDragPreview: Sendable {
    let baseRender: RenderMesh
    let baseEdges: FeatureEdgeSet
    let pickedTriangles: [Int]
    let vertexDisplacements: [(index: Int, direction: SIMD3<Float>)]
    let edgeDisplacements: [(index: Int, direction: SIMD3<Float>)]

    private static func positionKey(_ p: SIMD3<Float>) -> SIMD3<Int64> {
        SIMD3<Int64>(
            MeshQuantize.key64(p.x, inverseQuantum: 1e5),
            MeshQuantize.key64(p.y, inverseQuantum: 1e5),
            MeshQuantize.key64(p.z, inverseQuantum: 1e5)
        )
    }

    static func make(
        render: RenderMesh,
        edges: FeatureEdgeSet,
        targets: [(triangles: [Int], planarNormal: SIMD3<Double>?)]
    ) -> FastFaceDragPreview? {
        let triCount = render.triangleCount
        let posCount = render.positions.count
        guard triCount > 0, posCount > 0, render.normals.count == posCount else { return nil }

        var directionByKey = [SIMD3<Int64>: SIMD3<Float>]()
        var pickedTriangles = [Int]()

        func recordDirection(_ key: SIMD3<Int64>, _ dir: SIMD3<Float>) -> Bool {
            if let existing = directionByKey[key] {
                if simd_length_squared(existing - dir) > 1e-4 {
                    return false
                }
            } else {
                directionByKey[key] = dir
            }
            return true
        }

        for target in targets {
            pickedTriangles.append(contentsOf: target.triangles)
            if let planar = target.planarNormal {
                let len = simd_length(planar)
                guard len > 1e-12 else { continue }
                let n = planar / len
                let dir = SIMD3<Float>(Float(n.x), Float(n.y), Float(n.z))
                for t in target.triangles where t >= 0 && t < triCount {
                    for corner in 0..<3 {
                        let v = Int(render.indices[t * 3 + corner])
                        guard v < posCount else { continue }
                        if !recordDirection(positionKey(render.positions[v]), dir) {
                            return nil
                        }
                    }
                }
            } else {
                var accumByKey = [SIMD3<Int64>: SIMD3<Float>]()
                for t in target.triangles where t >= 0 && t < triCount {
                    for corner in 0..<3 {
                        let v = Int(render.indices[t * 3 + corner])
                        guard v < posCount else { continue }
                        let key = positionKey(render.positions[v])
                        accumByKey[key, default: .zero] += render.normals[v]
                    }
                }
                for (key, sum) in accumByKey {
                    let lenSq = simd_length_squared(sum)
                    guard lenSq > 1e-12 else { continue }
                    if !recordDirection(key, sum / sqrt(lenSq)) {
                        return nil
                    }
                }
            }
        }

        guard !directionByKey.isEmpty else { return nil }

        var vertexDisplacements = [(index: Int, direction: SIMD3<Float>)]()
        vertexDisplacements.reserveCapacity(directionByKey.count * 2)
        for i in 0..<posCount {
            if let dir = directionByKey[positionKey(render.positions[i])] {
                vertexDisplacements.append((index: i, direction: dir))
            }
        }
        guard !vertexDisplacements.isEmpty else { return nil }

        var edgeDisplacements = [(index: Int, direction: SIMD3<Float>)]()
        for i in 0..<edges.segments.count {
            if let dir = directionByKey[positionKey(edges.segments[i])] {
                edgeDisplacements.append((index: i, direction: dir))
            }
        }

        return FastFaceDragPreview(
            baseRender: render,
            baseEdges: edges,
            pickedTriangles: pickedTriangles,
            vertexDisplacements: vertexDisplacements,
            edgeDisplacements: edgeDisplacements
        )
    }

    func deformed(localDistance: Double) -> (render: RenderMesh, edges: FeatureEdgeSet) {
        guard localDistance.isFinite else { return (baseRender, baseEdges) }
        let d = Float(localDistance)
        var positions = baseRender.positions
        for entry in vertexDisplacements {
            positions[entry.index] += entry.direction * d
        }
        var segments = baseEdges.segments
        for entry in edgeDisplacements {
            segments[entry.index] += entry.direction * d
        }
        let render = RenderMesh(
            positions: positions,
            normals: baseRender.normals,
            indices: baseRender.indices,
            texcoords: baseRender.texcoords,
            faceRegions: baseRender.faceRegions
        )
        return (render, FeatureEdgeSet(segments: segments))
    }
}
