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

        /// The distance types the bar offers for this face.
        var distanceTypes: [DistanceType] {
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
                      thickness: thickness(behind: planar, in: mesh))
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
            guard case let .cylinder(radius, convex) = target.surface else { return nil }
            let newRadius = type == .radius ? value : value / 2
            guard newRadius > 0 else { return nil }
            return convex ? newRadius - radius : radius - newRadius
        }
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
            guard case let .cylinder(radius, convex) = target.surface else { return nil }
            let newRadius = convex ? radius + offset : radius - offset
            return type == .radius ? newRadius : newRadius * 2
        }
    }

    // MARK: - Helpers

    /// The solid's thickness across a planar face: the distance back to the
    /// nearest facet that faces the opposite way and lies behind the face.
    static func thickness(behind face: FaceTopology.PlanarFace, in mesh: RenderMesh) -> Double? {
        let n = simd_normalize(SIMD3<Double>(face.normal))
        let level = simd_dot(n, face.origin)
        let own = Set(face.triangles)
        var best: Double?
        for t in 0..<mesh.triangleCount where !own.contains(t) {
            guard let tri = triangle(t, in: mesh),
                  simd_dot(tri.normal, n) < -0.9999 else { continue }
            let depth = level - simd_dot(n, tri.centroid)
            guard depth > 1e-6 else { continue }
            if best.map({ depth < $0 }) ?? true { best = depth }
        }
        return best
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
