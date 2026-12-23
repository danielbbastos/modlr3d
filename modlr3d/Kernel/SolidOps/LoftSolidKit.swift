//
//  LoftSolidKit.swift
//  modlr3d
//
//  The exact solid of a designed loft, built from `LoftLayout`'s surfaces —
//  the same ones the preview mesh samples. The solid is always the aim; only
//  when the kernel cannot make a valid one does the mesh stand in, and the
//  caller must say so.
//

import Euclid
import Foundation
import simd

nonisolated enum LoftSolidKit {

    enum Outcome {
        /// The exact, checked solid. `names` are filled when a node was given.
        case exact(solid: BRepHandle, names: [Int: ElementName], layout: LoftLayout)
        /// The shape is fine but the kernel could not build it: show the
        /// mesh from `layout`, with `warning`.
        case meshFallback(layout: LoftLayout, warning: String)
        /// The design cannot be built at all.
        case refused(message: String)
        /// Stopped before finishing: says nothing about the input.
        case cancelled
    }

    static var meshFallbackWarning: String {
        L("The exact solid could not be built, so this loft is a mesh. Booleans and edits on it may be less precise.")
    }

    /// The loft was exact but the body it was combined with ends up a mesh:
    /// it was one already, or the kernel boolean failed.
    static var meshResultWarning: String {
        L("The loft is exact, but combining it with the other body left a mesh. Booleans and edits on it may be less precise.")
    }

    #if DEBUG
    /// Tests: make the kernel step fail.
    nonisolated(unsafe) static var debugForceKernelFailure = false
    #endif

    /// Layout, self-intersection check and solid in one go. `node` names
    /// the faces.
    static func build(design: LoftDesign, sections: [LoftSectionInput],
                      node: FeatureID? = nil, isCancelled: () -> Bool = { false }) -> Outcome {
        let layout: LoftLayout
        switch LoftLayout.make(design: design, sections: sections) {
        case let .success(made): layout = made
        case let .failure(problem): return .refused(message: problem.message)
        }
        if isCancelled() { return .cancelled }
        if layout.selfIntersects() { return .refused(message: LoftLayout.Problem.crossesItself.message) }
        if isCancelled() { return .cancelled }
        let profile = sections[0].profile, holes = sections[0].holes
        return build(layout: layout, firstProfile: profile, firstHoles: holes, node: node)
    }

    /// The solid for a layout already checked not to cross itself.
    static func build(layout: LoftLayout, firstProfile: Profile, firstHoles: [Profile],
                      node: FeatureID? = nil) -> Outcome {
        #if DEBUG
        if debugForceKernelFailure { return .meshFallback(layout: layout, warning: meshFallbackWarning) }
        #endif
        let history = node == nil ? nil : OCCTShapeHistory()
        guard let raw = OCCTKernel.loftSolid(layout: layout, history: history) else {
            return .meshFallback(layout: layout, warning: meshFallbackWarning)
        }
        switch OCCTKernel.ensureValid(raw) {
        case let .failure(error):
            return error.isFinal ? .meshFallback(layout: layout, warning: meshFallbackWarning) : .cancelled
        case let .success(solid):
            // A healed solid has rebuilt faces: the rows no longer apply.
            guard let node, let history, solid === raw else {
                return .exact(solid: solid, names: [:], layout: layout)
            }
            let names = ElementNaming.extrudeNames(creator: node, ancestry: ShapeAncestry(history),
                                                   outer: firstProfile, holes: firstHoles)
            return .exact(solid: solid, names: names, layout: layout)
        }
    }
}
