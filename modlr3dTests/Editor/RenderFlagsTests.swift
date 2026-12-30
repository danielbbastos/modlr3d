//
//  RenderFlagsTests.swift
//  modlr3dTests
//
//  Phase B render-pipeline depth: uniform struct layout guards, ViewportScene
//  flag defaults (which must preserve the pre-mode output), section-plane
//  math, and image-quad texture cache revision invalidation.
//

import XCTest
import Metal
import simd
import UIKit
import Euclid
@testable import modlr3d

@MainActor
final class RenderFlagsTests: XCTestCase {

    // MARK: - Uniform struct layout (Swift ↔ MSL shared via ShaderTypes.h)

    func testFrameUniformsStride() {
        // 1 float4x4 (64) + 12 float4 (192) + 4 floats (16) = 272,
        // rounded to the imported C struct's 16-byte tail alignment (288),
        // + keyLightColor float4 (16, Visualization) = 304.
        // MSL compiles the same header, so a drift here means the GPU reads
        // garbage — update both sides together.
        XCTAssertEqual(MemoryLayout<FrameUniforms>.stride, 304)
        XCTAssertEqual(MemoryLayout<FrameUniforms>.stride % 16, 0)
    }

    func testBodyUniformsStride() {
        // float4x4 (64) + float4 (16) + uint + 3 floats (16) + emission
        // float + pad (16) = 112, plus flipNormal (the carve's hole walls),
        // which pads the struct out to the next 16 (128).
        XCTAssertEqual(MemoryLayout<BodyUniforms>.stride, 128)
        XCTAssertEqual(MemoryLayout<BodyUniforms>.stride % 16, 0)
    }

    func testUniformDefaultsPreserveLegacyShading() {
        // Zero-initialized C structs are the defaults the renderer relies on:
        // clip off, legacy highlight (roughness 0), dielectric (metallic 0).
        let frame = FrameUniforms()
        XCTAssertEqual(frame.clipEnabled, 0)
        XCTAssertEqual(frame.clipPlane, SIMD4<Float>.zero)

        let body = BodyUniforms()
        XCTAssertEqual(body.metallic, 0)
        XCTAssertEqual(body.roughness, 0)
    }

    // MARK: - ViewportScene flag defaults (today's output must be unchanged)

    func testSceneDefaultsMatchLegacyRendering() {
        let scene = ViewportScene()
        XCTAssertNil(scene.sectionPlane)
        XCTAssertEqual(scene.displayMode, .shaded)
        XCTAssertFalse(scene.showHiddenEdges)
        XCTAssertTrue(scene.imageQuads.isEmpty)
        XCTAssertFalse(scene.groundShadow)
    }

    func testBodyDrawableDefaultsHaveNoMaterial() {
        let drawable = BodyDrawable(
            id: BodyID(),
            renderMesh: RenderMesh(positions: [], normals: [], indices: []),
            edges: nil,
            meshRevision: 1,
            modelMatrix: matrix_identity_float4x4,
            baseColor: SIMD4(1, 1, 1, 1)
        )
        XCTAssertNil(drawable.material)
        XCTAssertEqual(drawable.selectionState, 0)
        XCTAssertFalse(drawable.isTranslucent)
    }

    // MARK: - Section plane math

    func testSectionClipVectorKeepsNormalSide() {
        let section = SectionPlaneState(
            point: SIMD3(0, 2, 0),
            normal: SIMD3(0, 3, 0) // non-unit on purpose
        )
        let plane = section.clipVector
        // Unit normal.
        XCTAssertEqual(simd_length(SIMD3(plane.x, plane.y, plane.z)), 1, accuracy: 1e-6)
        // Point on the plane evaluates to 0.
        XCTAssertEqual(simd_dot(SIMD3<Float>(0, 2, 0), SIMD3(plane.x, plane.y, plane.z)) + plane.w,
                       0, accuracy: 1e-6)
        // The side the normal points to is kept (positive), the other clipped.
        let above = simd_dot(SIMD3<Float>(5, 3, -1), SIMD3(plane.x, plane.y, plane.z)) + plane.w
        let below = simd_dot(SIMD3<Float>(5, 1, -1), SIMD3(plane.x, plane.y, plane.z)) + plane.w
        XCTAssertGreaterThan(above, 0)
        XCTAssertLessThan(below, 0)
    }

    func testSectionClipVectorDegenerateNormalIsZero() {
        let section = SectionPlaneState(point: SIMD3(1, 2, 3), normal: .zero)
        XCTAssertEqual(section.clipVector, .zero)
    }

    // MARK: - Image quad texture cache

    private func makePNGData(side: CGFloat = 4) -> Data {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side))
        return renderer.pngData { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        }
    }

    private func makeQuad(id: UUID, data: Data, revision: UInt64) -> ImageQuadDrawable {
        ImageQuadDrawable(
            id: id,
            origin: .zero,
            xAxis: SIMD3(1, 0, 0),
            yAxis: SIMD3(0, 0, -1),
            width: 10,
            height: 10,
            opacity: 0.8,
            textureData: data,
            textureRevision: revision
        )
    }

    func testTextureCacheRevisionInvalidation() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal unavailable")
        }
        let cache = ImageQuadTextureCache()
        let id = UUID()
        let png = makePNGData()

        cache.sync(quads: [makeQuad(id: id, data: png, revision: 1)], device: device)
        let first = cache.texture(for: id)
        XCTAssertNotNil(first)
        XCTAssertEqual(cache.entryCount, 1)

        // Same revision: the decoded texture is reused, not re-created.
        cache.sync(quads: [makeQuad(id: id, data: png, revision: 1)], device: device)
        XCTAssertTrue(cache.texture(for: id) === first)

        // Bumped revision: the texture is re-decoded.
        cache.sync(quads: [makeQuad(id: id, data: png, revision: 2)], device: device)
        let second = cache.texture(for: id)
        XCTAssertNotNil(second)
        XCTAssertFalse(second === first)

        // Removed quad: the entry is evicted.
        cache.sync(quads: [], device: device)
        XCTAssertEqual(cache.entryCount, 0)
        XCTAssertNil(cache.texture(for: id))
    }

    func testTextureCacheToleratesUndecodableData() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal unavailable")
        }
        let cache = ImageQuadTextureCache()
        let id = UUID()
        cache.sync(quads: [makeQuad(id: id, data: Data([0x00, 0x01]), revision: 1)],
                   device: device)
        // The failed decode is cached (no retry storm) and returns nil.
        XCTAssertEqual(cache.entryCount, 1)
        XCTAssertNil(cache.texture(for: id))
    }

    // MARK: - Offscreen render smoke tests (thumbnail path honors the flags)

    /// Shared across tests and deliberately never deallocated: tearing down a
    /// MainActor-isolated class inside XCTest currently trips a Swift-runtime
    /// malloc fault in swift_task_deinitOnExecutorImpl (same issue that made
    /// ImageQuadTextureCache nonisolated).
    private static var sharedRenderer: Renderer?

    /// A renderer looking at one 4×4×4 cube sitting on the ground plane.
    private func makeCubeRenderer() throws -> Renderer {
        if let renderer = Self.sharedRenderer {
            return renderer
        }
        guard let context = RenderContext() else {
            throw XCTSkip("Metal unavailable")
        }
        let body = Body(
            name: "Cube",
            euclidMesh: .primitive(.box(width: 4, depth: 4, height: 4)),
            revision: 1
        )
        let renderer = Renderer(context: context)
        var scene = ViewportScene()
        scene.bodies = [BodyDrawable(
            id: body.id,
            renderMesh: body.render,
            edges: body.edges,
            meshRevision: body.meshRevision,
            modelMatrix: matrix_identity_float4x4,
            baseColor: SIMD4(0.72, 0.75, 0.79, 1)
        )]
        renderer.scene = scene
        if let bounds = renderer.scene.worldBounds {
            renderer.camera.fit(boundsMin: bounds.min, boundsMax: bounds.max)
        }
        Self.sharedRenderer = renderer
        return renderer
    }

    private static var edgeRenderer: Renderer?

    /// Visible body edges are drawn as quads `edgeStrokeWidthPixels` wide,
    /// not 1px lines: a box seen straight down shows its top edges wider
    /// than a hairline.
    func testVisibleBodyEdgesAreThick() throws {
        let renderer: Renderer
        if let existing = Self.edgeRenderer {
            renderer = existing
        } else {
            guard let context = RenderContext() else { throw XCTSkip("Metal unavailable") }
            renderer = Renderer(context: context)
            Self.edgeRenderer = renderer
        }
        let body = Body(name: "Cube", euclidMesh: .primitive(.box(width: 4, depth: 4, height: 4)),
                        revision: 1)
        var scene = ViewportScene()
        scene.bodies = [BodyDrawable(
            id: body.id, renderMesh: body.render, edges: body.edges,
            meshRevision: body.meshRevision, modelMatrix: matrix_identity_float4x4,
            baseColor: SIMD4(0.9, 0.9, 0.9, 1))]
        renderer.scene = scene
        var camera = TurntableCamera()
        camera.target = SIMD3(0, 4, 0)
        camera.distance = 20
        camera.azimuth = 0
        camera.elevation = .pi / 2
        camera.projection = .orthographic
        renderer.camera = camera

        let side = 200
        let png = try XCTUnwrap(renderer.makeThumbnailPNG(
            width: side, height: side, transparentBackground: false, showGrid: false))
        let cg = try XCTUnwrap(UIImage(data: png)?.cgImage)
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress, width: side, height: side, bitsPerComponent: 8,
                bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        XCTAssertTrue(drawn)
        // Ink across the −x edge on the middle row (left half), summed as
        // coverage: a line rarely starts on a pixel boundary, so counting
        // dark pixels would depend on where it lands.
        let row = side / 2
        let lum = (0..<(side / 2)).map { x -> Double in
            let i = (row * side + x) * 4
            return Double(Int(pixels[i]) + Int(pixels[i + 1]) + Int(pixels[i + 2])) / 3
        }
        let darkest = try XCTUnwrap(lum.indices.min { lum[$0] < lum[$1] })
        let window = (darkest - 5)...(darkest + 5)
        XCTAssertTrue(lum.indices.contains(window.lowerBound) && lum.indices.contains(window.upperBound))
        let ink = 255 * 0.15   // the edge colour's grey
        let width = window.reduce(0.0) { sum, x in
            let surround = x < darkest ? lum[window.lowerBound] : lum[window.upperBound]
            return sum + max(0, (surround - lum[x]) / (surround - ink))
        }
        XCTAssertEqual(width, Double(Renderer.edgeStrokeWidthPixels), accuracy: 0.5)
    }

    /// A picked point's dot shows on a body and is hidden behind it.
    func testPointDotsAreHiddenBehindABody() throws {
        let renderer = try makeCubeRenderer()
        renderer.viewHeightPoints = 120
        let before = renderer.scene
        defer { renderer.scene = before; renderer.viewHeightPoints = 0 }
        let bounds = try XCTUnwrap(before.worldBounds)
        let middle = SIMD3<Double>((bounds.min + bounds.max) / 2)
        let side = SIMD3<Double>(renderer.camera.side), reach = Double(simd_length(bounds.max - bounds.min))
        func png(_ markers: [PointMarker]) -> Data? {
            renderer.scene.pointMarkers = markers
            return renderer.makeThumbnailPNG(width: 160, height: 120)
        }
        let plain = try XCTUnwrap(png([]))
        XCTAssertNotEqual(png([PointMarker(position: middle + side * reach, style: .active)]), plain)
        XCTAssertEqual(png([PointMarker(position: middle - side * reach, style: .active)]), plain)
    }

    /// A `showsThrough` dot behind a body renders faintly instead of vanishing.
    func testShowsThroughPointDotsAreVisibleBehindABody() throws {
        let renderer = try makeCubeRenderer()
        renderer.viewHeightPoints = 120
        let before = renderer.scene
        defer { renderer.scene = before; renderer.viewHeightPoints = 0 }
        let bounds = try XCTUnwrap(before.worldBounds)
        let middle = SIMD3<Double>((bounds.min + bounds.max) / 2)
        let side = SIMD3<Double>(renderer.camera.side), reach = Double(simd_length(bounds.max - bounds.min))
        func png(_ markers: [PointMarker]) -> Data? {
            renderer.scene.pointMarkers = markers
            return renderer.makeThumbnailPNG(width: 160, height: 120)
        }
        let plain = try XCTUnwrap(png([]))
        let front = try XCTUnwrap(png([PointMarker(position: middle + side * reach, style: .hint, showsThrough: true)]))
        let back = try XCTUnwrap(png([PointMarker(position: middle - side * reach, style: .hint, showsThrough: true)]))
        XCTAssertNotEqual(back, plain, "showsThrough dot behind a body should still draw")
        XCTAssertNotEqual(back, front, "occluded showsThrough dot should differ from front dot")
    }

    func testDisplayModesAndFlagsChangeOffscreenOutput() throws {
        let renderer = try makeCubeRenderer()

        func png(_ mutate: (inout ViewportScene) -> Void) -> Data? {
            var scene = renderer.scene
            mutate(&scene)
            let before = renderer.scene
            renderer.scene = scene
            defer { renderer.scene = before }
            return renderer.makeThumbnailPNG(width: 160, height: 120)
        }

        guard let shaded = png({ _ in }) else {
            return XCTFail("shaded render failed")
        }
        // Every non-default flag must change the offscreen capture — this is
        // the screenshot/thumbnail path, so it proves item 5 end to end.
        let variants: [(String, Data?)] = [
            ("shadedNoEdges", png { $0.displayMode = .shadedNoEdges }),
            ("wireframe", png { $0.displayMode = .wireframe }),
            ("xray", png { $0.displayMode = .xray }),
            ("hiddenEdges", png { $0.showHiddenEdges = true }),
            ("groundShadow", png { $0.groundShadow = true }),
            ("section", png {
                $0.sectionPlane = SectionPlaneState(
                    point: SIMD3(0, 2, 0), normal: SIMD3(0, -1, 0)
                )
            }),
        ]
        for (name, data) in variants {
            guard let data else {
                XCTFail("\(name) render failed"); continue
            }
            XCTAssertNotEqual(data, shaded, "\(name) should alter the capture")
        }

        // A DISABLED section plane must leave the default output untouched.
        let disabledSection = png {
            $0.sectionPlane = SectionPlaneState(
                point: SIMD3(0, 2, 0), normal: SIMD3(0, -1, 0), enabled: false
            )
        }
        XCTAssertEqual(disabledSection, shaded)
    }

    func testImageQuadRendersIntoOffscreenCapture() throws {
        let renderer = try makeCubeRenderer()
        guard let plain = renderer.makeThumbnailPNG(width: 160, height: 120) else {
            return XCTFail("baseline render failed")
        }
        var scene = renderer.scene
        scene.imageQuads = [ImageQuadDrawable(
            id: UUID(),
            origin: SIMD3(0, 2, 0),
            xAxis: SIMD3(1, 0, 0),
            yAxis: SIMD3(0, 1, 0),
            width: 12,
            height: 12,
            opacity: 1,
            textureData: makePNGData(side: 8),
            textureRevision: 1
        )]
        let before = renderer.scene
        renderer.scene = scene
        defer { renderer.scene = before }
        let withQuad = renderer.makeThumbnailPNG(width: 160, height: 120)
        XCTAssertNotNil(withQuad)
        XCTAssertNotEqual(withQuad, plain, "textured quad should be visible")
    }
}
