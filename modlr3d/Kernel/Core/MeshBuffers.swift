//
//  MeshBuffers.swift
//  modlr3d
//
//  Flat, Metal-friendly mesh buffers plus the compact binary blob used for
//  persistence ("MDLR" format).
//

import Foundation
import simd

/// Per-face slice inside a `RenderMesh` tessellated from OCCT, allowing
/// `GPUResourceCache` to reuse unchanged faces' vertex/normal slots in
/// existing Metal buffers.
nonisolated struct FaceMeshRange: Sendable, Equatable {
    var faceIndex: UInt32
    var vertexOffset: UInt32
    var vertexCount: UInt32
    var indexOffset: UInt32
    var indexCount: UInt32
    var contentKey: UInt64
}

/// Indexed triangle mesh in body-local coordinates, ready for GPU upload.
/// Vertices are welded by (position, normal) so hard edges are preserved.
nonisolated struct RenderMesh: Sendable, Equatable {
    var positions: [SIMD3<Float>] {
        // A new box for the new positions; copies keep theirs. Kernel edges
        // were read off the old positions, so they go too (back to creases).
        didSet {
            aabbMemo = AABBMemo()
            kernelEdgeSegments = nil
            kernelEdgeIDs = nil
            faceRanges = nil
            derivedMemo = DerivedMemo()
        }
    }
    var normals: [SIMD3<Float>] {
        didSet {
            faceRanges = nil
            derivedMemo = DerivedMemo()
        }
    }
    var indices: [UInt32] {
        didSet {
            faceRanges = nil
            derivedMemo = DerivedMemo()
        }
    }
    /// Per-vertex texture coordinates (Metal convention: (0,0) is the image's
    /// top-left), present only on meshes that arrived with a texture — an
    /// imported OBJ/glTF/USDZ. Modelled bodies have none; every geometry op
    /// that rebuilds a mesh drops them, which is right: a boolean or blend
    /// has no way to carry a photo across the new faces.
    var texcoords: [SIMD2<Float>]? = nil
    /// Per-triangle face id, present on a body whose faces carry an Imprint
    /// Edge (spec §4.17), the OCCT face each triangle tessellates, and on a
    /// sweep shown by its light mesh, the wall and path piece it lies on.
    /// An edge is drawn where it changes. Every op that rebuilds the mesh
    /// drops it, as it does `texcoords`.
    var faceRegions: [UInt32]? = nil { didSet { derivedMemo = DerivedMemo() } }
    /// Whether face picking and naming stop at a change of region too: an
    /// imprinted region is its own face even though it is coplanar with its
    /// neighbour. Not on a sweep, whose flat side over several path pieces is
    /// one face, as saved references to it know it.
    var regionsBoundFaces = true { didSet { derivedMemo = DerivedMemo() } }
    /// The B-rep's own edges as a line list `[a0, b0, a1, b1, …]` of mesh
    /// vertex positions, present only on a body tessellated from OCCT. When
    /// present it decides which mesh edges are drawn and pickable, instead
    /// of the dihedral-angle test: a fillet's tangent edge (no crease) is an
    /// edge, and a bend between two triangles of one curved face is not.
    /// Derived from the B-rep, so it is not part of `==` and not persisted.
    var kernelEdgeSegments: [SIMD3<Float>]? = nil {
        didSet {
            if kernelEdgeSegments == nil { kernelEdgeIDs = nil }
            derivedMemo = DerivedMemo()
        }
    }
    /// Parallel to `kernelEdgeSegments` (one 1-based OCCT edge-map index per
    /// segment pair, so `kernelEdgeIDs.count * 2 == kernelEdgeSegments.count`).
    /// Derived from the B-rep, so not part of `==` and not persisted.
    var kernelEdgeIDs: [UInt32]? = nil { didSet { derivedMemo = DerivedMemo() } }
    /// Per-face vertex/index ranges for partial GPU buffer updates. Derived from
    /// the B-rep tessellation, so not part of `==` and not persisted.
    var faceRanges: [FaceMeshRange]? = nil

    var triangleCount: Int { indices.count / 3 }

    /// Body-local bounding box, used for pick-ray rejection and fit-view.
    /// Worked out once per set of positions: it is asked for on every tap
    /// (pick rejection), every scene build (fit bounds) and every frame
    /// (ground shadows), and a scan's mesh has hundreds of thousands of
    /// vertices.
    var localAABB: (min: SIMD3<Float>, max: SIMD3<Float>) {
        aabbMemo.value { [positions] in
            guard !positions.isEmpty else { return (.zero, .zero) }
            var lo = positions[0]
            var hi = positions[0]
            for p in positions {
                lo = simd_min(lo, p)
                hi = simd_max(hi, p)
            }
            return (lo, hi)
        }
    }

    /// `localAABB`'s cache. Not part of the mesh's value (`==` ignores it).
    var aabbMemo = AABBMemo()

    /// Tables derived from the triangles (face adjacency, selectable edges),
    /// worked out once per mesh instead of on every tap: one face tap used
    /// to rebuild the adjacency map six times. Replaced whenever positions,
    /// indices, face regions or kernel edges are set; `==` ignores it.
    var derivedMemo = DerivedMemo()

    static func == (lhs: RenderMesh, rhs: RenderMesh) -> Bool {
        lhs.indices == rhs.indices && lhs.positions == rhs.positions && lhs.normals == rhs.normals
            && lhs.texcoords == rhs.texcoords && lhs.faceRegions == rhs.faceRegions
            && lhs.regionsBoundFaces == rhs.regionsBoundFaces
    }

    /// `faceRegions` when it is usable — one entry per triangle.
    var validFaceRegions: [UInt32]? {
        faceRegions.flatMap { $0.count == triangleCount ? $0 : nil }
    }
}

/// One triangle's side of a mesh edge on a mesh with face regions: its region
/// and its own (position, normal) vertices at the edge's two ends.
nonisolated struct RegionSide {
    var region: UInt32
    var a: UInt32
    var b: UInt32

    /// Whether the edge between two triangles is one of the body's: where the
    /// region changes, or at a crease that is not shaded across. Facets of one
    /// smooth face share their vertices however sharply they meet.
    static func isEdge(_ s: RegionSide, _ t: RegionSide, crease: Bool) -> Bool {
        s.region != t.region || (crease && (s.a != t.a || s.b != t.b))
    }
}

/// Feature edges as a line list: pairs of world-space endpoints [a0,b0, a1,b1, ...].
nonisolated struct FeatureEdgeSet: Sendable {
    var segments: [SIMD3<Float>]
    var segmentCount: Int { segments.count / 2 }
}

/// Quantization for vertex welding, shared by `EuclidBridge` (render weld) and
/// `FeatureEdgeExtractor` (topology weld).
///
/// `Int32(Float)` TRAPS on a non-finite value or one outside Int32's range —
/// and at the 1e-5 quantum used here, that range is only ±21.47 m of model
/// space. A metre-unit import, an architectural-scale model, or a single NaN
/// out of a degenerate kernel op therefore crashed the app while merely
/// BUILDING a mesh (2026-08-25 review round 2). Clamping keeps the weld
/// well-defined: coordinates past the limit collapse together, which is a
/// cosmetic weld artifact at 21 m, not a crash.
nonisolated enum MeshQuantize {
    /// `Int64` variant for the Double-precision welds (sketch/profile/shell/
    /// projection/blend-chain). `Int64(Double.nan)` traps exactly like the
    /// Int32 case, and the round-2 fix that clamped only the Int32 sites
    /// MOVED the crash rather than removing it: an oversized or NaN-bearing
    /// import now succeeds, then trapped later in Shell or Blend on the
    /// resulting body.
    static func key64(_ value: Double, inverseQuantum: Double) -> Int64 {
        clamp64((value * inverseQuantum).rounded())
    }

    /// Same, for call sites that divide by a quantum (kept separate so the
    /// arithmetic is byte-identical to what those sites did before).
    static func key64(_ value: Double, quantum: Double) -> Int64 {
        clamp64((value / quantum).rounded())
    }

    static func clampedToInt(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(value, -1e15), 1e15)
    }

    private static func clamp64(_ scaled: Double) -> Int64 {
        guard scaled.isFinite else { return 0 }
        // Int64's bounds are NOT exactly representable in Double (2^63), so
        // clamp to the largest/smallest Double that converts safely.
        let limit = Double(Int64.max - 1024) // 2^63 - 1024, exact in Double
        return Int64(min(max(scaled, -limit), limit))
    }

    /// Float overload for the render/topology welds. Returns Int64: at the
    /// 1e-5 mm quantum these keys use, Int32 saturates at only ±21.47 m, so
    /// clamping there did not crash but silently WELDED every far vertex to
    /// the same key — collapsing whole triangles and deleting geometry (the
    /// round-2 clamp traded a crash for silent destruction). Int64 covers
    /// ~9.2e13 mm, past any real model, so the weld keeps its exact
    /// semantics everywhere.
    static func key64(_ value: Float, inverseQuantum: Float) -> Int64 {
        clamp64((Double(value) * Double(inverseQuantum)).rounded())
    }

    static func key(_ value: Float, inverseQuantum: Float) -> Int32 {
        // Clamp in DOUBLE space: Float cannot represent Int32.max (it rounds
        // up to 2^31), so a Float-space clamp still hands Int32() a value one
        // past the top and traps — the very bug this guards against.
        // Double represents both bounds exactly.
        let scaled = (Double(value) * Double(inverseQuantum)).rounded()
        guard scaled.isFinite else { return 0 }
        return Int32(min(max(scaled, Double(Int32.min)), Double(Int32.max)))
    }
}

/// Compact binary serialization of a RenderMesh.
/// Layout (little-endian): "MDLR" magic, u32 version, u32 vertexCount,
/// u32 indexCount, positions (f32×3 × vertexCount), normals (f32×3 × vertexCount),
/// indices (u32 × indexCount).
///
/// A mesh with `faceRegions` appends a trailer after everything else: "FREG"
/// then one u32 per triangle, or "EREG" for regions that bound no faces.
/// Builds with `MDLR` support that predate either stop reading before it (they
/// just lose the imprint, or a sweep's divisions).
nonisolated enum MeshBlob {
    static let magic: UInt32 = 0x4D444C52 // "MDLR"
    /// v1: positions, normals, indices. v2 (2026-09-04) appends per-vertex
    /// texture coordinates after the indices; written only when the mesh
    /// carries them, so every untextured body stays a v1 blob that builds
    /// with `MDLR` support (predating v2) can still read.
    static let version: UInt32 = 1
    static let texturedVersion: UInt32 = 2
    static let faceRegionMagic: UInt32 = 0x46524547 // "FREG"
    static let edgeRegionMagic: UInt32 = 0x45524547 // "EREG"

    /// Compares two encoded `MeshBlob` payloads, requiring both to carry `magic`.
    static func sameEncodedGeometry(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count >= 4, rhs.count >= 4, lhs == rhs else {
            return false
        }
        let lhsMagic = lhs.withUnsafeBytes {
            UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
        }
        return lhsMagic == magic
    }

    enum BlobError: Error {
        case badMagic
        case unsupportedVersion(UInt32)
        case truncated
        /// Well-formed lengths, but the triangle list is not usable: an index
        /// past the vertex array, or a count that isn't whole triangles.
        case corruptIndices
    }

    static func encode(_ mesh: RenderMesh) -> Data {
        let vertexCount = UInt32(mesh.positions.count)
        let indexCount = UInt32(mesh.indices.count)
        let texcoords = mesh.texcoords.flatMap { $0.count == mesh.positions.count ? $0 : nil }
        var data = Data(capacity: 16 + mesh.positions.count * 32 + mesh.indices.count * 4)
        withUnsafeBytes(of: magic.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: (texcoords == nil ? version : texturedVersion).littleEndian) {
            data.append(contentsOf: $0)
        }
        withUnsafeBytes(of: vertexCount.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: indexCount.littleEndian) { data.append(contentsOf: $0) }
        // SIMD3<Float> has 16-byte stride; write tightly packed 12-byte triples.
        for p in mesh.positions {
            withUnsafeBytes(of: p.x) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: p.y) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: p.z) { data.append(contentsOf: $0) }
        }
        for n in mesh.normals {
            withUnsafeBytes(of: n.x) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: n.y) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: n.z) { data.append(contentsOf: $0) }
        }
        mesh.indices.withUnsafeBytes { data.append(contentsOf: $0) }
        if let texcoords {
            for t in texcoords {
                withUnsafeBytes(of: t.x) { data.append(contentsOf: $0) }
                withUnsafeBytes(of: t.y) { data.append(contentsOf: $0) }
            }
        }
        if let regions = mesh.validFaceRegions {
            let magic = mesh.regionsBoundFaces ? faceRegionMagic : edgeRegionMagic
            withUnsafeBytes(of: magic.littleEndian) { data.append(contentsOf: $0) }
            regions.withUnsafeBytes { data.append(contentsOf: $0) }
        }
        return data
    }

    static func decode(_ data: Data) throws -> RenderMesh {
        var offset = 0
        func read<T>(_ type: T.Type) throws -> T {
            let size = MemoryLayout<T>.size
            guard offset + size <= data.count else { throw BlobError.truncated }
            defer { offset += size }
            return data.withUnsafeBytes { raw in
                raw.loadUnaligned(fromByteOffset: offset, as: T.self)
            }
        }

        let magicValue = try read(UInt32.self)
        guard magicValue == magic else { throw BlobError.badMagic }
        let versionValue = try read(UInt32.self)
        guard versionValue == version || versionValue == texturedVersion else {
            throw BlobError.unsupportedVersion(versionValue)
        }
        let textured = versionValue == texturedVersion
        let vertexCount = Int(try read(UInt32.self))
        let indexCount = Int(try read(UInt32.self))

        let payloadBytes = vertexCount * (textured ? 32 : 24) + indexCount * 4
        guard offset + payloadBytes <= data.count else { throw BlobError.truncated }
        // Lengths alone are not enough: the INDEX VALUES are unvalidated input
        // too. Every consumer subscripts `positions[index]` directly
        // (HitTester, FaceTopology, EdgeTopology) and Metal reads the buffer
        // raw, so an out-of-range index in a shared/corrupt .mdlr file was a
        // hard trap on first touch (2026-08-25 review round 2).
        guard indexCount % 3 == 0 else { throw BlobError.corruptIndices }

        var positions = [SIMD3<Float>]()
        positions.reserveCapacity(vertexCount)
        for _ in 0..<vertexCount {
            let x = try read(Float.self)
            let y = try read(Float.self)
            let z = try read(Float.self)
            positions.append(SIMD3(x, y, z))
        }
        var normals = [SIMD3<Float>]()
        normals.reserveCapacity(vertexCount)
        for _ in 0..<vertexCount {
            let x = try read(Float.self)
            let y = try read(Float.self)
            let z = try read(Float.self)
            normals.append(SIMD3(x, y, z))
        }
        var indices = [UInt32]()
        indices.reserveCapacity(indexCount)
        let vertexLimit = UInt32(vertexCount)
        for _ in 0..<indexCount {
            let index = try read(UInt32.self)
            guard index < vertexLimit else { throw BlobError.corruptIndices }
            indices.append(index)
        }
        var mesh = RenderMesh(positions: positions, normals: normals, indices: indices)
        if textured {
            var texcoords = [SIMD2<Float>]()
            texcoords.reserveCapacity(vertexCount)
            for _ in 0..<vertexCount {
                let u = try read(Float.self)
                let v = try read(Float.self)
                texcoords.append(SIMD2(u, v))
            }
            mesh.texcoords = texcoords
        }
        // Optional trailer; anything that is not exactly one well-formed
        // region table is ignored rather than failing the whole mesh.
        let regionBytes = 4 + mesh.triangleCount * 4
        if data.count - offset == regionBytes, let kind = try? read(UInt32.self),
           kind == faceRegionMagic || kind == edgeRegionMagic {
            var regions = [UInt32]()
            regions.reserveCapacity(mesh.triangleCount)
            for _ in 0..<mesh.triangleCount { regions.append(try read(UInt32.self)) }
            mesh.faceRegions = regions
            mesh.regionsBoundFaces = kind == faceRegionMagic
        }
        return mesh
    }
}

nonisolated extension Double {
    /// Safe for `Int(_:)`: non-finite becomes 0, huge magnitudes clamp.
    /// `Int(Double.nan)` and `Int(1e300)` both trap.
    var clampedToInt: Double { MeshQuantize.clampedToInt(self) }
}

/// A bounding box computed at most once, shared by the copies of one
/// `RenderMesh` value. Meshes cross threads, so the fill is locked.
/// A per-mesh cache of derived tables, one slot per value type. Copies of a
/// mesh share it until one of them changes its triangles.
nonisolated final class DerivedMemo: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [ObjectIdentifier: Any] = [:]

    func value<T>(_ compute: () -> T) -> T {
        let key = ObjectIdentifier(T.self)
        lock.lock()
        if let hit = values[key] as? T { lock.unlock(); return hit }
        lock.unlock()
        let computed = compute()
        lock.lock()
        values[key] = computed
        lock.unlock()
        return computed
    }
}

nonisolated final class AABBMemo: @unchecked Sendable {
    private let lock = NSLock()
    private var cached: (min: SIMD3<Float>, max: SIMD3<Float>)?

    func value(_ compute: () -> (min: SIMD3<Float>, max: SIMD3<Float>)) -> (min: SIMD3<Float>, max: SIMD3<Float>) {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        let box = compute()
        cached = box
        return box
    }
}
