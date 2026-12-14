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
    static func prism(_ loop: FaceLoop, distance: Float) -> RenderMesh {
        guard distance.isFinite else {
            return RenderMesh(positions: [], normals: [], indices: [])
        }
        #if DEBUG
        Debug.recordPrism()
        #endif

        let vertexCount = loop.positions.count
        var moved: [SIMD3<Float>] = []
        moved.reserveCapacity(vertexCount)
        for i in 0..<vertexCount {
            moved.append(loop.positions[i] + loop.normals[i] * distance)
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
            appendTriangle(loop.positions[Int(tri.x)], loop.positions[Int(tri.z)], loop.positions[Int(tri.y)])
        }

        // Side walls along each directed boundary edge.
        for edge in loop.boundary {
            let a = Int(edge.a)
            let b = Int(edge.b)
            let pa = loop.positions[a]
            let pb = loop.positions[b]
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
