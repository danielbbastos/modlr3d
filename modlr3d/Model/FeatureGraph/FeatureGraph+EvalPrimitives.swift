//
//  FeatureGraph+EvalPrimitives.swift
//  modlr3d
//
//  Extracted from FeatureGraph.swift: Transform, Primitive, Extrude, Boolean, ref upgrade.
//

import Foundation
import simd
import Euclid
import os

nonisolated extension FeatureGraph {
    /// Moves a body IN PLACE: the delta (rotation, uniform scale, translation)
    /// is composed onto its placement, the geometry stays body-local (no
    /// kernel call — the analytic solid and its element names survive,
    /// exactly as a pattern instance's do) and the body keeps its id, so
    /// everything downstream that referenced it still resolves. Rotation and
    /// scale are about the world origin; "about a point" is folded into the
    /// delta by the caller (T·R·T⁻¹, see `parseTransform`).
    func evalTransform(
        _ node: FeatureNode,
        bodyRef: BodyRef,
        delta: Transform3D,
        into state: inout EvalState,
        next nextRevision: () -> UInt64
    ) {
        guard let input = state.bodies[bodyRef.bodyID] else {
            state.errors[node.id] = .brokenRef("transform body unresolved")
            return
        }
        guard delta.scale > 1e-12 else {
            state.errors[node.id] = .kernelFailure("transform: scale must be positive (\(delta.scale))")
            return
        }
        var body = input
        // Scale rides in the placement too: the renderer's matrix, the B-rep
        // placement (`OCCTKernel.transformed`, a uniform-scale gp_Trsf) and
        // the volume (cubic) all honour `transform.scale` already.
        body.transform = delta.composed(onto: input.transform)
        // A new revision even though the local mesh is unchanged: the session
        // skips replacing a body whose revision did not move, and this one did.
        body.meshRevision = nextRevision()
        let names = state.kernelNames[input.id]
        let table = state.naming.faceTable(for: body, createdBy: node.id, scheme: .generic)
        state.put(body, table: table)
        // An isometry keeps every face: the names carry over unchanged.
        if let names, !names.isEmpty {
            state.kernelNames[input.id] = names
        }
    }

    /// Translates bodies from `design.start` to `design.end` in place, or
    /// emits translated copies using `node.outputBodyIDs`, preserving rotation,
    /// scale, B-rep handles, and kernel face names.
    func evalTranslate(
        _ node: FeatureNode,
        design: TranslateDesign,
        into state: inout EvalState,
        next nextRevision: () -> UInt64
    ) {
        let sources = design.bodies.compactMap { state.bodies[$0.bodyID] }
        guard sources.count == design.bodies.count else {
            state.errors[node.id] = .brokenRef("translate body unresolved")
            return
        }
        if design.copy && node.outputBodyIDs.count < sources.count {
            state.errors[node.id] = .brokenRef("translate copy missing output BodyID")
            return
        }
        let delta = design.delta
        for (index, source) in sources.enumerated() {
            var placed = source.transform
            placed.translation += delta
            if !design.copy {
                var body = source
                body.transform = placed
                body.meshRevision = nextRevision()
                let names = state.kernelNames[source.id]
                let table = state.naming.faceTable(for: body, createdBy: node.id, scheme: .generic)
                state.put(body, table: table)
                if let names, !names.isEmpty {
                    state.kernelNames[source.id] = names
                }
            } else {
                var copy = Body(
                    id: node.outputBodyIDs[index],
                    name: node.name,
                    transform: placed,
                    primitive: nil,
                    euclidMesh: source.euclidMesh(),
                    revision: nextRevision())
                copy.brep = source.brep
                let table = state.naming.faceTable(for: copy, createdBy: node.id, scheme: .generic)
                state.put(copy, table: table)
                if let sourceNames = state.kernelNames[source.id], !sourceNames.isEmpty {
                    state.kernelNames[copy.id] = sourceNames
                }
            }
        }
    }

    /// Rotates bodies (in place or as copies), planar faces, or edges about
    /// `(design.axisPoint, design.axisDirection)` by `design.angle` (degrees)
    /// via `RotateAroundAxisBuild`. Re-resolves every persisted `FaceRef` and
    /// `EdgeRef` against the updated solid and fails with a step error if any
    /// target cannot be located.
    func evalRotateAroundAxis(
        _ node: FeatureNode,
        design: RotateAroundAxisDesign,
        into state: inout EvalState,
        next nextRevision: () -> UInt64
    ) {
        let degrees = design.angle.value
        guard degrees.isFinite else {
            state.errors[node.id] = .kernelFailure("rotateAroundAxis: invalid angle")
            return
        }
        guard simd_length(design.axisDirection) > 1e-12 else {
            state.errors[node.id] = .kernelFailure("rotateAroundAxis: degenerate axis direction")
            return
        }
        if design.copy && (!design.faces.isEmpty || !design.edges.isEmpty) {
            state.errors[node.id] = .kernelFailure("rotateAroundAxis: copy is only supported for whole bodies")
            return
        }

        // Deduplicated whole-body refs (preserving order).
        var wholeBodyRefs: [BodyRef] = []
        var wholeBodySet = Set<BodyID>()
        for ref in design.bodies where wholeBodySet.insert(ref.bodyID).inserted {
            wholeBodyRefs.append(ref)
        }

        // Verify every referenced body exists before mutating anything.
        var allBodyIDs: [BodyID] = wholeBodyRefs.map(\.bodyID)
        for ref in design.faces where !allBodyIDs.contains(ref.body.bodyID) {
            allBodyIDs.append(ref.body.bodyID)
        }
        for ref in design.edges where !allBodyIDs.contains(ref.body.bodyID) {
            allBodyIDs.append(ref.body.bodyID)
        }
        guard allBodyIDs.allSatisfy({ state.bodies[$0] != nil }) else {
            state.errors[node.id] = .brokenRef("rotateAroundAxis body unresolved")
            return
        }
        if design.copy && node.outputBodyIDs.count < wholeBodyRefs.count {
            state.errors[node.id] = .brokenRef("rotateAroundAxis copy missing output BodyID")
            return
        }

        // Group non-body-covered face and edge refs per body, preserving order.
        var facesByBody: [BodyID: [FaceRef]] = [:]
        var edgesByBody: [BodyID: [EdgeRef]] = [:]
        var deformBodyIDs: [BodyID] = []
        for ref in design.faces where !wholeBodySet.contains(ref.body.bodyID) {
            if !deformBodyIDs.contains(ref.body.bodyID) { deformBodyIDs.append(ref.body.bodyID) }
            facesByBody[ref.body.bodyID, default: []].append(ref)
        }
        for ref in design.edges where !wholeBodySet.contains(ref.body.bodyID) {
            if !deformBodyIDs.contains(ref.body.bodyID) { deformBodyIDs.append(ref.body.bodyID) }
            edgesByBody[ref.body.bodyID, default: []].append(ref)
        }

        // Resolve all face and edge references on the current solids first so
        // missing references always surface as a step error rather than a silent skip.
        var resolvedFacesByBody: [BodyID: [MixedPick.FaceItem]] = [:]
        var resolvedEdgesByBody: [BodyID: [MixedPick.EdgeItem]] = [:]

        for bodyID in deformBodyIDs {
            guard let body = state.bodies[bodyID] else { continue }
            let table = state.faceTables[bodyID]

            if let faceRefs = facesByBody[bodyID], !faceRefs.isEmpty {
                var items: [MixedPick.FaceItem] = []
                items.reserveCapacity(faceRefs.count)
                for faceRef in faceRefs {
                    guard let resolved = state.naming.resolve(faceRef, in: body, table: table),
                          let planar = resolved.planar,
                          !planar.triangles.isEmpty else {
                        state.errors[node.id] = .brokenRef("rotateAroundAxis face did not resolve")
                        return
                    }
                    proposeUpgrade(node, ref: faceRef, resolved: resolved, into: &state)
                    items.append(MixedPick.FaceItem(
                        bodyID: body.id,
                        meshRevision: body.meshRevision,
                        triangles: planar.triangles
                    ))
                }
                resolvedFacesByBody[bodyID] = items
            }

            if let edgeRefs = edgesByBody[bodyID], !edgeRefs.isEmpty {
                let available = EdgeTopology.selectableEdges(from: body.render)
                let aabb = body.render.localAABB
                let scale = Double(simd_length(aabb.max - aabb.min))
                let names = state.kernelNames[bodyID]
                let edgeNames: [Int: EdgeName]? = {
                    guard OCCTKernel.useOCCTAsSourceOfTruth,
                          let brep = body.brep,
                          let names, !names.isEmpty else { return nil }
                    return ElementNaming.edgeNames(
                        adjacency: OCCTKernel.edgeFaceAdjacency(brep),
                        names: names
                    )
                }()
                let tolerance = body.brep.map { OCCTKernel.matchTolerance(for: $0) } ?? 0

                var items: [MixedPick.EdgeItem] = []
                items.reserveCapacity(edgeRefs.count)
                for edgeRef in edgeRefs {
                    var matchedEdges: [SelectableEdge]?
                    if let name = edgeRef.faceNames, let edgeNames,
                       let kernelIndex = edgeNames.first(where: { $0.value == name })?.key {
                        let group = available.filter { $0.kernelEdge == kernelIndex }
                        if !group.isEmpty {
                            matchedEdges = group
                        }
                    }
                    if matchedEdges == nil {
                        guard let resolvedEdge = EdgeTopology.resolve(
                            edgeRef.signature, in: available, sizeScale: scale
                        ) else {
                            state.errors[node.id] = .brokenRef("rotateAroundAxis edge did not resolve")
                            return
                        }
                        if edgeRef.faceNames == nil,
                           OCCTKernel.useOCCTAsSourceOfTruth,
                           let brep = body.brep,
                           let edgeNames {
                            let mid = resolvedEdge.midpoint
                            let mid3 = SIMD3<Double>(Double(mid.x), Double(mid.y), Double(mid.z))
                            if let index = resolvedEdge.kernelEdge
                                ?? OCCTKernel.nearestEdgeIndex(brep, to: mid3, tolerance: tolerance),
                               let edgeName = edgeNames[index] {
                                proposeEdgeUpgrade(node, ref: edgeRef, faceNames: edgeName, into: &state)
                            }
                        }
                        if let k = resolvedEdge.kernelEdge {
                            let group = available.filter { $0.kernelEdge == k }
                            matchedEdges = group.isEmpty ? [resolvedEdge] : group
                        } else {
                            matchedEdges = [resolvedEdge]
                        }
                    }
                    guard let pickedEdges = matchedEdges, !pickedEdges.isEmpty else {
                        state.errors[node.id] = .brokenRef("rotateAroundAxis edge did not resolve")
                        return
                    }
                    items.append(MixedPick.EdgeItem(
                        bodyID: body.id,
                        meshRevision: body.meshRevision,
                        edges: pickedEdges
                    ))
                }
                resolvedEdgesByBody[bodyID] = items
            }
        }

        if !design.copy && RotateAroundAxisBuild.isNoChangeAngle(degrees) {
            return
        }

        // Build all outputs before writing into `state` so multi-body failures are atomic.
        struct PendingOutput {
            var body: Body
            var table: FaceTable
            var kernelNames: [Int: ElementName]?
        }
        var pending: [PendingOutput] = []
        var combinedWarning: String?

        for (index, ref) in wholeBodyRefs.enumerated() {
            guard let source = state.bodies[ref.bodyID] else { continue }
            let rotated = RotateAroundAxisBuild.rotateTransform(
                source.transform,
                point: design.axisPoint,
                direction: design.axisDirection,
                angleDegrees: degrees
            )
            let sourceNames = state.kernelNames[source.id]
            if !design.copy {
                var body = source
                body.transform = rotated
                body.meshRevision = nextRevision()
                var table = state.naming.faceTable(for: body, createdBy: node.id, scheme: .generic)
                if let brep = body.brep, let sourceNames, !sourceNames.isEmpty {
                    table = ElementNaming.attach(
                        sourceNames, to: table,
                        channel: OCCTKernel.renderMeshFaceChannel(from: brep))
                }
                pending.append(PendingOutput(
                    body: body,
                    table: table,
                    kernelNames: (sourceNames?.isEmpty == false) ? sourceNames : nil
                ))
            } else {
                var copy = Body(
                    id: node.outputBodyIDs[index],
                    name: node.name,
                    transform: rotated,
                    render: source.render,
                    edges: source.edges,
                    revision: nextRevision()
                )
                copy.primitive = source.primitive
                copy.euclid = source.euclid
                copy.brep = source.brep
                copy.material = source.material
                copy.faceMaterials = source.faceMaterials
                var table = state.naming.faceTable(for: copy, createdBy: node.id, scheme: .generic)
                if let brep = copy.brep, let sourceNames, !sourceNames.isEmpty {
                    table = ElementNaming.attach(
                        sourceNames, to: table,
                        channel: OCCTKernel.renderMeshFaceChannel(from: brep))
                }
                pending.append(PendingOutput(
                    body: copy,
                    table: table,
                    kernelNames: (sourceNames?.isEmpty == false) ? sourceNames : nil
                ))
            }
        }

        for bodyID in deformBodyIDs {
            guard let source = state.bodies[bodyID] else { continue }
            let result = RotateAroundAxisBuild.applyToBody(
                body: source,
                faces: resolvedFacesByBody[bodyID] ?? [],
                edges: resolvedEdgesByBody[bodyID] ?? [],
                axisPoint: design.axisPoint,
                axisDirection: design.axisDirection,
                angleDegrees: degrees
            )
            switch result {
            case .exact(let handle, let warning):
                if let warning, combinedWarning == nil { combinedWarning = warning }
                var updated = Body(
                    id: source.id,
                    name: source.name,
                    transform: source.transform,
                    primitive: nil,
                    euclidMesh: Euclid.Mesh([]),
                    revision: nextRevision()
                ).keepingAppearance(of: source)
                guard updated.adoptBRep(handle) else {
                    state.errors[node.id] = .emptyGeometry
                    return
                }
                let table: FaceTable
                if let existingTable = state.faceTables[source.id] {
                    table = state.naming.propagate(inputs: [existingTable], output: updated, op: .pushPull)
                } else {
                    table = state.naming.faceTable(for: updated, createdBy: node.id, scheme: .generic)
                }
                pending.append(PendingOutput(body: updated, table: table, kernelNames: nil))

            case .mesh(let mesh, let warning):
                if let warning, combinedWarning == nil { combinedWarning = warning }
                guard !mesh.polygons.isEmpty else {
                    state.errors[node.id] = .emptyGeometry
                    return
                }
                let updated = Body(
                    id: source.id,
                    name: source.name,
                    transform: source.transform,
                    primitive: nil,
                    euclidMesh: mesh,
                    revision: nextRevision()
                ).keepingAppearance(of: source)
                let table: FaceTable
                if let existingTable = state.faceTables[source.id] {
                    table = state.naming.propagate(inputs: [existingTable], output: updated, op: .pushPull)
                } else {
                    table = state.naming.faceTable(for: updated, createdBy: node.id, scheme: .generic)
                }
                pending.append(PendingOutput(body: updated, table: table, kernelNames: nil))

            case .failure(let message):
                state.errors[node.id] = .kernelFailure(message)
                return
            }
        }

        for entry in pending {
            state.put(entry.body, table: entry.table)
            if let names = entry.kernelNames, !names.isEmpty {
                state.kernelNames[entry.body.id] = names
            }
        }
        if let combinedWarning {
            state.warnings[node.id] = combinedWarning
        }
    }

    /// Non-uniformly scale a body about `pivot` by `factors`, keeping the body
    /// id so downstream references stay valid.
    func evalScale(
        _ node: FeatureNode,
        bodyRef: BodyRef,
        factors: SIMD3<Double>,
        pivot: SIMD3<Double>,
        into state: inout EvalState,
        next nextRevision: () -> UInt64
    ) {
        guard let input = state.bodies[bodyRef.bodyID] else {
            state.errors[node.id] = .brokenRef("scale body unresolved")
            return
        }
        guard factors.x > 1e-6, factors.y > 1e-6, factors.z > 1e-6 else {
            state.errors[node.id] = .kernelFailure("scale: factors must be positive")
            return
        }
        let worldMesh = input.euclidMesh().transformed(by: input.transform.euclid)
        let scaledWorld = KernelOps.scale(mesh: worldMesh, about: pivot, factors: factors)
        guard !scaledWorld.polygons.isEmpty else {
            state.errors[node.id] = .emptyGeometry
            return
        }
        let newOrigin = pivot + (input.transform.translation - pivot) * factors
        var outTransform = Transform3D.identity
        outTransform.translation = newOrigin
        let localMesh = scaledWorld.translated(by: Vector(-newOrigin.x, -newOrigin.y, -newOrigin.z))
        var body = Body(
            id: input.id, name: input.name, transform: outTransform,
            primitive: nil, euclidMesh: localMesh, revision: nextRevision()
        )
        if OCCTKernel.useOCCTAsSourceOfTruth, let sourceBrep = input.brep {
            var toLocal = Transform3D.identity
            toLocal.translation = -newOrigin
            guard let placed = OCCTKernel.transformed(sourceBrep, by: input.transform),
                  let scaledBrep = OCCTKernel.nonUniformlyScaled(placed, about: pivot, factors: factors),
                  let localBrep = OCCTKernel.transformed(scaledBrep, by: toLocal)
            else {
                state.errors[node.id] = .kernelFailure("scale: OCCT non-uniform scale failed")
                return
            }
            body.brep = localBrep
            let m = OCCTKernel.renderMesh(from: localBrep)
            if !m.positions.isEmpty {
                body.render = RenderMesh(positions: m.positions, normals: m.normals, indices: m.indices)
                body.edges = FeatureEdgeExtractor.edges(from: body.render)
            }
        }
        let table = state.naming.faceTable(for: body, createdBy: node.id, scheme: .generic)
        state.put(body, table: table)
    }

    func evalPrimitive(
        _ node: FeatureNode,
        spec: PrimitiveSpec,
        placement: Transform3D,
        into state: inout EvalState,
        next nextRevision: () -> UInt64
    ) {
        guard let id = node.outputBodyIDs.first else {
            state.errors[node.id] = .brokenRef("primitive node has no output BodyID")
            return
        }
        // Same path the app uses (Euclid.Mesh.primitive), then bake the placement
        // so body-local space == the coordinate space every downstream op (and the
        // face signatures) works in. Body transform stays identity in tranche 1.
        var mesh = Euclid.Mesh.primitive(spec)
        if placement != .identity {
            mesh = mesh.transformed(by: placement.euclid)
        }
        guard !mesh.polygons.isEmpty else {
            state.errors[node.id] = .emptyGeometry
            return
        }
        var body = Body(
            id: id, name: node.name, transform: .identity,
            primitive: placement == .identity ? spec : nil,
            euclidMesh: mesh, revision: nextRevision())
        // Give primitives an analytic B-rep too, so booleans that mix a primitive
        // with a cylinder stay analytic (and round). Only CURVED primitives take
        // the OCCT render mesh — a box looks identical either way, so it keeps the
        // Euclid render and existing coverage is unperturbed.
        var adoptedHandle: BRepHandle?
        if OCCTKernel.useOCCTAsSourceOfTruth,
           let handle = OCCTKernel.primitiveShape(spec, placement: placement) {
            if OCCTKernel.hasCurvedFaces(spec) {
                // Curved primitive: OCCT owns render AND CSG (one tessellation).
                if body.adoptBRep(handle) { adoptedHandle = handle }
            } else {
                // A box looks identical either way — keep the Euclid mesh it was
                // built with, but still carry the brep so booleans stay analytic.
                body.brep = handle
            }
        }
        // A primitive's role IS its identity, so its entries are named
        // outright — no kernel channel needed, which also covers the box's
        // deliberately-Euclid render (TOPO_NAMING_HISTORY_DESIGN step 2).
        let table = ElementNaming.namePrimitiveEntries(
            state.naming.faceTable(for: body, createdBy: node.id,
                                   scheme: .primitive(spec)),
            creator: node.id)
        state.put(body, table: table)
        // The composable layer booleans inherit through — recoverable only
        // where the render IS the OCCT tessellation. The box keeps its
        // Euclid render, so its map waits for a direct derivation (noted in
        // the design doc); its faces then simply have nothing to pass on.
        if let adoptedHandle {
            state.kernelNames[body.id] = ElementNaming.kernelNames(
                from: table,
                channel: OCCTKernel.renderMeshFaceChannel(from: adoptedHandle))
        }
    }

    func evalExtrude(
        _ node: FeatureNode,
        profileRef: ProfileRef,
        planeRef: PlaneRef,
        distance: Expr,
        symmetric: Bool,
        boolean: BooleanIntent,
        extraProfileRefs: [ProfileRef],
        into state: inout EvalState,
        next nextRevision: () -> UInt64
    ) {
        guard let plane = state.resolvePlane(planeRef) else {
            state.errors[node.id] = .brokenRef("extrude plane unresolved")
            return
        }
        guard let (outer, holes) = state.resolveProfile(profileRef) else {
            state.errors[node.id] = .brokenRef("extrude profile unresolved")
            return
        }

        // Resolve extra profiles once; both the new-body and the cut paths use them.
        var extras: [(profile: Profile, holes: [Profile])] = []
        for ref in extraProfileRefs {
            guard let (extra, extraHoles) = state.resolveProfile(ref) else {
                state.errors[node.id] = .brokenRef("extrude extra profile unresolved")
                return
            }
            extras.append((profile: extra, holes: extraHoles))
        }

        if boolean.op == .newBody {
            guard let id = node.outputBodyIDs.first else {
                state.errors[node.id] = .brokenRef("extrude node has no output BodyID")
                return
            }
            // B-rep source of truth for EVERY extrude: circles become an
            // analytic cylinder (round), circular HOLES an analytic bore, other
            // profiles an exact polygonal prism, and extra regions fuse in.
            // The kernel goes FIRST and, when its solid tessellates, the body
            // is built from that tessellation alone — the Euclid prism below
            // is the fallback, never a prerequisite: cutting holes through it
            // is a BSP CSG, quadratic-plus on a spline outline's thousand
            // samples, and a 72-point cam with a bore wedged the eval for
            // minutes that way (gotcha 24).
            var names: [Int: ElementName] = [:]
            var channel: [UInt32] = []
            var adopted: Body? = nil
            if OCCTKernel.useOCCTAsSourceOfTruth {
                let z = OCCTKernel.extrudeZRange(distance: distance.value, symmetric: symmetric)
                let history: OCCTShapeHistory? = extras.isEmpty ? OCCTShapeHistory() : nil
                if let handle = OCCTKernel.extrudeSolid(
                    outer: outer, holes: holes, extras: extras,
                    zMin: z.zMin, zMax: z.zMax,
                    origin: plane.origin, xAxis: plane.xAxis,
                    yAxis: plane.yAxis, normal: plane.normal,
                    history: history) {
                    var candidate = Body(
                        id: id, name: node.name, transform: .identity, primitive: nil,
                        euclidMesh: Euclid.Mesh([]), revision: nextRevision())
                    // Names attach through the per-triangle channel, which
                    // only aligns when the OCCT tessellation IS the render —
                    // so only when adoption succeeded (step 2 wiring).
                    if candidate.adoptBRep(handle) {
                        if let history {
                            names = ElementNaming.extrudeNames(
                                creator: node.id, ancestry: ShapeAncestry(history),
                                outer: outer, holes: holes)
                            channel = OCCTKernel.renderMeshFaceChannel(from: handle)
                        }
                        adopted = candidate
                    }
                }
            }
            var body: Body
            if let adopted {
                body = adopted
            } else {
                // Fallback: FLUSH prisms unioned — exact as-drawn geometry.
                var solid = KernelOps.extrude(
                    profile: outer, holes: holes, in: plane, distance: distance.value, symmetric: symmetric)
                for extra in extras {
                    solid = solid.union(KernelOps.extrude(
                        profile: extra.profile, holes: extra.holes, in: plane,
                        distance: distance.value, symmetric: symmetric))
                }
                guard !solid.polygons.isEmpty else {
                    state.errors[node.id] = .emptyGeometry
                    return
                }
                body = Body(
                    id: id, name: node.name, transform: .identity, primitive: nil,
                    euclidMesh: solid, revision: nextRevision())
            }
            var table = state.naming.faceTable(for: body, createdBy: node.id, scheme: .extrude(outer))
            table = ElementNaming.attach(names, to: table, channel: channel)
            state.put(body, table: table)
            if !names.isEmpty { state.kernelNames[id] = names }
            return
        }

        // Boolean-into-target: the extrude modifies an existing body in place.
        guard let kind = boolean.op.kernelKind else {
            state.errors[node.id] = .kernelFailure("unsupported boolean op")
            return
        }
        guard let targetRef = boolean.resolvedTargets.first,
              let target = state.bodies[targetRef.bodyID] else {
            state.errors[node.id] = .brokenRef("extrude boolean target unresolved")
            return
        }
        // The tool body is built LAZILY: from the kernel tool's own
        // tessellation when OCCT owns the boolean (below), else the padded
        // Euclid prism in the fallback. The Euclid prism used to be built
        // here unconditionally, holes and all — a BSP subtract, quadratic-plus
        // on a spline outline's thousand samples, that wedged the eval on a
        // 72-point cam with a bore (gotcha 24) — and then thrown away.
        var toolBody: Body? = nil
        // OCCT FIRST, Euclid only when OCCT declines — the same §3b decision
        // evalBoolean got, applied late to this branch: the Euclid CSG here
        // ran UNCONDITIONALLY and was thrown away whenever OCCT succeeded,
        // and on a dense adopted tessellation it is not merely slow but
        // UNBOUNDED (a tangent union in a filleted cover model wedged the MainActor
        // here at 99% CPU, past every kernel deadline, because the spin was
        // never in the kernel).
        //
        // B-rep source of truth: when the target is analytic and the tool is
        // a single-profile extrude, compose the boolean in OCCT, so a cut
        // into a cylinder stays round. This branch previously rebuilt the
        // target mesh-only, and the next save silently dropped its brep — a
        // PERMANENT smooth→faceted degrade (2026-08-25 review, C4). The OCCT
        // tool is the EXACT prism (no overlap padding — analytic booleans
        // merge coincident faces robustly without it).
        var result = Body(
            id: target.id, name: target.name, transform: .identity, primitive: nil,
            euclidMesh: Euclid.Mesh([]), revision: nextRevision())
        var resultNames: [Int: ElementName] = [:]
        var resultHandle: BRepHandle?
        var occtOwned = false
        if OCCTKernel.useOCCTAsSourceOfTruth,
           let targetBrep = target.brep,
           let a = OCCTKernel.transformed(targetBrep, by: target.transform) {
            // A cut's start cap backs off the sketch plane (no membrane skin
            // when the plane sits a rounding hair inside the target's face).
            let z = OCCTKernel.extrudeZRange(distance: distance.value, symmetric: symmetric,
                                             cut: kind == .subtract)
            let history: OCCTShapeHistory? = extras.isEmpty ? OCCTShapeHistory() : nil
            if let toolBrep = OCCTKernel.extrudeSolid(
                   outer: outer, holes: holes, extras: extras,
                   zMin: z.zMin, zMax: z.zMax,
                   origin: plane.origin, xAxis: plane.xAxis,
                   yAxis: plane.yAxis, normal: plane.normal,
                   history: history) {
                // The transient tool's identities: its walls and caps belong
                // to THIS extrude node — the cut's trench walls are "wall of
                // sketch entity X, created by extrude N" exactly like a
                // new-body extrude's would be (step 3, cut branch).
                let toolNames = history.map {
                    ElementNaming.extrudeNames(
                        creator: node.id, ancestry: ShapeAncestry($0),
                        outer: outer, holes: holes)
                } ?? [:]
                switch OCCTKernel.booleanResultWithAncestry(
                    a, toolBrep, op: OCCTKernel.booleanOp(kind)) {
                case let .success((outcome, ancestry)):
                    if result.adoptBRep(outcome.handle) {
                        occtOwned = true
                        resultHandle = outcome.handle
                        resultNames = ElementNaming.composeNames(
                            operation: node.id, ancestry: ancestry,
                            inputNames: [state.kernelNames[target.id] ?? [:],
                                         toolNames])
                        // The tool's face table from the SAME tessellator as
                        // the result, for the signature-propagation layer.
                        var occtTool = Body(
                            id: BodyID(), name: "\(node.name) tool", transform: .identity,
                            primitive: nil, euclidMesh: Euclid.Mesh([]), revision: 0)
                        if occtTool.adoptBRep(toolBrep) { toolBody = occtTool }
                    }
                case let .failure(error):
                    // Both operands were analytic; a mesh-only result here
                    // would silently drop the target's brep on the next save
                    // (C4). Surface the failure instead.
                    state.errors[node.id] = .kernelFailure("boolean: \(error.message)")
                    return
                }
            }
        }
        if !occtOwned {
            // Either the target is mesh-only or OCCT declined the tool
            // (multi-profile with a failed piece, holed loft…). Euclid
            // legitimately owns the result. Use the OVERLAPPED (padded) tool
            // — exactly what the live extrude-cut uses — so coplanar / flush
            // cut faces merge cleanly instead of leaving hanging thin walls;
            // wrapped identity so KernelOps.boolean bakes no extra transform.
            let toolMesh = KernelOps.overlapExtrudeTool(
                profile: outer, holes: holes, extraProfiles: extras,
                in: plane, distance: distance.value, symmetric: symmetric)
            guard !toolMesh.polygons.isEmpty else {
                state.errors[node.id] = .emptyGeometry
                return
            }
            let euclidTool = Body(
                id: BodyID(), name: "\(node.name) tool", transform: .identity, primitive: nil,
                euclidMesh: toolMesh, revision: 0)
            toolBody = euclidTool
            let resultMesh = KernelOps.boolean(kind, target: target, tool: euclidTool)
            guard !resultMesh.polygons.isEmpty else {
                state.errors[node.id] = .emptyGeometry
                return
            }
            result = Body(
                id: target.id, name: target.name, transform: .identity, primitive: nil,
                euclidMesh: resultMesh, revision: nextRevision())
        }
        let toolTable = toolBody.map {
            state.naming.faceTable(for: $0, createdBy: node.id, scheme: .extrude(outer))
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

    func evalBoolean(
        _ node: FeatureNode,
        kind: BooleanKind,
        target targetRef: BodyRef,
        tools toolRefs: [BodyRef],
        design: BooleanDesign? = nil,
        into state: inout EvalState,
        next nextRevision: () -> UInt64
    ) {
        guard let target = state.bodies[targetRef.bodyID] else {
            state.errors[node.id] = .brokenRef("boolean target unresolved")
            return
        }
        func operand(_ body: Body) -> BooleanCore.Operand {
            BooleanCore.Operand(body: body, table: state.faceTables[body.id],
                                names: state.kernelNames[body.id] ?? [:])
        }
        var tools: [BooleanCore.Operand] = []
        for toolRef in toolRefs {
            guard let tool = state.bodies[toolRef.bodyID] else {
                state.errors[node.id] = .brokenRef("boolean tool unresolved")
                return
            }
            tools.append(operand(tool))
        }
        if let design {
            evalDesignedBoolean(node, kind: kind, target: operand(target), tools: tools,
                                design: design, into: &state, next: nextRevision)
            return
        }

        switch BooleanCore.step(kind, target: operand(target), tools: tools, resultID: target.id,
                                operation: node.id, next: nextRevision) {
        case let .success(output):
            // Remove the consumed tool bodies from the live set.
            for tool in tools { state.remove(tool.body.id) }
            put(output, table: BooleanCore.table(of: output, kind: kind, naming: state.naming), into: &state)
        case let .failure(failure):
            state.errors[node.id] = failure.featureError ?? .emptyGeometry
        }
    }

    /// A boolean of several bodies (`BooleanDesign`). All or nothing: on any
    /// error the live bodies are left as they were.
    private func evalDesignedBoolean(
        _ node: FeatureNode,
        kind: BooleanKind,
        target: BooleanCore.Operand,
        tools: [BooleanCore.Operand],
        design: BooleanDesign,
        into state: inout EvalState,
        next nextRevision: () -> UInt64
    ) {
        var targets = [target]
        for ref in design.extraTargets {
            guard let body = state.bodies[ref.bodyID] else {
                state.errors[node.id] = .brokenRef("boolean target unresolved")
                return
            }
            targets.append(BooleanCore.Operand(body: body, table: state.faceTables[body.id],
                                               names: state.kernelNames[body.id] ?? [:]))
        }
        let slots = kind == .union ? 1 : targets.count
        let resultIDs: [BodyID]
        if design.keepTargets {
            // Copies take the node's own ids; eval never mints one.
            guard node.outputBodyIDs.count >= slots else {
                state.errors[node.id] = .brokenRef("boolean has too few output BodyIDs")
                return
            }
            resultIDs = Array(node.outputBodyIDs.prefix(slots))
        } else {
            resultIDs = targets.prefix(slots).map(\.body.id)
        }

        switch BooleanCore.design(kind, targets: targets, tools: tools, resultIDs: resultIDs,
                                  operation: node.id, naming: state.naming, next: nextRevision) {
        case let .failure(failure):
            state.errors[node.id] = failure.featureError ?? .emptyGeometry
        case let .success(results):
            for result in results {
                put(result.output, table: result.table
                        ?? BooleanCore.table(of: result.output, kind: kind, naming: state.naming),
                    into: &state)
            }
            var consumed: [BodyID] = []
            if kind == .union {
                if !design.keepTargets { consumed = (targets.dropFirst() + tools).map(\.body.id) }
            } else {
                if !design.keepTools { consumed += tools.map(\.body.id) }
                if !design.keepTargets {
                    // A target left with nothing goes with the tools.
                    let kept = Set(results.map(\.targetIndex))
                    consumed += targets.indices.filter { !kept.contains($0) }.map { targets[$0].body.id }
                }
            }
            for id in consumed { state.remove(id) }
        }
    }

    private func put(_ output: BooleanCore.Output, table: FaceTable, into state: inout EvalState) {
        state.put(output.body, table: table)
        if !output.names.isEmpty { state.kernelNames[output.body.id] = output.names }
    }

    /// Record an upgrade proposal when this resolution EARNED one. Layered
    /// onto any earlier proposal for the same node, so multi-ref kinds
    /// (shell, deleteFace) accumulate per-ref upgrades into one edit.
    func proposeUpgrade(_ node: FeatureNode, ref: FaceRef,
                                resolved: ResolvedFace,
                                into state: inout EvalState) {
        guard let upgraded = ElementNaming.upgraded(ref, from: resolved) else { return }
        let base = state.proposedUpgrades[node.id] ?? node.kind
        guard let kind = Self.kind(base, replacing: ref, with: upgraded) else { return }
        state.proposedUpgrades[node.id] = kind
    }

    /// `kind` with one FaceRef swapped for its upgraded copy — the central
    /// switch, so a new ref-carrying kind that forgets to appear here simply
    /// never upgrades (safe) rather than upgrading wrongly.
    static func kind(_ kind: FeatureKind, replacing ref: FaceRef,
                             with upgraded: FaceRef) -> FeatureKind? {
        switch kind {
        case let .pushPull(face, distance, mode) where face == ref:
            return .pushPull(face: upgraded, distance: distance, mode: mode)
        case let .moveFace(face, delta) where face == ref:
            return .moveFace(face: upgraded, delta: delta)
        case let .scaleFace(face, factor) where face == ref:
            return .scaleFace(face: upgraded, factor: factor)
        case let .rotateFace(face, angle, axis) where face == ref:
            return .rotateFace(face: upgraded, angle: angle, axis: axis)
        case let .draftFace(face, origin, normal, angle) where face == ref:
            return .draftFace(face: upgraded, neutralOrigin: origin,
                              neutralNormal: normal, angle: angle)
        case let .replaceFace(face, origin, normal, flip) where face == ref:
            return .replaceFace(face: upgraded, targetOrigin: origin,
                                targetNormal: normal, flip: flip)
        case let .shell(body, openFaces, thickness, corner) where openFaces.contains(ref):
            return .shell(body: body,
                          openFaces: openFaces.map { $0 == ref ? upgraded : $0 },
                          thickness: thickness, corner: corner)
        case let .deleteFace(body, faces) where faces.contains(ref):
            return .deleteFace(body: body,
                               faces: faces.map { $0 == ref ? upgraded : $0 })
        case let .offsetFace(body, faces, distance) where faces.contains(ref):
            return .offsetFace(body: body,
                               faces: faces.map { $0 == ref ? upgraded : $0 },
                               distance: distance)
        case let .blendRadius(body, faces, radius) where faces.contains(ref):
            return .blendRadius(body: body,
                                faces: faces.map { $0 == ref ? upgraded : $0 },
                                radius: radius)
        case let .rotateAroundAxis(design) where design.faces.contains(ref):
            var next = design
            next.faces = design.faces.map { $0 == ref ? upgraded : $0 }
            return .rotateAroundAxis(design: next)
        default:
            return nil
        }
    }

    /// Step 5b for edges: record an upgrade proposal when a legacy blend
    /// `EdgeRef` earned its crease name during a rebuild. Layers onto any
    /// earlier proposal for the same node, so a multi-edge fillet accumulates
    /// per-edge upgrades into one edit.
    func proposeEdgeUpgrade(_ node: FeatureNode, ref: EdgeRef,
                                    faceNames: EdgeName,
                                    into state: inout EvalState) {
        guard let upgraded = ElementNaming.upgraded(ref, faceNames: faceNames) else { return }
        let base = state.proposedUpgrades[node.id] ?? node.kind
        guard let kind = Self.kind(base, replacingEdge: ref, with: upgraded) else { return }
        state.proposedUpgrades[node.id] = kind
    }

    /// `kind` with one blend `EdgeRef` swapped for its upgraded copy — the
    /// edge twin of `kind(_:replacing:with:)`. Only fillet/chamfer carry
    /// EdgeRefs; a kind missing here simply never upgrades (safe).
    static func kind(_ kind: FeatureKind, replacingEdge ref: EdgeRef,
                             with upgraded: EdgeRef) -> FeatureKind? {
        switch kind {
        case let .fillet(body, edges, radius) where edges.contains(ref):
            return .fillet(body: body,
                           edges: edges.map { $0 == ref ? upgraded : $0 },
                           radius: radius)
        case let .chamfer(body, edges, setback) where edges.contains(ref):
            return .chamfer(body: body,
                            edges: edges.map { $0 == ref ? upgraded : $0 },
                            setback: setback)
        case let .rotateAroundAxis(design) where design.edges.contains(ref):
            var next = design
            next.edges = design.edges.map { $0 == ref ? upgraded : $0 }
            return .rotateAroundAxis(design: next)
        default:
            return nil
        }
    }
}
