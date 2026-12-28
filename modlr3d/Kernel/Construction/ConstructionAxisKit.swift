//
//  ConstructionAxisKit.swift
//  modlr3d
//
//  Spec §6.2 (Construction axis) — the geometry half. The corpus documents five
//  ways to define an axis; this derives all five as pure values so the document
//  entity, History parameters and UI can be layered on without re-deriving math.
//
//  Axes feed Revolve (§4.10), circular patterns (§5.7) and transforms (§5.3),
//  which today can only revolve/rotate about a sketch line or an explicit axis.
//

import Foundation
import simd

nonisolated struct ConstructionAxisID: Hashable, Codable, Sendable {
    let raw: UUID
    init() { self.raw = UUID() }
    init(raw: UUID) { self.raw = raw }
}

/// An infinite construction axis: a point plus a unit direction. `length` is the
/// display extent (the History parameter the spec calls "Length"); it never
/// affects the math.
///
/// Unlike planes — where `ConstructionPlane` wraps a separate `SketchPlane`
/// because sketching needs the geometry on its own — the axis geometry has no
/// second consumer, so identity lives directly on this type rather than in a
/// wrapper. The kit's constructors mint a fresh `id` for every axis they build.
nonisolated struct ConstructionAxis: Identifiable, Codable, Equatable, Sendable {
    let id: ConstructionAxisID
    var origin: SIMD3<Double>
    /// Always unit length.
    var direction: SIMD3<Double>
    var length: Double = 100
    /// Items Manager display name (spec §11); defaulted on decode so a
    /// document written before axes existed still loads.
    var name: String
    /// Items Manager visibility (spec §11).
    var isHidden: Bool

    /// Nil when `direction` is degenerate — callers surface "can't build an axis
    /// from this selection" rather than propagating NaNs.
    init?(
        id: ConstructionAxisID = ConstructionAxisID(),
        origin: SIMD3<Double>,
        direction: SIMD3<Double>,
        length: Double = 100,
        name: String = L("Axis"),
        isHidden: Bool = false
    ) {
        let n = simd_length(direction)
        guard n > 1e-9, n.isFinite else { return nil }
        // A non-finite origin or length would poison every downstream
        // projection the same way a NaN direction would.
        guard origin.x.isFinite, origin.y.isFinite, origin.z.isFinite,
              length.isFinite, length > 0
        else { return nil }
        self.id = id
        self.origin = origin
        self.direction = direction / n
        self.length = length
        self.name = name
        self.isHidden = isHidden
    }

    private enum CodingKeys: String, CodingKey {
        case id, origin, direction, length, name, isHidden
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(ConstructionAxisID.self, forKey: .id)
        origin = try c.decode(SIMD3<Double>.self, forKey: .origin)
        direction = try c.decode(SIMD3<Double>.self, forKey: .direction)
        length = try c.decode(Double.self, forKey: .length)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Axis"
        isHidden = try c.decodeIfPresent(Bool.self, forKey: .isHidden) ?? false
    }

    /// The drawn segment, centred on `origin`.
    var endpoints: (start: SIMD3<Double>, end: SIMD3<Double>) {
        let half = direction * (length / 2)
        return (origin - half, origin + half)
    }

    /// Closest point on the axis to `p` — the basis for snapping and for
    /// measuring a revolve radius.
    func closestPoint(to p: SIMD3<Double>) -> SIMD3<Double> {
        origin + direction * simd_dot(p - origin, direction)
    }

    func distance(to p: SIMD3<Double>) -> Double {
        simd_length(p - closestPoint(to: p))
    }
}

nonisolated enum ConstructionAxisKit {

    /// **Axis Through 2 Points** — nil if the points coincide.
    static func through(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> ConstructionAxis? {
        ConstructionAxis(origin: a, direction: b - a,
                         length: max(simd_length(b - a), 1e-6))
    }

    /// **Axis Along Edge** — same as two points, but sized to the edge and
    /// centred on it so the drawn axis straddles the edge.
    static func alongEdge(start: SIMD3<Double>, end: SIMD3<Double>) -> ConstructionAxis? {
        let mid = (start + end) / 2
        return ConstructionAxis(origin: mid, direction: end - start,
                                length: max(simd_length(end - start), 1e-6))
    }

    /// **Axis Perpendicular to Face at Point** — the face normal through `point`.
    static func perpendicular(
        toFaceNormal normal: SIMD3<Double>, at point: SIMD3<Double>
    ) -> ConstructionAxis? {
        ConstructionAxis(origin: point, direction: normal)
    }

    /// **Axis Through 2 Planes** — the intersection line of two planes, each
    /// given as a point + normal. Nil when the planes are parallel (no unique
    /// line), which is the case the UI must report rather than silently fail.
    static func intersection(
        planeAOrigin: SIMD3<Double>, planeANormal: SIMD3<Double>,
        planeBOrigin: SIMD3<Double>, planeBNormal: SIMD3<Double>
    ) -> ConstructionAxis? {
        let nA = simd_normalize(planeANormal)
        let nB = simd_normalize(planeBNormal)
        let dir = simd_cross(nA, nB)
        guard simd_length(dir) > 1e-9 else { return nil }  // parallel planes

        // A point on both planes: solve the 2x2 system in the plane spanned by
        // the two normals (standard plane-plane intersection).
        let dA = simd_dot(nA, planeAOrigin)
        let dB = simd_dot(nB, planeBOrigin)
        let nAnB = simd_dot(nA, nB)
        let det = 1 - nAnB * nAnB
        guard abs(det) > 1e-12 else { return nil }
        let c1 = (dA - dB * nAnB) / det
        let c2 = (dB - dA * nAnB) / det
        return ConstructionAxis(origin: nA * c1 + nB * c2, direction: dir)
    }

    /// **Axis of Cylinder/Cone** fitted from points on a surface of
    /// revolution and the outward normals there (paired), or nil when the
    /// samples are not a cylinder or cone (flat, spherical, toroidal,
    /// freeform).
    ///
    /// The normals of a cylinder or cone all make one angle with the axis,
    /// so their unit tips lie on one plane: the axis is that plane's normal,
    /// the smallest eigenvector of the normals' covariance (mean removed).
    /// A cylinder's normals are square to it; its centre is fitted in the
    /// cross-section. A cone's tangent planes all pass through the apex,
    /// solved by least squares from n·(apex − p) = 0. The axis is drawn
    /// centred on the samples' extent along it, not on the apex.
    static func axisOfRevolution(
        points: [SIMD3<Double>], normals: [SIMD3<Double>]
    ) -> ConstructionAxis? {
        guard points.count >= 4, points.count == normals.count else { return nil }
        var samples: [(p: SIMD3<Double>, n: SIMD3<Double>)] = []
        for (p, n) in zip(points, normals) {
            let l = simd_length(n)
            guard l > 1e-9, l.isFinite, p.x.isFinite, p.y.isFinite, p.z.isFinite else { continue }
            samples.append((p, n / l))
        }
        guard samples.count >= 4 else { return nil }
        let count = Double(samples.count)

        var mean = SIMD3<Double>.zero
        for s in samples { mean += s.n }
        mean /= count
        var covariance = simd_double3x3(0)
        for s in samples {
            let d = s.n - mean
            covariance += simd_double3x3(columns: (d * d.x, d * d.y, d * d.z))
        }
        covariance = covariance * (1 / count)
        guard let eigen = symmetricEigen(covariance) else { return nil }
        // The normals must spread across the plane (not one direction: a
        // flat face), and lie on it (not over a sphere or torus).
        guard eigen.values.y > 1e-5, eigen.values.x <= 0.02 * eigen.values.y,
              max(eigen.values.x, 0).squareRoot() < 0.02 else { return nil }
        var direction = simd_normalize(eigen.vectors.0)
        if simd_dot(mean, direction) < 0 { direction = -direction }
        let cosine = simd_dot(mean, direction)

        var extent = 0.0
        if let first = samples.first?.p {
            for s in samples { extent = max(extent, simd_length(s.p - first)) }
        }
        guard extent > 1e-9 else { return nil }

        func cylinderCentre() -> SIMD3<Double>? {
            // The centre of the cross-section circle.
            let u = Self.anyPerpendicular(to: direction)
            let v = simd_cross(direction, u)
            var a11 = 0.0, a12 = 0.0, a22 = 0.0, b1 = 0.0, b2 = 0.0
            for s in samples {
                let p = SIMD2(simd_dot(s.p, u), simd_dot(s.p, v))
                var n = SIMD2(simd_dot(s.n, u), simd_dot(s.n, v))
                let l = simd_length(n)
                guard l > 1e-9 else { continue }
                n /= l
                // The centre lies on every normal line: (−n.y, n.x)·(c − p) = 0.
                let rx = -n.y, ry = n.x
                let rhs = rx * p.x + ry * p.y
                a11 += rx * rx; a12 += rx * ry; a22 += ry * ry
                b1 += rx * rhs; b2 += ry * rhs
            }
            let det = a11 * a22 - a12 * a12
            guard abs(det) > 1e-12 * max(a11 * a22, 1e-300) else { return nil }
            let c = SIMD2((b1 * a22 - b2 * a12) / det, (a11 * b2 - a12 * b1) / det)
            let centre = u * c.x + v * c.y
            let radii = samples.map { s -> Double in
                let d = s.p - centre
                return simd_length(d - direction * simd_dot(d, direction))
            }
            let meanRadius = radii.reduce(0, +) / count
            guard meanRadius > 1e-9,
                  radii.allSatisfy({ abs($0 - meanRadius) <= 0.02 * meanRadius + 1e-9 })
            else { return nil }
            return centre
        }
        func coneApex() -> SIMD3<Double>? {
            // The apex lies on every tangent plane.
            var a = simd_double3x3(0)
            var b = SIMD3<Double>.zero
            for s in samples {
                a += simd_double3x3(columns: (s.n * s.n.x, s.n * s.n.y, s.n * s.n.z))
                b += s.n * simd_dot(s.n, s.p)
            }
            guard abs(a.determinant) > 1e-12 * count * count * count else { return nil }
            let apex = a.inverse * b
            guard apex.x.isFinite, apex.y.isFinite, apex.z.isFinite else { return nil }
            let tolerance = 0.01 * extent
            guard samples.allSatisfy({ abs(simd_dot($0.n, apex - $0.p)) <= tolerance }) else { return nil }
            // Every point's radius over its height is the one cone's slope.
            let slopes = samples.map { s -> Double in
                let d = s.p - apex
                let h = simd_dot(d, direction)
                return simd_length(d - direction * h) / max(abs(h), 1e-12)
            }
            let meanSlope = slopes.reduce(0, +) / count
            guard slopes.allSatisfy({ abs($0 - meanSlope) <= 0.03 * max(meanSlope, 1) }) else { return nil }
            return apex
        }
        guard let pointOnAxis = (cosine < 0.02 ? cylinderCentre() : nil) ?? coneApex() else { return nil }

        let heights = samples.map { simd_dot($0.p - pointOnAxis, direction) }
        guard let lo = heights.min(), let hi = heights.max() else { return nil }
        return ConstructionAxis(origin: pointOnAxis + direction * ((lo + hi) / 2),
                                direction: direction, length: max(hi - lo, 1e-6))
    }

    /// Eigenvalues (ascending) and unit eigenvectors of a symmetric 3×3
    /// matrix, by Jacobi rotations.
    static func symmetricEigen(_ m: simd_double3x3)
        -> (values: SIMD3<Double>, vectors: (SIMD3<Double>, SIMD3<Double>, SIMD3<Double>))? {
        var a = [[m[0][0], m[1][0], m[2][0]], [m[0][1], m[1][1], m[2][1]], [m[0][2], m[1][2], m[2][2]]]
        var v: [[Double]] = [[1, 0, 0], [0, 1, 0], [0, 0, 1]]
        for _ in 0..<64 {
            var p = 0, q = 1
            var largest = abs(a[0][1])
            if abs(a[0][2]) > largest { largest = abs(a[0][2]); p = 0; q = 2 }
            if abs(a[1][2]) > largest { largest = abs(a[1][2]); p = 1; q = 2 }
            if largest < 1e-15 { break }
            let theta = (a[q][q] - a[p][p]) / (2 * a[p][q])
            let t = (theta >= 0 ? 1.0 : -1.0) / (abs(theta) + (theta * theta + 1).squareRoot())
            let c = 1 / (t * t + 1).squareRoot()
            let s = t * c
            for k in 0..<3 {
                let akp = a[k][p], akq = a[k][q]
                a[k][p] = c * akp - s * akq
                a[k][q] = s * akp + c * akq
            }
            for k in 0..<3 {
                let apk = a[p][k], aqk = a[q][k]
                a[p][k] = c * apk - s * aqk
                a[q][k] = s * apk + c * aqk
            }
            for k in 0..<3 {
                let vkp = v[k][p], vkq = v[k][q]
                v[k][p] = c * vkp - s * vkq
                v[k][q] = s * vkp + c * vkq
            }
        }
        let order = [0, 1, 2].sorted { a[$0][$0] < a[$1][$1] }
        func column(_ i: Int) -> SIMD3<Double> { SIMD3(v[0][i], v[1][i], v[2][i]) }
        let values = SIMD3(a[order[0]][order[0]], a[order[1]][order[1]], a[order[2]][order[2]])
        guard values.x.isFinite, values.y.isFinite, values.z.isFinite else { return nil }
        return (values, (column(order[0]), column(order[1]), column(order[2])))
    }

    /// Any unit vector perpendicular to `d` (picks the smallest component to
    /// stay numerically stable).
    private static func anyPerpendicular(to d: SIMD3<Double>) -> SIMD3<Double> {
        let a = abs(d.x) < abs(d.y)
            ? (abs(d.x) < abs(d.z) ? SIMD3<Double>(1, 0, 0) : SIMD3<Double>(0, 0, 1))
            : (abs(d.y) < abs(d.z) ? SIMD3<Double>(0, 1, 0) : SIMD3<Double>(0, 0, 1))
        return simd_normalize(simd_cross(d, a))
    }
}

/// Construct ▸ Axis (spec §6.2), in menu order. `.automatic` derives the
/// construction from whatever is tapped (an edge, a round face, one or two
/// flat faces); the others ask for exactly their own references.
nonisolated enum AxisConstruction: String, CaseIterable, Codable, Sendable {
    case automatic
    case twoPoints
    case twoPlanes
    case cylinder
    case alongEdge
    case perpendicularToFaceAtPoint

    var title: String {
        switch self {
        case .automatic: return L("Axis")
        case .twoPoints: return L("Axis Through 2 Points")
        case .twoPlanes: return L("Axis Through 2 Planes")
        case .cylinder: return L("Axis of Cylinder/Cone")
        case .alongEdge: return L("Axis Along Edge")
        case .perpendicularToFaceAtPoint: return L("Axis Perpendicular to Face at Point")
        }
    }

    /// Menu label: the automatic entry reads as a choice, not a bare noun.
    var menuTitle: String { self == .automatic ? L("Automatic") : title }

    /// The tool rail's label under Reference ▸ Axis, without the "Axis".
    var railLabel: (title: String, mode: String?) {
        switch self {
        case .automatic: return (L("Automatic"), nil)
        case .twoPoints: return (L("Through 2 Points"), nil)
        case .twoPlanes: return (L("Through 2 Planes"), nil)
        case .cylinder: return (L("Cylinder or Cone"), nil)
        case .alongEdge: return (L("Along Edge"), nil)
        case .perpendicularToFaceAtPoint: return (L("Perpendicular to Face"), L("at point"))
        }
    }

    /// Qualified label for the contextual selection rail, where Plane and Axis
    /// tools appear alongside Sketch and Text.
    var selectionRailLabel: (title: String, mode: String?) {
        (L("Axis: \(railLabel.title)"), railLabel.mode)
    }

    var symbol: String {
        switch self {
        case .automatic: return "wand.and.stars"
        case .twoPoints: return "point.topleft.down.to.point.bottomright.filled.curvepath"
        case .twoPlanes: return "square.3.layers.3d"
        case .cylinder: return "cylinder"
        case .alongEdge: return "line.diagonal"
        case .perpendicularToFaceAtPoint: return "arrow.up.square"
        }
    }

    /// References the construction needs (automatic takes up to two).
    var pickCount: Int {
        switch self {
        case .automatic, .twoPoints, .twoPlanes, .perpendicularToFaceAtPoint: return 2
        case .cylinder, .alongEdge: return 1
        }
    }
}
