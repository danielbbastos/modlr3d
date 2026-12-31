//
//  Renderer.swift
//  modlr3d
//
//  Frame orchestration. Pass order in one encoder:
//  background → opaque bodies → feature edges → grid → translucent bodies.
//  (Sketch overlay and gizmo join in later build steps.)
//

import Foundation
import Metal
import MetalKit
import simd
import UIKit
import CoreGraphics

final class Renderer: NSObject, MTKViewDelegate {
    let context: RenderContext
    var camera = TurntableCamera()
    /// NDC shift of the on-screen image's centre — the phone palette's safe
    /// area (`ViewportSafeArea`). Set by the viewport coordinator, which picks
    /// and projects with this same value; offscreen captures stay centred.
    var centerOffset: SIMD2<Float> = .zero
    var scene = ViewportScene()

    private let cache = GPUResourceCache()

    /// The app is in dark mode (Settings ▸ Theme, or the system's): the
    /// viewport goes dark with it instead of staying light grey.
    var darkAppearance = false

    /// The modelling background, top and bottom of its gradient. Dark is
    /// near-flat #191919, a touch lighter at the top; light is the
    /// app's original pale grey.
    static func viewportBackground(dark: Bool) -> (top: SIMD4<Float>, bottom: SIMD4<Float>) {
        dark
            ? (SIMD4(0.118, 0.118, 0.125, 1), SIMD4(0.098, 0.098, 0.098, 1))
            : (SIMD4(0.94, 0.95, 0.97, 1), SIMD4(0.82, 0.84, 0.88, 1))
    }

    // Coplanar tie-break (#141, `CoplanarDepthRanks`): each opaque body's
    // rank, recomputed only when the bodies, their placement or the selection
    // change, and the mesh-local boxes it is computed from.
    private struct DepthRankInput: Equatable {
        var id: BodyID
        var revision: UInt64
        var matrix: simd_float4x4
        var selected: Bool
    }
    private var depthRankInputs: [DepthRankInput] = []
    private var depthRanks: [BodyID: Int] = [:]
    private var localBoxes: [BodyID: (revision: UInt64, min: SIMD3<Float>, max: SIMD3<Float>)] = [:]
    /// Depth-bias units (constant and slope) per rank — the step the decal
    /// and edge passes already use to win a surface.
    private static let coplanarBiasStep: Float = 2
    /// Face-material patches' vertex buffers, by patch key.
    private var patchBuffers: [String: (positions: MTLBuffer, normals: MTLBuffer, count: Int)] = [:]
    private let quadTextures = ImageQuadTextureCache()
    private let decalTextures = ImageQuadTextureCache()
    private let bodyTextures = BodyTextureCache()
    /// Face materials' projected pictures (the `.image` pattern).
    private let patchTextures = FingerprintTextureCache()
    /// Bound for the lit shader's picture when there is none to show: Metal
    /// wants every texture the function reads bound.
    private lazy var whiteTexture: MTLTexture? = {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
        descriptor.usage = .shaderRead
        guard let texture = context.device.makeTexture(descriptor: descriptor) else { return nil }
        var white: [UInt8] = [255, 255, 255, 255]
        texture.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &white, bytesPerRow: 4)
        return texture
    }()

    private func syncPatchTextures() {
        patchTextures.sync(images: scene.facePatches.compactMap { patch in
            patch.material.textureData.map { (patch.material.textureRevision, $0) }
        }, device: context.device)
    }
    private let gizmoRenderer = GizmoRenderer()
    #if DEBUG
    private var didMarkFirstDraw = false
    #endif
    private let orientationCubeRenderer = OrientationCubeRenderer()
    private var viewportSize = CGSize(width: 1, height: 1)

    /// Sketch stroke weight, in DRAWABLE PIXELS (`viewportSize` is the drawable,
    /// so this is already device pixels — ~3pt on a 2× display). Metal lines are
    /// 1px, which reads as a hairline; sketch strokes are chunky.
    static let sketchStrokeWidthPixels: Float = 6

    /// Visible body-edge weight, in drawable pixels: thick enough to read and
    /// to aim a pencil at, lighter than a sketch stroke (which covers about
    /// 3px: `vertex_thickLine` offsets by half its nominal width). Hidden
    /// edges stay 1px hairlines (overlapping translucent quads would dot
    /// their joints).
    static let edgeStrokeWidthPixels: Float = 2

    /// One gizmo unit as a fraction of the half view height. 0.24 drew the
    /// move gizmo about twice too big (owner, 2026-12-03); origin
    /// tiles share the unit and scale `originTileGizmoUnits` to stay put.
    /// Up 10 % (0.18 -> 0.198, 2026-12-24).
    static let gizmoViewFraction: Float = 0.198

    /// World-units-per-gizmo-unit for constant ~screen size, shared by
    /// rendering and hit-testing.
    func gizmoScale(origin: SIMD3<Float>) -> Float {
        simd_length(camera.position - origin) * tan(camera.fovY * 0.5) * Self.gizmoViewFraction
    }

    /// The view's height in screen points, for sizes given in points.
    var viewHeightPoints: Float = 0

    /// World units one screen point covers at `position`.
    private func worldPerPoint(at position: SIMD3<Float>) -> Float {
        guard viewHeightPoints > 0 else { return 0 }
        let depth = camera.projection == .orthographic
            ? camera.distance : max(simd_dot(camera.position - position, camera.side), 0)
        return 2 * depth * tan(camera.fovY * 0.5) / viewHeightPoints
    }

    init(context: RenderContext) {
        self.context = context
        super.init()
    }

    /// Called when the viewport is laid out or resized (rotation, split view).
    /// The coordinator uses it to re-publish the camera, since every SwiftUI
    /// overlay that projects world points is sized off this view.
    var viewportSizeChanged: (() -> Void)?

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        if size.width > 0, size.height > 0 {
            viewportSize = size
            viewportSizeChanged?()
            // Rendering is paused/on-demand. Rotation can otherwise stretch
            // the previous drawable while SwiftUI markers already project
            // against the new bounds, until an unrelated scene action redraws.
            view.setNeedsDisplay()
        }
    }

    func draw(in view: MTKView) {
        #if DEBUG
        if !didMarkFirstDraw { didMarkFirstDraw = true; OpenTiming.mark("first draw") }
        #endif
        guard
            let descriptor = view.currentRenderPassDescriptor,
            let commandBuffer = context.commandQueue.makeCommandBuffer()
        else { return }

        // Every frame ends in a second overlay pass (cleared depth): the
        // orientation cube always, plus gizmo/pull arrow/plane pickers when
        // present. Keep the MSAA color texture and resolve at the end.
        let msaaColor = descriptor.colorAttachments[0].texture
        let resolveTarget = descriptor.colorAttachments[0].resolveTexture
        // A pass with a resolveTexture attached must use a resolving store
        // action (Metal validation asserts otherwise) — detach it here and
        // resolve in the overlay pass instead.
        descriptor.colorAttachments[0].resolveTexture = nil
        descriptor.colorAttachments[0].storeAction = .store
        descriptor.depthAttachment.storeAction = .dontCare
        descriptor.stencilAttachment.storeAction = .dontCare

        cache.sync(with: scene, device: context.device)
        quadTextures.sync(quads: scene.imageQuads, device: context.device)
        bodyTextures.sync(bodies: scene.bodies, device: context.device)
        syncPatchTextures()

        viewHeightPoints = Float(view.bounds.height)
        var frame = makeFrameUniforms()
        if let target = descriptor.colorAttachments[0].texture,
           var blur = depthOfFieldUniforms(frame, width: target.width, height: target.height),
           let targets = liveDepthOfFieldTargets(width: target.width, height: target.height) {
            // Depth of field: the scene into textures of its own, then blurred
            // onto the screen.
            guard encodeScene(into: targets, clearColor: descriptor.colorAttachments[0].clearColor,
                              commandBuffer: commandBuffer, frame: &frame),
                  let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else { return }
            encodeDepthOfField(encoder: encoder, from: targets, uniforms: &blur)
            encoder.endEncoding()
        } else {
            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else {
                return
            }
            encodeScene(encoder: encoder, frame: &frame)
            encoder.endEncoding()
        }

        // Overlays are never sectioned (they use the unclipped flat-color
        // fragment shader, but keep the uniforms honest too).
        frame.clipEnabled = 0

        // 6. Overlay pass: depth cleared so overlays draw on top.
        if let msaaColor {
            let overlay = MTLRenderPassDescriptor()
            overlay.colorAttachments[0].texture = msaaColor
            overlay.colorAttachments[0].loadAction = .load
            if let resolveTarget {
                overlay.colorAttachments[0].resolveTexture = resolveTarget
                overlay.colorAttachments[0].storeAction = .multisampleResolve
            } else {
                overlay.colorAttachments[0].storeAction = .store
            }
            RenderContext.attachDepthStencil(overlay, texture: descriptor.depthAttachment.texture,
                                             storeDepth: .dontCare)

            if let overlayEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: overlay) {
                gizmoRenderer.prepare(device: context.device)
                if var gizmo = scene.gizmo {
                    gizmo.scale = gizmoScale(origin: gizmo.origin)
                    gizmoRenderer.draw(
                        encoder: overlayEncoder,
                        pipelines: context.pipelines,
                        frame: &frame,
                        gizmo: gizmo
                    )
                }
                if !scene.planePickers.isEmpty {
                    // Origin tiles keep a constant on-screen size and stay in
                    // the octant locked when the tool activated (falling back
                    // to the current camera side if unlocked).
                    let side = scene.originPlaneSide ?? SIMD3<Double>(camera.side)
                    let tiles = scene.planePickers.map { tile -> PlanePickerTile in
                        guard tile.screenProportional else { return tile }
                        let o = tile.plane.origin
                        let origin = SIMD3<Float>(Float(o.x), Float(o.y), Float(o.z))
                        return tile.resolved(gizmoUnit: Double(gizmoScale(origin: origin)), side: side)
                    }
                    gizmoRenderer.drawPlaneTiles(
                        encoder: overlayEncoder,
                        pipelines: context.pipelines,
                        frame: &frame,
                        tiles: tiles
                    )
                }
                drawPointMarkers(onTop: true, encoder: overlayEncoder, frame: &frame)
                // The pull handle is drawn as an always-on-top SwiftUI SF Symbol
                // overlay (ExtrudeGizmoOverlay), not in the 3D pass — so it stays
                // visible when the cap dips below/behind a surface. `scene.pullArrow`
                // is still populated for the geometric grab hit-test.
                // Orientation cube (spec §7.2), always on. Layout math is in
                // points so its NDC placement matches tap hit-testing.
                orientationCubeRenderer.prepare(device: context.device)
                orientationCubeRenderer.draw(
                    encoder: overlayEncoder,
                    pipelines: context.pipelines,
                    camera: camera,
                    viewSize: view.bounds.size,
                    dark: darkAppearance
                )
                overlayEncoder.endEncoding()
            }
        }

        if let drawable = view.currentDrawable {
            // When this frame reaches the screen (diagnostics, off by default).
            // The simulator's SDK has no presented time to ask for.
            #if !targetEnvironment(simulator)
            if InteractionLatencyRecorder.isOn {
                drawable.addPresentedHandler { shown in
                    let time = shown.presentedTime
                    Task { @MainActor in InteractionLatencyRecorder.shared.framePresented(at: time) }
                }
            }
            #endif
            commandBuffer.present(drawable)
        }
        commandBuffer.commit()
    }

    /// Everything except the gizmo overlay — shared by live drawing and
    /// offscreen thumbnail/screenshot capture. `drawBackground`/`drawGrid`
    /// support screenshot options (transparent background, grid off).
    private func encodeScene(
        encoder: MTLRenderCommandEncoder,
        frame: inout FrameUniforms,
        drawBackground: Bool = true,
        drawGrid: Bool = true
    ) {
        let pipelines = context.pipelines
        let mode = scene.displayMode

        // 1. Background gradient
        if drawBackground {
            encoder.setRenderPipelineState(pipelines.background)
            encoder.setDepthStencilState(pipelines.depthIgnore)
            encoder.setFragmentBytes(&frame, length: MemoryLayout<FrameUniforms>.stride,
                                     index: Int(BufferIndexFrameUniforms.rawValue))
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }

        // Frame uniforms for both stages up front; the fragment binding feeds
        // the section clip test in the edge/fill/sketch shaders.
        encoder.setVertexBytes(&frame, length: MemoryLayout<FrameUniforms>.stride,
                               index: Int(BufferIndexFrameUniforms.rawValue))
        encoder.setFragmentBytes(&frame, length: MemoryLayout<FrameUniforms>.stride,
                                 index: Int(BufferIndexFrameUniforms.rawValue))

        // 1b. Ground blob shadows, before any body fragments land.
        if scene.groundShadow {
            drawGroundShadows(encoder: encoder)
        }

        // Face-material buffers of patches no longer in the scene go.
        if !patchBuffers.isEmpty {
            let live = Set(scene.facePatches.map(\.key))
            patchBuffers = patchBuffers.filter { live.contains($0.key) }
        }

        refreshDepthRanks()

        // 2. Opaque bodies. Wireframe swaps the fill for a depth-only prepass
        // so hidden lines stay hidden; x-ray defers every body to the
        // translucent pass (6).
        switch mode {
        case .shaded, .shadedNoEdges:
            encoder.setDepthStencilState(pipelines.depthReadWrite)
            for drawable in scene.bodies where !drawable.isSeeThrough {
                drawBody(drawable, encoder: encoder, pipeline: pipelines.lit)
            }
            drawFacePatches(seeThrough: false, encoder: encoder, pipeline: pipelines.lit)
            drawDecals(encoder: encoder)
        case .wireframe:
            encoder.setDepthStencilState(pipelines.depthReadWrite)
            for drawable in scene.bodies where !drawable.isSeeThrough {
                drawBody(drawable, encoder: encoder, pipeline: pipelines.depthOnly)
            }
            drawFacePatches(seeThrough: false, encoder: encoder, pipeline: pipelines.depthOnly)
        case .xray:
            break
        }

        // 3. Feature edges (+ optional hidden-edge pass, reversed depth test).
        // Visualization shows the surfaces alone.
        if mode != .shadedNoEdges, scene.visualization == nil {
            encoder.setDepthStencilState(pipelines.depthReadOnly)
            func edged(_ drawable: BodyDrawable) -> Bool { !drawable.isTranslucent }
            for drawable in scene.bodies where edged(drawable) {
                encoder.setDepthStencilState(pipelines.depthReadOnly)
                drawEdges(drawable, encoder: encoder, thick: true)
            }
            let sceneHidden = scene.showHiddenEdges
            let pass6bDrawsThrough = mode != .wireframe && mode != .xray && scene.visualization == nil
            for drawable in scene.bodies
            where edged(drawable)
                && !(drawable.showsThrough && pass6bDrawsThrough)
                && drawable.drawsHiddenEdges(sceneWide: sceneHidden) {
                encoder.setDepthStencilState(pipelines.depthGreaterReadOnly)
                drawEdges(drawable, encoder: encoder, alphaScale: 0.25, thick: false, hidden: true)
            }
        }

        // 4. Active sketch grid, or ground in modeling (blended, depth read only)
        if drawGrid, scene.visualization == nil {
            encoder.setRenderPipelineState(pipelines.grid)
            encoder.setDepthStencilState(pipelines.depthReadOnly)
            // A sketch plane's grid usually lies on a face: pull it toward
            // the eye so it wins that surface instead of flickering with it.
            // Clamped to the edge bias so it can't show through geometry.
            let onSketchPlane = scene.gridPlane != nil
            if onSketchPlane { encoder.setDepthBias(-4, slopeScale: -2, clamp: -1e-4) }
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            if onSketchPlane { encoder.setDepthBias(0, slopeScale: 0, clamp: 0) }
            drawGridNormalAxis(encoder: encoder, frame: frame)
        }

        // 4a. Image quads (Insert Image): blended, depth read, no depth write.
        if !scene.imageQuads.isEmpty {
            drawImageQuads(encoder: encoder)
        }

        // 4b. Closed-profile fills (edge pipeline reused for its depth bias so
        // fills win against coplanar body faces; blended, no depth write)
        if !scene.profileFills.isEmpty {
            encoder.setRenderPipelineState(pipelines.edge)
            encoder.setDepthStencilState(pipelines.depthReadOnly)
            for batch in scene.profileFills where !batch.triangles.isEmpty {
                var body = BodyUniforms()
                body.modelMatrix = matrix_identity_float4x4
                body.baseColor = batch.color
                let length = batch.triangles.count * MemoryLayout<SIMD3<Float>>.stride
                guard let buffer = batch.triangles.withUnsafeBytes({ raw in
                    context.device.makeBuffer(bytes: raw.baseAddress!, length: length,
                                              options: .storageModeShared)
                }) else { continue }
                encoder.setVertexBuffer(buffer, offset: 0, index: Int(BufferIndexPositions.rawValue))
                encoder.setVertexBytes(&body, length: MemoryLayout<BodyUniforms>.stride,
                                       index: Int(BufferIndexBodyUniforms.rawValue))
                encoder.setFragmentBytes(&body, length: MemoryLayout<BodyUniforms>.stride,
                                         index: Int(BufferIndexBodyUniforms.rawValue))
                encoder.drawPrimitives(type: .triangle, vertexStart: 0,
                                       vertexCount: batch.triangles.count)
                if batch.showsThrough {
                    body.baseColor.w *= 0.35
                    encoder.setFragmentBytes(&body, length: MemoryLayout<BodyUniforms>.stride,
                                             index: Int(BufferIndexBodyUniforms.rawValue))
                    encoder.setDepthStencilState(pipelines.depthGreaterReadOnly)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0,
                                           vertexCount: batch.triangles.count)
                    encoder.setDepthStencilState(pipelines.depthReadOnly)
                }
            }
        }

        // 5. Sketch overlay strokes. Drawn with the THICK-line pipeline: Metal's
        // line primitive is 1px (a hairline on Retina), and a sketch on a solid's
        // face is coplanar with it, so the hairline also lost the depth fight and
        // the stroke would vanish. The quad expansion carries a bigger bias.
        if !scene.sketchLines.isEmpty {
            encoder.setRenderPipelineState(pipelines.thickLine)
            encoder.setDepthStencilState(pipelines.depthReadOnly)
            for batch in scene.sketchLines where !batch.segments.isEmpty {
                encoder.setDepthStencilState(batch.onTop ? pipelines.depthIgnore : pipelines.depthReadOnly)
                var body = BodyUniforms()
                body.modelMatrix = matrix_identity_float4x4
                body.baseColor = batch.color
                body.lineHalfWidthPx = Self.sketchStrokeWidthPixels / (batch.isGuide ? 4 : 2)
                let length = batch.segments.count * MemoryLayout<SIMD3<Float>>.stride
                guard let buffer = batch.segments.withUnsafeBytes({ raw in
                    context.device.makeBuffer(bytes: raw.baseAddress!, length: length,
                                              options: .storageModeShared)
                }) else { continue }
                encoder.setVertexBuffer(buffer, offset: 0, index: Int(BufferIndexPositions.rawValue))
                encoder.setVertexBytes(&body, length: MemoryLayout<BodyUniforms>.stride,
                                       index: Int(BufferIndexBodyUniforms.rawValue))
                encoder.setFragmentBytes(&body, length: MemoryLayout<BodyUniforms>.stride,
                                         index: Int(BufferIndexBodyUniforms.rawValue))
                // 2 endpoints per segment → 6 quad vertices per segment.
                encoder.drawPrimitives(type: .triangle, vertexStart: 0,
                                       vertexCount: batch.segments.count / 2 * 6)
            }
        }

        drawAxes(encoder: encoder)

        // 6. Translucent bodies (previews) last; in x-ray every body renders
        // here at a fixed low alpha (depth read, no write).
        for drawable in scene.bodies where drawable.isSeeThrough || mode == .xray {
            encoder.setDepthStencilState(pipelines.depthReadOnly)
            // Previews take the Tool Preview Opacity setting; a glass-like
            // material keeps its own opacity.
            // A ghost (the shape before a live face edit) is a darker grey
            // and less faint than a tool preview, so what an edit removes
            // reads clearly against the result.
            let alpha: Float? = drawable.isGhost ? max(0.3, scene.toolPreviewOpacity * 0.65)
                : drawable.isTranslucent ? scene.toolPreviewOpacity
                : mode == .xray ? 0.35 : nil
            var shown = drawable
            if drawable.isGhost {
                shown.baseColor = drawable.ghostTint ?? Self.ghostColor
                shown.material = nil
            }
            // A ghost loses every depth tie with the shape it shares faces
            // with (positive bias = farther), so only what it adds shows.
            // The constant covers walls facing the camera, where the slope
            // term is nothing: a curved wall's facets in the result need not
            // match the old ones, so the two differ by the chord error. In
            // perspective it is about 0.06 % of the view distance; more would
            // widen the untinted band where the ghost leaves the result.
            if drawable.isGhost { encoder.setDepthBias(96, slopeScale: 2, clamp: 1e-3) }
            drawBody(shown, encoder: encoder, pipeline: pipelines.litBlended,
                     alphaOverride: alpha)
            if drawable.isGhost { encoder.setDepthBias(0, slopeScale: 0, clamp: 0) }
        }
        // …then see-through face materials (every patch in x-ray).
        if mode != .wireframe {
            encoder.setDepthStencilState(pipelines.depthReadOnly)
            drawFacePatches(seeThrough: mode == .xray ? nil : true, encoder: encoder,
                            pipeline: pipelines.litBlended, alphaOverride: mode == .xray ? 0.35 : nil)
        }

        // …then picked points, over any preview they mark.
        drawPointMarkers(onTop: false, encoder: encoder, frame: &frame)

        // 6b. Opaque bodies marked `showsThrough` (Pattern – Linear's blue
        // original behind overlapping copies) bleed softly through whatever
        // covers them. Back faces are culled so a body doesn't double-shade
        // its own rear wall.
        if mode != .wireframe, mode != .xray, scene.visualization == nil,
           scene.bodies.contains(where: { !$0.isSeeThrough && $0.showsThrough }) {
            encoder.setDepthStencilState(pipelines.depthGreaterReadOnly)
            encoder.setFrontFacing(.counterClockwise)
            encoder.setCullMode(.back)
            for drawable in scene.bodies where !drawable.isSeeThrough && drawable.showsThrough {
                drawBody(drawable, encoder: encoder, pipeline: pipelines.litBlended,
                         alphaOverride: Self.showsThroughAlpha)
            }
            encoder.setCullMode(.none)
            if mode != .shadedNoEdges {
                encoder.setDepthStencilState(pipelines.depthGreaterReadOnly)
                for drawable in scene.bodies where !drawable.isSeeThrough && drawable.showsThrough {
                    drawEdges(drawable, encoder: encoder,
                              alphaScale: Self.showsThroughEdgeAlpha, thick: false, hidden: true)
                }
            }
        }

        // 7. A ghost's edges: write ghost front depth first so edges on the
        // front of a translucent ghost stay firm (thick) while edges behind
        // the ghost itself or behind another body fall into the faint,
        // desaturated hidden-edge pass — making visible vs hidden edges easy
        // to tell apart. (Pass 7 is last in encodeScene, so writing depth here
        // cannot affect any earlier blended surface.)
        if mode != .shadedNoEdges, scene.visualization == nil,
           scene.bodies.contains(where: { $0.isGhost }) {
            encoder.setDepthStencilState(pipelines.depthReadWrite)
            for drawable in scene.bodies where drawable.isGhost {
                encoder.setDepthBias(96, slopeScale: 2, clamp: 1e-3)
                drawBody(drawable, encoder: encoder, pipeline: pipelines.depthOnly)
            }
            for drawable in scene.bodies where drawable.isGhost {
                encoder.setDepthStencilState(pipelines.depthReadOnly)
                drawEdges(drawable, encoder: encoder, alphaScale: 0.85, thick: true)
                if drawable.drawsHiddenEdges(sceneWide: scene.showHiddenEdges) {
                    encoder.setDepthStencilState(pipelines.depthGreaterReadOnly)
                    drawEdges(drawable, encoder: encoder,
                              alphaScale: Self.hiddenGhostEdgeAlpha, thick: false, hidden: true)
                }
            }
        }
    }

    /// Construction axes: first what is hidden, faintly, then what is not.
    private func drawAxes(encoder: MTLRenderCommandEncoder) {
        guard !scene.axes.isEmpty else { return }
        let ends = scene.axes.flatMap { [$0.start, $0.end] }
        guard let buffer = ends.withUnsafeBytes({ raw in
            context.device.makeBuffer(bytes: raw.baseAddress!, length: raw.count, options: .storageModeShared)
        }) else { return }
        encoder.setRenderPipelineState(context.pipelines.axisLine)
        encoder.setVertexBuffer(buffer, offset: 0, index: Int(BufferIndexPositions.rawValue))
        let baseLineWidthPx = viewHeightPoints > 0 ? Float(viewportSize.height) / viewHeightPoints : 2
        var body = BodyUniforms()
        body.modelMatrix = matrix_identity_float4x4
        func draw(_ depth: MTLDepthStencilState, opacity: Float) {
            encoder.setDepthStencilState(depth)
            for (index, axis) in scene.axes.enumerated() {
                body.baseColor = axis.color
                body.baseColor.w = axis.color.w * opacity
                body.lineHalfWidthPx = baseLineWidthPx * max(axis.lineWidthScale, 0.1)
                body.pattern = axis.style == .reference ? 1 : 0
                encoder.setVertexBytes(&body, length: MemoryLayout<BodyUniforms>.stride,
                                       index: Int(BufferIndexBodyUniforms.rawValue))
                encoder.setFragmentBytes(&body, length: MemoryLayout<BodyUniforms>.stride,
                                         index: Int(BufferIndexBodyUniforms.rawValue))
                encoder.drawPrimitives(type: .triangle, vertexStart: index * 6, vertexCount: 6)
            }
        }
        draw(context.pipelines.depthGreaterReadOnly, opacity: AxisDrawable.hiddenOpacity)
        draw(context.pipelines.depthReadOnly, opacity: 1)
    }

    /// Picked points and snap hints as dots facing the camera. Those over
    /// the bodies go in the overlay pass, the rest are hidden by what is in
    /// front of them — except markers marked `showsThrough`, which also draw
    /// faintly where a body hides them.
    private func drawPointMarkers(onTop: Bool, encoder: MTLRenderCommandEncoder, frame: inout FrameUniforms) {
        let markers = scene.pointMarkers.filter { $0.onTop == onTop }
        guard !markers.isEmpty, viewHeightPoints > 0 else { return }
        let side = camera.side, up = camera.up, eye = camera.position
        let orthographic = camera.projection == .orthographic
        let right = simd_normalize(simd_cross(up, side))
        func buildBatches(_ subset: [PointMarker]) -> [PointMarkerMesh.Batch] {
            PointMarkerMesh.batches(
                subset, right: right, up: up,
                worldPerPoint: worldPerPoint(at:),
                towardEye: { orthographic ? side : simd_normalize(eye - $0) })
        }
        encoder.setRenderPipelineState(onTop ? context.pipelines.unlitColor : context.pipelines.edge)
        if onTop {
            encoder.setVertexBytes(&frame, length: MemoryLayout<FrameUniforms>.stride,
                                   index: Int(BufferIndexFrameUniforms.rawValue))
        }
        func draw(_ batches: [PointMarkerMesh.Batch], depth: MTLDepthStencilState, alphaScale: Float = 1) {
            encoder.setDepthStencilState(depth)
            for batch in batches {
                var body = BodyUniforms()
                body.modelMatrix = matrix_identity_float4x4
                body.baseColor = batch.color
                body.baseColor.w *= alphaScale
                guard let buffer = batch.triangles.withUnsafeBytes({ raw in
                    context.device.makeBuffer(bytes: raw.baseAddress!, length: raw.count, options: .storageModeShared)
                }) else { continue }
                encoder.setVertexBuffer(buffer, offset: 0, index: Int(BufferIndexPositions.rawValue))
                encoder.setVertexBytes(&body, length: MemoryLayout<BodyUniforms>.stride,
                                       index: Int(BufferIndexBodyUniforms.rawValue))
                encoder.setFragmentBytes(&body, length: MemoryLayout<BodyUniforms>.stride,
                                         index: Int(BufferIndexBodyUniforms.rawValue))
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: batch.triangles.count)
            }
        }
        let batches = buildBatches(markers)
        if onTop {
            draw(batches, depth: context.pipelines.depthIgnore)
        } else {
            let throughMarkers = markers.filter(\.showsThrough)
            if !throughMarkers.isEmpty {
                draw(buildBatches(throughMarkers),
                     depth: context.pipelines.depthGreaterReadOnly,
                     alphaScale: PointMarker.hiddenOpacity)
            }
            draw(batches, depth: context.pipelines.depthReadOnly)
        }
    }

    /// The fill of a ghost (`BodyDrawable.isGhost`): a mid grey, darker than
    /// a body, so the removed part reads as a shadow of the old shape.
    static let ghostColor = SIMD4<Float>(0.42, 0.44, 0.48, 1)
    /// Insert-Image reference quads: textured, blended, both windings so the
    /// image reads from either side (mirrored from the back, like paper).
    private func drawImageQuads(encoder: MTLRenderCommandEncoder) {
        encoder.setRenderPipelineState(context.pipelines.texturedQuad)
        encoder.setDepthStencilState(context.pipelines.depthReadOnly)
        for quad in scene.imageQuads {
            guard let texture = quadTextures.texture(for: quad.id) else { continue }
            let hx = quad.xAxis * (quad.width * 0.5)
            let hy = quad.yAxis * (quad.height * 0.5)
            let c0 = quad.origin - hx - hy // bottom-left
            let c1 = quad.origin + hx - hy // bottom-right
            let c2 = quad.origin + hx + hy // top-right
            let c3 = quad.origin - hx + hy // top-left
            let positions: [SIMD3<Float>] = [
                c0, c1, c2, c0, c2, c3,
                c0, c2, c1, c0, c3, c2,
            ]
            // Image v runs top-down: v=0 at the top edge (c3/c2).
            let u0 = SIMD2<Float>(0, 1), u1 = SIMD2<Float>(1, 1)
            let u2 = SIMD2<Float>(1, 0), u3 = SIMD2<Float>(0, 0)
            let uvs: [SIMD2<Float>] = [
                u0, u1, u2, u0, u2, u3,
                u0, u2, u1, u0, u3, u2,
            ]

            var body = BodyUniforms()
            body.modelMatrix = matrix_identity_float4x4
            body.baseColor = SIMD4(1, 1, 1, max(0, min(1, quad.opacity)))
            positions.withUnsafeBytes { raw in
                encoder.setVertexBytes(raw.baseAddress!, length: raw.count,
                                       index: Int(BufferIndexPositions.rawValue))
            }
            uvs.withUnsafeBytes { raw in
                encoder.setVertexBytes(raw.baseAddress!, length: raw.count,
                                       index: Int(BufferIndexTexcoords.rawValue))
            }
            encoder.setFragmentBytes(&body, length: MemoryLayout<BodyUniforms>.stride,
                                     index: Int(BufferIndexBodyUniforms.rawValue))
            encoder.setFragmentTexture(texture, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0,
                                   vertexCount: positions.count)
        }
    }

    /// Cheap planar blob shadows (visualization v1): one soft dark ellipse on
    /// the ground plane under each opaque body's AABB, fading as the body
    /// lifts off the ground.
    private func drawGroundShadows(encoder: MTLRenderCommandEncoder) {
        encoder.setRenderPipelineState(context.pipelines.blobShadow)
        encoder.setDepthStencilState(context.pipelines.depthReadOnly)
        for drawable in scene.bodies where !drawable.isTranslucent {
            let aabb = drawable.renderMesh.localAABB
            var lo = SIMD3<Float>(.greatestFiniteMagnitude, .greatestFiniteMagnitude,
                                  .greatestFiniteMagnitude)
            var hi = -lo
            for i in 0..<8 {
                let corner = SIMD3<Float>(
                    (i & 1) == 0 ? aabb.min.x : aabb.max.x,
                    (i & 2) == 0 ? aabb.min.y : aabb.max.y,
                    (i & 4) == 0 ? aabb.min.z : aabb.max.z
                )
                let world4 = drawable.modelMatrix * SIMD4(corner, 1)
                let world = SIMD3(world4.x, world4.y, world4.z)
                lo = simd_min(lo, world)
                hi = simd_max(hi, world)
            }
            let rx = max((hi.x - lo.x) * 0.5, 1e-3) * 1.25
            let ry = max((hi.y - lo.y) * 0.5, 1e-3) * 1.25
            let cx = (lo.x + hi.x) * 0.5
            let cy = (lo.y + hi.y) * 0.5
            let lift = max(lo.z, 0)
            let footprint = max(rx, ry)
            // Slight lift above z=0 to dodge z-fighting with coplanar faces.
            let z: Float = 0.002
            let c0 = SIMD3<Float>(cx - rx, cy - ry, z)
            let c1 = SIMD3<Float>(cx + rx, cy - ry, z)
            let c2 = SIMD3<Float>(cx + rx, cy + ry, z)
            let c3 = SIMD3<Float>(cx - rx, cy + ry, z)
            let positions: [SIMD3<Float>] = [c0, c1, c2, c0, c2, c3]
            let uvs: [SIMD2<Float>] = [
                SIMD2(0, 0), SIMD2(1, 0), SIMD2(1, 1),
                SIMD2(0, 0), SIMD2(1, 1), SIMD2(0, 1),
            ]

            var body = BodyUniforms()
            body.modelMatrix = matrix_identity_float4x4
            let strength: Float = 0.30 / (1 + lift / max(footprint, 1e-3))
            body.baseColor = SIMD4(0.05, 0.06, 0.08, strength)
            positions.withUnsafeBytes { raw in
                encoder.setVertexBytes(raw.baseAddress!, length: raw.count,
                                       index: Int(BufferIndexPositions.rawValue))
            }
            uvs.withUnsafeBytes { raw in
                encoder.setVertexBytes(raw.baseAddress!, length: raw.count,
                                       index: Int(BufferIndexTexcoords.rawValue))
            }
            encoder.setFragmentBytes(&body, length: MemoryLayout<BodyUniforms>.stride,
                                     index: Int(BufferIndexBodyUniforms.rawValue))
            encoder.drawPrimitives(type: .triangle, vertexStart: 0,
                                   vertexCount: positions.count)
        }
    }

    // MARK: - Depth of field (spec §14)

    /// The scene's colour (multisample when anti-aliasing is on, with its
    /// resolve) and depth, kept for the blur pass to read.
    struct DepthOfFieldTargets {
        var color: MTLTexture
        var resolved: MTLTexture?
        var depth: MTLTexture
        var readable: MTLTexture { resolved ?? color }
    }

    private var depthOfFieldTargetCache: DepthOfFieldTargets?

    private func liveDepthOfFieldTargets(width: Int, height: Int) -> DepthOfFieldTargets? {
        if let cached = depthOfFieldTargetCache, cached.color.width == width, cached.color.height == height {
            return cached
        }
        depthOfFieldTargetCache = makeDepthOfFieldTargets(width: width, height: height)
        return depthOfFieldTargetCache
    }

    private func makeDepthOfFieldTargets(width: Int, height: Int) -> DepthOfFieldTargets? {
        let device = context.device, samples = RenderContext.sampleCount
        func texture(_ format: MTLPixelFormat, multisample: Bool, read: Bool) -> MTLTexture? {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: format, width: width, height: height, mipmapped: false)
            if multisample {
                descriptor.textureType = .type2DMultisample
                descriptor.sampleCount = samples
            }
            descriptor.usage = read ? [.renderTarget, .shaderRead] : [.renderTarget]
            descriptor.storageMode = .private
            return device.makeTexture(descriptor: descriptor)
        }
        let multisample = samples > 1
        guard let color = texture(RenderContext.colorPixelFormat, multisample: multisample, read: !multisample),
              let depth = texture(RenderContext.depthPixelFormat, multisample: multisample, read: true) else { return nil }
        let resolved = multisample ? texture(RenderContext.colorPixelFormat, multisample: false, read: true) : nil
        if multisample, resolved == nil { return nil }
        return DepthOfFieldTargets(color: color, resolved: resolved, depth: depth)
    }

    /// The blur pass's uniforms for an image `width` × `height` drawn with
    /// `frame`; nil when depth of field is off.
    private func depthOfFieldUniforms(_ frame: FrameUniforms, width: Int, height: Int) -> DepthOfFieldUniforms? {
        guard let dof = scene.visualization?.depthOfField, scene.displayMode != .wireframe else { return nil }
        let eye = camera.position
        let forward = simd_normalize(camera.target - eye)
        var u = DepthOfFieldUniforms()
        u.inverseViewProjection = simd_inverse(frame.viewProjectionMatrix)
        u.cameraPosition = SIMD4(eye, 1)
        u.viewDirection = SIMD4(forward, 0)
        u.focusDistance = DepthOfFieldKit.focusDistance(eye: eye, viewDirection: forward, focus: dof.focus ?? camera.target)
        u.widestRadius = dof.blur * Float(height) * DepthOfFieldKit.maxRadiusFraction
        u.imageWidth = Float(width)
        u.imageHeight = Float(height)
        return u
    }

    /// The scene into `targets`, keeping its depth for the blur.
    @discardableResult
    private func encodeScene(into targets: DepthOfFieldTargets, clearColor: MTLClearColor,
                             commandBuffer: MTLCommandBuffer, frame: inout FrameUniforms,
                             drawBackground: Bool = true, drawGrid: Bool = true) -> Bool {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = targets.color
        pass.colorAttachments[0].resolveTexture = targets.resolved
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = clearColor
        pass.colorAttachments[0].storeAction = targets.resolved != nil ? .multisampleResolve : .store
        RenderContext.attachDepthStencil(pass, texture: targets.depth, storeDepth: .store)
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return false }
        encodeScene(encoder: encoder, frame: &frame, drawBackground: drawBackground, drawGrid: drawGrid)
        encoder.endEncoding()
        return true
    }

    private func encodeDepthOfField(encoder: MTLRenderCommandEncoder, from targets: DepthOfFieldTargets,
                                    uniforms: inout DepthOfFieldUniforms) {
        let pipelines = context.pipelines
        encoder.setRenderPipelineState(targets.depth.textureType == .type2DMultisample
                                       ? pipelines.depthOfFieldMS : pipelines.depthOfField)
        encoder.setDepthStencilState(pipelines.depthIgnore)
        encoder.setFragmentTexture(targets.readable, index: 0)
        encoder.setFragmentTexture(targets.depth, index: 1)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<DepthOfFieldUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    }

    // MARK: - Thumbnail capture

    /// Offscreen render of the current scene (no gizmo), returned as PNG data.
    /// Screenshot options: `transparentBackground` clears to alpha 0 and skips
    /// the gradient pass; `showGrid` off skips the ground grid.
    func makeThumbnailPNG(
        width: Int = 640,
        height: Int = 480,
        transparentBackground: Bool = false,
        showGrid: Bool = true
    ) -> Data? {
        let device = context.device

        let colorDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: RenderContext.colorPixelFormat, width: width, height: height, mipmapped: false
        )
        colorDescriptor.textureType = .type2DMultisample
        colorDescriptor.sampleCount = RenderContext.sampleCount
        colorDescriptor.usage = [.renderTarget]
        colorDescriptor.storageMode = .private

        let resolveDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: RenderContext.colorPixelFormat, width: width, height: height, mipmapped: false
        )
        resolveDescriptor.usage = [.renderTarget, .shaderRead]
        resolveDescriptor.storageMode = .shared

        let depthDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: RenderContext.depthPixelFormat, width: width, height: height, mipmapped: false
        )
        depthDescriptor.textureType = .type2DMultisample
        depthDescriptor.sampleCount = RenderContext.sampleCount
        depthDescriptor.usage = [.renderTarget]
        depthDescriptor.storageMode = .private

        guard
            let colorTexture = device.makeTexture(descriptor: colorDescriptor),
            let resolveTexture = device.makeTexture(descriptor: resolveDescriptor),
            let depthTexture = device.makeTexture(descriptor: depthDescriptor),
            let commandBuffer = context.commandQueue.makeCommandBuffer()
        else {
            NSLog("[Modlr] thumbnail: texture/commandBuffer creation failed")
            return nil
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = colorTexture
        pass.colorAttachments[0].resolveTexture = resolveTexture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .multisampleResolve
        pass.colorAttachments[0].clearColor = transparentBackground
            ? MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            : MTLClearColor(red: 0.93, green: 0.94, blue: 0.96, alpha: 1)
        RenderContext.attachDepthStencil(pass, texture: depthTexture, storeDepth: .dontCare)

        cache.sync(with: scene, device: context.device)
        quadTextures.sync(quads: scene.imageQuads, device: context.device)
        bodyTextures.sync(bodies: scene.bodies, device: context.device)
        syncPatchTextures()
        var frame = makeFrameUniforms(viewportSize: CGSize(width: width, height: height))
        if var blur = depthOfFieldUniforms(frame, width: width, height: height),
           let targets = makeDepthOfFieldTargets(width: width, height: height) {
            // Depth of field: the scene first, then blurred into the capture.
            guard encodeScene(into: targets, clearColor: pass.colorAttachments[0].clearColor,
                              commandBuffer: commandBuffer, frame: &frame,
                              drawBackground: !transparentBackground, drawGrid: showGrid),
                  let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return nil }
            encodeDepthOfField(encoder: encoder, from: targets, uniforms: &blur)
            encoder.endEncoding()
        } else {
            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
                NSLog("[Modlr] thumbnail: encoder creation failed")
                return nil
            }
            encodeScene(
                encoder: encoder,
                frame: &frame,
                drawBackground: !transparentBackground,
                drawGrid: showGrid
            )
            encoder.endEncoding()
        }
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        // Read back BGRA and wrap as PNG.
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
        pixels.withUnsafeMutableBytes { raw in
            resolveTexture.getBytes(
                raw.baseAddress!,
                bytesPerRow: bytesPerRow,
                from: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0
            )
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue
            | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard
            let providerData = CFDataCreate(nil, pixels, pixels.count),
            let provider = CGDataProvider(data: providerData),
            let image = CGImage(
                width: width, height: height,
                bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
                space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
                provider: provider, decode: nil, shouldInterpolate: false,
                intent: .defaultIntent
            )
        else {
            NSLog("[Modlr] thumbnail: CGImage creation failed")
            return nil
        }
        return UIImage(cgImage: image).pngData()
    }

    // MARK: - Draw helpers

    private func drawBody(
        _ drawable: BodyDrawable,
        encoder: MTLRenderCommandEncoder,
        pipeline: MTLRenderPipelineState,
        alphaOverride: Float? = nil,
        flipNormals: Bool = false
    ) {
        guard let resources = cache.resources(for: drawable.id), resources.indexCount > 0 else { return }
        // An imported body with a texture and texcoords shades through the
        // textured twin of the requested lit pipeline; depth-only and other
        // passes keep the pipeline they asked for.
        var chosen = pipeline
        // A projected picture (the `.image` pattern) is the lit shader's own
        // business, texcoords or not.
        let projectsImage = (drawable.material?.pattern ?? 0) > MaterialPattern.imageThreshold
        if !projectsImage, let texcoords = resources.texcoordBuffer,
           let texture = bodyTextures.texture(for: drawable.id) {
            if pipeline === context.pipelines.lit {
                chosen = context.pipelines.litTextured
            } else if pipeline === context.pipelines.litBlended {
                chosen = context.pipelines.litTexturedBlended
            }
            if chosen !== pipeline {
                encoder.setVertexBuffer(texcoords, offset: 0,
                                        index: Int(BufferIndexTexcoords.rawValue))
                encoder.setFragmentTexture(texture, index: 0)
            }
        }
        if chosen === pipeline {
            let picture = projectsImage ? bodyTextures.texture(for: drawable.id) : nil
            encoder.setFragmentTexture(picture ?? whiteTexture, index: 0)
        }
        encoder.setRenderPipelineState(chosen)
        setCoplanarBias(for: drawable.id, encoder: encoder)
        defer { encoder.setDepthBias(0, slopeScale: 0, clamp: 0) }
        var body = makeBodyUniforms(drawable)
        if let alphaOverride {
            body.baseColor.w = alphaOverride
        }
        if flipNormals { body.flipNormal = 1 }
        encoder.setVertexBuffer(resources.positionBuffer, offset: 0,
                                index: Int(BufferIndexPositions.rawValue))
        encoder.setVertexBuffer(resources.normalBuffer, offset: 0,
                                index: Int(BufferIndexNormals.rawValue))
        encoder.setVertexBytes(&body, length: MemoryLayout<BodyUniforms>.stride,
                               index: Int(BufferIndexBodyUniforms.rawValue))
        encoder.setFragmentBytes(&body, length: MemoryLayout<BodyUniforms>.stride,
                                 index: Int(BufferIndexBodyUniforms.rawValue))
        var frame = makeFrameUniforms()
        encoder.setFragmentBytes(&frame, length: MemoryLayout<FrameUniforms>.stride,
                                 index: Int(BufferIndexFrameUniforms.rawValue))
        encoder.drawIndexedPrimitives(
            type: .triangle,
            indexCount: resources.indexCount,
            indexType: .uint32,
            indexBuffer: resources.indexBuffer,
            indexBufferOffset: 0
        )
    }

    // MARK: - Coplanar tie-break (#141)

    /// Rank the opaque bodies so faces two of them share on one plane always
    /// resolve to the same body instead of z-fighting.
    private func refreshDepthRanks() {
        let opaque = scene.bodies.filter { !$0.isSeeThrough }
        let inputs = opaque.map {
            DepthRankInput(id: $0.id, revision: $0.meshRevision, matrix: $0.modelMatrix,
                           selected: $0.selectionState != 0)
        }
        guard inputs != depthRankInputs else { return }
        depthRankInputs = inputs
        let live = Set(opaque.map(\.id))
        localBoxes = localBoxes.filter { live.contains($0.key) }
        var boxes: [CoplanarDepthRanks.Box] = []
        boxes.reserveCapacity(opaque.count)
        for drawable in opaque {
            var local = localBoxes[drawable.id]
            if local?.revision != drawable.meshRevision {
                let aabb = drawable.renderMesh.localAABB
                local = (drawable.meshRevision, aabb.min, aabb.max)
                localBoxes[drawable.id] = local
            }
            boxes.append(.init(local: (local!.min, local!.max), transformedBy: drawable.modelMatrix))
        }
        let ranks = CoplanarDepthRanks.ranks(boxes: boxes, preferred: inputs.map(\.selected))
        depthRanks = [:]
        for (drawable, rank) in zip(opaque, ranks) where rank > 0 { depthRanks[drawable.id] = rank }
    }

    /// Push a ranked body's faces back by its rank; rank 0 (and anything
    /// unranked: previews, see-through bodies) draws as it is.
    private func setCoplanarBias(for id: BodyID, encoder: MTLRenderCommandEncoder) {
        guard let rank = depthRanks[id] else { return }
        let bias = Float(rank) * Self.coplanarBiasStep
        encoder.setDepthBias(bias, slopeScale: bias, clamp: 0)
    }

    /// Opacity of occluded front faces on a `showsThrough` body (Pattern – Linear's original).
    nonisolated static let showsThroughAlpha: Float = 0.32
    /// Opacity of occluded edges on a `showsThrough` body.
    nonisolated static let showsThroughEdgeAlpha: Float = 0.38
    /// Opacity of hidden edges on a translucent ghost (behind the ghost itself
    /// or behind another body), kept faint so visible edges stand out clearly.
    nonisolated static let hiddenGhostEdgeAlpha: Float = 0.22

    /// Edge color for a tinted ghost: darkened tint when visible, desaturated
    /// toward luminance gray when hidden so through-transparency edges recede.
    nonisolated static func ghostEdgeColor(tint: SIMD4<Float>, hidden: Bool) -> SIMD4<Float> {
        let base = SIMD3<Float>(tint.x * 0.6, tint.y * 0.6, tint.z * 0.6)
        guard hidden else { return SIMD4(base, 1) }
        let luma = 0.299 * base.x + 0.587 * base.y + 0.114 * base.z
        let muted = base * 0.4 + SIMD3<Float>(repeating: luma) * 0.6
        return SIMD4(muted, 1)
    }

    private func drawEdges(
        _ drawable: BodyDrawable,
        encoder: MTLRenderCommandEncoder,
        alphaScale: Float = 1,
        thick: Bool,
        hidden: Bool = false
    ) {
        guard let resources = cache.resources(for: drawable.id),
              let edgeBuffer = resources.edgeVertexBuffer,
              resources.edgeVertexCount > 0
        else { return }
        var body = makeBodyUniforms(drawable)
        let selected = drawable.selectionState == SelectionStateSelected.rawValue
        body.baseColor = selected
            ? makeFrameUniforms().accentColor
            : SIMD4(0.13, 0.15, 0.17, 1)
        // A tinted ghost's edges take its colour, darker, to read over it;
        // hidden edges desaturate so visible and occluded edges separate cleanly.
        if let tint = drawable.ghostTint {
            body.baseColor = Self.ghostEdgeColor(tint: tint, hidden: hidden)
        }
        body.baseColor.w *= alphaScale
        // Each draw sets its own pipeline: thick and hairline passes alternate
        // inside the same loops.
        encoder.setRenderPipelineState(thick ? context.pipelines.thickEdge : context.pipelines.edge)
        if thick { body.lineHalfWidthPx = Self.edgeStrokeWidthPixels / 2 }
        encoder.setVertexBuffer(edgeBuffer, offset: 0, index: Int(BufferIndexPositions.rawValue))
        encoder.setVertexBytes(&body, length: MemoryLayout<BodyUniforms>.stride,
                               index: Int(BufferIndexBodyUniforms.rawValue))
        encoder.setFragmentBytes(&body, length: MemoryLayout<BodyUniforms>.stride,
                                 index: Int(BufferIndexBodyUniforms.rawValue))
        if thick {
            // 2 endpoints per segment → 6 quad vertices per segment.
            encoder.drawPrimitives(type: .triangle, vertexStart: 0,
                                   vertexCount: resources.edgeVertexCount / 2 * 6)
        } else {
            encoder.drawPrimitives(type: .line, vertexStart: 0,
                                   vertexCount: resources.edgeVertexCount)
        }
    }

    // MARK: - Uniforms

    private func makeFrameUniforms(viewportSize: CGSize? = nil) -> FrameUniforms {
        // An explicit size is an offscreen capture: no palette sits over it.
        let centerOffset = viewportSize == nil ? self.centerOffset : .zero
        let viewportSize = viewportSize ?? self.viewportSize
        let aspect = Float(viewportSize.width / max(viewportSize.height, 1))
        let cameraPosition = camera.position

        // Headlight: key light fixed relative to the camera, offset up and left,
        // so the model never goes dark while orbiting.
        let view = camera.viewMatrix
        let right = SIMD3(view.columns.0.x, view.columns.1.x, view.columns.2.x)
        let up = SIMD3(view.columns.0.y, view.columns.1.y, view.columns.2.y)
        let forward = simd_normalize(camera.target - cameraPosition)
        let lightDirection = simd_normalize(forward + right * 0.35 - up * 0.45)

        var frame = FrameUniforms()
        frame.viewProjectionMatrix = camera.viewProjection(aspect: aspect, centerOffset: centerOffset)
        frame.cameraPosition = SIMD4(cameraPosition, 1)
        frame.keyLightDirection = SIMD4(lightDirection, 0)
        frame.skyColor = SIMD4(1.0, 1.0, 1.05, 1)
        frame.groundColor = SIMD4(0.62, 0.60, 0.58, 1)
        let background = Self.viewportBackground(dark: darkAppearance)
        frame.backgroundTop = background.top
        frame.backgroundBottom = background.bottom
        if let lighting = scene.visualization {
            // Visualization: a world-fixed sun and the environment's colours.
            frame.keyLightDirection = SIMD4(lighting.lightDirection, 0)
            frame.keyLightColor = SIMD4(lighting.lightColor, 1)
            frame.skyColor = SIMD4(lighting.sky, 1)
            frame.groundColor = SIMD4(lighting.ground, 1)
            frame.backgroundTop = SIMD4(lighting.backgroundTop, 1)
            frame.backgroundBottom = SIMD4(lighting.backgroundBottom, 1)
        }
        frame.accentColor = SIMD4(0.0, 0.52, 1.0, 1) // the selection blue
        // The grid follows the zoom (bug report abb6ea37): at a fixed 1 mm
        // pitch and 120 mm fade radius it vanished as soon as the view pulled
        // back to metre scale. The pitch steps by decades so the view always
        // holds on the order of ten minor lines (a round 1/5 × 10ⁿ size,
        // `GridScale`), and the fade radius grows with the camera distance so
        // the plane never runs out under a large model. Majors stay every
        // tenth minor.
        let minorSpacing = Float(scene.lockedGridSpacing
            ?? camera.gridMinorSpacing(imperial: scene.gridImperial))
        let fadeRadius = max(120, camera.distance * 10)
        // w: Surface Analysis for the lit shaders (the grid ignores it).
        frame.gridParams = SIMD4(minorSpacing, 10, fadeRadius, scene.surfaceAnalysis.shaderValue)
        let gridPlane = scene.gridPlane ?? .worldXY
        let gridCenter = gridPlane.toWorld(gridPlane.toLocal(SIMD3<Double>(camera.target)))
        frame.gridCenter = SIMD4(SIMD3<Float>(gridCenter), 0)
        frame.gridOrigin = SIMD4(SIMD3<Float>(gridPlane.origin), 0)
        frame.gridXAxis = SIMD4(SIMD3<Float>(gridPlane.xAxis), 0)
        frame.gridYAxis = SIMD4(SIMD3<Float>(gridPlane.yAxis), 0)
        // Edges are pulled toward the eye by this much NDC depth. Near is 1 %
        // of the camera distance, so NDC Δz ≈ Δd·near/d²: 1e-4 was ~1 % of
        // the distance (6 mm on a 200 mm part) and hidden edges near a
        // silhouette corner showed through the solid (owner, 2026-12-03).
        // 8e-6 is ~0.08 %: about one pixel, still ahead of the edge's faces.
        frame.edgeDepthBiasNDC = 8e-6
        frame.viewportWidth = Float(max(viewportSize.width, 1))
        frame.viewportHeight = Float(max(viewportSize.height, 1))

        // Section view: fragments beyond the plane are discarded (spec §16.1).
        if let section = scene.sectionPlane, section.enabled {
            let plane = section.clipVector
            if plane != .zero {
                frame.clipPlane = plane
                frame.clipEnabled = 1
            }
        }
        return frame
    }

    /// The third world axis, standing out of the grid from the origin: the
    /// grid shader colours the two in its plane; this draws the one along
    /// its normal (Y on the ground grid), positive half only, in that axis's
    /// colour. Only for a grid through the world origin — a sketch on a face
    /// has no origin of its own to stand it on.
    static func gridNormalAxis(origin: SIMD3<Float>, xAxis: SIMD3<Float>, yAxis: SIMD3<Float>,
                               length: Float) -> (from: SIMD3<Float>, to: SIMD3<Float>, color: SIMD4<Float>)? {
        var normal = simd_normalize(simd_cross(xAxis, yAxis))
        guard abs(simd_dot(origin, normal)) < 1e-3, simd_length(origin) < 1e-3 else { return nil }
        let a = abs(normal)
        let dominant = a.x >= a.y && a.x >= a.z ? 0 : (a.y >= a.z ? 1 : 2)
        if normal[dominant] < 0 { normal = -normal }
        let color = OrientationCubeRenderer.axisColors[dominant]
        return (.zero, normal * length, color)
    }

    private func drawGridNormalAxis(encoder: MTLRenderCommandEncoder, frame: FrameUniforms) {
        let x = SIMD3(frame.gridXAxis.x, frame.gridXAxis.y, frame.gridXAxis.z)
        let y = SIMD3(frame.gridYAxis.x, frame.gridYAxis.y, frame.gridYAxis.z)
        let o = SIMD3(frame.gridOrigin.x, frame.gridOrigin.y, frame.gridOrigin.z)
        guard let axis = Self.gridNormalAxis(origin: o, xAxis: x, yAxis: y,
                                             length: frame.gridParams.z * 0.6) else { return }
        var points = [axis.from, axis.to]
        var body = BodyUniforms()
        body.modelMatrix = matrix_identity_float4x4
        body.baseColor = SIMD4(axis.color.x, axis.color.y, axis.color.z, 0.9)
        let pipelines = context.pipelines
        encoder.setRenderPipelineState(pipelines.unlitColor)
        encoder.setDepthStencilState(pipelines.depthReadOnly)
        encoder.setVertexBytes(&points, length: MemoryLayout<SIMD3<Float>>.stride * 2,
                               index: Int(BufferIndexPositions.rawValue))
        encoder.setVertexBytes(&body, length: MemoryLayout<BodyUniforms>.stride,
                               index: Int(BufferIndexBodyUniforms.rawValue))
        encoder.setFragmentBytes(&body, length: MemoryLayout<BodyUniforms>.stride,
                                 index: Int(BufferIndexBodyUniforms.rawValue))
        encoder.drawPrimitives(type: .line, vertexStart: 0, vertexCount: 2)
    }

    /// Decals (spec §14): each decal's body drawn again — its own triangles
    /// and its face-material patches — through the decal shader, which keeps
    /// what falls in the decal's box; pulled toward the eye to win the surface.
    private func drawDecals(encoder: MTLRenderCommandEncoder) {
        guard !scene.decals.isEmpty else { return }
        decalTextures.sync(images: scene.decals.map { ($0.id, 0, $0.image) }, device: context.device)
        let pipelines = context.pipelines
        encoder.setDepthStencilState(pipelines.depthReadOnly)
        encoder.setDepthBias(-2, slopeScale: -2, clamp: 0)
        defer { encoder.setDepthBias(0, slopeScale: 0, clamp: 0) }
        var frame = makeFrameUniforms()
        for decal in scene.decals {
            guard let drawable = scene.bodies.first(where: { $0.id == decal.bodyID }), !drawable.isTranslucent,
                  let resources = cache.resources(for: decal.bodyID),
                  let texture = decalTextures.texture(for: decal.id) else { continue }
            encoder.setRenderPipelineState(pipelines.decal)
            var body = makeBodyUniforms(drawable)
            var u = DecalUniforms()
            u.center = SIMD4(decal.center, 1)
            u.axisU = SIMD4(decal.u, decal.halfWidth)
            u.axisV = SIMD4(decal.v, decal.halfHeight)
            u.normal = SIMD4(decal.n, decal.depth)
            u.opacity = decal.opacity
            u.selected = decal.isSelected ? 1 : 0
            encoder.setVertexBytes(&body, length: MemoryLayout<BodyUniforms>.stride,
                                   index: Int(BufferIndexBodyUniforms.rawValue))
            encoder.setFragmentBytes(&frame, length: MemoryLayout<FrameUniforms>.stride,
                                     index: Int(BufferIndexFrameUniforms.rawValue))
            encoder.setFragmentBytes(&u, length: MemoryLayout<DecalUniforms>.stride,
                                     index: Int(BufferIndexDecal.rawValue))
            encoder.setFragmentTexture(texture, index: 0)
            if resources.indexCount > 0 {
                encoder.setVertexBuffer(resources.positionBuffer, offset: 0, index: Int(BufferIndexPositions.rawValue))
                encoder.setVertexBuffer(resources.normalBuffer, offset: 0, index: Int(BufferIndexNormals.rawValue))
                encoder.drawIndexedPrimitives(type: .triangle, indexCount: resources.indexCount, indexType: .uint32,
                                              indexBuffer: resources.indexBuffer, indexBufferOffset: 0)
            }
            for patch in scene.facePatches where patch.bodyID == decal.bodyID {
                guard let buffers = patchBuffers[patch.key] else { continue }
                encoder.setVertexBuffer(buffers.positions, offset: 0, index: Int(BufferIndexPositions.rawValue))
                encoder.setVertexBuffer(buffers.normals, offset: 0, index: Int(BufferIndexNormals.rawValue))
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: buffers.count)
            }
        }
    }

    /// Face materials (spec §14): the faces a body leaves out, each drawn in
    /// its own material — opaque ones (`seeThrough` false) with the opaque
    /// bodies, see-through ones (true) in the blended pass; nil draws all.
    private func drawFacePatches(seeThrough: Bool?, encoder: MTLRenderCommandEncoder,
                                 pipeline: MTLRenderPipelineState, alphaOverride: Float? = nil) {
        let drawn = Set(scene.bodies.filter { !$0.isTranslucent }.map(\.id))
        for patch in scene.facePatches where drawn.contains(patch.bodyID) {
            if let seeThrough, (patch.material.baseColor.w < 0.999) != seeThrough { continue }
            if patchBuffers[patch.key] == nil {
                let length = patch.positions.count * MemoryLayout<SIMD3<Float>>.stride
                guard length > 0,
                      let positions = patch.positions.withUnsafeBytes({
                          context.device.makeBuffer(bytes: $0.baseAddress!, length: length, options: .storageModeShared)
                      }),
                      let normals = patch.normals.withUnsafeBytes({
                          context.device.makeBuffer(bytes: $0.baseAddress!, length: length, options: .storageModeShared)
                      }) else { continue }
                patchBuffers[patch.key] = (positions, normals, patch.positions.count)
            }
            guard let buffers = patchBuffers[patch.key] else { continue }
            encoder.setRenderPipelineState(pipeline)
            // A painted face sits with its body on a shared plane.
            setCoplanarBias(for: patch.bodyID, encoder: encoder)
            defer { encoder.setDepthBias(0, slopeScale: 0, clamp: 0) }
            var body = makeBodyUniforms(BodyDrawable(
                id: patch.bodyID, renderMesh: RenderMesh(positions: [], normals: [], indices: []), edges: nil,
                meshRevision: 0, modelMatrix: patch.modelMatrix, baseColor: patch.material.baseColor,
                selectionState: patch.selectionState, material: patch.material))
            if let alphaOverride { body.baseColor.w = alphaOverride }
            let picture = patch.material.pattern > MaterialPattern.imageThreshold
                ? patchTextures.texture(for: patch.material.textureRevision) : nil
            encoder.setFragmentTexture(picture ?? whiteTexture, index: 0)
            encoder.setVertexBuffer(buffers.positions, offset: 0, index: Int(BufferIndexPositions.rawValue))
            encoder.setVertexBuffer(buffers.normals, offset: 0, index: Int(BufferIndexNormals.rawValue))
            encoder.setVertexBytes(&body, length: MemoryLayout<BodyUniforms>.stride,
                                   index: Int(BufferIndexBodyUniforms.rawValue))
            encoder.setFragmentBytes(&body, length: MemoryLayout<BodyUniforms>.stride,
                                     index: Int(BufferIndexBodyUniforms.rawValue))
            var frame = makeFrameUniforms()
            encoder.setFragmentBytes(&frame, length: MemoryLayout<FrameUniforms>.stride,
                                     index: Int(BufferIndexFrameUniforms.rawValue))
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: buffers.count)
        }
    }

    private func makeBodyUniforms(_ drawable: BodyDrawable) -> BodyUniforms {
        var body = BodyUniforms()
        body.modelMatrix = drawable.modelMatrix
        body.baseColor = drawable.baseColor
        body.selectionState = drawable.selectionState
        // Visualization-lite material: zero metallic/roughness (the C-struct
        // default) keeps the legacy shading path in fragment_lit.
        if let material = drawable.material {
            body.baseColor = material.baseColor
            body.metallic = material.metallic
            body.roughness = material.roughness
            body.emission = material.emission
            body.pattern = material.pattern
            body.patternSize = material.patternSize
            body.patternRotation = material.patternRotation
        }
        return body
    }
}
