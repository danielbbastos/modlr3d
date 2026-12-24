//
//  ApproximateSweep.swift
//  modlr3d
//
//  Kernel-free mesh of a designed sweep (`SweepDesign`): rings of the profile
//  at the layout's sections, joined by walls and closed by two caps. Cheap
//  enough to rebuild on every drag tick; the exact solid
//  (`SweepSolidKit`) comes from the same layout.
//
//  `plan` does the per (profile, plane) work once: cleaned loops, smooth /
//  sharp corners, cap triangles. `build` lays it along a path.
//
//  A Round corner's fan is laid over the two runs without a boolean, so that
//  mesh overlaps itself inside: right to look at, not to measure.
//

import Euclid
import Foundation
import simd

nonisolated enum ApproximateSweep {

    /// The path-independent part, built once per profile.
    struct Plan: Sendable {
        var profile: Profile
        var plane: SketchPlane
        /// `loops[0]` is the outer loop (counter-clockwise), the rest holes
        /// (clockwise), in the plane's own coordinates.
        var loops: [ApproximateRevolve.Loop]
        var capVertices: [SIMD2<Double>]
        var capTriangles: [Int]
        /// The farthest profile point from its centroid.
        var reach: Double
    }

    /// Display fineness.
    static let maxTurn = 5.0 * Double.pi / 180
    static let maxTwist = 5.0 * Double.pi / 180
    /// Sections are thinned to stay under this many wall triangles.
    static let maxWallTriangles = 400_000
    /// The same while a drag rebuilds the mesh on every tick.
    static let maxDraftTriangles = 60_000

    static func plan(profile: Profile, holes: [Profile], plane: SketchPlane) -> Plan? {
        guard var outer = ApproximateRevolve.sectionLoop(profile, map: { $0 }) else { return nil }
        if Profile.signedArea(outer.points) < 0 { outer = ApproximateRevolve.reversed(outer) }
        var loops = [outer]
        for hole in holes {
            guard var loop = ApproximateRevolve.sectionLoop(hole, map: { $0 }) else { continue }
            if Profile.signedArea(loop.points) > 0 { loop = ApproximateRevolve.reversed(loop) }
            loops.append(loop)
        }
        let cap = PolygonTriangulator.triangulate(outer: outer.points, holes: loops.dropFirst().map(\.points))
        guard cap.triangles.count >= 3 else { return nil }
        let centroid = profile.centroid
        return Plan(profile: profile, plane: plane, loops: loops,
                    capVertices: cap.vertices, capTriangles: cap.triangles.map { Int($0) },
                    reach: outer.points.map { simd_distance($0, centroid) }.max() ?? 0)
    }

    /// `draft`: coarser, for a mesh rebuilt on every tick of a drag.
    static func layout(_ plan: Plan, design: SweepDesign,
                       draft: Bool = false) -> Result<SweepLayout, SweepLayout.Problem> {
        // A tight twist on a dense profile gets coarser rather than huge.
        let points = max(1, plan.loops.reduce(0) { $0 + $1.points.count })
        let budget = max(24.0, Double(draft ? maxDraftTriangles : maxWallTriangles) / Double(2 * points))
        let twist = max(draft ? 2 * maxTwist : maxTwist, abs(design.twist.value) * .pi / 180 / budget)
        let result = SweepLayout.make(design: design, profile: plan.profile, plane: plan.plane,
                                      maxTurn: draft ? 2 * maxTurn : maxTurn, maxTwist: twist)
        guard case let .success(layout) = result else { return result }
        return folds(plan, layout) ? .failure(.tooTight) : result
    }

    /// Whether a wall runs backwards: the path bends tighter than the profile
    /// is wide, or a mitre eats a whole leg.
    private static func folds(_ plan: Plan, _ layout: SweepLayout) -> Bool {
        guard layout.design.orientation == .normalToPath else { return false }
        let outer = plan.loops[0].points
        // Enough of the outline to catch its extremes.
        let step = max(1, outer.count / 64)
        for run in layout.runs {
            for (a, b) in zip(run.sections, run.sections.dropFirst()) {
                let along = simd_normalize(a.tangent + b.tangent)
                for i in stride(from: 0, to: outer.count, by: step)
                where simd_dot(b.place(outer[i]) - a.place(outer[i]), along) <= 1e-9 {
                    return true
                }
            }
        }
        return false
    }

    // MARK: Rings

    /// The most a wall may tilt across one facet, for `refined`.
    private static let maxTilt = 5.0 * Double.pi / 180
    private static let maxPieces = 24

    /// A twisted wall leans one way at one end of a profile side and the other
    /// way at the other, so one facet across a wide side is folded enough to
    /// read as an edge. Such sides are split; the caps get the same points.
    private static func refined(_ plan: Plan, _ layout: SweepLayout) -> Plan {
        let twist: Double = abs(layout.design.twist.value) * Double.pi / 180
        guard twist > 1e-9, layout.length > 1e-9 else { return plan }
        let rate = twist / layout.length
        // Never past the size a mesh may have: many turns stay coarser.
        let rings = layout.runs.reduce(0) { $0 + $1.sections.count }
        let count = plan.loops.reduce(0) { $0 + $1.points.count }
        let most = min(maxPieces, maxWallTriangles / max(1, 2 * rings * count))
        guard most > 1 else { return plan }
        struct Side: Hashable { var a, b: SIMD2<Double> }
        var inserted: [Side: [SIMD2<Double>]] = [:]
        var out = plan
        for (l, loop) in plan.loops.enumerated() {
            var points: [SIMD2<Double>] = [], smooth: [Bool] = []
            for i in loop.points.indices {
                let a = loop.points[i], b = loop.points[(i + 1) % loop.points.count]
                points.append(a)
                smooth.append(loop.smooth[i])
                let tilt: Double = Foundation.atan(rate * simd_distance(a, b))
                let pieces = min(most, Int((tilt / maxTilt).rounded(.up)))
                guard pieces > 1 else { continue }
                let between: [SIMD2<Double>] = (1..<pieces).map { k in
                    let t = Double(k) / Double(pieces)
                    return a + (b - a) * t
                }
                points += between
                smooth += between.map { _ in true }
                inserted[Side(a: a, b: b)] = between
                inserted[Side(a: b, b: a)] = between.reversed()
            }
            out.loops[l].points = points
            out.loops[l].smooth = smooth
        }
        guard !inserted.isEmpty else { return plan }
        out.capTriangles = []
        func index(_ p: SIMD2<Double>) -> Int {
            out.capVertices.append(p)
            return out.capVertices.count - 1
        }
        for t in stride(from: 0, to: plan.capTriangles.count - 2, by: 3) {
            let corners = [0, 1, 2].map { plan.capTriangles[t + $0] }
            // The triangle's outline with the new points, and its split sides.
            var outline: [Int] = [], split: [Int] = []
            for k in 0..<3 {
                let a = corners[k], b = corners[(k + 1) % 3]
                outline.append(a)
                if let between = inserted[Side(a: plan.capVertices[a], b: plan.capVertices[b])] {
                    split.append(k)
                    outline += between.map(index)
                }
            }
            if split.isEmpty { out.capTriangles += corners; continue }
            // One split side: a fan from the corner across. More: from the middle.
            let hub = split.count == 1 ? corners[(split[0] + 2) % 3]
                : index(corners.reduce(SIMD2<Double>.zero) { $0 + plan.capVertices[$1] } / 3)
            for i in outline.indices {
                let a = outline[i], b = outline[(i + 1) % outline.count]
                if a != hub, b != hub { out.capTriangles += [hub, a, b] }
            }
        }
        return out
    }

    /// A strip of rings with no crease between them.
    private struct Band {
        /// Per loop, per ring, per point.
        var rings: [[[SIMD3<Double>]]]
    }

    private static func bands(_ plan: Plan, _ layout: SweepLayout) -> [Band] {
        var out: [Band] = []
        let joined = layout.design.corner == .mitre || layout.design.orientation == .parallelToProfile
        for (r, run) in layout.runs.enumerated() {
            var rings = plan.loops.map { loop in
                run.sections.map { section in loop.points.map { section.place($0) } }
            }
            // The same points on both sides of a mitre, to the last bit.
            if joined, r > 0, let previous = out.last {
                for l in rings.indices { rings[l][0] = previous.rings[l][previous.rings[l].count - 1] }
            }
            out.append(Band(rings: rings))
            guard r < layout.bends.count else { continue }
            let bend = layout.bends[r]
            let steps = max(2, Int((bend.angle / maxTurn).rounded(.up)))
            let fan = plan.loops.map { loop -> [[SIMD3<Double>]] in
                let arms = loop.points.map { q -> SIMD3<Double> in
                    let arm = bend.section.place(q) - bend.pivot
                    // Inside the bend the runs already overlap.
                    return arm - min(0, simd_dot(arm, bend.outward)) * bend.outward
                }
                return (0...steps).map { k in
                    let turn = simd_quatd(angle: bend.angle * Double(k) / Double(steps), axis: bend.axis)
                    return arms.map { bend.pivot + simd_act(turn, $0) }
                }
            }
            out.append(Band(rings: fan))
        }
        // A ring closes on the very same points.
        if layout.isClosed, let first = out.first, let last = out.indices.last {
            for l in first.rings.indices { out[last].rings[l][out[last].rings[l].count - 1] = first.rings[l][0] }
        }
        return out
    }

    /// Which wall each step lies on.
    private struct WallStep {
        var band: Int, loop: Int, ring: Int, point: Int
    }

    /// Calls `emit` with every wall triangle: where it lies, its corners and
    /// their outward normals.
    private static func walls(
        _ plan: Plan, _ bands: [Band], flip: Bool,
        emit: (_ step: WallStep, _ corners: (SIMD3<Double>, SIMD3<Double>, SIMD3<Double>),
               _ normals: (SIMD3<Double>, SIMD3<Double>, SIMD3<Double>)) -> Void
    ) {
        for (b, band) in bands.enumerated() {
            for (l, loop) in plan.loops.enumerated() {
                let rings = band.rings[l]
                let n = loop.points.count, m = rings.count
                /// Outward normal at a ring point, for the edge arriving
                /// (`side` -1) or leaving (+1), or both when smooth.
                func normal(_ j: Int, _ i: Int, _ side: Int) -> SIMD3<Double> {
                    let smooth = loop.smooth[i]
                    let prev = rings[j][(i + n - 1) % n], here = rings[j][i], next = rings[j][(i + 1) % n]
                    var around = SIMD3<Double>.zero
                    if smooth || side < 0 { around += unit(here - prev) }
                    if smooth || side > 0 { around += unit(next - here) }
                    let along = rings[min(j + 1, m - 1)][i] - rings[max(j - 1, 0)][i]
                    let out = simd_cross(around, along)
                    return flip ? -unit(out) : unit(out)
                }
                for j in 0..<(m - 1) {
                    for i in 0..<n {
                        let k = (i + 1) % n
                        let at = WallStep(band: b, loop: l, ring: j, point: i)
                        let a = rings[j][i], b = rings[j][k], c = rings[j + 1][k], d = rings[j + 1][i]
                        let na = normal(j, i, 1), nb = normal(j, k, -1)
                        let nc = normal(j + 1, k, -1), nd = normal(j + 1, i, 1)
                        // A twisted quad is not flat: alternate the diagonal
                        // so one choice's error cancels the other's.
                        if (i + j) % 2 == 0 {
                            if flip { emit(at, (a, c, b), (na, nc, nb)); emit(at, (a, d, c), (na, nd, nc)) }
                            else { emit(at, (a, b, c), (na, nb, nc)); emit(at, (a, c, d), (na, nc, nd)) }
                        } else {
                            if flip { emit(at, (a, d, b), (na, nd, nb)); emit(at, (b, d, c), (nb, nd, nc)) }
                            else { emit(at, (a, b, d), (na, nb, nd)); emit(at, (b, c, d), (nb, nc, nd)) }
                        }
                    }
                }
            }
        }
    }

    private static func caps(
        _ plan: Plan, _ layout: SweepLayout,
        emit: (_ atEnd: Bool, _ corners: (SIMD3<Double>, SIMD3<Double>, SIMD3<Double>),
               _ normal: SIMD3<Double>) -> Void
    ) {
        guard !layout.isClosed, let first = layout.runs.first?.sections.first,
              let last = layout.runs.last?.sections.last else { return }
        for (section, atEnd) in [(first, false), (last, true)] {
            let up = unit(simd_cross(section.u, section.v))
            // The start cap faces back along the path.
            let keep = atEnd == layout.facesForward
            let normal = keep ? up : -up
            for t in stride(from: 0, to: plan.capTriangles.count - 2, by: 3) {
                let a = section.place(plan.capVertices[plan.capTriangles[t]])
                let b = section.place(plan.capVertices[plan.capTriangles[t + 1]])
                let c = section.place(plan.capVertices[plan.capTriangles[t + 2]])
                if keep { emit(atEnd, (a, b, c), normal) } else { emit(atEnd, (a, c, b), normal) }
            }
        }
    }

    @inline(__always)
    private static func unit(_ v: SIMD3<Double>) -> SIMD3<Double> {
        let l = simd_length(v)
        return l > 1e-15 ? v / l : .zero
    }

    // MARK: Meshes

    /// World-space preview mesh and edge lines.
    static func build(_ plan: Plan, layout: SweepLayout) -> (mesh: RenderMesh, edges: FeatureEdgeSet) {
        let plan = refined(plan, layout)
        let bands = bands(plan, layout)
        var positions: [SIMD3<Float>] = [], normals: [SIMD3<Float>] = []
        var count = plan.capTriangles.count * 2
        for band in bands {
            for rings in band.rings { count += (rings.count - 1) * (rings.first?.count ?? 0) * 6 }
        }
        positions.reserveCapacity(count)
        normals.reserveCapacity(count)
        @inline(__always) func f(_ v: SIMD3<Double>) -> SIMD3<Float> {
            SIMD3<Float>(Float(v.x), Float(v.y), Float(v.z))
        }
        walls(plan, bands, flip: !layout.facesForward) { _, p, n in
            positions.append(f(p.0)); positions.append(f(p.1)); positions.append(f(p.2))
            normals.append(f(n.0)); normals.append(f(n.1)); normals.append(f(n.2))
        }
        caps(plan, layout) { _, p, n in
            positions.append(f(p.0)); positions.append(f(p.1)); positions.append(f(p.2))
            normals.append(f(n)); normals.append(f(n)); normals.append(f(n))
        }
        let indices = (0..<UInt32(positions.count)).map { $0 }

        // Edge lines: paths of sharp corners, both caps, and each joint
        // between path pieces, smooth ones included.
        var segments: [SIMD3<Float>] = []
        func ring(_ points: [SIMD3<Double>]) {
            for i in points.indices {
                segments.append(f(points[i]))
                segments.append(f(points[(i + 1) % points.count]))
            }
        }
        let rounded = !layout.bends.isEmpty
        let pieces = layout.runs.indices.map { layout.pieces(ofRun: $0) }
        let closesOnAJoint = layout.isClosed && pieces.first?.first != pieces.last?.last
        for (b, band) in bands.enumerated() {
            for (l, loop) in plan.loops.enumerated() {
                let rings = band.rings[l]
                for i in loop.points.indices where !loop.smooth[i] {
                    for j in 0..<(rings.count - 1) {
                        segments.append(f(rings[j][i]))
                        segments.append(f(rings[j + 1][i]))
                    }
                }
                let isLast = b == bands.count - 1
                if b == 0, !layout.isClosed || closesOnAJoint { ring(rings[0]) }
                // With Round corners every other band is a bend.
                if !rounded || b % 2 == 0 {
                    for joint in layout.runs[rounded ? b / 2 : b].joints { ring(rings[joint]) }
                }
                if isLast ? !layout.isClosed : !rounded { ring(rings[rings.count - 1]) }
            }
        }
        return (RenderMesh(positions: positions, normals: normals, indices: indices),
                FeatureEdgeSet(segments: segments))
    }

    /// The same solid as a Double-precision mesh, with the same shading.
    static func euclidMesh(_ plan: Plan, layout: SweepLayout) -> Euclid.Mesh {
        solidMesh(plan, layout: layout).mesh
    }

    /// The same, with its render mesh. That one names the wall and the path
    /// piece of every triangle (`RenderMesh.faceRegions`), so the body's edges
    /// are where those change: at a narrow end of an ellipse two facets of one
    /// smooth wall meet at more than the crease angle, and the smooth joint
    /// between two path pieces has no crease at all.
    static func displayMesh(_ plan: Plan, layout: SweepLayout) -> SweepSolidKit.DisplayMesh {
        let (mesh, regions) = solidMesh(plan, layout: layout)
        var render = EuclidBridge.renderMesh(from: mesh)
        if regions.count == render.triangleCount {
            render.faceRegions = regions
            render.regionsBoundFaces = false
        }
        return SweepSolidKit.DisplayMesh(euclid: mesh, render: render)
    }

    private static func solidMesh(_ plan: Plan, layout: SweepLayout) -> (mesh: Euclid.Mesh, regions: [UInt32]) {
        let plan = refined(plan, layout)
        let sides = sideWalls(plan)
        let pieces = layout.runs.indices.map { layout.pieces(ofRun: $0) }
        var polygons: [Euclid.Polygon] = [], regions: [UInt32] = []
        func add(_ region: Int, _ p: (SIMD3<Double>, SIMD3<Double>, SIMD3<Double>),
                 _ n: (SIMD3<Double>, SIMD3<Double>, SIMD3<Double>)) {
            guard simd_length(simd_cross(p.1 - p.0, p.2 - p.0)) > 1e-14 else { return }
            let vertices = [(p.0, n.0), (p.1, n.1), (p.2, n.2)].map {
                Euclid.Vertex(Vector($0.0.x, $0.0.y, $0.0.z), Vector($0.1.x, $0.1.y, $0.1.z))
            }
            guard let polygon = Euclid.Polygon(vertices) else { return }
            polygons.append(polygon)
            regions.append(UInt32(region))
        }
        // 1 and 2 are the caps. A Round corner's bends lie between the runs'
        // bands; such a mesh is only ever measured, so they share the walls'.
        let rounded = !layout.bends.isEmpty
        walls(plan, bands(plan, layout), flip: !layout.facesForward) { at, p, n in
            let run = pieces[rounded ? at.band / 2 : at.band]
            let piece = run[min(at.ring, run.count - 1)]
            add(3 + piece * sides.count + sides.walls[at.loop][at.point], p, n)
        }
        caps(plan, layout) { atEnd, p, n in add(atEnd ? 2 : 1, p, (n, n, n)) }
        return (Euclid.Mesh(polygons), regions)
    }

    /// Per loop, the wall each profile side belongs to: sides joined by smooth
    /// corners are one wall.
    private static func sideWalls(_ plan: Plan) -> (walls: [[Int]], count: Int) {
        var count = 0
        let walls = plan.loops.map { loop -> [Int] in
            let n = loop.points.count
            let start = loop.smooth.firstIndex(of: false) ?? 0
            var out = [Int](repeating: 0, count: n)
            for k in 0..<n {
                let i = (start + k) % n
                if k > 0, !loop.smooth[i] { count += 1 }
                out[i] = count
            }
            count += 1
            return out
        }
        return (walls, count)
    }
}
