//
//  CarveRenderTests.swift
//  modlr3dTests
//
//  The renderer's carve (`BodyDrawable.carvedBy`) end to end, offscreen:
//  a body with a closed slab carved out of it shows the hole's walls, not
//  the body's front faces and not the background.
//

import XCTest
import simd
import UIKit
@testable import modlr3d

final class CarveRenderTests: XCTestCase {
    /// Never deallocated (see `RenderFlagsTests.sharedRenderer`).
    private static var sharedRenderer: Renderer?

    private func renderer() throws -> Renderer {
        if let renderer = Self.sharedRenderer { return renderer }
        guard let context = RenderContext() else { throw XCTSkip("Metal unavailable") }
        let renderer = Renderer(context: context)
        Self.sharedRenderer = renderer
        return renderer
    }

    private func box(from lo: SIMD3<Float>, to hi: SIMD3<Float>) -> RenderMesh {
        let body = Body(name: "b", euclidMesh: .primitive(.box(width: 1, depth: 1, height: 1)), revision: 1)
        var mesh = body.render
        let bounds = (min: mesh.positions.reduce(SIMD3<Float>(repeating: .infinity), simd_min),
                      max: mesh.positions.reduce(SIMD3<Float>(repeating: -.infinity), simd_max))
        mesh.positions = mesh.positions.map { p in
            let t = (p - bounds.min) / (bounds.max - bounds.min)
            return lo + t * (hi - lo)
        }
        return mesh
    }

    private struct Image {
        let width: Int, height: Int
        let rgba: [UInt8]
        func pixel(_ x: Int, _ y: Int) -> SIMD3<Int> {
            let i = (y * width + x) * 4
            return SIMD3(Int(rgba[i]), Int(rgba[i + 1]), Int(rgba[i + 2]))
        }
    }

    private func decode(_ png: Data) throws -> Image {
        let cg = try XCTUnwrap(UIImage(data: png)?.cgImage)
        var data = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
        let ctx = try XCTUnwrap(CGContext(
            data: &data, width: cg.width, height: cg.height, bitsPerComponent: 8,
            bytesPerRow: cg.width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        return Image(width: cg.width, height: cg.height, rgba: data)
    }

    /// A 4 mm cube with a pocket in its top face, viewed from above and the
    /// front. The pocket cutter is the box x,z in [-1, 1], y in [2, 4.01]
    /// (padded above the top face).
    func testCarvedPocketShowsItsWallsAndMatchesTheUncarvedBodyElsewhere() throws {
        let renderer = try renderer()
        let cube = box(from: SIMD3(-2, 0, -2), to: SIMD3(2, 4, 2))
        let cutter = box(from: SIMD3(-1, 2, -1), to: SIMD3(1, 4.01, 1))
        let cubeID = BodyID(), cutterID = BodyID()
        func drawables(carved: Bool) -> [BodyDrawable] {
            var body = BodyDrawable(id: cubeID, renderMesh: cube, edges: nil, meshRevision: 1,
                                    modelMatrix: matrix_identity_float4x4,
                                    baseColor: SIMD4(0.72, 0.75, 0.79, 1))
            guard carved else { return [body] }
            body.carvedBy = cutterID
            // The slab rides along as the (invisible here) ghost it is in the editor.
            let slab = BodyDrawable(id: cutterID, renderMesh: cutter, edges: nil, meshRevision: 1,
                                    modelMatrix: matrix_identity_float4x4,
                                    baseColor: SIMD4(0.72, 0.75, 0.79, 1),
                                    isTranslucent: true, isGhost: true)
            return [body, slab]
        }
        // The renderer is shared across this class's tests: put its camera
        // and scene back afterwards.
        let savedCamera = renderer.camera, savedScene = renderer.scene
        defer { renderer.camera = savedCamera; renderer.scene = savedScene }
        renderer.camera.target = SIMD3(0, 2, 0)
        renderer.camera.distance = 14
        renderer.camera.azimuth = .pi / 5
        renderer.camera.elevation = .pi / 3

        func render(_ carved: Bool, _ mutate: (inout ViewportScene) -> Void = { _ in }) throws -> Image {
            var scene = ViewportScene()
            scene.bodies = drawables(carved: carved)
            mutate(&scene)
            renderer.scene = scene
            let png = try XCTUnwrap(renderer.makeThumbnailPNG(width: 320, height: 240, showGrid: false))
            return try decode(png)
        }
        let plain = try render(false)
        let carved = try render(true)
        let background = SIMD3<Int>(237, 240, 245) // the clear colour, approximately
        func isBackground(_ p: SIMD3<Int>) -> Bool { abs(p.x - background.x) + abs(p.y - background.y) + abs(p.z - background.z) < 12 }

        // The pocket (the middle of the top face) now shows a wall or floor:
        // a body colour that differs from the intact top face, not the
        // background and not the top face.
        let pocket = carved.pixel(150, 92)
        XCTAssertFalse(isBackground(pocket), "the pocket must not show the background")
        XCTAssertNotEqual(pocket, plain.pixel(150, 92), "the pocket must not show the top face")
        // The rim of the top face and the body's sides are untouched.
        XCTAssertEqual(carved.pixel(108, 100), plain.pixel(108, 100))
        XCTAssertEqual(carved.pixel(120, 150), plain.pixel(120, 150))
        XCTAssertEqual(carved.pixel(200, 140), plain.pixel(200, 140))
        // The silhouette never changes: only interior pixels differ.
        var silhouetteChanges = 0, changed = 0
        for y in 0..<plain.height { for x in 0..<plain.width {
            if isBackground(plain.pixel(x, y)) != isBackground(carved.pixel(x, y)) { silhouetteChanges += 1 }
            if plain.pixel(x, y) != carved.pixel(x, y) { changed += 1 }
        } }
        XCTAssertEqual(silhouetteChanges, 0)
        XCTAssertGreaterThan(changed, 300)

        // Other display modes and a section view fall back without breaking.
        XCTAssertNotNil(try? render(true) { $0.displayMode = .xray })
        XCTAssertNotNil(try? render(true) { $0.displayMode = .wireframe })
        XCTAssertNotNil(try? render(true) {
            $0.sectionPlane = SectionPlaneState(point: SIMD3(0, 3, 0), normal: SIMD3(0, -1, 0))
        })
    }

    /// A 4 mm cube whose top is pushed in 1 mm (flush carve): the slab's edges
    /// draw the new rim, and the cube's own top rim, inside the removed slab,
    /// draws nothing.
    func testCarvedBodyDrawsTheResultsRimAndHidesTheRemovedOldRim() throws {
        let renderer = try renderer()
        let cube = box(from: SIMD3(-2, 0, -2), to: SIMD3(2, 4, 2))
        let cutter = box(from: SIMD3(-2.01, 3, -2.01), to: SIMD3(2.01, 4.01, 2.01))
        let corners = (0..<8).map { SIMD3<Float>($0 & 1 == 0 ? -2 : 2, $0 & 2 == 0 ? 0 : 4, $0 & 4 == 0 ? -2 : 2) }
        var cubeEdges: [SIMD3<Float>] = []
        for a in 0..<8 { for bit in [1, 2, 4] where a & bit == 0 { cubeEdges += [corners[a], corners[a | bit]] } }
        func rim(_ y: Float, _ h: Float) -> [SIMD3<Float>] {
            let c = [SIMD3<Float>(-h, y, -h), SIMD3(h, y, -h), SIMD3(h, y, h), SIMD3(-h, y, h)]
            return (0..<4).flatMap { [c[$0], c[($0 + 1) % 4]] }
        }
        let cubeID = BodyID(), cutterID = BodyID()
        var body = BodyDrawable(id: cubeID, renderMesh: cube, edges: FeatureEdgeSet(segments: cubeEdges),
                                meshRevision: 1, modelMatrix: matrix_identity_float4x4,
                                baseColor: SIMD4(0.72, 0.75, 0.79, 1))
        let plain = body
        body.carvedBy = cutterID
        let slab = BodyDrawable(id: cutterID, renderMesh: cutter, edges: FeatureEdgeSet(segments: rim(3, 2.01)),
                                meshRevision: 1, modelMatrix: matrix_identity_float4x4,
                                baseColor: SIMD4(0.72, 0.75, 0.79, 1),
                                isTranslucent: true, isGhost: true, isApproxSlab: true)

        let savedCamera = renderer.camera, savedScene = renderer.scene
        defer { renderer.camera = savedCamera; renderer.scene = savedScene }
        renderer.camera.target = SIMD3(0, 2, 0)
        renderer.camera.distance = 14
        renderer.camera.azimuth = .pi / 5
        renderer.camera.elevation = .pi / 3
        let (width, height) = (320, 240)
        let viewProjection = renderer.camera.viewProjection(aspect: Float(width) / Float(height))

        func render(_ drawables: [BodyDrawable]) throws -> Image {
            var scene = ViewportScene()
            scene.bodies = drawables
            renderer.scene = scene
            let png = try XCTUnwrap(renderer.makeThumbnailPNG(width: width, height: height, showGrid: false))
            return try decode(png)
        }
        /// Edge-dark pixels within 2 px of the world point.
        func dark(_ image: Image, near p: SIMD3<Float>) -> Int {
            let clip = viewProjection * SIMD4(p, 1)
            let x = Int(((clip.x / clip.w) * 0.5 + 0.5) * Float(width))
            let y = Int((1 - ((clip.y / clip.w) * 0.5 + 0.5)) * Float(height))
            var count = 0
            for dy in -2...2 { for dx in -2...2 {
                let q = image.pixel(min(max(x + dx, 0), width - 1), min(max(y + dy, 0), height - 1))
                if q.x + q.y + q.z < 330 { count += 1 }
            } }
            return count
        }
        let oldRim: [SIMD3<Float>] = [SIMD3(0, 4, 2), SIMD3(2, 4, 0), SIMD3(0, 4, -2), SIMD3(-2, 4, 0)]
        let newRim: [SIMD3<Float>] = [SIMD3(0, 3, 2.01), SIMD3(2.01, 3, 0), SIMD3(0, 3, -2.01), SIMD3(-2.01, 3, 0)]

        let uncarved = try render([plain])
        let visibleOld = oldRim.filter { dark(uncarved, near: $0) > 0 }
        XCTAssertGreaterThanOrEqual(visibleOld.count, 2, "sanity: the uncarved cube shows its top rim")

        let carved = try render([body, slab])
        for p in visibleOld {
            XCTAssertEqual(dark(carved, near: p), 0, "removed old rim at \(p) must not draw")
        }
        XCTAssertGreaterThanOrEqual(newRim.filter { dark(carved, near: $0) > 0 }.count, 2,
                                    "the new rim draws from the slab's edges")
    }
}
