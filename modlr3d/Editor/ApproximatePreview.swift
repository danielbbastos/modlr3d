//
//  ApproximatePreview.swift
//  modlr3d
//
//  Pure mesh-only approximate drag previews: builds per-drag face loops and
//  closed prisms for face tools, and analytic chamfer/fillet strips for edge
//  blends linearly per frame without touching OCCT or Euclid CSG.
//

import Foundation
import os
import simd

nonisolated enum ApproximatePreview {
    /// Distance-independent topology of the picked face(s), built once per drag.
    struct FaceLoop: Sendable {
        var faceTriangles: [SIMD3<UInt32>]   // indices into `positions`, original winding
        var positions: [SIMD3<Float>]        // face vertices, compacted (body-local)
        var normals: [SIMD3<Float>]          // per-vertex offset direction (unit)
        var boundary: [(a: UInt32, b: UInt32)] // boundary edges, directed as in face winding
    }

    private static let weldQuantum: Float = 1e-5

    private struct PositionKey: Hashable {
        let x, y, z: Int64

        init(_ p: SIMD3<Float>) {
            let inv = 1 / ApproximatePreview.weldQuantum
            x = MeshQuantize.key64(p.x, inverseQuantum: inv)
            y = MeshQuantize.key64(p.y, inverseQuantum: inv)
            z = MeshQuantize.key64(p.z, inverseQuantum: inv)
        }
    }

    private struct EdgeKey: Hashable {
        let lo, hi: UInt32

        init(_ a: UInt32, _ b: UInt32) {
            if a <= b {
                lo = a
                hi = b
            } else {
                lo = b
                hi = a
            }
        }
    }

    /// `triangles`: triangle indices into `mesh`. `planarNormal` non-nil → every vertex
    /// moves along it (push/pull, planar offset); nil → along the mesh vertex normals (curved offset).
    static func faceLoop(in mesh: RenderMesh, triangles: [Int], planarNormal: SIMD3<Float>?) -> FaceLoop? {
        guard !triangles.isEmpty else { return nil }

        let fixedNormal: SIMD3<Float>?
        if let planarNormal {
            let len = simd_length(planarNormal)
            guard len.isFinite, len > 1e-6 else { return nil }
            fixedNormal = planarNormal / len
        } else {
            fixedNormal = nil
        }

        var positions: [SIMD3<Float>] = []
        var normalSums: [SIMD3<Float>] = []
        var keyToIndex: [PositionKey: UInt32] = [:]
        var faceTriangles: [SIMD3<UInt32>] = []
        faceTriangles.reserveCapacity(triangles.count)

        var seenTriangles = Set<Int>()
        seenTriangles.reserveCapacity(triangles.count)

        var edgeOrder: [EdgeKey] = []
        var edgeEntries: [EdgeKey: (count: Int, directed: (UInt32, UInt32))] = [:]
        edgeEntries.reserveCapacity(triangles.count * 2)

        func compactedIndex(for rawIndex: Int, fallbackNormal: SIMD3<Float>) -> UInt32 {
            let p = mesh.positions[rawIndex]
            let key = PositionKey(p)
            let index: UInt32
            if let existing = keyToIndex[key] {
                index = existing
            } else {
                index = UInt32(positions.count)
                keyToIndex[key] = index
                positions.append(p)
                normalSums.append(.zero)
            }
            if fixedNormal == nil {
                let vn = rawIndex < mesh.normals.count ? mesh.normals[rawIndex] : fallbackNormal
                normalSums[Int(index)] += vn
            }
            return index
        }

        func recordEdge(_ a: UInt32, _ b: UInt32) {
            let key = EdgeKey(a, b)
            if var entry = edgeEntries[key] {
                entry.count += 1
                edgeEntries[key] = entry
            } else {
                edgeOrder.append(key)
                edgeEntries[key] = (count: 1, directed: (a, b))
            }
        }

        for tri in triangles {
            guard tri >= 0, tri < mesh.triangleCount, seenTriangles.insert(tri).inserted else { continue }
            let i0 = Int(mesh.indices[tri * 3])
            let i1 = Int(mesh.indices[tri * 3 + 1])
            let i2 = Int(mesh.indices[tri * 3 + 2])
            guard i0 < mesh.positions.count, i1 < mesh.positions.count, i2 < mesh.positions.count else { continue }

            let p0 = mesh.positions[i0]
            let p1 = mesh.positions[i1]
            let p2 = mesh.positions[i2]
            let cross = simd_cross(p1 - p0, p2 - p0)
            let crossLen = simd_length(cross)
            let triNormal = crossLen > 1e-12 ? cross / crossLen : SIMD3<Float>(0, 0, 1)

            let v0 = compactedIndex(for: i0, fallbackNormal: triNormal)
            let v1 = compactedIndex(for: i1, fallbackNormal: triNormal)
            let v2 = compactedIndex(for: i2, fallbackNormal: triNormal)
            guard v0 != v1, v1 != v2, v2 != v0 else { continue }

            faceTriangles.append(SIMD3<UInt32>(v0, v1, v2))
            recordEdge(v0, v1)
            recordEdge(v1, v2)
            recordEdge(v2, v0)
        }

        guard !faceTriangles.isEmpty else { return nil }

        var boundary: [(a: UInt32, b: UInt32)] = []
        for key in edgeOrder {
            if let entry = edgeEntries[key], entry.count == 1 {
                boundary.append(entry.directed)
            }
        }
        guard !boundary.isEmpty else { return nil }

        let normals: [SIMD3<Float>]
        if let fixedNormal {
            normals = Array(repeating: fixedNormal, count: positions.count)
        } else {
            normals = normalSums.map { sum in
                let len = simd_length(sum)
                return len.isFinite && len > 1e-6 ? sum / len : SIMD3<Float>(0, 0, 1)
            }
        }

        return FaceLoop(
            faceTriangles: faceTriangles,
            positions: positions,
            normals: normals,
            boundary: boundary
        )
    }

    /// Closed prism between the face and the face moved `distance` (body-local mm):
    /// moved cap + walls along each boundary edge + the original face reversed as the base.
    /// Outward-facing for either sign of `distance`.
    ///
    /// `pad` (body-local mm, >= 0) makes the prism safe to combine with the
    /// source body in the renderer: the base moves `pad` off the face so it no
    /// longer shares the body's face (a depth tie). A carving prism (`carves`,
    /// material removed) moves it OUT of the body along the face normal and
    /// grows its walls `pad` outward in the face plane, off the neighbouring
    /// faces; a growing one sinks the base INTO the body. The side follows
    /// the role, not the sign of `distance`: an op can push its slab either
    /// way. 0 gives the exact prism.
    static func prism(_ loop: FaceLoop, distance: Float, pad: Float = 0,
                      carves: Bool = false) -> RenderMesh {
        guard distance.isFinite else {
            return RenderMesh(positions: [], normals: [], indices: [])
        }
        #if DEBUG
        Debug.recordPrism()
        #endif

        let vertexCount = loop.positions.count
        let padding = pad.isFinite && pad > 0 ? pad : 0
        var lateral = [SIMD3<Float>](repeating: .zero, count: padding > 0 && carves ? vertexCount : 0)
        if !lateral.isEmpty {
            // Outward in the face plane at each boundary vertex: the sum of its
            // boundary edges' outward unit directions (a miter, so each wall
            // moves by exactly `pad`). For a boundary edge directed as in the
            // face winding, outward is (direction x normal).
            for edge in loop.boundary {
                let a = Int(edge.a), b = Int(edge.b)
                let d = loop.positions[b] - loop.positions[a]
                let out = simd_cross(d, loop.normals[a])
                let len = simd_length(out)
                guard len > 1e-9 else { continue }
                lateral[a] += out / len
                lateral[b] += out / len
            }
        }
        // Face normals point out of the body.
        let behind: Float = carves ? 1 : -1
        // When the role and the drag disagree (a subtract pulled out, a union
        // pushed in) the base moves TOWARD the cap: keep it short of the cap
        // so the prism never turns inside out on a tiny drag.
        let baseOffset = behind * (behind * distance > 0 ? min(padding, abs(distance) / 2) : padding)
        var baseP: [SIMD3<Float>] = []
        var moved: [SIMD3<Float>] = []
        baseP.reserveCapacity(vertexCount)
        moved.reserveCapacity(vertexCount)
        for i in 0..<vertexCount {
            var p = loop.positions[i]
            if !lateral.isEmpty { p += lateral[i] * padding }
            moved.append(p + loop.normals[i] * distance)
            baseP.append(p + loop.normals[i] * baseOffset)
        }

        let totalTriangles = loop.faceTriangles.count * 2 + loop.boundary.count * 2
        var positions: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var indices: [UInt32] = []
        positions.reserveCapacity(totalTriangles * 3)
        normals.reserveCapacity(totalTriangles * 3)
        indices.reserveCapacity(totalTriangles * 3)

        let flip = distance < 0

        func appendTriangle(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>) {
            let p0 = a
            let p1 = flip ? c : b
            let p2 = flip ? b : c
            let cross = simd_cross(p1 - p0, p2 - p0)
            let len = simd_length(cross)
            let n = len > 1e-9 ? cross / len : SIMD3<Float>(0, 0, 1)
            let base = UInt32(positions.count)
            positions.append(p0)
            positions.append(p1)
            positions.append(p2)
            normals.append(n)
            normals.append(n)
            normals.append(n)
            indices.append(base)
            indices.append(base + 1)
            indices.append(base + 2)
        }

        // Cap (moved face).
        for tri in loop.faceTriangles {
            appendTriangle(moved[Int(tri.x)], moved[Int(tri.y)], moved[Int(tri.z)])
        }

        // Base (original face, reversed).
        for tri in loop.faceTriangles {
            appendTriangle(baseP[Int(tri.x)], baseP[Int(tri.z)], baseP[Int(tri.y)])
        }

        // Side walls along each directed boundary edge.
        for edge in loop.boundary {
            let a = Int(edge.a)
            let b = Int(edge.b)
            let pa = baseP[a]
            let pb = baseP[b]
            let pa1 = moved[a]
            let pb1 = moved[b]
            appendTriangle(pa, pb, pb1)
            appendTriangle(pa, pb1, pa1)
        }

        return RenderMesh(positions: positions, normals: normals, indices: indices)
    }

    /// Distance-independent frame of one selected edge segment for blend strips.
    struct BlendEdge: Sendable {
        var start: SIMD3<Float>
        var end: SIMD3<Float>
        var normalA: SIMD3<Float>   // unit, perpendicular to edge direction
        var normalB: SIMD3<Float>   // unit, perpendicular to edge direction
        var tangentA: SIMD3<Float>  // unit, in face A, pointing away from edge
        var tangentB: SIMD3<Float>  // unit, in face B, pointing away from edge
        var bisector: SIMD3<Float>  // unit outward bisector of normalA + normalB
        var halfAngle: Float        // alpha in (0, pi/2)
        var isConvex: Bool
    }

    /// Build distance-independent frames once per drag for the selected edges.
    static func blendEdges(from edges: [SelectableEdge]) -> [BlendEdge] {
        var result: [BlendEdge] = []
        result.reserveCapacity(edges.count)
        for edge in edges {
            let d = edge.end - edge.start
            let len = simd_length(d)
            guard len.isFinite, len > 1e-6 else { continue }
            let t = d / len

            let nARaw = edge.normalA - simd_dot(edge.normalA, t) * t
            let nALen = simd_length(nARaw)
            guard nALen.isFinite, nALen > 1e-6 else { continue }
            let nA = nARaw / nALen

            let nBRaw = edge.normalB - simd_dot(edge.normalB, t) * t
            let nBLen = simd_length(nBRaw)
            guard nBLen.isFinite, nBLen > 1e-6 else { continue }
            let nB = nBRaw / nBLen

            let dotAB = simd_clamp(simd_dot(nA, nB), -1, 1)
            guard dotAB <= 0.9995 else { continue }

            let bisRaw = nA + nB
            let bisLen = simd_length(bisRaw)
            guard bisLen.isFinite, bisLen > 1e-5 else { continue }
            let bisector = bisRaw / bisLen

            let cosAlpha = simd_clamp(simd_dot(bisector, nA), 0.15, 0.9999)
            let halfAngle = acos(cosAlpha)

            let s: Float = edge.isConvex ? -1 : 1
            let uARaw = nB - simd_dot(nB, nA) * nA
            let uALen = simd_length(uARaw)
            guard uALen.isFinite, uALen > 1e-6 else { continue }
            let tangentA = s * (uARaw / uALen)

            let uBRaw = nA - simd_dot(nA, nB) * nB
            let uBLen = simd_length(uBRaw)
            guard uBLen.isFinite, uBLen > 1e-6 else { continue }
            let tangentB = s * (uBRaw / uBLen)

            result.append(BlendEdge(
                start: edge.start,
                end: edge.end,
                normalA: nA,
                normalB: nB,
                tangentA: tangentA,
                tangentB: tangentB,
                bisector: bisector,
                halfAngle: halfAngle,
                isConvex: edge.isConvex
            ))
        }
        return result
    }

    /// Analytic bevel (chamfer) or rolling-ball arc (fillet) strip mesh along
    /// precomputed `BlendEdge` segments (body-local mm).
    static func blendStrip(
        _ edges: [BlendEdge],
        kind: BlendKind,
        size: Float,
        filletSegments: Int = 6
    ) -> RenderMesh {
        guard size.isFinite, size > 1e-6, !edges.isEmpty else {
            return RenderMesh(positions: [], normals: [], indices: [])
        }
        #if DEBUG
        Debug.recordBlendStrip()
        #endif

        var positions: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var indices: [UInt32] = []

        switch kind {
        case .chamfer:
            positions.reserveCapacity(edges.count * 4)
            normals.reserveCapacity(edges.count * 4)
            indices.reserveCapacity(edges.count * 6)

            for e in edges {
                let offA = e.tangentA * size
                let offB = e.tangentB * size
                let pA0 = e.start + offA
                let pB0 = e.start + offB
                let pB1 = e.end + offB
                let pA1 = e.end + offA

                let base = UInt32(positions.count)
                positions.append(pA0)
                positions.append(pB0)
                positions.append(pB1)
                positions.append(pA1)
                normals.append(e.bisector)
                normals.append(e.bisector)
                normals.append(e.bisector)
                normals.append(e.bisector)

                let forward = simd_dot(simd_cross(pB0 - pA0, pA1 - pA0), e.bisector) >= 0
                if forward {
                    indices.append(contentsOf: [base, base + 1, base + 2, base, base + 2, base + 3])
                } else {
                    indices.append(contentsOf: [base, base + 2, base + 1, base, base + 3, base + 2])
                }
            }

        case .fillet:
            let n = max(2, filletSegments)
            positions.reserveCapacity(edges.count * (n + 1) * 2)
            normals.reserveCapacity(edges.count * (n + 1) * 2)
            indices.reserveCapacity(edges.count * n * 6)

            var arcNormals: [SIMD3<Float>] = []
            var arcOffsets: [SIMD3<Float>] = []
            arcNormals.reserveCapacity(n + 1)
            arcOffsets.reserveCapacity(n + 1)

            for e in edges {
                arcNormals.removeAll(keepingCapacity: true)
                arcOffsets.removeAll(keepingCapacity: true)

                let s: Float = e.isConvex ? -1 : 1
                let cosAlpha = max(cos(e.halfAngle), 0.15)
                let centerOffset = e.bisector * (s * size / cosAlpha)
                let twoAlpha = 2 * e.halfAngle
                let sinTwoAlpha = sin(twoAlpha)

                for k in 0...n {
                    let u = Float(k) / Float(n)
                    let mk: SIMD3<Float>
                    if sinTwoAlpha > 1e-5 {
                        mk = (sin((1 - u) * twoAlpha) * e.normalA + sin(u * twoAlpha) * e.normalB) / sinTwoAlpha
                    } else {
                        mk = simd_normalize((1 - u) * e.normalA + u * e.normalB)
                    }
                    arcNormals.append(mk)
                    arcOffsets.append(centerOffset - mk * (s * size))
                }

                let base = UInt32(positions.count)
                for k in 0...n {
                    positions.append(e.start + arcOffsets[k])
                    positions.append(e.end + arcOffsets[k])
                    normals.append(arcNormals[k])
                    normals.append(arcNormals[k])
                }

                for k in 0..<n {
                    let i00 = base + UInt32(k * 2)
                    let i01 = i00 + 1
                    let i10 = i00 + 2
                    let i11 = i00 + 3

                    let p00 = positions[Int(i00)]
                    let p01 = positions[Int(i01)]
                    let p10 = positions[Int(i10)]
                    let midNormal = simd_normalize(arcNormals[k] + arcNormals[k + 1])

                    if simd_dot(simd_cross(p10 - p00, p01 - p00), midNormal) >= 0 {
                        indices.append(contentsOf: [i00, i10, i11, i00, i11, i01])
                    } else {
                        indices.append(contentsOf: [i00, i11, i10, i00, i01, i11])
                    }
                }
            }
        }

        return RenderMesh(positions: positions, normals: normals, indices: indices)
    }

    /// The volume a blend adds or removes along each edge, as a CLOSED,
    /// outward-wound prism per edge: the cross-section (the edge point, then
    /// the chamfer's two end points or the fillet's arc) swept along the edge.
    /// For a convex edge it is the wedge of material the blend removes; for a
    /// concave edge, the fill it adds. `blendStrip` is only the blend surface;
    /// this is its solid, for the renderer's carve and the opaque grown look.
    ///
    /// `pad` (body-local mm) displaces the section away from the faces it
    /// touches so the wedge no longer shares them with the source body (a
    /// depth tie): positive grows it OUT of the body (a carving wedge contains
    /// the faces' corner strictly), negative sinks it INTO the body (an added
    /// fill hides its contact faces). The ends extend by |pad| along the edge.
    static func blendWedge(
        _ edges: [BlendEdge],
        kind: BlendKind,
        size: Float,
        filletSegments: Int = 6,
        pad: Float = 0
    ) -> RenderMesh {
        guard size.isFinite, size > 1e-6, !edges.isEmpty else {
            return RenderMesh(positions: [], normals: [], indices: [])
        }
        #if DEBUG
        Debug.recordBlendStrip()
        #endif
        let padding = pad.isFinite ? pad : 0
        let n = max(2, filletSegments)

        var positions: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var indices: [UInt32] = []

        for e in edges {
            let s: Float = e.isConvex ? -1 : 1
            // Cross-section polygon (offsets from the edge point) with the
            // outward direction (away from the body's faces) each point is
            // padded along; the first is the edge point itself.
            var section: [(offset: SIMD3<Float>, out: SIMD3<Float>)] = [(.zero, e.normalA + e.normalB)]
            // Smooth shading normals of the blend surface: one per section
            // point after the first (nil for the chamfer's flat plane).
            var surfaceNormals: [SIMD3<Float>] = []
            switch kind {
            case .chamfer:
                section.append((e.tangentA * size, e.normalA))
                section.append((e.tangentB * size, e.normalB))
                surfaceNormals = [e.bisector, e.bisector]
            case .fillet:
                let cosAlpha = max(cos(e.halfAngle), 0.15)
                let centerOffset = e.bisector * (s * size / cosAlpha)
                let twoAlpha = 2 * e.halfAngle
                let sinTwoAlpha = sin(twoAlpha)
                for k in 0...n {
                    let u = Float(k) / Float(n)
                    let mk: SIMD3<Float>
                    if sinTwoAlpha > 1e-5 {
                        mk = (sin((1 - u) * twoAlpha) * e.normalA + sin(u * twoAlpha) * e.normalB) / sinTwoAlpha
                    } else {
                        mk = simd_normalize((1 - u) * e.normalA + u * e.normalB)
                    }
                    section.append((centerOffset - mk * (s * size), mk))
                    surfaceNormals.append(mk)
                }
            }

            let axis = e.end - e.start
            let axisLen = simd_length(axis)
            let along = axisLen > 1e-9 ? axis / axisLen : .zero
            let a0 = e.start - along * abs(padding)
            let a1 = e.end + along * abs(padding)
            let ring = section.map { entry -> SIMD3<Float> in
                entry.offset + (padding == 0 ? .zero : entry.out * padding)
            }

            // Orient by the signed volume of this edge's prism (divergence
            // theorem over its triangles) so every wedge is outward-wound
            // whichever side of the edge its section falls.
            struct Tri { var a, b, c: SIMD3<Float>; var shading: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)? }
            var tris: [Tri] = []
            let m = ring.count
            // Caps, fanned from the edge point.
            for k in 1..<(m - 1) {
                tris.append(Tri(a: a0 + ring[0], b: a0 + ring[k], c: a0 + ring[k + 1], shading: nil))
                tris.append(Tri(a: a1 + ring[0], b: a1 + ring[k + 1], c: a1 + ring[k], shading: nil))
            }
            // Sides between consecutive section points; the closing side
            // (last point back to the edge point) and the first are the two
            // face contacts, the rest is the blend surface.
            for k in 0..<m {
                let j = (k + 1) % m
                var shade: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)?
                if k >= 1 && k < m - 1 {
                    let nk = surfaceNormals[k - 1], nj = surfaceNormals[k]
                    shade = (nk, nk, nj)
                }
                tris.append(Tri(a: a0 + ring[k], b: a1 + ring[k], c: a1 + ring[j], shading: shade))
                var shade2: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)?
                if let shade { shade2 = (shade.0, shade.2, surfaceNormals[k]) }
                tris.append(Tri(a: a0 + ring[k], b: a1 + ring[j], c: a0 + ring[j], shading: shade2))
            }
            var volume: Float = 0
            for t in tris { volume += simd_dot(t.a, simd_cross(t.b, t.c)) }
            let flip = volume < 0

            for t in tris {
                let p0 = t.a, p1 = flip ? t.c : t.b, p2 = flip ? t.b : t.c
                let cross = simd_cross(p1 - p0, p2 - p0)
                let len = simd_length(cross)
                let flat = len > 1e-12 ? cross / len : SIMD3<Float>(0, 0, 1)
                let base = UInt32(positions.count)
                positions.append(contentsOf: [p0, p1, p2])
                if let shading = t.shading {
                    // The blend surface keeps its analytic normals, signed to
                    // agree with the winding.
                    var triNormals = flip ? [shading.0, shading.2, shading.1] : [shading.0, shading.1, shading.2]
                    for i in 0..<3 where simd_dot(triNormals[i], flat) < 0 { triNormals[i] = -triNormals[i] }
                    normals.append(contentsOf: triNormals)
                } else {
                    normals.append(contentsOf: [flat, flat, flat])
                }
                indices.append(contentsOf: [base, base + 1, base + 2])
            }
        }

        return RenderMesh(positions: positions, normals: normals, indices: indices)
    }

    #if DEBUG
    enum Debug {
        private static let countLock = OSAllocatedUnfairLock(initialState: (prism: 0, blendStrip: 0))
        static var prismCount: Int { countLock.withLock { $0.prism } }
        static var blendStripCount: Int { countLock.withLock { $0.blendStrip } }
        static func recordPrism() { countLock.withLock { $0.prism += 1 } }
        static func recordBlendStrip() { countLock.withLock { $0.blendStrip += 1 } }
        static func reset() { countLock.withLock { $0 = (0, 0) } }
    }
    #endif
}
