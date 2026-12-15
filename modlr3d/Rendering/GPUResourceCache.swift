//
//  GPUResourceCache.swift
//  modlr3d
//
//  Per-body MTLBuffers, keyed by body ID and invalidated by mesh revision.
//  Range-tracked OCCT meshes allocate 1.5x vertex/normal buffer capacity so
//  edits reuse unchanged faces' slots in place and compact on overflow.
//

import Foundation
import ImageIO
import Metal
import MetalKit
import simd

nonisolated final class BodyGPUResources {
    let meshRevision: UInt64
    let positionBuffer: MTLBuffer
    let normalBuffer: MTLBuffer
    let indexBuffer: MTLBuffer
    let indexCount: Int
    let edgeVertexBuffer: MTLBuffer?
    let edgeVertexCount: Int
    /// Present only for meshes that carry texture coordinates (imports).
    let texcoordBuffer: MTLBuffer?

    private let vertexCapacity: Int
    private let vertexHighWater: Int
    private let faceSlots: [UInt64: (vertexOffset: Int, vertexCount: Int)]

    #if DEBUG
    private(set) var debugLastUploadedVertexCount: Int = 0
    private(set) var debugLastReusedVertexCount: Int = 0
    private(set) var debugDidPartialUpload: Bool = false
    #endif

    private init(
        meshRevision: UInt64,
        positionBuffer: MTLBuffer,
        normalBuffer: MTLBuffer,
        indexBuffer: MTLBuffer,
        indexCount: Int,
        edgeVertexBuffer: MTLBuffer?,
        edgeVertexCount: Int,
        texcoordBuffer: MTLBuffer?,
        vertexCapacity: Int,
        vertexHighWater: Int,
        faceSlots: [UInt64: (vertexOffset: Int, vertexCount: Int)],
        uploadedVertexCount: Int,
        reusedVertexCount: Int,
        didPartialUpload: Bool
    ) {
        self.meshRevision = meshRevision
        self.positionBuffer = positionBuffer
        self.normalBuffer = normalBuffer
        self.indexBuffer = indexBuffer
        self.indexCount = indexCount
        self.edgeVertexBuffer = edgeVertexBuffer
        self.edgeVertexCount = edgeVertexCount
        self.texcoordBuffer = texcoordBuffer
        self.vertexCapacity = vertexCapacity
        self.vertexHighWater = vertexHighWater
        self.faceSlots = faceSlots
        #if DEBUG
        self.debugLastUploadedVertexCount = uploadedVertexCount
        self.debugLastReusedVertexCount = reusedVertexCount
        self.debugDidPartialUpload = didPartialUpload
        #endif
    }

    init?(drawable: BodyDrawable, device: MTLDevice) {
        let mesh = drawable.renderMesh
        guard !mesh.positions.isEmpty,
              mesh.normals.count == mesh.positions.count,
              !mesh.indices.isEmpty
        else { return nil }
        let stride = MemoryLayout<SIMD3<Float>>.stride
        let drawn = drawable.drawnIndices ?? mesh.indices
        // Every face may be a face material's patch: no triangles of its own,
        // but its edges still draw (a one-index buffer stands in, unused).
        let indexLength = max(1, drawn.count) * MemoryLayout<UInt32>.stride

        let ranges = mesh.faceRanges ?? []
        let canTrackRanges = drawable.drawnIndices == nil
            && mesh.texcoords == nil
            && !ranges.isEmpty
            && mesh.positions.count == mesh.normals.count
        let capacity = canTrackRanges ? max(mesh.positions.count, (mesh.positions.count * 3) / 2) : mesh.positions.count
        let positionBufferLength = capacity * stride
        let normalBufferLength = capacity * stride
        let activeByteLength = mesh.positions.count * stride
        let activeNormalLength = mesh.normals.count * stride

        guard
            let positions = device.makeBuffer(length: positionBufferLength, options: .storageModeShared),
            let normals = device.makeBuffer(length: normalBufferLength, options: .storageModeShared),
            let indices = (drawn.isEmpty ? [0] : drawn).withUnsafeBytes({ raw in
                device.makeBuffer(bytes: raw.baseAddress!, length: indexLength, options: .storageModeShared)
            })
        else { return nil }

        mesh.positions.withUnsafeBytes { raw in
            memcpy(positions.contents(), raw.baseAddress!, activeByteLength)
        }
        mesh.normals.withUnsafeBytes { raw in
            memcpy(normals.contents(), raw.baseAddress!, activeNormalLength)
        }

        meshRevision = drawable.gpuRevision
        positionBuffer = positions
        normalBuffer = normals
        indexBuffer = indices
        indexCount = drawn.count
        if let texcoords = mesh.texcoords, texcoords.count == mesh.positions.count {
            let length = texcoords.count * MemoryLayout<SIMD2<Float>>.stride
            texcoordBuffer = texcoords.withUnsafeBytes { raw in
                device.makeBuffer(bytes: raw.baseAddress!, length: length, options: .storageModeShared)
            }
        } else {
            texcoordBuffer = nil
        }

        if let edges = drawable.edges, !edges.segments.isEmpty {
            let edgeLength = edges.segments.count * stride
            edgeVertexBuffer = edges.segments.withUnsafeBytes { raw in
                device.makeBuffer(bytes: raw.baseAddress!, length: edgeLength, options: .storageModeShared)
            }
            edgeVertexCount = edges.segments.count
        } else {
            edgeVertexBuffer = nil
            edgeVertexCount = 0
        }

        vertexCapacity = capacity
        vertexHighWater = mesh.positions.count
        if canTrackRanges {
            var slots = [UInt64: (vertexOffset: Int, vertexCount: Int)]()
            slots.reserveCapacity(ranges.count)
            for r in ranges where r.vertexCount > 0 && Int(r.vertexOffset) + Int(r.vertexCount) <= mesh.positions.count {
                if slots[r.contentKey] == nil {
                    slots[r.contentKey] = (Int(r.vertexOffset), Int(r.vertexCount))
                }
            }
            faceSlots = slots
        } else {
            faceSlots = [:]
        }
        #if DEBUG
        debugLastUploadedVertexCount = mesh.positions.count
        debugLastReusedVertexCount = 0
        debugDidPartialUpload = false
        #endif
    }

    func updating(drawable: BodyDrawable, device: MTLDevice) -> BodyGPUResources? {
        let mesh = drawable.renderMesh
        guard drawable.drawnIndices == nil,
              mesh.texcoords == nil,
              let ranges = mesh.faceRanges, !ranges.isEmpty,
              !faceSlots.isEmpty,
              !mesh.positions.isEmpty, !mesh.indices.isEmpty,
              mesh.positions.count == mesh.normals.count
        else { return nil }

        var totalRangeIndices = 0
        for r in ranges {
            guard Int(r.vertexOffset) + Int(r.vertexCount) <= mesh.positions.count,
                  Int(r.indexOffset) + Int(r.indexCount) <= mesh.indices.count else {
                return nil
            }
            totalRangeIndices += Int(r.indexCount)
        }
        guard totalRangeIndices == mesh.indices.count else { return nil }

        var resolvedOffsets = [Int](repeating: 0, count: ranges.count)
        var reusedVertexCount = 0
        var newVertexCount = 0
        var newFaceIndices = [Int]()
        var newSlots = [UInt64: (vertexOffset: Int, vertexCount: Int)]()
        newSlots.reserveCapacity(ranges.count)

        for (idx, r) in ranges.enumerated() {
            let vCount = Int(r.vertexCount)
            if let slot = faceSlots[r.contentKey], slot.vertexCount == vCount {
                resolvedOffsets[idx] = slot.vertexOffset
                reusedVertexCount += vCount
                if newSlots[r.contentKey] == nil && vCount > 0 {
                    newSlots[r.contentKey] = slot
                }
            } else {
                let offset = vertexHighWater + newVertexCount
                resolvedOffsets[idx] = offset
                if newSlots[r.contentKey] == nil && vCount > 0 {
                    newSlots[r.contentKey] = (offset, vCount)
                }
                newVertexCount += vCount
                newFaceIndices.append(idx)
            }
        }

        guard reusedVertexCount > 0, vertexHighWater + newVertexCount <= vertexCapacity else {
            return nil
        }

        let stride = MemoryLayout<SIMD3<Float>>.stride
        if newVertexCount > 0 {
            let posDst = positionBuffer.contents().assumingMemoryBound(to: SIMD3<Float>.self)
            let normDst = normalBuffer.contents().assumingMemoryBound(to: SIMD3<Float>.self)
            mesh.positions.withUnsafeBufferPointer { posSrc in
                mesh.normals.withUnsafeBufferPointer { normSrc in
                    for idx in newFaceIndices {
                        let r = ranges[idx]
                        let vCount = Int(r.vertexCount)
                        guard vCount > 0 else { continue }
                        let srcStart = Int(r.vertexOffset)
                        let dstStart = resolvedOffsets[idx]
                        memcpy(posDst.advanced(by: dstStart), posSrc.baseAddress!.advanced(by: srcStart), vCount * stride)
                        memcpy(normDst.advanced(by: dstStart), normSrc.baseAddress!.advanced(by: srcStart), vCount * stride)
                    }
                }
            }
        }

        var rebasedIndices = [UInt32](repeating: 0, count: mesh.indices.count)
        var validIndices = true
        rebasedIndices.withUnsafeMutableBufferPointer { dst in
            mesh.indices.withUnsafeBufferPointer { src in
                for (idx, r) in ranges.enumerated() {
                    let iStart = Int(r.indexOffset)
                    let iCount = Int(r.indexCount)
                    let srcBase = Int(r.vertexOffset)
                    let gpuBase = resolvedOffsets[idx]
                    for k in iStart..<(iStart + iCount) {
                        let local = Int(src[k]) - srcBase
                        if local < 0 || local >= Int(r.vertexCount) {
                            validIndices = false
                            return
                        }
                        dst[k] = UInt32(gpuBase + local)
                    }
                }
            }
        }
        guard validIndices else { return nil }

        let indexLength = rebasedIndices.count * MemoryLayout<UInt32>.stride
        guard let newIndexBuffer = rebasedIndices.withUnsafeBytes({ raw in
            device.makeBuffer(bytes: raw.baseAddress!, length: indexLength, options: .storageModeShared)
        }) else { return nil }

        let newEdgeBuffer: MTLBuffer?
        let newEdgeCount: Int
        if let edges = drawable.edges, !edges.segments.isEmpty {
            let edgeLength = edges.segments.count * stride
            newEdgeBuffer = edges.segments.withUnsafeBytes { raw in
                device.makeBuffer(bytes: raw.baseAddress!, length: edgeLength, options: .storageModeShared)
            }
            newEdgeCount = edges.segments.count
        } else {
            newEdgeBuffer = nil
            newEdgeCount = 0
        }

        return BodyGPUResources(
            meshRevision: drawable.gpuRevision,
            positionBuffer: positionBuffer,
            normalBuffer: normalBuffer,
            indexBuffer: newIndexBuffer,
            indexCount: rebasedIndices.count,
            edgeVertexBuffer: newEdgeBuffer,
            edgeVertexCount: newEdgeCount,
            texcoordBuffer: nil,
            vertexCapacity: vertexCapacity,
            vertexHighWater: vertexHighWater + newVertexCount,
            faceSlots: newSlots,
            uploadedVertexCount: newVertexCount,
            reusedVertexCount: reusedVertexCount,
            didPartialUpload: true
        )
    }
}

nonisolated final class GPUResourceCache {
    private var cache: [BodyID: BodyGPUResources] = [:]

    func sync(with scene: ViewportScene, device: MTLDevice) {
        var liveIDs = Set<BodyID>()
        for drawable in scene.bodies {
            liveIDs.insert(drawable.id)
            if let existing = cache[drawable.id] {
                if existing.meshRevision == drawable.gpuRevision {
                    continue
                }
                cache[drawable.id] = existing.updating(drawable: drawable, device: device)
                    ?? BodyGPUResources(drawable: drawable, device: device)
            } else {
                cache[drawable.id] = BodyGPUResources(drawable: drawable, device: device)
            }
        }
        cache = cache.filter { liveIDs.contains($0.key) }
    }

    func resources(for id: BodyID) -> BodyGPUResources? {
        cache[id]
    }
}

/// Decoded MTLTextures for Insert-Image quads, keyed by quad ID and
/// invalidated by textureRevision (same pattern as BodyGPUResources: images
/// change at user-action rate, so a stale texture is simply re-decoded).
/// Nonisolated: an isolated deinit is both unnecessary and currently trips a
/// Swift-runtime malloc fault when the cache is deallocated under XCTest.
nonisolated final class ImageQuadTextureCache {
    private struct Entry {
        let revision: UInt64
        let texture: MTLTexture?
    }

    private var cache: [UUID: Entry] = [:]
    private var loader: MTKTextureLoader?

    func sync(quads: [ImageQuadDrawable], device: MTLDevice) {
        sync(images: quads.map { ($0.id, $0.textureRevision, $0.textureData) }, device: device)
    }

    /// Any set of images by id (decals use it too).
    func sync(images: [(id: UUID, revision: UInt64, data: Data)], device: MTLDevice) {
        var liveIDs = Set<UUID>()
        for quad in images {
            liveIDs.insert(quad.id)
            if let existing = cache[quad.id], existing.revision == quad.revision {
                continue
            }
            let loader = self.loader ?? MTKTextureLoader(device: device)
            self.loader = loader
            // Decode via ImageIO first — MTKTextureLoader's data path is not
            // safe against undecodable bytes. Failed decodes are cached as
            // nil so a bad image doesn't retry every frame.
            var texture: MTLTexture?
            if let source = CGImageSourceCreateWithData(quad.data as CFData, nil),
               let image = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                // The viewport renders into a non-sRGB target, so load
                // without sRGB conversion to keep image colors consistent
                // with body colors.
                texture = try? loader.newTexture(cgImage: image, options: [
                    .SRGB: false,
                    .textureUsage: MTLTextureUsage.shaderRead.rawValue,
                    .textureStorageMode: MTLStorageMode.shared.rawValue,
                ])
            }
            cache[quad.id] = Entry(revision: quad.revision, texture: texture)
        }
        cache = cache.filter { liveIDs.contains($0.key) }
    }

    func texture(for id: UUID) -> MTLTexture? {
        cache[id]?.texture
    }

    /// Live entries — test hook for revision/eviction behavior.
    var entryCount: Int { cache.count }
}


/// Albedo textures for imported bodies — the body-side twin of
/// `ImageQuadTextureCache`, keyed by body id and refreshed when the
/// material's `textureRevision` moves. A body without texture data (every
/// modelled body) never enters the cache.
final class BodyTextureCache {
    private struct Entry {
        let revision: UInt64
        let texture: MTLTexture?
    }

    private var cache: [BodyID: Entry] = [:]
    private var loader: MTKTextureLoader?

    func sync(bodies: [BodyDrawable], device: MTLDevice) {
        var liveIDs = Set<BodyID>()
        for body in bodies {
            guard let material = body.material, let data = material.textureData else { continue }
            liveIDs.insert(body.id)
            if let existing = cache[body.id], existing.revision == material.textureRevision {
                continue
            }
            let loader = self.loader ?? MTKTextureLoader(device: device)
            self.loader = loader
            var texture: MTLTexture?
            if let source = CGImageSourceCreateWithData(data as CFData, nil),
               let image = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                texture = try? loader.newTexture(cgImage: image, options: [
                    .SRGB: false,
                    .textureUsage: MTLTextureUsage.shaderRead.rawValue,
                    .textureStorageMode: MTLStorageMode.shared.rawValue,
                    .generateMipmaps: true,
                ])
            }
            cache[body.id] = Entry(revision: material.textureRevision, texture: texture)
        }
        cache = cache.filter { liveIDs.contains($0.key) }
    }

    func texture(for id: BodyID) -> MTLTexture? {
        cache[id]?.texture
    }

    var entryCount: Int { cache.count }
}

/// Pictures by `ImageFingerprint` — a face material's projected image
/// (spec §14 texture mapping), shared by every patch that shows it; mipmapped,
/// since a picture tiled small across a part is minified.
final class FingerprintTextureCache {
    private var cache: [UInt64: MTLTexture?] = [:]
    private var loader: MTKTextureLoader?

    func sync(images: [(fingerprint: UInt64, data: Data)], device: MTLDevice) {
        var live = Set<UInt64>()
        for image in images {
            live.insert(image.fingerprint)
            guard cache[image.fingerprint] == nil else { continue }
            let loader = self.loader ?? MTKTextureLoader(device: device)
            self.loader = loader
            var texture: MTLTexture?
            if let source = CGImageSourceCreateWithData(image.data as CFData, nil),
               let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                texture = try? loader.newTexture(cgImage: cgImage, options: [
                    .SRGB: false,
                    .textureUsage: MTLTextureUsage.shaderRead.rawValue,
                    .textureStorageMode: MTLStorageMode.shared.rawValue,
                    .generateMipmaps: true,
                ])
            }
            cache[image.fingerprint] = .some(texture)
        }
        cache = cache.filter { live.contains($0.key) }
    }

    func texture(for fingerprint: UInt64) -> MTLTexture? { cache[fingerprint] ?? nil }
}
