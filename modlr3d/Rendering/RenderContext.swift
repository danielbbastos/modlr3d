//
//  RenderContext.swift
//  modlr3d
//

import Foundation
import Metal
import MetalKit

/// Long-lived Metal objects shared by all render passes.
final class RenderContext {
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let library: MTLLibrary
    let pipelines: PipelineStore

    static let colorPixelFormat: MTLPixelFormat = .bgra8Unorm
    /// Depth and stencil share one texture: the stencil drives the carve of an
    /// approximate drag preview (`Renderer.drawCarvedBody`). Every pipeline and
    /// render pass that attaches depth attaches the stencil too.
    static let depthPixelFormat: MTLPixelFormat = .depth32Float_stencil8

    /// Attach `texture` (a `depthPixelFormat` texture) as a pass's depth and
    /// stencil: both cleared on load (depth 1, stencil 0), stencil never kept.
    static func attachDepthStencil(_ pass: MTLRenderPassDescriptor, texture: MTLTexture?,
                                   storeDepth: MTLStoreAction) {
        pass.depthAttachment.texture = texture
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = storeDepth
        pass.depthAttachment.clearDepth = 1
        pass.stencilAttachment.texture = texture
        pass.stencilAttachment.loadAction = .clear
        pass.stencilAttachment.storeAction = .dontCare
        pass.stencilAttachment.clearStencil = 0
    }
    /// MSAA samples, from Settings (1/2/4). Read once at launch — pipelines
    /// bake the sample count, so changing the setting applies next launch.
    static let sampleCount = AppSettings.launchSampleCount()

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = device.makeDefaultLibrary()
        else { return nil }
        self.device = device
        self.commandQueue = queue
        self.library = library
        guard let pipelines = PipelineStore(device: device, library: library) else { return nil }
        self.pipelines = pipelines
    }

    func configure(view: MTKView) {
        view.device = device
        view.colorPixelFormat = Self.colorPixelFormat
        view.depthStencilPixelFormat = Self.depthPixelFormat
        view.sampleCount = Self.sampleCount
        view.clearColor = MTLClearColor(red: 0.93, green: 0.94, blue: 0.96, alpha: 1)
        view.clearDepth = 1.0
        view.clearStencil = 0
        view.enableSetNeedsDisplay = true
        view.isPaused = true
    }
}
