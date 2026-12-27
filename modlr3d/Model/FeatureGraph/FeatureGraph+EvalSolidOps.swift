//
//  FeatureGraph+EvalSolidOps.swift
//  modlr3d
//
//  Extracted from FeatureGraph.swift: Revolve, sweep, loft, draft, mirror, pattern.
//

import Foundation
import simd
import Euclid
import os

nonisolated extension FeatureGraph {
    /// Emit a freshly built world-space `mesh` as either a NEW body or a boolean
    /// into an existing target. Unlike extrude's cut (which uses a padded overlap
    /// prism), revolve/sweep/loft merge the FULL solid: the tool is `mesh` wrapped
    /// in an identity `Body` and fed straight to `KernelOps.boolean`.
    /// Emit a whole-solid feature's result.
    ///
    /// `brep` is the ANALYTIC solid when the op could build one. It is adopted
    /// rather than merely stored, so the rendered mesh comes from OCCT's
    /// tessellation of the exact shape — a revolved circle then renders as a
    /// true torus instead of a 48-gon approximation, and every downstream
    /// fillet, boolean and STEP export stays exact. Nil keeps the Euclid mesh
    /// exactly as before, which is what a sweep along a path OCCT refuses, or
    /// a loft with holes, still needs.
    func emitFullSolid(
        _ node: FeatureNode,
        mesh: Euclid.Mesh,
        render: RenderMesh? = nil,
        brep: BRepHandle? = nil,
        kernelNames: [Int: ElementName] = [:],
        boolean: BooleanIntent,
        scheme: FaceScheme,
        into state: inout EvalState,
        next nextRevision: () -> UInt64
    ) {
        guard !mesh.polygons.isEmpty else {
            state.errors[node.id] = .emptyGeometry
            return
        }

        if boolean.op == .newBody {
            guard let id = node.outputBodyIDs.first else {
                state.errors[node.id] = .brokenRef("node has no output BodyID")
                return
            }
            let revision = nextRevision()
            var body = render.map {
                Body(id: id, name: node.name, euclidMesh: mesh, render: $0, revision: revision)
            } ?? Body(id: id, name: node.name, euclidMesh: mesh, revision: revision)
            if OCCTKernel.useOCCTAsSourceOfTruth, let brep {
                // ASSIGN, do not adopt. Adopting would replace the render with
                // OCCT's own tessellation, and for a revolved circle that is
                // 49,928 triangles against the Euclid mesh's 4,608 — measured.
                // The naming pass that follows scales badly in the triangle
                // count (`faceTable` already takes ~65 s on the 4,608-triangle
                // version), so adopting turns a slow step into an unusable one.
                //
                // Assigning gets what this work is actually for: the body
                // carries an exact solid, so STEP export, analytic fillets and
                // OCCT booleans all work on it. The render stays the mesh the
                // user already saw. Same split the box primitive uses.
                body.brep = brep
            }
            let table = state.naming.faceTable(for: body, createdBy: node.id, scheme: scheme)
            state.put(body, table: table)
            // The COMPOSABLE identity layer (kernel-face indices → names).
            // No table attach here: the render is NOT the kernel
            // tessellation, so the triangle channel cannot align — but the
            // kernel-side consumers (/v1/faces, identity blends, boolean
            // composition) key on indices and work regardless.
            if body.brep != nil, !kernelNames.isEmpty {
                state.kernelNames[id] = kernelNames
            }
            return
        }

        guard let kind = boolean.op.kernelKind else {
            state.errors[node.id] = .kernelFailure("unsupported boolean op")
            return
        }
        guard let targetRef = boolean.resolvedTargets.first,
              let target = state.bodies[targetRef.bodyID] else {
            state.errors[node.id] = .brokenRef("boolean target unresolved")
            return
        }
        // The full solid, wrapped identity so KernelOps.boolean bakes no extra
        // transform (mesh already lives in the shared world space). The brep,
        // when there is one, rides along so the OCCT composition below sees
        // the tool exactly as a boolean node would.
        var toolBody = Body(
            id: BodyID(), name: "\(node.name) tool", transform: .identity, primitive: nil,
            euclidMesh: mesh, revision: 0)
        toolBody.brep = brep
        let toolTable = state.naming.faceTable(for: toolBody, createdBy: node.id, scheme: scheme)

        // OCCT FIRST, Euclid only when OCCT declines — the same order
        // `evalExtrude`'s boolean branch and `evalBoolean` already follow.
        // This branch used to run the Euclid CSG unconditionally and then
        // ASSIGN the OCCT result's brep over it, which was not merely wasted
        // work: it KILLED the app. A loft whose top section sits exactly on
        // the target's bottom face (a motor end cap, 2026-09-02)
        // hands the Euclid union two coincident coplanar caps whose edges
        // disagree at the 1e-6 level — the target's CSG mesh is rebuilt from
        // Float32 render buffers, the tool's is Double — and the BSP clip
        // leaves a wall polygon with four vertices 5e-7 mm apart. Its
        // triangulation drops the sliver, the mesh is no longer watertight,
        // and Euclid's own `assert` on the carried watertight claim trapped
        // the process with no crash report. Adopting OCCT's fused solid
        // (render, edges AND euclid from its tessellation) never touches
        // the Euclid CSG for the analytic case at all. When OCCT OWNS the op
        // (both sides analytic) and fails for cause, surface it: shipping
        // the mesh result would silently drop the brep on the next save.
        var result: Body?
        var resultHandle: BRepHandle?
        var resultNames: [Int: ElementName] = [:]
        switch OCCTKernel.composedBooleanResultWithAncestry(kind, target: target, tool: toolBody) {
        case let .success((outcome, ancestry)):
            var body = Body(
                id: target.id, name: target.name, transform: .identity, primitive: nil,
                euclidMesh: Euclid.Mesh([]), revision: nextRevision())
            if body.adoptBRep(outcome.handle) {
                result = body
                resultHandle = outcome.handle
                // Inherit / mint through the boolean's ancestry: the target's
                // own names and the tool's (this node's walls and caps).
                resultNames = ElementNaming.composeNames(
                    operation: node.id, ancestry: ancestry,
                    inputNames: [state.kernelNames[target.id] ?? [:], kernelNames])
            }
        case let .failure(error):
            state.errors[node.id] = .kernelFailure("boolean: \(error.message)")
            return
        case nil:
            break  // an operand is mesh-only — Euclid legitimately owns it
        }
        if result == nil {
            // Either operand is mesh-only (a holed loft, an imported mesh), or
            // OCCT produced something that would not tessellate.
            let resultMesh = KernelOps.boolean(kind, target: target, tool: toolBody)
            guard !resultMesh.polygons.isEmpty else {
                state.errors[node.id] = .emptyGeometry
                return
            }
            result = Body(
                id: target.id, name: target.name, transform: .identity, primitive: nil,
                euclidMesh: resultMesh, revision: nextRevision())
        }
        guard let result else {
            state.errors[node.id] = .emptyGeometry
            return
        }
        let inputTables = [state.faceTables[target.id], toolTable].compactMap { $0 }
        var table = state.naming.propagate(inputs: inputTables, output: result, op: .boolean(kind))
        if let resultHandle, !resultNames.isEmpty {
            table = ElementNaming.attach(
                resultNames, to: table,
                channel: OCCTKernel.renderMeshFaceChannel(from: resultHandle))
        }
        state.put(result, table: table)
        if !resultNames.isEmpty { state.kernelNames[result.id] = resultNames }
    }

    /// What a revolve without a B-rep reports: nothing to build, or a body
    /// OCCT refused. Nil when the brep exists.
    static func revolveFailure(mesh: Euclid.Mesh, brep: BRepHandle?) -> FeatureError? {
        guard brep == nil else { return nil }
        return mesh.polygons.isEmpty
            ? .emptyGeometry
            : .kernelFailure(L("The revolved body wouldn't be valid."))
    }

    func evalRevolve(
        _ node: FeatureNode,
        profileRef: ProfileRef,
        planeRef: PlaneRef,
        axisRef: AxisRef,
        angle: Expr,
        boolean: BooleanIntent,
        elevation: Expr? = nil,
        into state: inout EvalState,
        next nextRevision: () -> UInt64
    ) {
        guard let plane = state.resolvePlane(planeRef) else {
            state.errors[node.id] = .brokenRef("revolve plane unresolved")
            return
        }
        guard let (outer, holes) = state.resolveProfile(profileRef) else {
            state.errors[node.id] = .brokenRef("revolve profile unresolved")
            return
        }
        guard let axis = state.resolveAxis(axisRef) else {
            state.errors[node.id] = .brokenRef("revolve axis unresolved")
            return
        }
        // `RevolveAxis` is 2D IN THE SKETCH PLANE, while OCCT wants a world
        // axis — lift it through the plane's own basis rather than assuming
        // the two agree.
        let axisWorldOrigin = plane.origin
            + plane.xAxis * axis.point.x + plane.yAxis * axis.point.y
        let axisWorldDirection =
            plane.xAxis * axis.direction.x + plane.yAxis * axis.direction.y
        let history: OCCTShapeHistory? =
            OCCTKernel.useOCCTAsSourceOfTruth ? OCCTShapeHistory() : nil

        let mesh: Euclid.Mesh
        let brep: BRepHandle?
        if let elevation {
            // The one guard for tool, evaluation and agent: the kernel itself
            // accepts a coil that runs into itself, so nothing reaches it
            // before the plan passes `RevolveValidity`.
            guard let plan = ApproximateRevolve.plan(profile: outer, holes: holes,
                                                     plane: plane, axis: axis) else {
                state.errors[node.id] = .emptyGeometry
                return
            }
            let verdict = RevolveValidity.check(plan, angleDegrees: angle.value,
                                                elevation: elevation.value)
            if let message = RevolveValidity.message(verdict) {
                state.errors[node.id] = .kernelFailure(message)
                return
            }
            mesh = ApproximateRevolve.euclidMesh(plan, angleDegrees: angle.value,
                                                 elevation: elevation.value)
            if OCCTKernel.useOCCTAsSourceOfTruth {
                brep = elevation.value == 0
                    ? OCCTKernel.revolveSolid(
                        outer: outer, holes: holes, plane: plane,
                        axisOrigin: axisWorldOrigin, axisDirection: axisWorldDirection,
                        angleRadians: angle.value * .pi / 180, history: history)
                    : OCCTKernel.coilSolid(
                        outer: outer, holes: holes, plane: plane,
                        axisOrigin: axisWorldOrigin, axisDirection: axisWorldDirection,
                        angleRadians: angle.value * .pi / 180, elevation: elevation.value,
                        history: history)
            } else {
                brep = nil
            }
        } else {
            // KernelOps.revolve returns an EMPTY mesh when the profile crosses/collapses
            // onto the axis — reported as .emptyGeometry.
            mesh = KernelOps.revolve(
                profile: outer, holes: holes, in: plane, axis: axis, angle: angle.value)
            // Analytic revolve: a revolved circle is a torus, not 48 flat strips —
            // and until this landed, a revolve was the commonest way to end up with
            // a brep-less body, which then took the slow mesh path for every fillet
            // and could not be exported to STEP at all.
            brep = OCCTKernel.useOCCTAsSourceOfTruth
                ? OCCTKernel.revolveSolid(
                    outer: outer, holes: holes, plane: plane,
                    axisOrigin: axisWorldOrigin, axisDirection: axisWorldDirection,
                    angleRadians: angle.value * .pi / 180,
                    history: history)
                : nil
        }
        // A revolve OCCT refused, flat or elevated, is an error before any
        // boolean, not a mesh-only body that would silently lose STEP and blends.
        if OCCTKernel.useOCCTAsSourceOfTruth,
           let failure = Self.revolveFailure(mesh: mesh, brep: brep) {
            state.errors[node.id] = failure
            return
        }
        let names = (brep != nil ? history : nil).map {
            ElementNaming.extrudeNames(creator: node.id,
                                       ancestry: ShapeAncestry($0),
                                       outer: outer, holes: holes)
        } ?? [:]
        emitFullSolid(node, mesh: mesh, brep: brep, kernelNames: names,
                      boolean: boolean, scheme: .revolve,
                      into: &state, next: nextRevision)
    }

    func evalSweep(
        _ node: FeatureNode,
        profileRef: ProfileRef,
        planeRef: PlaneRef,
        spine: [PointWrapper],
        boolean: BooleanIntent,
        helix: HelixSpec? = nil,
        design: SweepDesign? = nil,
        into state: inout EvalState,
        next nextRevision: () -> UInt64
    ) {
        guard let plane = state.resolvePlane(planeRef) else {
            state.errors[node.id] = .brokenRef("sweep plane unresolved")
            return
        }
        guard let (outer, holes) = state.resolveProfile(profileRef) else {
            state.errors[node.id] = .brokenRef("sweep profile unresolved")
            return
        }
        if let design {
            evalDesignedSweep(node, outer: outer, holes: holes, plane: plane, design: design,
                              boolean: boolean, into: &state, next: nextRevision)
            return
        }
        let spinePts = spine.map(\.point)   // WORLD-space 3D points
        // The render mesh follows the sampled polyline either way; the B-rep
        // follows the EXACT helix when the node carries one (`HelixSpec`).
        let mesh = SweepLoftKit.sweep(profile: outer, holes: holes, in: plane, alongPath: spinePts, helix: helix)
        var brep: BRepHandle? = nil
        var names: [Int: ElementName] = [:]
        if OCCTKernel.useOCCTAsSourceOfTruth {
            // Sweep the OUTER alone, named from its profile; then each hole as
            // its own tube, named from ITS hole entity, subtracted with
            // ancestry and composed — exactly as the drafted bore does. The
            // bridge's own in-sweep cut would leave the bore walls nameless
            // (its history covers the outer sweep only), so a holed sweep's
            // bore could only be found by geometry, never by identity.
            let history = OCCTShapeHistory()
            guard var solid = OCCTKernel.sweepSolid(outer: outer, holes: [], plane: plane,
                                                    spine: spinePts, helix: helix, history: history) else {
                emitFullSolid(node, mesh: mesh, brep: nil, kernelNames: [:],
                              boolean: boolean, scheme: .generic,
                              into: &state, next: nextRevision)
                return
            }
            names = ElementNaming.extrudeNames(creator: node.id, ancestry: ShapeAncestry(history),
                                               outer: outer, holes: [])
            for hole in holes {
                let boreHistory = OCCTShapeHistory()
                guard let bore = OCCTKernel.sweepSolid(outer: hole, holes: [], plane: plane,
                                                       spine: spinePts, helix: helix, history: boreHistory) else {
                    state.errors[node.id] = .kernelFailure("sweep hole tube failed")
                    return
                }
                let boreNames = ElementNaming.extrudeNames(creator: node.id, ancestry: ShapeAncestry(boreHistory),
                                                           outer: hole, holes: [])
                switch OCCTKernel.booleanResultWithAncestry(solid, bore, op: OCCTKernel.booleanOp(.subtract)) {
                case let .success((outcome, ancestry)):
                    solid = outcome.handle
                    names = ElementNaming.composeNames(operation: node.id, ancestry: ancestry,
                                                       inputNames: [names, boreNames])
                case let .failure(error):
                    state.errors[node.id] = .kernelFailure("sweep hole cut: \(error.message)")
                    return
                }
            }
            brep = solid
        }
        emitFullSolid(node, mesh: mesh, brep: brep, kernelNames: names,
                      boolean: boolean, scheme: .generic,
                      into: &state, next: nextRevision)
    }

    /// The Sweep tool's sweep: the same layout, mesh and solid its preview
    /// was built from.
    private func evalDesignedSweep(
        _ node: FeatureNode, outer: Profile, holes: [Profile], plane: SketchPlane,
        design: SweepDesign, boolean: BooleanIntent,
        into state: inout EvalState, next nextRevision: () -> UInt64
    ) {
        guard let plan = ApproximateSweep.plan(profile: outer, holes: holes, plane: plane) else {
            state.errors[node.id] = .emptyGeometry
            return
        }
        // The one guard for tool and evaluation: the kernel itself accepts a
        // pipe that runs into itself.
        let layout: SweepLayout
        switch ApproximateSweep.layout(plan, design: design) {
        case let .success(made): layout = made
        case let .failure(problem):
            state.errors[node.id] = .kernelFailure(problem.message)
            return
        }
        guard OCCTKernel.useOCCTAsSourceOfTruth else {
            let shown = ApproximateSweep.displayMesh(plan, layout: layout)
            emitFullSolid(node, mesh: shown.euclid, render: shown.render, boolean: boolean,
                          scheme: .generic, into: &state, next: nextRevision)
            return
        }
        switch SweepSolidKit.build(profile: outer, holes: holes, plane: plane, design: design, node: node.id) {
        case let .failure(failure):
            state.errors[node.id] = .kernelFailure(failure.message)
        case let .success((solid, names)):
            guard let mesh = SweepSolidKit.displayMesh(solid: solid, plan: plan, design: design) else {
                state.errors[node.id] = .kernelFailure(SweepSolidKit.Failure.invalid.message)
                return
            }
            emitFullSolid(node, mesh: mesh.euclid, render: mesh.render, brep: solid, kernelNames: names,
                          boolean: boolean,
                          scheme: .generic, into: &state, next: nextRevision)
        }
    }

    func evalLoft(
        _ node: FeatureNode,
        sectionRefs: [ProfileRef],
        boolean: BooleanIntent,
        into state: inout EvalState,
        next nextRevision: () -> UInt64
    ) {
        // Resolve each section's profile (outer + holes) AND its plane, in order.
        // ANY unresolvable section is a broken reference: error out rather than
        // silently lofting a subset (e.g. deleting a middle section's sketch must
        // surface a broken-ref badge, not reshape the body into an A->C loft the
        // user never authored). Matches revolve/sweep/mirror's error contract.
        var sections: [(profile: Profile, holes: [Profile], plane: SketchPlane)] = []
        for ref in sectionRefs {
            guard let (outer, holes) = state.resolveProfile(ref),
                  let plane = state.resolvePlane(PlaneRef(source: .sketch(ref.sketchID))) else {
                state.errors[node.id] = .brokenRef("loft section profile/plane unresolved")
                return
            }
            sections.append((outer, holes, plane))
        }
        guard sections.count >= 2 else {
            state.errors[node.id] = .brokenRef("loft needs >= 2 sections")
            return
        }
        let mesh = SweepLoftKit.loft(profiles: sections)
        // OCCT's ThruSections takes ONE wire per section, so a section with
        // holes cannot be expressed; those keep the mesh result rather than
        // silently losing their inner loops.
        let analytic = OCCTKernel.useOCCTAsSourceOfTruth
            && sections.allSatisfy { $0.holes.isEmpty }
        let history: OCCTShapeHistory? = analytic ? OCCTShapeHistory() : nil
        let brep = analytic
            ? OCCTKernel.loftSolid(sections: sections.map { ($0.profile, $0.plane) },
                                   history: history)
            : nil
        // Walls are named for the FIRST section's profile edges (ThruSections
        // makes one lateral face per corresponding edge column); the two caps
        // come from FirstShape/LastShape. Later sections' identities are not
        // separately expressible — a wall spans them all — which is the
        // deferred half of loft naming the design doc records.
        let names = (brep != nil ? history : nil).map {
            ElementNaming.extrudeNames(creator: node.id,
                                       ancestry: ShapeAncestry($0),
                                       outer: sections[0].profile, holes: [])
        } ?? [:]
        emitFullSolid(node, mesh: mesh, brep: brep, kernelNames: names,
                      boolean: boolean, scheme: .generic,
                      into: &state, next: nextRevision)
    }

    /// Extrude with draft: loft the profile to an OFFSET copy of itself
    /// `distance` away, so the walls slope by `taperAngle`. A positive angle
    /// CONTRACTS the section along the extrude direction (mould-release draft —
    /// wider at the base); offset = −tan(angle)·distance. Slice 1: hole-free
    /// profiles, single direction (see `docs/DRAFT_TAPER_DESIGN.md`).
    func evalDraftExtrude(
        _ node: FeatureNode,
        profileRef: ProfileRef,
        planeRef: PlaneRef,
        distance: Expr,
        taperAngle: Expr,
        symmetric: Bool,
        boolean: BooleanIntent,
        into state: inout EvalState,
        next nextRevision: () -> UInt64
    ) {
        guard let (outer, holes) = state.resolveProfile(profileRef) else {
            state.errors[node.id] = .brokenRef("draft-extrude profile unresolved")
            return
        }
        guard let plane = state.resolvePlane(planeRef) else {
            state.errors[node.id] = .brokenRef("draft-extrude plane unresolved")
            return
        }
        let d = distance.value
        guard abs(d) > 1e-9 else {
            state.errors[node.id] = .kernelFailure("draft-extrude distance must be non-zero")
            return
        }
        // The outer boundary contracts along the extrude by `offsetDistance`;
        // every HOLE offsets the OPPOSITE way (a bore widens toward the far
        // end, so a core pin releases), keeping the wall's draft consistent.
        // `symmetric` drafts BOTH ways from the sketch plane (±d), so the base
        // profile is the widest section in the middle and both ends taper.
        let offsetDistance = -tan(taperAngle.value * .pi / 180) * d
        func polyProfile(_ loop: [SIMD2<Double>], from src: Profile) -> Profile {
            // POLYLINE sections so the loft matches edge-for-edge (a conic base
            // against a polygonal top would desync ThruSections).
            Profile(loop: loop, kind: .polygonal,
                    sourceEntityIDs: src.sourceEntityIDs, edgeEntityIDs: src.edgeEntityIDs)
        }
        // A concentric circle at `radius`, kept as an exact conic so the loft
        // reads its `.circle` kind and builds a single conic wire.
        func circleProfile(center: SIMD2<Double>, radius: Double, from src: Profile) -> Profile {
            let n = ProfileDetector.circleSegments
            let loop = (0..<n).map { i -> SIMD2<Double> in
                let a = Double(i) / Double(n) * 2 * Double.pi
                return center + SIMD2(cos(a), sin(a)) * radius
            }
            return Profile(loop: loop, kind: .circle(center: center, radius: radius),
                           sourceEntityIDs: src.sourceEntityIDs)
        }
        // For a profile, the base (at the sketch plane) and its offset copy.
        func sections(_ p: Profile, offsetBy dist: Double) -> (base: Profile, offset: Profile)? {
            // A circle's offset is EXACT — a concentric circle of radius ± dist.
            // This sidesteps OCC's single-edge-wire 2D offset (the gotcha
            // FreeCAD flags) AND lofts conic→conic, so a drafted circle becomes
            // a true cone frustum with ONE conical wall, not a 48-facet shell.
            if case let .circle(center, radius) = p.kind {
                let newRadius = radius + dist          // +dist expands, −dist contracts
                guard newRadius > 1e-6 else { return nil }
                return (p, circleProfile(center: center, radius: newRadius, from: p))
            }
            // A boundary WITH arcs (rounded rectangle, slot): offset the exact
            // segments — lines shift, arcs stay concentric — and loft both
            // sections on the segments channel, so a drafted arc wall is a true
            // cone. Both sections are tessellated by the same sampler so the
            // render loft pairs points 1:1. A joint that is not exactly
            // offsettable (nil) falls through to the polygon path below.
            if p.segments.contains(where: { $0.mid != nil }),
               let off = SegmentOffset.offset(p.segments, by: dist) {
                func exact(_ segs: [Profile.Segment]) -> Profile {
                    Profile(loop: SegmentOffset.loop(from: segs), kind: .polygonal,
                            sourceEntityIDs: p.sourceEntityIDs, segments: segs,
                            segmentEntityIDs: p.segmentEntityIDs)
                }
                return (exact(p.segments), exact(off))
            }
            guard let off = ProfileOffset.offsetLoop(p.loop, by: dist) else { return nil }
            return (polyProfile(p.loop, from: p), polyProfile(off, from: p))
        }
        guard let outerS = sections(outer, offsetBy: offsetDistance) else {
            state.errors[node.id] = .kernelFailure(
                "the taper offsets the profile into itself — reduce the angle or the depth")
            return
        }
        var holeS: [(base: Profile, offset: Profile)] = []
        for hole in holes {
            guard let s = sections(hole, offsetBy: -offsetDistance) else {
                state.errors[node.id] = .kernelFailure(
                    "the taper offsets a hole into itself — reduce the angle or the depth")
                return
            }
            holeS.append(s)
        }

        let n = simd_normalize(plane.normal)
        func planeAt(_ t: Double) -> SketchPlane {
            SketchPlane(origin: plane.origin + n * t,
                        xAxis: plane.xAxis, yAxis: plane.yAxis)
        }
        // The stack of section planes and whether each uses the OFFSET profile:
        // symmetric drafts an offset end at ±d with the base in the middle.
        let stack: [(plane: SketchPlane, offset: Bool)] = symmetric
            ? [(planeAt(-d), true), (planeAt(0), false), (planeAt(d), true)]
            : [(planeAt(0), false), (planeAt(d), true)]

        func pick(_ s: (base: Profile, offset: Profile), _ useOffset: Bool) -> Profile {
            useOffset ? s.offset : s.base
        }
        // Render mesh: one lofted shell with the holes carried per section.
        let mesh = SweepLoftKit.loft(profiles: stack.map { step in
            (pick(outerS, step.offset), holeS.map { pick($0, step.offset) }, step.plane)
        })

        // B-rep: loft the outer through the stack, then subtract each hole's
        // own loft, composing names through each subtraction so the result is
        // identity-named throughout — outer walls by the outer entity, bore
        // walls by their hole entity, caps by the outer loft.
        var brep: BRepHandle?
        var names: [Int: ElementName] = [:]
        if OCCTKernel.useOCCTAsSourceOfTruth {
            let history = OCCTShapeHistory()
            // RULED: a symmetric draft's three sections must be two frustums
            // back to back; ThruSections' smooth surface bulges through the
            // middle section (found against the wheel's conical cutters).
            guard var solid = OCCTKernel.loftSolid(
                sections: stack.map { (pick(outerS, $0.offset), $0.plane) },
                ruled: symmetric, history: history) else {
                state.errors[node.id] = .kernelFailure("draft-extrude loft failed")
                return
            }
            // Name the outer loft from its profile. With holes, name each bore
            // loft from ITS hole profile — so a bore wall carries the hole
            // entity's identity — and compose through every subtraction
            // exactly as evalBoolean does. A drafted bore's walls then resolve
            // by identity for downstream edits, not by geometry.
            names = ElementNaming.extrudeNames(
                creator: node.id, ancestry: ShapeAncestry(history),
                outer: pick(outerS, stack[0].offset), holes: [])
            for hs in holeS {
                let boreHistory = OCCTShapeHistory()
                guard let bore = OCCTKernel.loftSolid(
                        sections: stack.map { (pick(hs, $0.offset), $0.plane) },
                        ruled: symmetric, history: boreHistory) else {
                    state.errors[node.id] = .kernelFailure("draft-extrude hole loft failed")
                    return
                }
                let boreNames = ElementNaming.extrudeNames(
                    creator: node.id, ancestry: ShapeAncestry(boreHistory),
                    outer: pick(hs, stack[0].offset), holes: [])
                switch OCCTKernel.booleanResultWithAncestry(
                    solid, bore, op: OCCTKernel.booleanOp(.subtract)) {
                case let .success((outcome, ancestry)):
                    solid = outcome.handle
                    names = ElementNaming.composeNames(
                        operation: node.id, ancestry: ancestry,
                        inputNames: [names, boreNames])
                case let .failure(error):
                    state.errors[node.id] = .kernelFailure("draft-extrude hole cut: \(error.message)")
                    return
                }
            }
            brep = solid
        }
        emitFullSolid(node, mesh: mesh, brep: brep, kernelNames: names,
                      boolean: boolean, scheme: .generic,
                      into: &state, next: nextRevision)
    }

    func evalMirror(
        _ node: FeatureNode,
        bodyRef: BodyRef,
        planeRef: PlaneRef,
        keepOriginal: Bool,
        into state: inout EvalState,
        next nextRevision: () -> UInt64
    ) {
        guard let input = state.bodies[bodyRef.bodyID] else {
            state.errors[node.id] = .brokenRef("mirror body unresolved")
            return
        }
        guard let plane = state.resolvePlane(planeRef) else {
            state.errors[node.id] = .brokenRef("mirror plane unresolved")
            return
        }
        // Reflect the input in world space (its transform is identity in replay,
        // but bake it in to stay correct if that ever changes).
        let worldInput = input.euclidMesh().transformed(by: input.transform.euclid)
        let mirrored = KernelOps.mirror(mesh: worldInput, across: plane)
        guard !mirrored.polygons.isEmpty else {
            state.errors[node.id] = .emptyGeometry
            return
        }
        guard let id = node.outputBodyIDs.first else {
            state.errors[node.id] = .brokenRef("mirror node has no output BodyID")
            return
        }
        // The mirror node ADDS its own output body; with keepOriginal false the
        // source is consumed as well (removed below, after the copy is placed),
        // so "mirror to the other side" leaves one body, not two.
        var body = Body(
            id: id, name: node.name, transform: .identity, primitive: nil,
            euclidMesh: mirrored, revision: nextRevision())
        // Reflect the solid alongside the mesh. The mirrored body's transform
        // is identity, so its local space IS world space — the source's own
        // transform is baked in first, exactly as the mesh above does it.
        // `brep` is assigned rather than adopted so the render mesh stays the
        // Euclid mirror that existing coverage measures; the brep is what
        // downstream fillets, booleans and STEP will read.
        if OCCTKernel.useOCCTAsSourceOfTruth, let sourceBrep = input.brep,
           let placed = OCCTKernel.transformed(sourceBrep, by: input.transform) {
            body.brep = OCCTKernel.mirrored(
                placed, origin: plane.origin, normal: simd_normalize(plane.normal))
        }
        let table = state.naming.faceTable(for: body, createdBy: node.id, scheme: .generic)
        state.put(body, table: table)
        // A mirror is a copying isometry: the reflected shape is
        // subshape-for-subshape isomorphic to its source, so element names
        // carry over BY INDEX (pinned by the centroid-reflection test).
        // Names are body-scoped, so the copy sharing the source's names is
        // unambiguous.
        if body.brep != nil, let sourceNames = state.kernelNames[bodyRef.bodyID],
           !sourceNames.isEmpty {
            state.kernelNames[id] = sourceNames
        }
        if !keepOriginal {
            state.remove(bodyRef.bodyID)
        }
    }

    /// Linear/circular body pattern. The source body (already in `state`) stays
    /// PUT; the pattern only ADDS `instanceCount − 1` copies of each source
    /// (body, then `extraBodies`, in order). Each copy reuses one of the
    /// node's pre-allocated `outputBodyIDs` (the recording/edit layer owns id
    /// allocation — never mint here), carries the composed instance transform, and
    /// reuses the source's LOCAL mesh (the app's live pattern does the same:
    /// copy transform = composed(instanceₙ, base: source.transform), mesh = source
    /// local mesh). If fewer `outputBodyIDs` are supplied than copies are needed,
    /// only the ids we have are emitted.
    func evalPattern(
        _ node: FeatureNode,
        bodyRefs: [BodyRef],
        spec: PatternSpec,
        into state: inout EvalState,
        next nextRevision: () -> UInt64
    ) {
        let sources = bodyRefs.compactMap { state.bodies[$0.bodyID] }
        guard sources.count == bodyRefs.count, !sources.isEmpty else {
            state.errors[node.id] = .brokenRef("pattern body unresolved")
            return
        }
        // Instance transforms; element 0 is identity (the original / source body,
        // which is NOT re-emitted). Same source as EditorViewModel.patternTransforms.
        let transforms = PatternKit.transforms(for: spec, referencePoint: PatternBuild.worldCenter(of: sources))

        var idIndex = 0
        for source in sources {
            let localMesh = source.euclidMesh()  // source stays put; copies reuse its local mesh
            for i in 1..<max(1, transforms.count) {
                guard idIndex < node.outputBodyIDs.count else { return } // never mint ids in eval
                var copy = Body(
                    id: node.outputBodyIDs[idIndex],
                    name: node.name,
                    transform: Self.composePatternTransform(transforms[i], base: source.transform),
                    primitive: nil,
                    euclidMesh: localMesh,
                    revision: nextRevision())
                idIndex += 1
                // A pattern copy is the SAME body-local geometry at a different
                // placement, and `brep` — like `render` — is body-local with the
                // placement held in `transform`. So the copy shares the source's
                // solid outright: no OCCT call, and no reason for patterning to be
                // the step that costs a part its analytic geometry. (`BRepHandle`
                // is a reference type and nothing mutates one in place; every
                // kernel op returns a new handle.)
                copy.brep = source.brep
                let table = state.naming.faceTable(for: copy, createdBy: node.id, scheme: .generic)
                state.put(copy, table: table)
                // The copy IS the source solid (shared handle, placement in
                // `transform`), so its element names are the source's, verbatim.
                if copy.brep != nil,
                   let sourceNames = state.kernelNames[source.id],
                   !sourceNames.isEmpty {
                    state.kernelNames[copy.id] = sourceNames
                }
            }
        }
    }

    /// A pattern with a result: originals and copies joined with the targets
    /// where they touch, or acting on them. All or nothing: on any error the
    /// live bodies are left as they were. The sources are used up, but for one
    /// that is itself a target or that a union doesn't reach.
    func evalPatternResult(
        _ node: FeatureNode,
        bodyRefs: [BodyRef],
        spec: PatternSpec,
        kind: BooleanKind,
        targetRefs: [BodyRef],
        into state: inout EvalState,
        next nextRevision: () -> UInt64
    ) {
        func operand(_ body: Body) -> BooleanCore.Operand {
            BooleanCore.Operand(body: body, table: state.faceTables[body.id],
                                names: state.kernelNames[body.id] ?? [:])
        }
        let sources = bodyRefs.compactMap { state.bodies[$0.bodyID] }
        guard sources.count == bodyRefs.count, !sources.isEmpty else {
            state.errors[node.id] = .brokenRef("pattern body unresolved")
            return
        }
        let targets = targetRefs.compactMap { state.bodies[$0.bodyID] }
        guard targets.count == targetRefs.count, kind == .union || !targets.isEmpty else {
            state.errors[node.id] = .brokenRef("pattern target unresolved")
            return
        }
        let naming = state.naming
        let used = Set((sources + targets).map(\.id))
        guard let instances = PatternBuild.operands(
            sources: sources.map(operand), spec: spec, operation: node.id,
            copyIDs: kind == .union ? node.outputBodyIDs.filter { !used.contains($0) } : [],
            copyTable: { naming.faceTable(for: $0, createdBy: node.id, scheme: .generic) })
        else { return }
        let targetOperands = targets.map(operand)
        switch PatternBuild.design(kind, instances: instances, sourceCount: sources.count,
                                   targets: targetOperands, operation: node.id,
                                   naming: state.naming, next: nextRevision) {
        case let .failure(failure):
            state.errors[node.id] = failure.featureError ?? .emptyGeometry
        case let .success(built):
            let resultIDs = Set(built.results.map(\.output.body.id))
            // Never mint ids in eval: a copy left on its own has to have one.
            guard resultIDs.isSubset(of: used.union(node.outputBodyIDs)) else {
                state.errors[node.id] = .brokenRef("pattern has too few output BodyIDs")
                return
            }
            for id in used.subtracting(built.kept).subtracting(resultIDs) { state.remove(id) }
            for result in built.results {
                state.put(result.output.body, table: result.table
                          ?? BooleanCore.table(of: result.output, kind: kind, naming: state.naming))
                if !result.output.names.isEmpty { state.kernelNames[result.output.body.id] = result.output.names }
            }
        }
    }

    /// Compose a pattern instance transform onto the source's base transform:
    /// world = pattern.rotation.act(base(x)) + pattern.translation, so rotation
    /// and translation pre-compose. Mirrors
    /// `EditorViewModel.composedPatternTransform` (kept here so eval stays
    /// `nonisolated` and free of the Editor layer).
    static func composePatternTransform(
        _ pattern: Transform3D, base: Transform3D
    ) -> Transform3D {
        var result = base
        result.rotation = simd_normalize(pattern.rotation * base.rotation)
        result.translation = pattern.rotation.act(base.translation) + pattern.translation
        return result
    }
}
