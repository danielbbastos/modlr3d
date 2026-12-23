//
//  FeatureGraph+EvalLoft.swift
//  modlr3d
//
//  The Loft tool's loft (`LoftDesign`): sections from sketch profiles or
//  planar body faces, one layout for mesh and solid, and the exact solid
//  whenever the kernel can make one — else the mesh, with a warning.
//

import Euclid
import Foundation
import simd

nonisolated enum LoftSectionResolution {
    case section(LoftSectionInput)
    case failed(FeatureError)
}

nonisolated extension FeatureGraph {

    func evalDesignedLoft(
        _ node: FeatureNode, design: LoftDesign, boolean: BooleanIntent,
        into state: inout EvalState, next nextRevision: () -> UInt64
    ) {
        var sections: [LoftSectionInput] = []
        for ref in design.sections {
            switch Self.resolveLoftSection(ref, in: state) {
            case let .section(section): sections.append(section)
            case let .failed(error):
                state.errors[node.id] = error
                return
            }
        }
        let layout: LoftLayout
        switch ApproximateLoft.plan(design: design, sections: sections) {
        case let .success(made): layout = made
        case let .failure(problem):
            state.errors[node.id] = .kernelFailure(problem.message)
            return
        }
        // The one guard for tool and evaluation: the kernel would build a
        // solid that runs into itself.
        guard !layout.selfIntersects() else {
            state.errors[node.id] = .kernelFailure(LoftLayout.Problem.crossesItself.message)
            return
        }
        guard OCCTKernel.useOCCTAsSourceOfTruth else {
            emitFullSolid(node, mesh: ApproximateLoft.euclidMesh(layout), boolean: boolean,
                          scheme: .generic, into: &state, next: nextRevision)
            return
        }
        switch LoftSolidKit.build(layout: layout, firstProfile: sections[0].profile,
                                  firstHoles: sections[0].holes, node: node.id) {
        case let .exact(solid, names, _):
            emitFullSolid(node, mesh: ApproximateLoft.euclidMesh(layout), brep: solid, kernelNames: names,
                          boolean: boolean, scheme: .generic, into: &state, next: nextRevision)
            // The loft was exact, but joining it to a mesh body (or a boolean
            // the kernel gave up on) leaves a mesh: never silently.
            if state.errors[node.id] == nil, let id = Self.loftResultBodyID(node, boolean: boolean),
               let body = state.bodies[id], body.brep == nil {
                state.warnings[node.id] = LoftSolidKit.meshResultWarning
            }
        case let .meshFallback(_, warning):
            state.warnings[node.id] = warning
            emitFullSolid(node, mesh: ApproximateLoft.euclidMesh(layout), boolean: boolean,
                          scheme: .generic, into: &state, next: nextRevision)
        case let .refused(message):
            state.errors[node.id] = .kernelFailure(message)
        case .cancelled:
            state.errors[node.id] = .kernelFailure(L("The loft was stopped before it finished."))
        }
    }

    /// The body the loft's result lands in.
    static func loftResultBodyID(_ node: FeatureNode, boolean: BooleanIntent) -> BodyID? {
        boolean.op == .newBody ? node.outputBodyIDs.first : boolean.resolvedTargets.first?.bodyID
    }

    /// One section as the layout reads it: a sketch profile on its sketch's
    /// plane, or a planar body face with the walls around it.
    static func resolveLoftSection(_ ref: LoftSectionRef,
                                   in state: EvalState) -> LoftSectionResolution {
        switch ref {
        case let .profile(profileRef):
            guard let (outer, holes) = state.resolveProfile(profileRef),
                  let plane = state.resolvePlane(PlaneRef(source: .sketch(profileRef.sketchID))) else {
                return .failed(.brokenRef("loft section profile/plane unresolved"))
            }
            return .section(LoftSectionInput(profile: outer, holes: holes, plane: plane))
        case let .face(faceRef):
            guard let body = state.bodies[faceRef.body.bodyID] else {
                return .failed(.brokenRef("loft section body unresolved"))
            }
            guard let resolved = state.naming.resolve(faceRef, in: body, table: state.faceTables[body.id]) else {
                return .failed(.brokenRef("loft section face did not resolve"))
            }
            guard let planar = resolved.planar else {
                return .failed(.kernelFailure(L("A loft section must be a flat face.")))
            }
            guard let section = loftSection(of: body, face: planar) else {
                return .failed(.kernelFailure(L("A loft section must be a flat face.")))
            }
            return .section(section)
        }
    }

    /// A planar face of `body` as a world-space section: from the exact
    /// solid when there is one (with the walls around it), else the face's
    /// outline. The Loft tool reads faces through this too, so its preview
    /// matches the rebuild.
    static func loftSection(of body: Body, face planar: PlanarFace) -> LoftSectionInput? {
        var section: LoftSectionInput?
        if let brep = body.brep, let inside = OCCTKernel.interiorPoint(of: planar.triangles, in: body.render),
           let index = OCCTKernel.nearestFaceIndex(brep, to: inside,
                                                    tolerance: OCCTKernel.matchTolerance(for: brep)) {
            // A curved face's flat facet is no section.
            guard let exact = OCCTKernel.loftSection(brep, faceIndex: index) else { return nil }
            section = exact
        }
        if section == nil { section = meshFaceSection(planar) }
        guard var placed = section else { return nil }
        if body.transform != .identity { placed = transformed(placed, by: body.transform) }
        return placed
    }

    /// A mesh body's face: its outline polygon, no walls to follow.
    private static func meshFaceSection(_ face: PlanarFace) -> LoftSectionInput? {
        guard face.outline.count >= 3 else { return nil }
        let plane = SketchPlane(origin: face.origin, xAxis: face.basisX, yAxis: face.basisY)
        func polygon(_ loop: [SIMD2<Double>]) -> Profile {
            Profile(loop: loop, kind: .polygonal, sourceEntityIDs: [])
        }
        return LoftSectionInput(profile: polygon(face.outline), holes: face.holes.map(polygon), plane: plane)
    }

    private static func transformed(_ section: LoftSectionInput, by t: Transform3D) -> LoftSectionInput {
        var out = section
        // The plane's axes stay unit length, so a scaled body scales the profile.
        out.profile = scaled(section.profile, by: t.scale)
        out.holes = section.holes.map { scaled($0, by: t.scale) }
        out.curves = section.curves.map { $0.map { $0?.map { $0.map { p in
            SIMD3(p.x * t.scale, p.y * t.scale, p.z)
        } } } }
        out.plane = SketchPlane(origin: t.applying(to: section.plane.origin),
                                xAxis: t.rotation.act(section.plane.xAxis),
                                yAxis: t.rotation.act(section.plane.yAxis))
        out.walls = section.walls.map { walls in
            LoftRimWalls(loops: walls.loops.map { $0.map { $0.map { s in
                LoftRimWalls.Sample(point: t.applying(to: s.point), tangent: t.rotation.act(s.tangent),
                                    normal: t.rotation.act(s.normal))
            } } })
        }
        return out
    }

    /// A face's profile (lines, arcs, splines through points or a circle)
    /// about its plane's origin.
    private static func scaled(_ profile: Profile, by k: Double) -> Profile {
        guard k != 1 else { return profile }
        var kind = profile.kind
        if case let .circle(center, radius) = kind { kind = .circle(center: center * k, radius: radius * k) }
        let segments = profile.segments.map { s in
            Profile.Segment(start: s.start * k, end: s.end * k, mid: s.mid.map { $0 * k },
                            controlPoints: s.controlPoints.map { $0.map { $0 * k } }, closed: s.closed)
        }
        return Profile(loop: profile.loop.map { $0 * k }, kind: kind,
                       sourceEntityIDs: profile.sourceEntityIDs, segments: segments)
    }
}
