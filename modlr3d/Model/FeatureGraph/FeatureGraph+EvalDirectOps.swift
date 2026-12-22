//
//  FeatureGraph+EvalDirectOps.swift
//  modlr3d
//
//  Extracted from FeatureGraph.swift: Direct face ops, chamfer/fillet, shell, offset face, imprint, replace face.
//

import Foundation
import simd
import Euclid
import os

nonisolated extension FeatureGraph {
    func evalPushPull(
        _ node: FeatureNode,
        face: FaceRef,
        distance: Expr,
        mode: PushPullMode,
        into state: inout EvalState,
        next nextRevision: () -> UInt64
    ) {
        guard mode == .planarAxial else {
            state.errors[node.id] = .kernelFailure("pushPull(.cylinderRadial) is tranche 2")
            return
        }
        guard let body = state.bodies[face.body.bodyID] else {
            state.errors[node.id] = .brokenRef("pushPull body unresolved")
            return
        }
        // Re-resolve the persisted FaceRef against the (possibly rebuilt) body —
        // this is the topological-naming step that lets the pushed face follow the
        // geometry after an upstream edit.
        let table = state.faceTables[body.id]
        guard let resolved = state.naming.resolve(face, in: body, table: table),
              let planar = resolved.planar else {
            state.errors[node.id] = .brokenRef("pushPull face did not resolve")
            return
        }
        proposeUpgrade(node, ref: face, resolved: resolved, into: &state)
        // An analytic body stays analytic. Any kernel refusal falls back to the
        // mesh path below — exactly what every push/pull did before.
        var result: Body?
        if OCCTKernel.useOCCTAsSourceOfTruth, let brep = body.brep,
           case let .success(handle) = OCCTKernel.pushPullResult(
               brep, face: planar, render: body.render, distance: distance.value) {
            var analytic = Body(
                id: body.id, name: body.name, transform: body.transform, primitive: nil,
                euclidMesh: Euclid.Mesh([]), revision: nextRevision())
            if analytic.adoptBRep(handle) { result = analytic }
        }
        if result == nil {
            let mesh = KernelOps.pushPullPlanarFace(
                mesh: body.euclidMesh(), face: planar, distance: distance.value)
            guard !mesh.polygons.isEmpty else {
                state.errors[node.id] = .emptyGeometry
                return
            }
            result = Body(
                id: body.id, name: body.name, transform: body.transform, primitive: nil,
                euclidMesh: mesh, revision: nextRevision())
        }
        guard let result else { return }
        // Carry the old labels forward through the push/pull.
        let newTable: FaceTable
        if let table {
            newTable = state.naming.propagate(inputs: [table], output: result, op: .pushPull)
        } else {
            newTable = state.naming.faceTable(for: result, createdBy: node.id, scheme: .generic)
        }
        state.put(result, table: newTable)
    }

    /// The exact Move / Scale / Rotate Face of an analytic body — the same
    /// kernel call the live commit makes (`EditorViewModel`), so a replay
    /// lands where the drag did. Nil for a brep-less body or any kernel
    /// refusal (a twist, a curved wall), and the caller keeps the mesh
    /// deform: before this every face deform dropped the body to a mesh for
    /// good, and fillets, STEP export and `/v1/check` after it lost the
    /// exact geometry (the push/pull of bug report a6fea315 had the same
    /// flaw).
    func analyticFaceDeform(
        _ body: Body, face: FaceTopology.PlanarFace, deform: OCCTKernel.FaceDeform,
        next nextRevision: () -> UInt64
    ) -> Body? {
        guard OCCTKernel.useOCCTAsSourceOfTruth, let brep = body.brep,
              case let .success(handle) = OCCTKernel.faceDeformResult(
                  brep, face: face, deform: deform)
        else { return nil }
        var analytic = Body(
            id: body.id, name: body.name, transform: body.transform, primitive: nil,
            euclidMesh: Euclid.Mesh([]), revision: nextRevision())
        return analytic.adoptBRep(handle) ? analytic : nil
    }

    /// Replay a face move: re-resolve the persisted `FaceRef` against the
    /// rebuilt body (topological naming), reconstruct the world/local delta from
    /// the stored face-basis components, and deform via `KernelOps.moveFace`.
    func evalMoveFace(
        _ node: FeatureNode,
        face: FaceRef,
        delta components: SIMD3<Double>,
        into state: inout EvalState,
        next nextRevision: () -> UInt64
    ) {
        guard let body = state.bodies[face.body.bodyID] else {
            state.errors[node.id] = .brokenRef("moveFace body unresolved")
            return
        }
        let table = state.faceTables[body.id]
        guard let resolved = state.naming.resolve(face, in: body, table: table),
              let planar = resolved.planar else {
            state.errors[node.id] = .brokenRef("moveFace face did not resolve")
            return
        }
        proposeUpgrade(node, ref: face, resolved: resolved, into: &state)
        // (u, v, n) in the resolved face's own basis → a local-space delta, so
        // the move is intrinsic to the face even after the geometry shifted.
        let bx = simd_normalize(planar.basisX)
        let by = simd_normalize(planar.basisY)
        let n = simd_normalize(SIMD3<Double>(
            Double(planar.normal.x), Double(planar.normal.y), Double(planar.normal.z)))
        let localDelta = bx * components.x + by * components.y + n * components.z

        guard let result = analyticFaceDeform(body, face: planar, deform: .move(localDelta),
                                              next: nextRevision) ?? {
            let mesh = KernelOps.moveFace(
                mesh: body.euclidMesh(), face: planar, delta: localDelta)
            guard !mesh.polygons.isEmpty else { return nil }
            return Body(
                id: body.id, name: body.name, transform: body.transform, primitive: nil,
                euclidMesh: mesh, revision: nextRevision())
        }() else {
            state.errors[node.id] = .emptyGeometry
            return
        }
        let newTable: FaceTable
        if let table {
            newTable = state.naming.propagate(inputs: [table], output: result, op: .pushPull)
        } else {
            newTable = state.naming.faceTable(for: result, createdBy: node.id, scheme: .generic)
        }
        state.put(result, table: newTable)
    }

    /// Replay a face scale: re-resolve the persisted `FaceRef` and taper the
    /// solid via `KernelOps.scaleFace`. The factor is intrinsic (a ratio), so no
    /// basis reconstruction is needed.
    func evalScaleFace(
        _ node: FeatureNode,
        face: FaceRef,
        factor: Double,
        into state: inout EvalState,
        next nextRevision: () -> UInt64
    ) {
        guard let body = state.bodies[face.body.bodyID] else {
            state.errors[node.id] = .brokenRef("scaleFace body unresolved")
            return
        }
        let table = state.faceTables[body.id]
        guard let resolved = state.naming.resolve(face, in: body, table: table),
              let planar = resolved.planar else {
            state.errors[node.id] = .brokenRef("scaleFace face did not resolve")
            return
        }
        proposeUpgrade(node, ref: face, resolved: resolved, into: &state)
        guard let result = analyticFaceDeform(body, face: planar, deform: .scale(factor),
                                              next: nextRevision) ?? {
            let mesh = KernelOps.scaleFace(
                mesh: body.euclidMesh(), face: planar, factor: factor)
            guard !mesh.polygons.isEmpty else { return nil }
            return Body(
                id: body.id, name: body.name, transform: body.transform, primitive: nil,
                euclidMesh: mesh, revision: nextRevision())
        }() else {
            state.errors[node.id] = .emptyGeometry
            return
        }
        let newTable: FaceTable
        if let table {
            newTable = state.naming.propagate(inputs: [table], output: result, op: .pushPull)
        } else {
            newTable = state.naming.faceTable(for: result, createdBy: node.id, scheme: .generic)
        }
        state.put(result, table: newTable)
    }

    /// Replay a face rotation: re-resolve the persisted `FaceRef` and reconstruct
    /// the rotation axis from its stored face-basis components (so an in-plane
    /// tilt / normal twist stays intrinsic to the face after an upstream edit),
    /// then deform via `KernelOps.rotateFace`.
    func evalRotateFace(
        _ node: FeatureNode,
        face: FaceRef,
        angle: Double,
        axis components: SIMD3<Double>,
        into state: inout EvalState,
        next nextRevision: () -> UInt64
    ) {
        guard let body = state.bodies[face.body.bodyID] else {
            state.errors[node.id] = .brokenRef("rotateFace body unresolved")
            return
        }
        let table = state.faceTables[body.id]
        guard let resolved = state.naming.resolve(face, in: body, table: table),
              let planar = resolved.planar else {
            state.errors[node.id] = .brokenRef("rotateFace face did not resolve")
            return
        }
        proposeUpgrade(node, ref: face, resolved: resolved, into: &state)
        // (u, v, n) in the resolved face's own basis → a world-space axis.
        let bx = simd_normalize(planar.basisX)
        let by = simd_normalize(planar.basisY)
        let n = simd_normalize(SIMD3<Double>(
            Double(planar.normal.x), Double(planar.normal.y), Double(planar.normal.z)))
        let axis = bx * components.x + by * components.y + n * components.z

        guard let result = analyticFaceDeform(
                  body, face: planar, deform: .rotate(angle: angle, axis: axis),
                  next: nextRevision) ?? {
            let mesh = KernelOps.rotateFace(
                mesh: body.euclidMesh(), face: planar, angle: angle, axis: axis)
            guard !mesh.polygons.isEmpty else { return nil }
            return Body(
                id: body.id, name: body.name, transform: body.transform, primitive: nil,
                euclidMesh: mesh, revision: nextRevision())
        }() else {
            state.errors[node.id] = .emptyGeometry
            return
        }
        let newTable: FaceTable
        if let table {
            newTable = state.naming.propagate(inputs: [table], output: result, op: .pushPull)
        } else {
            newTable = state.naming.faceTable(for: result, createdBy: node.id, scheme: .generic)
        }
        state.put(result, table: newTable)
    }

    /// Draft an existing face: resolve the ref, then shear the face about its
    /// intersection with the neutral plane (`KernelOps.draftFace`). The neutral
    /// plane is stored as a WORLD plane rather than a `FaceRef` — the same v1
    /// simplification `replaceFace` makes, and for the same reason: a parting
    /// line is usually a datum, not a face this body owns.
    func evalDraftFace(
        _ node: FeatureNode,
        face: FaceRef,
        neutralOrigin: SIMD3<Double>,
        neutralNormal: SIMD3<Double>,
        degrees: Double,
        into state: inout EvalState,
        next nextRevision: () -> UInt64
    ) {
        guard let body = state.bodies[face.body.bodyID] else {
            state.errors[node.id] = .brokenRef("draftFace body unresolved")
            return
        }
        let table = state.faceTables[body.id]
        guard let resolved = state.naming.resolve(face, in: body, table: table),
              resolved.planar != nil || resolved.cylinder != nil else {
            state.errors[node.id] = .brokenRef("draftFace face did not resolve")
            return
        }
        proposeUpgrade(node, ref: face, resolved: resolved, into: &state)

        // B-rep draft first (2026-09-04): `BRepOffsetAPI_DraftAngle` tilts the
        // real face about its intersection with the neutral plane, so a
        // drafted casting stays analytic — filletable, shellable, exportable —
        // where the mesh path below only shears render polygons and left the
        // body mesh-only (earlier models stopped there). The
        // picked face is handed to OCCT by a point on it, like the shell's
        // openings. A brep body whose OCCT draft is refused falls through to
        // the mesh path rather than erroring: the mesh result is the same
        // geometry to within the tessellation, unlike a failed blend.
        if OCCTKernel.useOCCTAsSourceOfTruth, let brep = body.brep,
           let point = Self.pointOnFace(resolved, mesh: body.render) {
            let worldPoint = body.transform.applying(to: point)
            if case let .success(drafted) = OCCTKernel.draftResult(
                brep, facesAt: [worldPoint], degrees: degrees,
                neutralOrigin: neutralOrigin, neutralNormal: neutralNormal,
                tolerance: OCCTKernel.matchTolerance(for: brep)) {
                var result = Body(
                    id: body.id, name: body.name, transform: body.transform, primitive: nil,
                    euclidMesh: Euclid.Mesh([]), revision: nextRevision())
                if result.adoptBRep(drafted) {
                    let newTable: FaceTable
                    if let table {
                        newTable = state.naming.propagate(inputs: [table], output: result, op: .pushPull)
                    } else {
                        newTable = state.naming.faceTable(for: result, createdBy: node.id, scheme: .generic)
                    }
                    state.put(result, table: newTable)
                    return
                }
            }
        }

        // The mesh shear only knows planar faces; a curved face that the
        // kernel declined stays an honest error rather than a guess.
        guard let planar = resolved.planar else {
            state.errors[node.id] = .kernelFailure("draft: the kernel declined to draft this curved face")
            return
        }
        let mesh = KernelOps.draftFace(
            mesh: body.euclidMesh(), face: planar,
            neutralOrigin: neutralOrigin, neutralNormal: neutralNormal, degrees: degrees)
        guard !mesh.polygons.isEmpty else {
            state.errors[node.id] = .emptyGeometry
            return
        }
        let result = Body(
            id: body.id, name: body.name, transform: body.transform, primitive: nil,
            euclidMesh: mesh, revision: nextRevision())
        let newTable: FaceTable
        if let table {
            newTable = state.naming.propagate(inputs: [table], output: result, op: .pushPull)
        } else {
            newTable = state.naming.faceTable(for: result, createdBy: node.id, scheme: .generic)
        }
        state.put(result, table: newTable)
    }

    /// A body-local point ON the resolved face, to hand the face to the
    /// kernel by proximity: a planar face's outline centroid; for a
    /// cylindrical face the centroid of its facets pushed radially onto the
    /// true surface (the facet centroid itself sits a hair inside the
    /// cylinder, and a whole-wall centroid would sit on the axis).
    static func pointOnFace(_ resolved: ResolvedFace, mesh: RenderMesh) -> SIMD3<Double>? {
        if let planar = resolved.planar {
            return pointOnPlanarFace(planar, mesh: mesh)
        }
        guard let cyl = resolved.cylinder, !cyl.triangles.isEmpty else { return nil }
        // ONE facet's centroid, pushed out to the true radius — never the
        // centroid of the whole face: a full 360° cylinder's facets average
        // to a point ON the axis, whose radial direction is undefined, and
        // every cylindrical draft in the app was silently skipped that way
        // (found 2026-09-04).
        let axis = simd_normalize(cyl.axisDir)
        for t in cyl.triangles where t * 3 + 2 < mesh.indices.count {
            var sum = SIMD3<Double>.zero
            for k in 0..<3 {
                let p = mesh.positions[Int(mesh.indices[t * 3 + k])]
                sum += SIMD3(Double(p.x), Double(p.y), Double(p.z))
            }
            let centroid = sum / 3
            let along = simd_dot(centroid - cyl.axisPoint, axis)
            let onAxis = cyl.axisPoint + axis * along
            let radial = centroid - onAxis
            guard simd_length(radial) > 1e-9 else { continue }
            return onAxis + simd_normalize(radial) * cyl.radius
        }
        return nil
    }

    /// A point guaranteed to lie ON a planar face: the centroid of its
    /// largest facet (well inside, away from edges and tolerance bands). The
    /// outline centroid is only a fallback for a face with no facets.
    static func pointOnPlanarFace(_ planar: FaceTopology.PlanarFace, mesh: RenderMesh) -> SIMD3<Double> {
        var best: (area: Double, centroid: SIMD3<Double>)?
        for t in planar.triangles where t * 3 + 2 < mesh.indices.count {
            let a = SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3])])
            let b = SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3 + 1])])
            let c = SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3 + 2])])
            let area = simd_length(simd_cross(b - a, c - a))
            if best == nil || area > best!.area { best = (area, (a + b + c) / 3) }
        }
        if let best { return best.centroid }
        let count = Double(max(planar.outline.count, 1))
        let c = planar.outline.reduce(SIMD2<Double>.zero, +) / count
        return planar.origin + planar.basisX * c.x + planar.basisY * c.y
    }

    /// Resolve each persisted `EdgeRef` against the input body's rebuilt edges
    /// and remove/round the corner. Refs resolve against the INPUT body because
    /// the blend destroys the very edges it names. Non-convex or unresolved edges
    /// are skipped; if none resolve the node errors so History shows a badge.
    func evalEdgeBlend(
        _ node: FeatureNode,
        bodyRef: BodyRef,
        edgeRefs: [EdgeRef],
        amount: Double,
        isFillet: Bool,
        into state: inout EvalState,
        next nextRevision: () -> UInt64
    ) {
        guard amount > 1e-6 else {
            state.errors[node.id] = .kernelFailure("blend amount must be positive")
            return
        }
        guard let body = state.bodies[bodyRef.bodyID] else {
            state.errors[node.id] = .brokenRef("blend body unresolved")
            return
        }

        // IDENTITY FIRST (TOPO_NAMING_HISTORY_DESIGN step 4b): when every
        // ref carries an edge name and the input body has kernel names,
        // resolve the blend edges by their adjacent-face NAME PAIRS and
        // blend by index — no geometric matching anywhere in the path, so
        // an upstream edit that moved or resized the edge cannot re-bind
        // the blend to a lookalike. All-or-nothing: a partial identity
        // resolution falls back to signatures WHOLESALE, because mixing the
        // two could blend one edge twice.
        if OCCTKernel.useOCCTAsSourceOfTruth, let brep = body.brep,
           !edgeRefs.isEmpty, edgeRefs.allSatisfy({ $0.faceNames != nil }),
           let names = state.kernelNames[body.id], !names.isEmpty {
            let adjacency = OCCTKernel.edgeFaceAdjacency(brep)
            let edgeNames = ElementNaming.edgeNames(adjacency: adjacency,
                                                    names: names)
            let indices = edgeRefs.compactMap { ref -> Int? in
                guard let name = ref.faceNames else { return nil }
                return edgeNames.first { $0.value == name }?.key
            }
            if indices.count == edgeRefs.count {
                // MANY refs can name ONE kernel edge: the picker selects mesh
                // segments, and a tessellated rim is a long chain of them over
                // a single OCCT edge, so every segment mints the same EdgeName.
                // Blend each crease once — duplicates are the same edge, the
                // kernel dedupes them anyway, and `edgeParents` below is keyed
                // BY INDEX (a repeat used to trap the whole app on rebuild).
                var seen = Set<Int>()
                let unique = indices.filter { seen.insert($0).inserted }
                let blended = isFillet
                    ? OCCTKernel.filletResultWithAncestry(
                        brep, edgeIndices: unique, radius: amount)
                    : OCCTKernel.chamferResultWithAncestry(
                        brep, edgeIndices: unique, distance: amount)
                switch blended {
                case let .success((handle, ancestry)):
                    var result = Body(
                        id: body.id, name: body.name, transform: body.transform,
                        primitive: nil, euclidMesh: Euclid.Mesh([]),
                        revision: nextRevision())
                    guard result.adoptBRep(handle) else {
                        state.errors[node.id] = .emptyGeometry
                        return
                    }
                    // Names survive the blend (step 5): untouched faces
                    // inherit, and each blend face is named FOR ITS CREASE —
                    // opFace(parents: the crease's two face names).
                    let edgeParents = Dictionary(uniqueKeysWithValues:
                        unique.compactMap { index -> (Int, [ElementName])? in
                            edgeNames[index].map { (index, [$0.faceA, $0.faceB]) }
                        })
                    let outNames = ElementNaming.composeNames(
                        operation: node.id, ancestry: ancestry,
                        inputNames: [names], edgeParents: edgeParents)
                    var table = state.naming.faceTable(
                        for: result, createdBy: node.id, scheme: .generic)
                    if !outNames.isEmpty {
                        table = ElementNaming.attach(
                            outNames, to: table,
                            channel: OCCTKernel.renderMeshFaceChannel(from: handle))
                    }
                    state.put(result, table: table)
                    if !outNames.isEmpty {
                        state.kernelNames[result.id] = outNames
                    }
                    return
                case let .failure(error):
                    // The named edges EXIST — the blend itself failed
                    // (radius too big, invalid result). Same typed surfacing
                    // as the point path; no silent fallback that would
                    // report a different edge's failure.
                    let verb = isFillet ? "fillet" : "chamfer"
                    state.errors[node.id] = .kernelFailure("\(verb): \(error.message)")
                    return
                }
            }
            // Some name no longer exists on the input body — fall through to
            // signature resolution, which reports honestly per edge.
        }

        let available = EdgeTopology.selectableEdges(from: body.render)
        let aabb = body.render.localAABB
        let scale = Double(simd_length(aabb.max - aabb.min))

        func d3(_ v: SIMD3<Float>) -> SIMD3<Double> {
            SIMD3(Double(v.x), Double(v.y), Double(v.z))
        }

        var specs = [BlendEdgeSpec]()
        var resolvedRefs = [(ref: EdgeRef, midpoint: SIMD3<Double>, kernelEdge: Int?)]()
        for ref in edgeRefs {
            guard let edge = EdgeTopology.resolve(
                ref.signature, in: available, sizeScale: scale)
            else { continue }
            let spec = BlendEdgeSpec(
                p0: d3(edge.start), p1: d3(edge.end),
                normalA: d3(edge.normalA), normalB: d3(edge.normalB),
                isConvex: edge.isConvex)
            specs.append(spec)
            resolvedRefs.append((ref, (spec.p0 + spec.p1) * 0.5, edge.kernelEdge))
        }
        guard !specs.isEmpty else {
            state.errors[node.id] = .brokenRef("no blend edge resolved")
            return
        }
        // B-rep fillet: when the body is analytic, round it with BRepFilletAPI so
        // the result STAYS analytic (a filleted cylinder keeps its round wall and
        // gains a real torus face) instead of collapsing to a mesh blend. A
        // tessellated rim is many mesh segments but one OCCT edge, so this also
        // propagates along tangent chains for free.
        //
        // For a body OCCT owns (`brep` present, source of truth), the analytic
        // blend is the ONLY acceptable result. The Euclid mesh-blend below is a
        // legacy path for brep-less bodies: on the curved analytic solids that
        // now flow through OCCT it produces malformed polygons (Euclid asserts
        // in debug, ships distorted/spiky facets in release) AND desyncs the
        // render from the brep. So a brep body whose OCCT blend fails ERRORS
        // with an actionable message rather than silently degrading — the fix
        // for the "some facets are distorted after filleting" bug. Smaller
        // radii, which OCCT handles cleanly, just work.
        if OCCTKernel.useOCCTAsSourceOfTruth, let brep = body.brep {
            let midpoints = specs.map { ($0.p0 + $0.p1) * 0.5 }
            // Pick tolerance is deflection-derived, not body-size-derived
            // (docs/FREECAD_PLAYBOOK.md T1): the midpoints above sit within
            // the tessellation deflection of the true edge no matter how big
            // the body is, and a body-scaled ball on a 100×1 mm plate was
            // wider than the wall it was picking across.
            let tolerance = OCCTKernel.matchTolerance(for: brep)
            // Step 5b (edges): a legacy EdgeRef that resolved by signature
            // earns the crease's name pair — from the kernel edge AT ITS OWN
            // resolved midpoint, so this pins exactly the edge the blend is
            // about to round, never re-binding. Only when the input body
            // carries kernel names (otherwise there is nothing to earn).
            if let names = state.kernelNames[body.id], !names.isEmpty {
                let adjacency = OCCTKernel.edgeFaceAdjacency(brep)
                let edgeNames = ElementNaming.edgeNames(adjacency: adjacency, names: names)
                for (ref, midpoint, kernelEdge) in resolvedRefs where ref.faceNames == nil {
                    guard let index = kernelEdge ?? OCCTKernel.nearestEdgeIndex(
                            brep, to: midpoint, tolerance: tolerance),
                          let name = edgeNames[index] else { continue }
                    proposeEdgeUpgrade(node, ref: ref, faceNames: name, into: &state)
                }
            }
            let blended: Result<BRepHandle, OCCTOpError>
            if let uniqueIndices = EdgeTopology.uniformKernelEdgeIDs(from: resolvedRefs.map(\.kernelEdge)) {
                blended = isFillet
                    ? OCCTKernel.filletResult(brep, edgeIndices: uniqueIndices, radius: amount)
                    : OCCTKernel.chamferResult(brep, edgeIndices: uniqueIndices, distance: amount)
            } else {
                blended = isFillet
                    ? OCCTKernel.filletResult(brep, at: midpoints, radius: amount,
                                              tolerance: tolerance)
                    : OCCTKernel.chamferResult(brep, at: midpoints, distance: amount,
                                               tolerance: tolerance)
            }
            guard case let .success(blended) = blended else {
                if case let .failure(error) = blended {
                    let verb = isFillet ? "fillet" : "chamfer"
                    state.errors[node.id] = .kernelFailure("\(verb): \(error.message)")
                }
                return
            }
            var result = Body(
                id: body.id, name: body.name, transform: body.transform, primitive: nil,
                euclidMesh: Euclid.Mesh([]), revision: nextRevision())
            guard result.adoptBRep(blended) else {
                state.errors[node.id] = .emptyGeometry
                return
            }
            let table = state.naming.faceTable(
                for: result, createdBy: node.id, scheme: .generic)
            state.put(result, table: table)
            return
        }

        let mesh = KernelOps.blendEdges(
            mesh: body.euclidMesh(), edges: specs, amount: amount, isFillet: isFillet)
        guard !mesh.polygons.isEmpty else {
            state.errors[node.id] = .emptyGeometry
            return
        }
        let result = Body(
            id: body.id, name: body.name, transform: body.transform, primitive: nil,
            euclidMesh: mesh, revision: nextRevision())
        // A blend changes face count/areas; relabel by geometry. Downstream
        // FaceRefs re-resolve by signature scoring against the surviving faces.
        let table = state.naming.faceTable(for: result, createdBy: node.id, scheme: .generic)
        state.put(result, table: table)
    }

    /// Hollow the body to `thickness`, opening the faces named by
    /// `openFaceRefs`. Refs resolve against the INPUT body (the shell rebuilds
    /// every face). An unresolved ref errors the node — silently shipping a
    /// closed hollow instead of the asked-for opening would be worse.
    func evalShell(
        _ node: FeatureNode,
        bodyRef: BodyRef,
        openFaceRefs: [FaceRef],
        thickness: Double,
        corner: ShellCorner = .round,
        into state: inout EvalState,
        next nextRevision: () -> UInt64
    ) {
        // Signed: positive hollows inward, negative grows the wall outward.
        guard abs(thickness) > 1e-6 else {
            state.errors[node.id] = .kernelFailure("shell thickness must be non-zero")
            return
        }
        guard let body = state.bodies[bodyRef.bodyID] else {
            state.errors[node.id] = .brokenRef("shell body unresolved")
            return
        }
        let table = state.faceTables[body.id]
        var openFaces = [FaceTopology.PlanarFace]()
        for ref in openFaceRefs {
            guard let resolved = state.naming.resolve(ref, in: body, table: table),
                  let planar = resolved.planar else {
                state.errors[node.id] = .brokenRef("shell open face did not resolve")
                return
            }
            proposeUpgrade(node, ref: ref, resolved: resolved, into: &state)
            openFaces.append(planar)
        }
        // B-rep shell: when the body is analytic, hollow it with
        // BRepOffsetAPI_MakeThickSolid so CURVED walls are correct — the mesh
        // path insets a planar face outline, which is only honest on prismatic
        // bodies (a shelled cylinder must end up with two concentric walls).
        //
        // A brep body whose OCCT shell fails ERRORS rather than degrading to
        // the mesh inset — the same decision the blends made (see
        // evalEdgeBlend): ShellKit clamps its mitre on corners sharper than
        // ~14.5° and ships thin walls that pass every downstream validity
        // check (review R3-E). The mesh path below stays for brep-less bodies.
        if OCCTKernel.useOCCTAsSourceOfTruth, let brep = body.brep {
            // A point ON each open face identifies it to OCCT — a facet's
            // centroid, not the outline's: an annular or L-shaped face's
            // outline centroid lies in its hole or outside it, and the shell
            // of every ring-topped hub was refused with "no face within
            // tolerance of the pick" (2026-09-04).
            let openPoints: [SIMD3<Double>] = openFaces.map {
                Self.pointOnPlanarFace($0, mesh: body.render)
            }
            switch OCCTKernel.shellResultWithAncestry(
                brep, openingAt: openPoints, thickness: thickness,
                tolerance: OCCTKernel.matchTolerance(for: brep), corner: corner) {
            case let .success((hollow, ancestry)):
                var result = Body(
                    id: body.id, name: body.name, transform: body.transform, primitive: nil,
                    euclidMesh: Euclid.Mesh([]), revision: nextRevision())
                guard result.adoptBRep(hollow) else {
                    state.errors[node.id] = .emptyGeometry
                    return
                }
                // Surviving outer faces keep their identities through the
                // hollow (step 5); the new inner faces mint from their
                // parents or stay honestly unnamed.
                let outNames = ElementNaming.composeNames(
                    operation: node.id, ancestry: ancestry,
                    inputNames: [state.kernelNames[body.id] ?? [:]])
                var newTable = state.naming.faceTable(
                    for: result, createdBy: node.id, scheme: .generic)
                if !outNames.isEmpty {
                    newTable = ElementNaming.attach(
                        outNames, to: newTable,
                        channel: OCCTKernel.renderMeshFaceChannel(from: hollow))
                }
                state.put(result, table: newTable)
                if !outNames.isEmpty { state.kernelNames[result.id] = outNames }
            case let .failure(error):
                state.errors[node.id] = .kernelFailure("shell: \(error.message)")
            }
            return
        }

        // The mesh inset only hollows inward; it cannot grow a wall outward.
        guard thickness > 0 else {
            state.errors[node.id] = .kernelFailure(
                "shell: an outward wall needs a B-rep body; this body is mesh-only")
            return
        }
        let mesh = KernelOps.shell(
            mesh: body.euclidMesh(), thickness: thickness, openFaces: openFaces)
        guard !mesh.polygons.isEmpty else {
            state.errors[node.id] = .emptyGeometry
            return
        }
        let result = Body(
            id: body.id, name: body.name, transform: body.transform, primitive: nil,
            euclidMesh: mesh, revision: nextRevision())
        // Shelling rebuilds every face; relabel by geometry like the blends.
        let newTable = state.naming.faceTable(for: result, createdBy: node.id, scheme: .generic)
        state.put(result, table: newTable)
    }

    /// Remove the referenced faces and let the neighbouring surfaces extend to
    /// re-close the body — the direct-modeling gesture that deletes a hole or
    /// pocket without unwinding the history that made it.
    ///
    /// This is B-rep-only on purpose. Healing means EXTENDING the adjacent
    /// surfaces to their new intersections; a triangle soup has no surfaces to
    /// extend, so a mesh fallback would silently produce a hole-shaped dent
    /// instead of a clean solid. Without a `brep` the node errors and the input
    /// body passes through untouched.
    func evalDeleteFace(
        _ node: FeatureNode,
        bodyRef: BodyRef,
        faceRefs: [FaceRef],
        into state: inout EvalState,
        next nextRevision: () -> UInt64
    ) {
        guard let body = state.bodies[bodyRef.bodyID] else {
            state.errors[node.id] = .brokenRef("delete-face body unresolved")
            return
        }
        guard !faceRefs.isEmpty else {
            state.errors[node.id] = .kernelFailure("delete face needs at least one face")
            return
        }
        guard OCCTKernel.useOCCTAsSourceOfTruth, let brep = body.brep else {
            state.errors[node.id] = .kernelFailure(
                "delete face needs a B-rep body — surfaces cannot heal on a mesh")
            return
        }

        let table = state.faceTables[body.id]
        var points = [SIMD3<Double>]()
        for ref in faceRefs {
            guard let resolved = state.naming.resolve(ref, in: body, table: table),
                  let point = Self.samplePoint(on: resolved) else {
                state.errors[node.id] = .brokenRef("delete-face target did not resolve")
                return
            }
            proposeUpgrade(node, ref: ref, resolved: resolved, into: &state)
            points.append(point)
        }

        let healed: BRepHandle
        let ancestry: ShapeAncestry
        switch OCCTKernel.removingFacesResultWithAncestry(
            brep, at: points, tolerance: OCCTKernel.matchTolerance(for: brep)) {
        case let .success((handle, history)):
            healed = handle
            ancestry = history
        case let .failure(error):
            // Defeaturing legitimately fails when the neighbours cannot close
            // (§4.16: those deletions leave sheet bodies). Report rather than
            // ship a broken solid.
            state.errors[node.id] = .kernelFailure("delete face: \(error.message)")
            return
        }
        var result = Body(
            id: body.id, name: body.name, transform: body.transform, primitive: nil,
            euclidMesh: Euclid.Mesh([]), revision: nextRevision())
        guard result.adoptBRep(healed) else {
            state.errors[node.id] = .emptyGeometry
            return
        }
        // Every remaining face may have been re-trimmed; relabel roles by
        // geometry — but IDENTITIES survive through the defeaturing history
        // (step 5; OCCT reports it, FreeCAD drops it, we keep it).
        let outNames = ElementNaming.composeNames(
            operation: node.id, ancestry: ancestry,
            inputNames: [state.kernelNames[body.id] ?? [:]])
        var newTable = state.naming.faceTable(for: result, createdBy: node.id, scheme: .generic)
        if !outNames.isEmpty {
            newTable = ElementNaming.attach(
                outNames, to: newTable,
                channel: OCCTKernel.renderMeshFaceChannel(from: healed))
        }
        state.put(result, table: newTable)
        if !outNames.isEmpty { state.kernelNames[result.id] = outNames }
    }

    /// Offset the referenced faces (and their tangent chain) by `distance`
    /// with the neighbours extended or trimmed — the same kernel call the
    /// live tool commits, so replay after an upstream edit rebuilds the very
    /// result the user saw. Identities survive through the offset's own
    /// history: an offset face is `modified`, never a new face.
    func evalOffsetFace(
        _ node: FeatureNode,
        bodyRef: BodyRef,
        faceRefs: [FaceRef],
        distance: Double,
        into state: inout EvalState,
        next nextRevision: () -> UInt64
    ) {
        guard let body = state.bodies[bodyRef.bodyID] else {
            state.errors[node.id] = .brokenRef("offset-face body unresolved")
            return
        }
        guard !faceRefs.isEmpty else {
            state.errors[node.id] = .kernelFailure("offset face needs at least one face")
            return
        }
        guard OCCTKernel.useOCCTAsSourceOfTruth, let brep = body.brep else {
            state.errors[node.id] = .kernelFailure(
                "offset face needs a B-rep body — a mesh has no surfaces to offset")
            return
        }
        guard abs(distance) > 1e-9 else {
            // A zero offset is the input itself: pass it through untouched.
            return
        }

        let table = state.faceTables[body.id]
        var points = [SIMD3<Double>]()
        var flats: [PlanarFace] = []
        for ref in faceRefs {
            guard let resolved = state.naming.resolve(ref, in: body, table: table),
                  let point = OffsetFaceKit.samplePoint(on: resolved, in: body.render)
                    ?? Self.samplePoint(on: resolved) else {
                state.errors[node.id] = .brokenRef("offset-face target did not resolve")
                return
            }
            proposeUpgrade(node, ref: ref, resolved: resolved, into: &state)
            points.append(point)
            if let planar = resolved.planar { flats.append(planar) }
        }

        let moved: BRepHandle
        let ancestry: ShapeAncestry
        // One flat face replays the same checked offset the tool committed.
        switch OCCTKernel.checkedOffsetFacesResultWithAncestry(
            brep, at: points, distance: distance,
            tolerance: OCCTKernel.matchTolerance(for: brep),
            flat: faceRefs.count == 1 ? flats.first : nil, render: body.render) {
        case let .success((handle, history)):
            moved = handle
            ancestry = history
        case let .failure(error):
            state.errors[node.id] = .kernelFailure("offset face: \(error.message)")
            return
        }
        var result = Body(
            id: body.id, name: body.name, transform: body.transform, primitive: nil,
            euclidMesh: Euclid.Mesh([]), revision: nextRevision())
        guard result.adoptBRep(moved) else {
            state.errors[node.id] = .emptyGeometry
            return
        }
        // The push/pull fallback (one flat face, see the checked offset)
        // has no kernel history: carry the face labels forward geometrically,
        // exactly as a Push/Pull replay does, so references downstream hold.
        if ancestry.rows.isEmpty, let table = state.faceTables[body.id] {
            state.put(result, table: state.naming.propagate(inputs: [table], output: result, op: .pushPull))
            return
        }
        let outNames = ElementNaming.composeNames(
            operation: node.id, ancestry: ancestry,
            inputNames: [state.kernelNames[body.id] ?? [:]])
        var newTable = state.naming.faceTable(for: result, createdBy: node.id, scheme: .generic)
        if !outNames.isEmpty {
            newTable = ElementNaming.attach(
                outNames, to: newTable,
                channel: OCCTKernel.renderMeshFaceChannel(from: moved))
        }
        state.put(result, table: newTable)
        if !outNames.isEmpty { state.kernelNames[result.id] = outNames }
    }

    /// Re-make the referenced rounds at `radius` — the kernel call the live
    /// tool commits. The rounds are removed and made again, so the result's
    /// faces carry no ancestry: they are labelled fresh, like a fillet's.
    func evalBlendRadius(
        _ node: FeatureNode,
        bodyRef: BodyRef,
        faceRefs: [FaceRef],
        radius: Double,
        into state: inout EvalState,
        next nextRevision: () -> UInt64
    ) {
        guard let body = state.bodies[bodyRef.bodyID] else {
            state.errors[node.id] = .brokenRef("blend-radius body unresolved")
            return
        }
        guard !faceRefs.isEmpty else {
            state.errors[node.id] = .kernelFailure("a blend radius needs at least one face")
            return
        }
        guard OCCTKernel.useOCCTAsSourceOfTruth, let brep = body.brep else {
            state.errors[node.id] = .kernelFailure(
                "a blend radius needs a B-rep body — a mesh has no rounds to re-make")
            return
        }
        let table = state.faceTables[body.id]
        var points = [SIMD3<Double>]()
        for ref in faceRefs {
            guard let resolved = state.naming.resolve(ref, in: body, table: table),
                  let point = OffsetFaceKit.samplePoint(on: resolved, in: body.render)
                    ?? Self.samplePoint(on: resolved) else {
                state.errors[node.id] = .brokenRef("blend-radius face did not resolve")
                return
            }
            proposeUpgrade(node, ref: ref, resolved: resolved, into: &state)
            points.append(point)
        }
        let made: BRepHandle
        switch OCCTKernel.reblendResult(
            brep, at: points, radius: radius, tolerance: OCCTKernel.matchTolerance(for: brep)) {
        case let .success(handle):
            made = handle
        case let .failure(error):
            state.errors[node.id] = .kernelFailure("blend radius: \(error.message)")
            return
        }
        var result = Body(
            id: body.id, name: body.name, transform: body.transform, primitive: nil,
            euclidMesh: Euclid.Mesh([]), revision: nextRevision())
        guard result.adoptBRep(made) else {
            state.errors[node.id] = .emptyGeometry
            return
        }
        let newTable = state.naming.faceTable(for: result, createdBy: node.id, scheme: .generic)
        state.put(result, table: newTable)
    }

    /// Split the body's faces along the sketches' curves. The sketch plane is
    /// carried into the body's frame, so a body moved after it was imprinted
    /// still meets the curves where the user drew them.
    func evalImprint(
        _ node: FeatureNode,
        bodyRef: BodyRef,
        sketchIDs: [SketchID],
        into state: inout EvalState,
        next nextRevision: () -> UInt64
    ) {
        guard let body = state.bodies[bodyRef.bodyID] else {
            state.errors[node.id] = .brokenRef("imprint body unresolved")
            return
        }
        var sketches: [Sketch] = []
        for sid in sketchIDs {
            guard let sketch = state.sketches.first(where: { $0.id == sid }) else {
                state.errors[node.id] = .brokenRef("imprint sketch missing")
                return
            }
            sketches.append(sketch)
        }
        let result: Body
        let ancestries: [ShapeAncestry]
        switch ImprintKit.imprint(body, sketches: sketches, revision: nextRevision()) {
        case let .success(outcome):
            (result, ancestries) = outcome
        case let .failure(failure):
            state.errors[node.id] = .kernelFailure("imprint: \(failure.message)")
            return
        }
        // Each split face keeps the identity of the face it came from.
        var names = state.kernelNames[body.id] ?? [:]
        for ancestry in ancestries {
            names = ElementNaming.composeNames(operation: node.id, ancestry: ancestry,
                                               inputNames: [names])
        }
        var newTable = state.naming.faceTable(for: result, createdBy: node.id, scheme: .generic)
        if !names.isEmpty {
            newTable = ElementNaming.attach(names, to: newTable,
                                            channel: result.render.faceRegions ?? [])
        }
        state.put(result, table: newTable)
        if !names.isEmpty { state.kernelNames[result.id] = names }
    }

    /// Extend or trim the referenced face until it lies on the target plane.
    ///
    /// Unlike Delete Face this has a mesh fallback, because the operation is a
    /// boolean with a prism and Euclid can do that honestly. But a body that
    /// HAS a brep takes the analytic route: running it through the mesh path
    /// would hand back a body with no `brep`, and the next save would write the
    /// tessellation as if it were the truth (2026-08-25 review, C4).
    func evalReplaceFace(
        _ node: FeatureNode,
        faceRef: FaceRef,
        targetOrigin: SIMD3<Double>,
        targetNormal: SIMD3<Double>,
        flip: Bool,
        into state: inout EvalState,
        next nextRevision: () -> UInt64
    ) {
        guard let body = state.bodies[faceRef.body.bodyID] else {
            state.errors[node.id] = .brokenRef("replace-face body unresolved")
            return
        }
        let table = state.faceTables[body.id]
        guard let resolved = state.naming.resolve(faceRef, in: body, table: table),
              let planar = resolved.planar else {
            state.errors[node.id] = .brokenRef("replace-face target did not resolve")
            return
        }
        proposeUpgrade(node, ref: faceRef, resolved: resolved, into: &state)
        let plan: ReplaceFaceKit.Plan
        do {
            plan = try ReplaceFaceKit.plan(
                face: planar, targetOrigin: targetOrigin,
                targetNormal: targetNormal, flip: flip)
        } catch {
            // A rebuild can move the face onto (or past) its own target — the
            // refusals are the honest outcome, not a crash.
            state.errors[node.id] = .kernelFailure(Self.replaceRefusalText(error))
            return
        }

        var result: Body
        var outNames: [Int: ElementName] = [:]
        var outHandle: BRepHandle?
        if OCCTKernel.useOCCTAsSourceOfTruth, let brep = body.brep,
           let (replaced, ancestry) = ReplaceFaceKit.applyBRepWithAncestry(
                to: brep, face: planar, plan: plan) {
            result = Body(
                id: body.id, name: body.name, transform: body.transform, primitive: nil,
                euclidMesh: Euclid.Mesh([]), revision: nextRevision())
            guard result.adoptBRep(replaced) else {
                state.errors[node.id] = .emptyGeometry
                return
            }
            outHandle = replaced
            // Replace-face is a boolean (body ⊕ prism): the body's untouched
            // faces keep their identities through the ancestry; the moved face
            // and any new walls descend only from the unnamed prism and mint
            // fresh. Input ordinal 0 = body, 1 = prism (no names).
            outNames = ElementNaming.composeNames(
                operation: node.id, ancestry: ancestry,
                inputNames: [state.kernelNames[body.id] ?? [:], [:]])
        } else {
            guard let mesh = ReplaceFaceKit.apply(
                to: body.euclidMesh(), face: planar, plan: plan),
                !mesh.polygons.isEmpty else {
                state.errors[node.id] = .emptyGeometry
                return
            }
            result = Body(
                id: body.id, name: body.name, transform: body.transform, primitive: nil,
                euclidMesh: mesh, revision: nextRevision())
        }
        // Roles relabel by geometry; the IDENTITIES that survived the boolean
        // are attached on top so a fillet/name upstream of the replace holds.
        var newTable = state.naming.faceTable(for: result, createdBy: node.id, scheme: .generic)
        if let outHandle, !outNames.isEmpty {
            newTable = ElementNaming.attach(
                outNames, to: newTable,
                channel: OCCTKernel.renderMeshFaceChannel(from: outHandle))
        }
        state.put(result, table: newTable)
        if !outNames.isEmpty { state.kernelNames[result.id] = outNames }
    }

    /// User-facing text for a `ReplaceFaceKit.Refusal`, shared by replay and
    /// the live tool so both say the same thing.
    static func replaceRefusalText(_ error: Error) -> String {
        switch error as? ReplaceFaceKit.Refusal {
        case .targetNotParallel:
            return L("the target face isn't parallel to the one being replaced")
        case .noChange:
            return L("the target plane passes through the face — nothing to replace")
        case .degenerateFace:
            return L("that face has no usable outline")
        case nil:
            return L("replace face failed")
        }
    }

    /// A world point lying ON the resolved face — how OCCT is told which face
    /// to remove. Planar faces use their outline centroid (always interior for
    /// the convex outlines the picker produces); cylinders use a point at
    /// mid-height on the surface itself, not on the axis.
    static func samplePoint(on face: ResolvedFace) -> SIMD3<Double>? {
        if let planar = face.planar, !planar.outline.isEmpty {
            let c = planar.outline.reduce(SIMD2<Double>.zero, +) / Double(planar.outline.count)
            return planar.origin + planar.basisX * c.x + planar.basisY * c.y
        }
        if let cyl = face.cylinder {
            let axis = simd_normalize(cyl.axisDir)
            // Any unit vector perpendicular to the axis puts us on the surface.
            let seed = abs(axis.x) < 0.9 ? SIMD3<Double>(1, 0, 0) : SIMD3<Double>(0, 1, 0)
            let radial = simd_normalize(simd_cross(axis, seed))
            let mid = (cyl.minT + cyl.maxT) / 2
            // axisPoint is on the axis but at an arbitrary axial position;
            // re-anchor it to the mid-height plane before stepping outward.
            let onAxis = cyl.axisPoint + axis * (mid - simd_dot(cyl.axisPoint, axis))
            return onAxis + radial * cyl.radius
        }
        return nil
    }
}
