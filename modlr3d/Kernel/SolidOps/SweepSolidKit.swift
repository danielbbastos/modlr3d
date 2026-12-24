//
//  SweepSolidKit.swift
//  modlr3d
//
//  The exact solid of a designed sweep, built from `SweepLayout`:
//
//  - no twist, no end scale: one pipe along the exact path, so an arc in the
//    path gives one torus wall, not a row of facets;
//  - twist or end scale: each run between corners is skinned through its
//    sections and the runs are united; a Round corner adds its rounded
//    outside.
//
//  The tool's preview and the feature evaluation both build through here.
//

import Euclid
import Foundation
import simd

nonisolated enum SweepSolidKit {

    struct Failure: Error, Equatable {
        var message: String
        /// False when the build was cancelled: it says nothing about the input.
        var isFinal = true

        static var invalid: Failure { Failure(message: L("The swept body wouldn't be valid.")) }
    }

    /// Kernel sections may sit further apart than the display's: the walls
    /// are smooth through them.
    static let maxTurn = 10.0 * Double.pi / 180
    static let maxTwist = 15.0 * Double.pi / 180

    /// The whole solid, holes cut. `node` names the faces where the kernel
    /// reports where they came from (a plain pipe).
    static func build(profile: Profile, holes: [Profile], plane: SketchPlane, design: SweepDesign,
                      node: FeatureID? = nil) -> Result<(solid: BRepHandle, names: [Int: ElementName]), Failure> {
        let layout: SweepLayout
        switch SweepLayout.make(design: design, profile: profile, plane: plane,
                                maxTurn: maxTurn, maxTwist: maxTwist) {
        case let .success(made): layout = made
        case let .failure(problem): return .failure(Failure(message: problem.message))
        }
        func tube(_ loop: Profile) -> Result<(BRepHandle, [Int: ElementName]), Failure> {
            guard !layout.twistsOrScales else { return skinned(loop, layout: layout).map { ($0, [:]) } }
            let history = node == nil ? nil : OCCTShapeHistory()
            guard let pipe = OCCTKernel.pipeSolid(
                loop: loop, start: layout.startPlane, path: layout.path,
                fixed: design.orientation == .parallelToProfile,
                roundCorners: design.corner == .round, history: history) else { return .failure(.invalid) }
            guard let node, let history else { return .success((pipe, [:])) }
            return .success((pipe, ElementNaming.extrudeNames(
                creator: node, ancestry: ShapeAncestry(history), outer: loop, holes: [])))
        }
        var solid: BRepHandle, names: [Int: ElementName]
        switch tube(profile) {
        case let .success(made): (solid, names) = made
        case let .failure(failure): return .failure(failure)
        }
        for hole in holes {
            switch tube(hole) {
            case let .failure(failure): return .failure(failure)
            case let .success((bore, boreNames)):
                switch OCCTKernel.booleanResultWithAncestry(solid, bore, op: OCCTKernel.booleanOp(.subtract)) {
                case let .failure(error):
                    return .failure(Failure(message: error.message, isFinal: error.isFinal))
                case let .success((outcome, ancestry)):
                    solid = outcome.handle
                    if let node {
                        names = ElementNaming.composeNames(operation: node, ancestry: ancestry,
                                                           inputNames: [names, boreNames])
                    }
                }
            }
        }
        return .success((solid, names))
    }

    private static func skinned(_ loop: Profile, layout: SweepLayout) -> Result<BRepHandle, Failure> {
        var parts: [BRepHandle] = []
        for (i, run) in layout.runs.enumerated() {
            let twisted = abs(layout.design.twist.value) > 1e-9
            // Straight and only scaled: two sections make it exactly.
            let plain = run.isStraight && !twisted
            let sections = plain ? [run.sections[0], run.sections[run.sections.count - 1]] : run.sections
            guard let part = OCCTKernel.skinSolid(loop: loop, sections: sections, ruled: plain) else {
                return .failure(.invalid)
            }
            parts.append(part)
            guard i < layout.bends.count else { continue }
            switch OCCTKernel.bendSolid(loop: loop, bend: layout.bends[i]) {
            case let .solid(bend): parts.append(bend)
            case .nothing: break
            case .failed: return .failure(.invalid)
            }
        }
        var solid = parts[0]
        for part in parts.dropFirst() {
            switch OCCTKernel.booleanResult(solid, part, op: OCCTKernel.booleanOp(.union)) {
            case let .success(outcome): solid = outcome.handle
            case let .failure(error): return .failure(Failure(message: error.message, isFinal: error.isFinal))
            }
        }
        return .success(solid)
    }

    /// A mesh to show and measure the solid by, and its render buffers with
    /// what they know about its edges.
    struct DisplayMesh {
        var euclid: Euclid.Mesh
        var render: RenderMesh
    }

    /// A body for the tool or the evaluation: the exact solid under the mesh
    /// that is shown for it. The light preview mesh, except at a Round
    /// corner, where that mesh overlaps itself and the kernel's own is used.
    static func displayMesh(solid: BRepHandle, plan: ApproximateSweep.Plan,
                            design: SweepDesign) -> DisplayMesh? {
        if design.corner == .round, design.orientation == .normalToPath {
            var body = Body(id: BodyID(), name: "", transform: .identity, primitive: nil,
                            euclidMesh: Euclid.Mesh([]), revision: 0)
            guard body.adoptBRep(solid, buildingEuclid: true) else { return nil }
            return body.euclid.map { DisplayMesh(euclid: $0, render: body.render) }
        }
        guard case let .success(layout) = ApproximateSweep.layout(plan, design: design) else { return nil }
        return ApproximateSweep.displayMesh(plan, layout: layout)
    }
}
