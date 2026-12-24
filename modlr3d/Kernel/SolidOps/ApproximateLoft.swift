//
//  ApproximateLoft.swift
//  modlr3d
//
//  Kernel-free mesh of a designed loft (`LoftDesign`): the layout's exact
//  wall surfaces sampled on one grid, closed by the two caps. Cheap enough
//  to rebuild on every drag tick; the exact solid (`LoftSolidKit`) is made
//  from the same surfaces.
//
//  Normals are smooth across the walls; creases only along real corners
//  and at the caps. Neighbouring columns share their seam points and the
//  caps use the ring points, so the mesh is watertight.
//

import Euclid
import Foundation
import simd

nonisolated enum ApproximateLoft {

    /// Display fineness.
    static let maxTurn = 5.0 * Double.pi / 180
    static let maxWallTriangles = 400_000
    /// The same while a drag rebuilds the mesh on every tick.
    static let maxDraftTriangles = 60_000

    /// The layout the mesh and the solid share.
    static func plan(design: LoftDesign, sections: [LoftSectionInput]) -> Result<LoftLayout, LoftLayout.Problem> {
        LoftLayout.make(design: design, sections: sections)
    }

    /// Calls `emit` with every triangle: corners and their normals.
    private static func triangles(
        _ layout: LoftLayout, draft: Bool,
        emit: (_ corners: (SIMD3<Double>, SIMD3<Double>, SIMD3<Double>),
               _ normals: (SIMD3<Double>, SIMD3<Double>, SIMD3<Double>)) -> Void
    ) -> (rings: LoftLayout.Rings, grid: LoftLayout.Grid) {
        let grid = layout.grid(maxTurn: draft ? 2 * maxTurn : maxTurn,
                               budget: draft ? maxDraftTriangles : maxWallTriangles)
        let rings = layout.rings(grid)
        let rows = grid.v.count
        // Closed, which way du × dv faces depends on which way the path runs
        // round: turn every family inside out when the outer one encloses
        // negative volume.
        var inward = false
        if layout.isPeriodic, let outer = rings.points.first {
            var volume = 0.0
            let n = outer[0].count
            for r in 0..<(rows - 1) {
                for i in 0..<n {
                    let j = (i + 1) % n
                    let a = outer[r][i], b = outer[r][j], c = outer[r + 1][j], d = outer[r + 1][i]
                    volume += simd_dot(a, simd_cross(b, c)) + simd_dot(a, simd_cross(c, d))
                }
            }
            inward = volume < 0
        }
        func out(_ p: (SIMD3<Double>, SIMD3<Double>, SIMD3<Double>),
                 _ n: (SIMD3<Double>, SIMD3<Double>, SIMD3<Double>)) {
            if inward { emit((p.0, p.2, p.1), (-n.0, -n.2, -n.1)) } else { emit(p, n) }
        }
        for f in rings.points.indices {
            let points = rings.points[f], nIn = rings.arriving[f], nOut = rings.leaving[f]
            let n = points[0].count
            // Holes run the same way round as the outer, so their walls face in.
            let hole = f > 0
            for r in 0..<(rows - 1) {
                for i in 0..<n {
                    let j = (i + 1) % n
                    let a = points[r][i], b = points[r][j], c = points[r + 1][j], d = points[r + 1][i]
                    let na = nOut[r][i], nb = nIn[r][j], nc = nIn[r + 1][j], nd = nOut[r + 1][i]
                    if hole {
                        out((a, c, b), (-na, -nc, -nb)); out((a, d, c), (-na, -nd, -nc))
                    } else {
                        out((a, b, c), (na, nb, nc)); out((a, c, d), (na, nc, nd))
                    }
                }
            }
        }
        guard !layout.isPeriodic else { return (rings, grid) }
        let last = layout.planes.count - 1
        for (s, r, facing) in [(0, 0, -layout.travelNormals[0]), (last, rows - 1, layout.travelNormals[last])] {
            let loops = rings.points.map { $0[r] }
            let all = loops.flatMap { $0 }
            let tri = layout.capTriangles(loops, section: s, facing: facing)
            for t in stride(from: 0, to: tri.count - 2, by: 3) {
                out((all[tri[t]], all[tri[t + 1]], all[tri[t + 2]]), (facing, facing, facing))
            }
        }
        return (rings, grid)
    }

    /// World-space preview mesh and edge lines: corners and the two caps'
    /// rims, nothing at the middle sections.
    static func build(_ layout: LoftLayout, draft: Bool = false) -> (mesh: RenderMesh, edges: FeatureEdgeSet) {
        var positions: [SIMD3<Float>] = [], normals: [SIMD3<Float>] = []
        @inline(__always) func f(_ v: SIMD3<Double>) -> SIMD3<Float> {
            SIMD3<Float>(Float(v.x), Float(v.y), Float(v.z))
        }
        let (rings, grid) = triangles(layout, draft: draft) { p, n in
            positions.append(f(p.0)); positions.append(f(p.1)); positions.append(f(p.2))
            normals.append(f(n.0)); normals.append(f(n.1)); normals.append(f(n.2))
        }
        let indices = (0..<UInt32(positions.count)).map { $0 }
        var segments: [SIMD3<Float>] = []
        let rows = grid.v.count
        for (fam, points) in rings.points.enumerated() {
            for i in rings.creases[fam] {
                for r in 0..<(rows - 1) {
                    segments.append(f(points[r][i]))
                    segments.append(f(points[r + 1][i]))
                }
            }
            guard !layout.isPeriodic else { continue }
            for r in [0, rows - 1] {
                let ring = points[r]
                for i in ring.indices {
                    segments.append(f(ring[i]))
                    segments.append(f(ring[(i + 1) % ring.count]))
                }
            }
        }
        return (RenderMesh(positions: positions, normals: normals, indices: indices),
                FeatureEdgeSet(segments: segments))
    }

    /// The same solid as a Double-precision mesh, with the same shading.
    static func euclidMesh(_ layout: LoftLayout, draft: Bool = false) -> Euclid.Mesh {
        var polygons: [Euclid.Polygon] = []
        _ = triangles(layout, draft: draft) { p, n in
            guard simd_length(simd_cross(p.1 - p.0, p.2 - p.0)) > 1e-14 else { return }
            let vertices = [(p.0, n.0), (p.1, n.1), (p.2, n.2)].map {
                Euclid.Vertex(Vector($0.0.x, $0.0.y, $0.0.z), Vector($0.1.x, $0.1.y, $0.1.z))
            }
            if let polygon = Euclid.Polygon(vertices) { polygons.append(polygon) }
        }
        return Euclid.Mesh(polygons)
    }
}
