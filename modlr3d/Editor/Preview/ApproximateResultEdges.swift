//
//  ApproximateResultEdges.swift
//  modlr3d
//
//  The edges of an approximate drag's mesh result: the real edges of the
//  source body and of the slab (tangent lines included, which no crease test
//  finds) where they still lie on the result, plus the result's own creases
//  where the slab meets the body, never two lines along the same stretch.
//

import Foundation
import simd

nonisolated extension ApproximateResult {
    /// Body-local segments of `render`'s edges, from the source body's edges
    /// and the slab's edges (each kept where it lies on the result's surface)
    /// and the result's creases, each stretch drawn once. `pad` is the slab's
    /// pad, under the tolerance so padded slab lines still count.
    static func resultEdges(render: RenderMesh, sourceEdges: [SIMD3<Float>],
                            slabEdges: [SIMD3<Float>], pad: Float) -> FeatureEdgeSet {
        let creases = FeatureEdgeExtractor.previewEdges(from: render).segments
        guard render.triangleCount > 0 else { return FeatureEdgeSet(segments: creases) }
        var low = SIMD3<Float>(repeating: .infinity), high = SIMD3<Float>(repeating: -.infinity)
        for p in render.positions { low = simd_min(low, p); high = simd_max(high, p) }
        let extent = simd_length(high - low)
        guard extent.isFinite, extent > 0 else { return FeatureEdgeSet(segments: creases) }
        let padding = pad.isFinite ? max(pad, 0) : 0
        let tolerance = max(1e-4 * extent, 1.5 * padding, 1e-4)

        let grid = EdgeGrid(low: low, high: high, tolerance: tolerance)
        let surface = SurfaceIndex(render, grid: grid)
        var lines = LineIndex(grid: grid)
        var out: [SIMD3<Float>] = []
        out.reserveCapacity(sourceEdges.count + slabEdges.count + creases.count)
        // A segment's runs join the index only once it is tested whole, so a
        // segment never hides its own pieces.
        // CSG leaves creases far too short to see, which would still draw as
        // a full stroke with its caps in any direction: those are dropped.
        func emit(_ runs: [(SIMD3<Float>, SIMD3<Float>)]) {
            for (p, q) in runs where simd_distance(p, q) > tolerance {
                out.append(p)
                out.append(q)
                lines.insert(p, q)
            }
        }

        func addClipped(_ list: [SIMD3<Float>]) {
            var i = 0
            while i + 1 < list.count {
                let a = list[i], b = list[i + 1]
                i += 2
                emit(clip(a, b, grid: grid) { p, dir in surface.contains(p) && !lines.covers(p, dir) })
            }
        }
        // The body's own edges where they survive, then the result's creases
        // (exact, where the slab meets the body), then the slab's edges
        // (padded off the body) for what neither has: tangent lines and seams.
        addClipped(sourceEdges)
        var i = 0
        while i + 1 < creases.count {
            let a = creases[i], b = creases[i + 1]
            i += 2
            emit(clip(a, b, grid: grid) { p, dir in !lines.covers(p, dir) })
        }
        addClipped(slabEdges)
        return FeatureEdgeSet(segments: out)
    }

    /// Splits `a`-`b` into pieces a few tolerances long (at most 32), keeps
    /// the pieces whose midpoint passes `keep`, and returns the merged runs.
    private static func clip(_ a: SIMD3<Float>, _ b: SIMD3<Float>, grid: EdgeGrid,
                             keep: (SIMD3<Float>, SIMD3<Float>) -> Bool) -> [(SIMD3<Float>, SIMD3<Float>)] {
        let d = b - a
        let length = simd_length(d)
        guard length.isFinite, length > 1e-9 else { return [] }
        let dir = d / length
        let count = min(32, max(1, Int((length / grid.piece).rounded(.up))))
        func mid(_ k: Int) -> Float { (Float(k) + 0.5) / Float(count) }
        let kept = (0..<count).map { keep(a + d * mid($0), dir) }
        // Where kept turns to dropped between two midpoints, a few halvings
        // put the run's end on the boundary.
        func boundary(_ k: Int) -> Float {
            var lo = mid(k - 1), hi = mid(k)
            let inside = kept[k - 1]
            for _ in 0..<5 {
                let m = (lo + hi) / 2
                if keep(a + d * m, dir) == inside { lo = m } else { hi = m }
            }
            return (lo + hi) / 2
        }
        var runs: [(Float, Float)] = []
        var start: Float?
        for k in 0..<count {
            if kept[k] {
                if start == nil { start = k == 0 ? 0 : boundary(k) }
            } else if let s = start {
                runs.append((s, boundary(k)))
                start = nil
            }
        }
        if let s = start { runs.append((s, 1)) }
        return runs.map { (a + d * $0.0, a + d * $0.1) }
    }

    /// A uniform grid over the result's bounds.
    private struct EdgeGrid {
        let low: SIMD3<Float>
        let cell: Float
        let dims: SIMD3<Int>
        let tolerance: Float
        /// The longest piece a segment is tested in.
        let piece: Float

        init(low: SIMD3<Float>, high: SIMD3<Float>, tolerance: Float) {
            self.tolerance = tolerance
            self.low = low - SIMD3(repeating: tolerance)
            let size = high - low + SIMD3(repeating: 2 * tolerance)
            let longest = max(size.x, size.y, size.z)
            cell = max(longest / 24, 2 * tolerance)
            piece = max(8 * tolerance, longest / 64)
            dims = SIMD3(Int((size.x / cell).rounded(.up)) + 1,
                         Int((size.y / cell).rounded(.up)) + 1,
                         Int((size.z / cell).rounded(.up)) + 1)
        }

        var count: Int { dims.x * dims.y * dims.z }

        func coordinate(_ p: SIMD3<Float>) -> SIMD3<Int> {
            let c = (p - low) / cell
            func clamp(_ v: Float, _ n: Int) -> Int {
                guard v.isFinite else { return 0 }
                return min(max(Int(v.rounded(.down)), 0), n - 1)
            }
            return SIMD3(clamp(c.x, dims.x), clamp(c.y, dims.y), clamp(c.z, dims.z))
        }

        func index(_ c: SIMD3<Int>) -> Int { (c.z * dims.y + c.y) * dims.x + c.x }

        /// Every cell the box `lo...hi` grown by the tolerance touches.
        func forEachCell(_ lo: SIMD3<Float>, _ hi: SIMD3<Float>, _ body: (Int) -> Void) {
            let a = coordinate(lo - SIMD3(repeating: tolerance))
            let b = coordinate(hi + SIMD3(repeating: tolerance))
            var z = a.z
            while z <= b.z {
                var y = a.y
                while y <= b.y {
                    let row = (z * dims.y + y) * dims.x
                    var x = a.x
                    while x <= b.x { body(row + x); x += 1 }
                    y += 1
                }
                z += 1
            }
        }
    }

    /// The result's triangles by grid cell (compressed rows).
    private struct SurfaceIndex {
        let grid: EdgeGrid
        let starts: [Int32]
        let items: [Int32]
        let corners: [SIMD3<Float>]   // three per triangle

        init(_ mesh: RenderMesh, grid: EdgeGrid) {
            self.grid = grid
            var corners: [SIMD3<Float>] = []
            corners.reserveCapacity(mesh.triangleCount * 3)
            for t in 0..<mesh.triangleCount {
                for k in 0..<3 { corners.append(mesh.positions[Int(mesh.indices[t * 3 + k])]) }
            }
            // Each triangle's cell range, then two passes over plain buffers
            // (this runs every drag tick; closures and checked subscripts
            // cost more than the work in a Debug build).
            let n = mesh.triangleCount
            var ranges = [Int32](repeating: 0, count: n * 6)
            let pad = grid.tolerance
            let inv = 1 / grid.cell
            let dims = (grid.dims.x, grid.dims.y, grid.dims.z)
            func cellOf(_ v: Float, _ origin: Float, _ count: Int) -> Int32 {
                let c = (v - origin) * inv
                guard c.isFinite else { return 0 }
                if c <= 0 { return 0 }
                return Int32(Swift.min(Int(c), count - 1))
            }
            let lowX = grid.low.x, lowY = grid.low.y, lowZ = grid.low.z
            corners.withUnsafeBufferPointer { c in
                // SIMD3<Float> is four floats wide; plain float loads are far
                // cheaper than element access in a Debug build.
                guard let base = c.baseAddress else { return }
                let f = UnsafeRawPointer(base).assumingMemoryBound(to: Float.self)
                let stride = MemoryLayout<SIMD3<Float>>.stride / MemoryLayout<Float>.stride
                ranges.withUnsafeMutableBufferPointer { r in
                    for t in 0..<n {
                        let i = t * 3 * stride
                        let ax = f[i], ay = f[i + 1], az = f[i + 2]
                        let bx = f[i + stride], by = f[i + stride + 1], bz = f[i + stride + 2]
                        let dx = f[i + 2 * stride], dy = f[i + 2 * stride + 1], dz = f[i + 2 * stride + 2]
                        r[t * 6] = cellOf(Swift.min(ax, Swift.min(bx, dx)) - pad, lowX, dims.0)
                        r[t * 6 + 1] = cellOf(Swift.min(ay, Swift.min(by, dy)) - pad, lowY, dims.1)
                        r[t * 6 + 2] = cellOf(Swift.min(az, Swift.min(bz, dz)) - pad, lowZ, dims.2)
                        r[t * 6 + 3] = cellOf(Swift.max(ax, Swift.max(bx, dx)) + pad, lowX, dims.0)
                        r[t * 6 + 4] = cellOf(Swift.max(ay, Swift.max(by, dy)) + pad, lowY, dims.1)
                        r[t * 6 + 5] = cellOf(Swift.max(az, Swift.max(bz, dz)) + pad, lowZ, dims.2)
                    }
                }
            }
            var counts = [Int32](repeating: 0, count: grid.count + 1)
            var items: [Int32] = []
            ranges.withUnsafeBufferPointer { r in
                counts.withUnsafeMutableBufferPointer { counts in
                    var t = 0
                    while t < n {
                        let x0 = Int(r[t * 6]), x1 = Int(r[t * 6 + 3]), y1 = Int(r[t * 6 + 4]), z1 = Int(r[t * 6 + 5])
                        var z = Int(r[t * 6 + 2])
                        while z <= z1 {
                            var y = Int(r[t * 6 + 1])
                            while y <= y1 {
                                let row = (z * dims.1 + y) * dims.0 + 1
                                var x = x0
                                while x <= x1 { counts[row + x] &+= 1; x += 1 }
                                y += 1
                            }
                            z += 1
                        }
                        t += 1
                    }
                    var i = 1
                    while i < counts.count { counts[i] &+= counts[i - 1]; i += 1 }
                }
                var fill = counts
                items = [Int32](repeating: 0, count: Int(counts[grid.count]))
                fill.withUnsafeMutableBufferPointer { fill in
                    items.withUnsafeMutableBufferPointer { items in
                        var t = 0
                        while t < n {
                            let x0 = Int(r[t * 6]), x1 = Int(r[t * 6 + 3]), y1 = Int(r[t * 6 + 4]), z1 = Int(r[t * 6 + 5])
                            let id = Int32(t)
                            var z = Int(r[t * 6 + 2])
                            while z <= z1 {
                                var y = Int(r[t * 6 + 1])
                                while y <= y1 {
                                    let row = (z * dims.1 + y) * dims.0
                                    var x = x0
                                    while x <= x1 {
                                        items[Int(fill[row + x])] = id
                                        fill[row + x] &+= 1
                                        x += 1
                                    }
                                    y += 1
                                }
                                z += 1
                            }
                            t += 1
                        }
                    }
                }
            }
            starts = counts
            self.items = items
            self.corners = corners
        }

        /// Whether `p` lies within the tolerance of a triangle.
        func contains(_ p: SIMD3<Float>) -> Bool {
            let cell = grid.index(grid.coordinate(p))
            let limit = grid.tolerance * grid.tolerance
            for k in Int(starts[cell])..<Int(starts[cell + 1]) {
                let t = Int(items[k])
                let q = ApproximateResult.closestPoint(p, corners[t * 3], corners[t * 3 + 1], corners[t * 3 + 2])
                if simd_length_squared(p - q) <= limit { return true }
            }
            return false
        }
    }

    /// The lines emitted so far, by grid cell.
    private struct LineIndex {
        let grid: EdgeGrid
        var cells: [Int: [Int32]] = [:]
        var ends: [SIMD3<Float>] = []

        init(grid: EdgeGrid) { self.grid = grid }

        mutating func insert(_ a: SIMD3<Float>, _ b: SIMD3<Float>) {
            let id = Int32(ends.count / 2)
            ends.append(a)
            ends.append(b)
            grid.forEachCell(simd_min(a, b), simd_max(a, b)) { cells[$0, default: []].append(id) }
        }

        /// Whether a line running along `dir` (within 15 degrees) passes
        /// within the tolerance of `p`.
        func covers(_ p: SIMD3<Float>, _ dir: SIMD3<Float>) -> Bool {
            guard let ids = cells[grid.index(grid.coordinate(p))] else { return false }
            let limit = grid.tolerance * grid.tolerance
            let parallel: Float = 0.966
            for id in ids {
                let a = ends[Int(id) * 2], b = ends[Int(id) * 2 + 1]
                let d = b - a
                let len2 = simd_length_squared(d)
                guard len2 > 1e-18 else { continue }
                guard abs(simd_dot(d, dir)) >= parallel * len2.squareRoot() else { continue }
                let t = min(max(simd_dot(p - a, d) / len2, 0), 1)
                if simd_length_squared(p - (a + d * t)) <= limit { return true }
            }
            return false
        }
    }

    /// The point of triangle `a b c` closest to `p`.
    static func closestPoint(_ p: SIMD3<Float>, _ a: SIMD3<Float>, _ b: SIMD3<Float>,
                             _ c: SIMD3<Float>) -> SIMD3<Float> {
        let ab = b - a, ac = c - a, ap = p - a
        let d1 = simd_dot(ab, ap), d2 = simd_dot(ac, ap)
        if d1 <= 0, d2 <= 0 { return a }
        let bp = p - b
        let d3 = simd_dot(ab, bp), d4 = simd_dot(ac, bp)
        if d3 >= 0, d4 <= d3 { return b }
        let vc = d1 * d4 - d3 * d2
        if vc <= 0, d1 >= 0, d3 <= 0 { return a + ab * (d1 / (d1 - d3)) }
        let cp = p - c
        let d5 = simd_dot(ab, cp), d6 = simd_dot(ac, cp)
        if d6 >= 0, d5 <= d6 { return c }
        let vb = d5 * d2 - d1 * d6
        if vb <= 0, d2 >= 0, d6 <= 0 { return a + ac * (d2 / (d2 - d6)) }
        let va = d3 * d6 - d5 * d4
        if va <= 0, d4 - d3 >= 0, d5 - d6 >= 0 {
            return b + (c - b) * ((d4 - d3) / ((d4 - d3) + (d5 - d6)))
        }
        let denom = va + vb + vc
        guard abs(denom) > 1e-30 else { return a }
        let v = vb / denom, w = vc / denom
        return a + ab * v + ac * w
    }
}
