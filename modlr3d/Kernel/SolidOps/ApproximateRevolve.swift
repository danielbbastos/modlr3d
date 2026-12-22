//
//  ApproximateRevolve.swift
//  modlr3d
//
//  Kernel-free and CSG-free mesh of a revolve: a closed section (with holes)
//  turned about an axis in its own plane, optionally lifted along the axis as
//  it turns (a coil). The section keeps its angle to the axis all the way
//  round; it is not turned square to the coil.
//
//  `plan` does the per (profile, axis) work once: the section in
//  (radius, height) coordinates, its smooth / sharp corners and the cap
//  triangulation. `build` turns it into rings on every drag tick, and
//  `KernelOps.revolve` builds its watertight Euclid mesh from the same plan
//  and the same ring maths, so previews and mesh fallbacks agree.
//
//  Direction: a positive angle is right-handed about the axis direction.
//

import Euclid
import Foundation
import simd

nonisolated enum ApproximateRevolve {

    /// One closed section loop in (radius, height) coordinates.
    struct Loop: Sendable {
        /// The outer loop runs counter-clockwise, holes clockwise.
        var points: [SIMD2<Double>]
        /// Per point: true where the surface is smooth across it (arcs,
        /// circles, splines), false at a corner (split normals, edge line).
        var smooth: [Bool]
    }

    /// The angle-independent part of a revolve, built once per profile and axis.
    struct Plan: Sendable {
        /// `loops[0]` is the outer loop, the rest are holes.
        var loops: [Loop]
        /// Cap triangulation in (radius, height), counter-clockwise.
        var capVertices: [SIMD2<Double>]
        var capTriangles: [Int32]
        /// World frame: a section point (r, h) at sweep angle a lies at
        /// `origin + r * (cos a * radial - sin a * normal) + h * axis`.
        var origin: SIMD3<Double>
        var axis: SIMD3<Double>
        var radial: SIMD3<Double>
        var normal: SIMD3<Double>
        /// Section area and centroid in (radius, height).
        var area: Double
        var centroid: SIMD2<Double>
        var maxRadius: Double
        var minHeight: Double
        var maxHeight: Double
        /// +1 when the profile lies on the sketch's right of the axis
        /// direction, -1 when it was mirrored onto the radius side.
        var side: Double

        /// World position of the section centroid on the sketch plane.
        var worldCentroid: SIMD3<Double> {
            origin + centroid.x * radial + centroid.y * axis
        }
    }

    /// Points closer than this to the axis are on it (same tolerance the
    /// axis-crossing test has always used).
    static let axisTolerance = 1e-7
    /// Turn above which a corner without curve information is sharp.
    static let smoothTurnDegrees = 25.0
    /// Largest allowed sagitta of a ring chord (model units), which sets how
    /// many rings a full turn gets for large radii.
    static let chordSagitta = 0.05
    static let minRingsPerTurn = 48
    static let maxRingsPerTurn = 128
    /// Hard cap on wall triangles, for very many turns of a dense section.
    static let maxWallTriangles = 1_000_000

    // MARK: - Plan

    static func plan(profile: Profile, holes: [Profile], plane: SketchPlane,
                     axis: RevolveAxis) -> Plan? {
        let dirLength = simd_length(axis.direction)
        guard dirLength > 1e-12, dirLength.isFinite else { return nil }
        let d = axis.direction / dirLength
        var perp = SIMD2(d.y, -d.x)
        let signed = profile.loop.map { simd_dot($0 - axis.point, perp) }
        let minS = signed.min() ?? 0
        let maxS = signed.max() ?? 0
        let tol = axisTolerance
        if minS < -tol, maxS > tol { return nil }
        guard max(maxS, -minS) > tol else { return nil }
        var side = 1.0
        if maxS <= tol { perp = -perp; side = -1 }

        func map(_ p: SIMD2<Double>) -> SIMD2<Double> {
            let r = p - axis.point
            let radius = simd_dot(r, perp)
            return SIMD2(radius <= tol ? 0 : radius, simd_dot(r, d))
        }

        guard var outer = sectionLoop(profile, map: map) else { return nil }
        if Profile.signedArea(outer.points) < 0 { outer = reversed(outer) }
        var loops = [outer]
        for hole in holes {
            guard var loop = sectionLoop(hole, map: map) else { continue }
            if Profile.signedArea(loop.points) > 0 { loop = reversed(loop) }
            loops.append(loop)
        }

        let cap = PolygonTriangulator.triangulate(
            outer: loops[0].points, holes: loops.dropFirst().map(\.points))

        // Area and centroid of the region (holes are clockwise, so they
        // subtract by themselves).
        var area = 0.0
        var cx = 0.0, cy = 0.0
        var maxR = 0.0, minH = Double.infinity, maxH = -Double.infinity
        for loop in loops {
            let pts = loop.points
            var j = pts.count - 1
            for i in 0..<pts.count {
                let a = pts[j], b = pts[i]
                let c = a.x * b.y - b.x * a.y
                area += c
                cx += (a.x + b.x) * c
                cy += (a.y + b.y) * c
                j = i
                maxR = max(maxR, b.x)
                minH = min(minH, b.y)
                maxH = max(maxH, b.y)
            }
        }
        area *= 0.5
        guard area > 1e-12 else { return nil }
        let centroid = SIMD2(cx, cy) / (6 * area)

        let pWorld = plane.xAxis * perp.x + plane.yAxis * perp.y
        let dWorld = plane.xAxis * d.x + plane.yAxis * d.y
        guard simd_length(pWorld) > 1e-12, simd_length(dWorld) > 1e-12 else { return nil }
        let radial = simd_normalize(pWorld)
        let axisDir = simd_normalize(dWorld)
        return Plan(
            loops: loops,
            capVertices: cap.vertices,
            capTriangles: cap.triangles.map { Int32($0) },
            origin: plane.toWorld(axis.point),
            axis: axisDir,
            radial: radial,
            normal: simd_cross(radial, axisDir),
            area: area, centroid: centroid,
            maxRadius: maxR, minHeight: minH, maxHeight: maxH,
            side: side)
    }

    private static func reversed(_ loop: Loop) -> Loop {
        Loop(points: loop.points.reversed(), smooth: loop.smooth.reversed())
    }

    /// The profile's loop mapped into (radius, height), cleaned the same way
    /// `PolygonTriangulator` cleans it so caps and walls share their points.
    private static func sectionLoop(_ profile: Profile,
                                    map: (SIMD2<Double>) -> SIMD2<Double>) -> Loop? {
        var pts: [SIMD2<Double>] = []
        pts.reserveCapacity(profile.loop.count)
        for p in profile.loop {
            let q = map(p)
            guard q.x.isFinite, q.y.isFinite else { return nil }
            if let last = pts.last, simd_distance(last, q) <= 1e-9 { continue }
            pts.append(q)
        }
        while pts.count > 1, simd_distance(pts[0], pts[pts.count - 1]) <= 1e-9 { pts.removeLast() }
        guard pts.count >= 3 else { return nil }
        return Loop(points: pts, smooth: smoothFlags(pts, profile: profile, map: map))
    }

    /// Which corners are smooth: everything on a circle or ellipse, points
    /// inside an arc or spline run, and otherwise a small turn angle. A joint
    /// between two straight segments is a corner unless it is straight.
    private static func smoothFlags(_ pts: [SIMD2<Double>], profile: Profile,
                                    map: (SIMD2<Double>) -> SIMD2<Double>) -> [Bool] {
        let n = pts.count
        switch profile.kind {
        case .circle, .ellipse: return Array(repeating: true, count: n)
        case .polygonal: break
        }
        func turn(_ i: Int) -> Double {
            let a = pts[(i + n - 1) % n], b = pts[i], c = pts[(i + 1) % n]
            let u = b - a, v = c - b
            let lu = simd_length(u), lv = simd_length(v)
            guard lu > 0, lv > 0 else { return 0 }
            let cosT = max(-1, min(1, simd_dot(u, v) / (lu * lv)))
            return Foundation.acos(cosT) * 180 / Double.pi
        }
        var flags = (0..<n).map { turn($0) < smoothTurnDegrees }
        guard !profile.segments.isEmpty else { return flags }

        func index(of p: SIMD2<Double>) -> Int? {
            let q = map(p)
            var best = -1, bestD = Double.infinity
            for i in 0..<n {
                let dd = simd_distance_squared(pts[i], q)
                if dd < bestD { bestD = dd; best = i }
            }
            return best >= 0 && bestD <= 1e-12 ? best : nil
        }
        var straightEnds = [UInt8](repeating: 0, count: n)
        for seg in profile.segments {
            guard let s = index(of: seg.start), let e = index(of: seg.end) else { continue }
            let curved = seg.mid != nil || seg.controlPoints != nil
            if curved {
                var i = (s + 1) % n
                var guardCount = 0
                while i != e, guardCount < n {
                    flags[i] = true
                    i = (i + 1) % n
                    guardCount += 1
                }
            } else {
                straightEnds[s] &+= 1
                straightEnds[e] &+= 1
            }
        }
        for i in 0..<n where straightEnds[i] >= 2 {
            flags[i] = turn(i) < 0.5
        }
        return flags
    }

    // MARK: - Sweep

    /// The angle- and elevation-dependent ring layout shared by `build` and
    /// `KernelOps.revolve`.
    struct Sweep {
        /// Signed sweep, radians.
        var theta: Double
        var elevation: Double
        /// Number of steps between rings.
        var segments: Int
        /// A full turn at zero elevation: the last ring is the first one.
        var closed: Bool
        /// Per ring (segments + 1 of them, or `segments` when closed).
        var radialDir: [SIMD3<Double>]
        var tangentDir: [SIMD3<Double>]
        var lift: [Double]

        var ringCount: Int { radialDir.count }
        /// Ring index after `j` along the sweep.
        @inline(__always) func next(_ j: Int) -> Int { closed && j + 1 == ringCount ? 0 : j + 1 }
        var lastRing: Int { closed ? 0 : segments }
        var flip: Bool { theta < 0 }
        /// Lift along the axis per radian of sweep.
        var pitchPerRadian: Double { theta == 0 ? 0 : elevation / theta }
    }

    static func sweep(_ plan: Plan, angleDegrees: Double, elevation: Double) -> Sweep? {
        guard angleDegrees.isFinite, elevation.isFinite else { return nil }
        var angle = angleDegrees
        if elevation == 0 { angle = max(-360, min(360, angle)) }
        guard abs(angle) > 1e-6 else { return nil }
        let closed = elevation == 0 && abs(angle) >= 360 - 1e-9
        if closed { angle = angle < 0 ? -360 : 360 }

        var perTurn = minRingsPerTurn
        if plan.maxRadius > chordSagitta {
            let c = 1 - chordSagitta / plan.maxRadius
            perTurn = Int((Double.pi / Foundation.acos(c)).rounded(.up))
        }
        perTurn = max(minRingsPerTurn, min(maxRingsPerTurn, perTurn))
        perTurn = (perTurn + 3) / 4 * 4
        let turns = abs(angle) / 360
        var segments = max(1, Int((turns * Double(perTurn) - 1e-9).rounded(.up)))
        let sectionPoints = max(1, plan.loops.reduce(0) { $0 + $1.points.count })
        let budget = max(1, maxWallTriangles / (2 * sectionPoints))
        segments = min(segments, max(budget, Int((turns * 4).rounded(.up))))

        let theta: Double = angle * Double.pi / 180
        let ringCount = closed ? segments : segments + 1
        var radialDir = [SIMD3<Double>](); radialDir.reserveCapacity(ringCount)
        var tangentDir = [SIMD3<Double>](); tangentDir.reserveCapacity(ringCount)
        var lift = [Double](); lift.reserveCapacity(ringCount)
        for j in 0..<ringCount {
            let t = Double(j) / Double(segments)
            let a = theta * t
            let c = cos(a), s = sin(a)
            radialDir.append(c * plan.radial - s * plan.normal)
            tangentDir.append(-s * plan.radial - c * plan.normal)
            lift.append(elevation * t)
        }
        return Sweep(theta: theta, elevation: elevation, segments: segments, closed: closed,
                     radialDir: radialDir, tangentDir: tangentDir, lift: lift)
    }

    @inline(__always)
    static func position(_ plan: Plan, _ sweep: Sweep, _ p: SIMD2<Double>, ring j: Int) -> SIMD3<Double> {
        plan.origin + p.x * sweep.radialDir[j] + (p.y + sweep.lift[j]) * plan.axis
    }

    /// Calls `emit` with each wall triangle of edge (i0 -> i1) between rings
    /// j and its next, as (point, ring) pairs, outward wound. Triangles that
    /// collapse onto the axis (zero elevation) are left out.
    @inline(__always)
    static func wallTriangles(_ sweep: Sweep, p0: SIMD2<Double>, p1: SIMD2<Double>, j: Int,
                              emit: (_ a: (Int, Int), _ b: (Int, Int), _ c: (Int, Int)) -> Void) {
        // (side, ring): side 0 = start point of the edge, 1 = end point.
        let j1 = sweep.next(j)
        let collapse = sweep.elevation == 0
        let axis0 = collapse && p0.x == 0
        let axis1 = collapse && p1.x == 0
        if axis0 && axis1 { return }
        let a = (0, j), b = (0, j1), c = (1, j1), d = (1, j)
        if !collapse && j % 2 == 1 {
            // A lifted quad is twisted: alternate the diagonal ring to ring
            // so the volume error of one choice cancels the other's.
            if sweep.flip { emit(a, d, b); emit(b, d, c) } else { emit(a, b, d); emit(b, c, d) }
            return
        }
        if !axis0 {
            if sweep.flip { emit(a, c, b) } else { emit(a, b, c) }
        }
        if !axis1 {
            if sweep.flip { emit(a, d, c) } else { emit(a, c, d) }
        }
    }

    // MARK: - Build (render mesh)

    /// World-space preview mesh and edge lines at a signed angle (degrees)
    /// and elevation (lift along the axis over the whole sweep). Nil at zero
    /// angle or non-finite input.
    static func build(_ plan: Plan, angleDegrees: Double,
                      elevation: Double = 0) -> (mesh: RenderMesh, edges: FeatureEdgeSet)? {
        guard let sw = sweep(plan, angleDegrees: angleDegrees, elevation: elevation) else { return nil }
        let capped = !sw.closed
        if capped && plan.capTriangles.isEmpty { return nil }
        let rings = sw.ringCount
        let k = sw.pitchPerRadian

        // Columns: one per smooth point, two per corner (in and out tangents).
        var colCount = 0
        for loop in plan.loops {
            for s in loop.smooth { colCount += s ? 1 : 2 }
        }
        let capVerts = capped ? 2 * plan.capVertices.count : 0
        var positions = [SIMD3<Float>](); positions.reserveCapacity(colCount * rings + capVerts)
        var normals = [SIMD3<Float>](); normals.reserveCapacity(colCount * rings + capVerts)
        var wallTris = 0
        for loop in plan.loops { wallTris += loop.points.count * sw.segments * 2 }
        var indices = [UInt32](); indices.reserveCapacity(wallTris * 3 + (capped ? plan.capTriangles.count * 2 : 0))
        var edgeSegs = [SIMD3<Float>]()

        @inline(__always) func f(_ v: SIMD3<Double>) -> SIMD3<Float> {
            SIMD3<Float>(Float(v.x), Float(v.y), Float(v.z))
        }

        // Per-ring frame in Float: the hot loops below only multiply and add.
        let oF = f(plan.origin), dF = f(plan.axis)
        let radF = sw.radialDir.map(f), tanF = sw.tangentDir.map(f)
        let liftF = sw.lift.map { Float($0) }
        let collapse = sw.elevation == 0
        let alternate = !collapse
        let flip = sw.flip

        for loop in plan.loops {
            let pts = loop.points
            let n = pts.count
            // Column base vertex for the outgoing and incoming side of each point.
            var outCol = [Int](repeating: 0, count: n)
            var inCol = [Int](repeating: 0, count: n)
            for i in 0..<n {
                let prev = pts[(i + n - 1) % n], p = pts[i], next = pts[(i + 1) % n]
                let tin = unit(p - prev), tout = unit(next - p)
                let r = Float(p.x), h = Float(p.y)
                let twist: Float = p.x > axisTolerance ? Float(k / p.x) : 0
                func addColumn(_ t: SIMD2<Double>) -> Int {
                    let base = positions.count
                    let tx = Float(t.x), ty = Float(t.y)
                    let tw = tx * twist
                    for j in 0..<rings {
                        positions.append(oF + r * radF[j] + (h + liftF[j]) * dF)
                        let nn = ty * radF[j] - tx * dF + tw * tanF[j]
                        let len = simd_length(nn)
                        normals.append(len > 1e-12 ? nn / len : nn)
                    }
                    return base
                }
                if loop.smooth[i] {
                    let c = addColumn(unit(tin + tout))
                    inCol[i] = c; outCol[i] = c
                } else {
                    inCol[i] = addColumn(tin)
                    outCol[i] = addColumn(tout)
                }
            }
            // Walls: same triangles as `wallTriangles`, written out inline.
            for i in 0..<n {
                let i1 = (i + 1) % n
                let c0 = UInt32(outCol[i]), c1 = UInt32(inCol[i1])
                let axis0 = collapse && pts[i].x == 0
                let axis1 = collapse && pts[i1].x == 0
                if axis0 && axis1 { continue }
                for j in 0..<sw.segments {
                    let j0 = UInt32(j), j1 = UInt32(sw.next(j))
                    let a = c0 + j0, b = c0 + j1, c = c1 + j1, d = c1 + j0
                    if alternate && j % 2 == 1 {
                        if flip {
                            indices.append(a); indices.append(d); indices.append(b)
                            indices.append(b); indices.append(d); indices.append(c)
                        } else {
                            indices.append(a); indices.append(b); indices.append(d)
                            indices.append(b); indices.append(c); indices.append(d)
                        }
                        continue
                    }
                    if !axis0 {
                        if flip { indices.append(a); indices.append(c); indices.append(b) }
                        else { indices.append(a); indices.append(b); indices.append(c) }
                    }
                    if !axis1 {
                        if flip { indices.append(a); indices.append(d); indices.append(c) }
                        else { indices.append(a); indices.append(c); indices.append(d) }
                    }
                }
            }
            // Edge lines: sweep paths of sharp corners, and cap rims.
            for i in 0..<n where !loop.smooth[i] {
                if sw.elevation == 0 && pts[i].x == 0 { continue }
                for j in 0..<sw.segments {
                    edgeSegs.append(f(position(plan, sw, pts[i], ring: j)))
                    edgeSegs.append(f(position(plan, sw, pts[i], ring: sw.next(j))))
                }
            }
            if capped {
                for ring in [0, sw.lastRing] {
                    for i in 0..<n {
                        edgeSegs.append(f(position(plan, sw, pts[i], ring: ring)))
                        edgeSegs.append(f(position(plan, sw, pts[(i + 1) % n], ring: ring)))
                    }
                }
            }
        }

        if capped {
            let sign: Double = sw.theta > 0 ? 1 : -1
            let startN = f(-sign * sw.tangentDir[0])
            let endN = f(sign * sw.tangentDir[sw.lastRing])
            let startBase = UInt32(positions.count)
            for v in plan.capVertices {
                positions.append(f(position(plan, sw, v, ring: 0)))
                normals.append(startN)
            }
            let endBase = UInt32(positions.count)
            for v in plan.capVertices {
                positions.append(f(position(plan, sw, v, ring: sw.lastRing)))
                normals.append(endN)
            }
            let tris = plan.capTriangles
            var t = 0
            while t + 2 < tris.count {
                let a = UInt32(tris[t]), b = UInt32(tris[t + 1]), c = UInt32(tris[t + 2])
                // Start cap: CCW in (r, h) faces +normal, outward for a positive sweep.
                if sw.flip {
                    indices.append(startBase + a); indices.append(startBase + c); indices.append(startBase + b)
                    indices.append(endBase + a); indices.append(endBase + b); indices.append(endBase + c)
                } else {
                    indices.append(startBase + a); indices.append(startBase + b); indices.append(startBase + c)
                    indices.append(endBase + a); indices.append(endBase + c); indices.append(endBase + b)
                }
                t += 3
            }
        }

        let mesh = RenderMesh(positions: positions, normals: normals, indices: indices)
        return (mesh, FeatureEdgeSet(segments: edgeSegs))
    }

    @inline(__always)
    private static func unit(_ v: SIMD2<Double>) -> SIMD2<Double> {
        let l = simd_length(v)
        return l > 1e-15 ? v / l : SIMD2(0, 0)
    }

    // MARK: - Exact-precision mesh

    /// The same solid as a Double-precision `Euclid.Mesh`, watertight, with
    /// the render mesh's shading normals (a committed revolve is drawn from
    /// this mesh). Empty at zero angle or non-finite input.
    static func euclidMesh(_ plan: Plan, angleDegrees: Double, elevation: Double = 0) -> Euclid.Mesh {
        guard let sw = sweep(plan, angleDegrees: angleDegrees, elevation: elevation) else {
            return Euclid.Mesh([])
        }
        let capped = !sw.closed
        if capped && plan.capTriangles.isEmpty { return Euclid.Mesh([]) }
        var polygons = [Euclid.Polygon]()
        var estimate = 0
        for loop in plan.loops { estimate += loop.points.count * sw.segments * 2 }
        polygons.reserveCapacity(estimate + (capped ? plan.capTriangles.count * 2 / 3 : 0))

        typealias Corner = (position: SIMD3<Double>, normal: SIMD3<Double>)
        func add(_ c0: Corner, _ c1: Corner, _ c2: Corner) {
            guard simd_length(simd_cross(c1.position - c0.position,
                                         c2.position - c0.position)) > 1e-14 else { return }
            let vertices = [c0, c1, c2].map { corner in
                Euclid.Vertex(Vector(corner.position.x, corner.position.y, corner.position.z),
                              Vector(corner.normal.x, corner.normal.y, corner.normal.z))
            }
            if let poly = Euclid.Polygon(vertices) { polygons.append(poly) }
        }
        let pitch = sw.pitchPerRadian
        /// A wall corner: the outward normal at `p` where the section runs
        /// along `t` (as `build` shades it).
        func wall(_ p: SIMD2<Double>, _ t: SIMD2<Double>, ring j: Int) -> Corner {
            let twist = p.x > axisTolerance ? t.x * pitch / p.x : 0
            let n = t.y * sw.radialDir[j] - t.x * plan.axis + twist * sw.tangentDir[j]
            return (position(plan, sw, p, ring: j), simd_normalize(n))
        }

        for loop in plan.loops {
            let pts = loop.points
            let n = pts.count
            for i in 0..<n {
                let i1 = (i + 1) % n
                let p0 = pts[i], p1 = pts[i1]
                let along = unit(p1 - p0)
                guard along != .zero else { continue }
                // Across a smooth point the shading blends into the next edge.
                let t0 = loop.smooth[i] ? unit(unit(p0 - pts[(i + n - 1) % n]) + along) : along
                let t1 = loop.smooth[i1] ? unit(along + unit(pts[(i1 + 1) % n] - p1)) : along
                for j in 0..<sw.segments {
                    wallTriangles(sw, p0: p0, p1: p1, j: j) { a, b, c in
                        add(wall(a.0 == 0 ? p0 : p1, a.0 == 0 ? t0 : t1, ring: a.1),
                            wall(b.0 == 0 ? p0 : p1, b.0 == 0 ? t0 : t1, ring: b.1),
                            wall(c.0 == 0 ? p0 : p1, c.0 == 0 ? t0 : t1, ring: c.1))
                    }
                }
            }
        }
        if capped {
            let tris = plan.capTriangles
            let cv = plan.capVertices
            let sign: Double = sw.theta > 0 ? 1 : -1
            let startNormal = -sign * sw.tangentDir[0]
            let endNormal = sign * sw.tangentDir[sw.lastRing]
            func start(_ p: SIMD2<Double>) -> Corner { (position(plan, sw, p, ring: 0), startNormal) }
            func end(_ p: SIMD2<Double>) -> Corner { (position(plan, sw, p, ring: sw.lastRing), endNormal) }
            var t = 0
            while t + 2 < tris.count {
                let a = cv[Int(tris[t])], b = cv[Int(tris[t + 1])], c = cv[Int(tris[t + 2])]
                if sw.flip {
                    add(start(a), start(c), start(b)); add(end(a), end(b), end(c))
                } else {
                    add(start(a), start(b), start(c)); add(end(a), end(c), end(b))
                }
                t += 3
            }
        }
        return Euclid.Mesh(polygons)
    }
}
