//
//  ExtrudeCutKit.swift
//  modlr3d
//
//  An Extrude subtract, union or intersect on one analytic body, for the
//  commits feature replay can't own (no history — an imported STEP part — or
//  a replay that declined): the same OCCT prism and boolean as the
//  evaluator, so a solid never degrades to a mesh. A union used to go
//  through the mesh: the imported part lost its B-rep, its rounds became
//  facets, and a face beside one could no longer be picked flat or pushed.
//

import Foundation
import simd
import Euclid

nonisolated enum ExtrudeCutKit {

    enum Outcome {
        case cut(Body)
        case failed(String)
        /// Mesh-only target, or no analytic prism: the mesh path owns it.
        case declined
    }

    static func cut(
        _ target: Body, outer: Profile, holes: [Profile],
        extras: [(profile: Profile, holes: [Profile])],
        plane: SketchPlane, distance: Double, symmetric: Bool,
        kind: BooleanKind = .subtract
    ) -> Outcome {
        guard OCCTKernel.useOCCTAsSourceOfTruth, let brep = target.brep,
              let world = OCCTKernel.transformed(brep, by: target.transform)
        else { return .declined }
        let z = OCCTKernel.extrudeZRange(distance: distance, symmetric: symmetric,
                                         cut: kind == .subtract)
        guard let tool = OCCTKernel.extrudeSolid(
            outer: outer, holes: holes, extras: extras,
            zMin: z.zMin, zMax: z.zMax,
            origin: plane.origin, xAxis: plane.xAxis, yAxis: plane.yAxis, normal: plane.normal)
        else { return .declined }

        switch OCCTKernel.booleanResult(world, tool, op: OCCTKernel.booleanOp(kind)) {
        case let .failure(error):
            // A union or intersect the kernel refuses (an empty intersect is
            // one) goes back to the mesh path, which reports it as it always
            // has; only a cut fails here.
            guard kind == .subtract else { return .declined }
            return .failed(L("The cut in “\(target.name)” failed: \(error.message)"))
        case let .success(outcome):
            // A union that leaves separate solids (the prism only touches
            // the part, or misses it) is not one body: the mesh path decides
            // what to do with it, as it always has.
            if kind != .subtract, outcome.solidCount > 1 { return .declined }
            // Keep the pivot; rotation and scale bake in, as on the mesh path.
            let pivot = target.transform.translation
            var toLocal = Transform3D.identity
            toLocal.translation = -pivot
            var placed = Transform3D.identity
            placed.translation = pivot
            var body = Body(
                id: target.id, name: target.name, transform: placed, primitive: nil,
                euclidMesh: Euclid.Mesh([]), revision: 0)
            guard let local = OCCTKernel.transformed(outcome.handle, by: toLocal),
                  body.adoptBRep(local)
            else {
                // Nothing left: a cut says so here; an empty intersect goes
                // back to the mesh path, which reports it and closes the tool.
                if kind != .subtract { return .declined }
                return .failed(L("The cut removed all of “\(target.name)”, so nothing was changed."))
            }
            return .cut(body)
        }
    }
}
