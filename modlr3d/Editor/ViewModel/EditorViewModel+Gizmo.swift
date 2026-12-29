//
//  EditorViewModel+Gizmo.swift
//  modlr3d
//
//  Extracted from EditorViewModel.swift: Gizmo pivot, orientation, drags, face scale/rotate, orbit, numeric entry.
//

import Foundation
import SwiftData
import Observation
import os
import simd
import Euclid
import ImageIO

extension EditorViewModel {
    /// Tap on the pivot: arm (or disarm) repositioning.
    func toggleGizmoReposition() {
        guard gizmoOrigin != nil else { return }
        let armed = gizmoRepositionArmed
        claimGizmoPivot()
        gizmoPivotArmed = !armed
    }

    func toggleGizmoAutoOrient() {
        gizmoAutoOrient.toggle()
    }

    /// Put the gizmo back at its natural attach point — the centre of the
    /// selection — after it was dropped somewhere else (Recenter badge).
    func recenterGizmoPivot() {
        claimGizmoPivot()
        gizmoPivotOffset = .zero
    }

    /// Drop the gizmo at `world` (the pivot drag; nothing else moves).
    func setGizmoPivot(world: SIMD3<Float>) {
        claimGizmoPivot()
        guard let base = gizmoBaseOrigin else { return }
        gizmoPivotOffset = world - base
    }

    /// Hand the pivot to whatever is selected NOW, dropping a previous
    /// selection's offset instead of adopting it.
    func claimGizmoPivot() {
        let owner = currentGizmoPivotOwner
        guard gizmoPivotOwner != owner else { return }
        gizmoPivotOwner = owner
        gizmoPivotOffset = .zero
    }

    /// Send the gizmo back to its natural attach point and put the dot back.
    func resetGizmoPivot() {
        gizmoPivotOffset = .zero
        gizmoPivotOwner = nil
        gizmoPivotArmed = false
    }

    /// Build the world-space `PlanarFace` for the currently selected face from
    /// its tool context (plane basis + profile loops are already world/scaled).
    func selectedFaceWorld(_ context: ToolContext) -> FaceTopology.PlanarFace {
        FaceTopology.PlanarFace(
            triangles: [],
            normal: SIMD3<Float>(Float(context.plane.normal.x),
                                 Float(context.plane.normal.y),
                                 Float(context.plane.normal.z)),
            origin: context.plane.origin,
            basisX: context.plane.xAxis,
            basisY: context.plane.yAxis,
            outline: context.profile.loop,
            holes: context.holes.map(\.loop)
        )
    }

    /// Build the face-selection `ToolContext` (pull-arrow + gizmo anchor) for a
    /// planar face of `body`, mapping its local basis/outline into world space
    /// (uniform scale + rotation + translation). Shared by the tap-to-select
    /// path and the post-deform re-selection so the two never diverge.
    func faceContext(body: Body, face: FaceTopology.PlanarFace) -> ToolContext {
        let transform = body.transform
        let originWorld = transform.applying(to: face.origin)
        let xWorld = transform.rotation.act(face.basisX)
        let yWorld = transform.rotation.act(face.basisY)
        let plane = SketchPlane(origin: originWorld, xAxis: xWorld, yAxis: yWorld)
        let scale = transform.scale
        let profile = Profile(
            loop: face.outline.map { $0 * scale }, kind: .polygonal, sourceEntityIDs: [])
        let holes = face.holes.map {
            Profile(loop: $0.map { $0 * scale }, kind: .polygonal, sourceEntityIDs: [])
        }
        return ToolContext(
            profile: profile, holes: holes, plane: plane, sketchID: nil,
            sourceBody: body.id, faceTriangles: face.triangles, kind: .extrude(distance: 0))
    }

    /// Tool context for a CURVED smooth face picked whole (twisted wall, blend).
    /// There is no meaningful profile/plane for it — the plane is a nominal frame
    /// at the tapped triangle, used only so the selection has somewhere to anchor
    /// — so `curvedRegion` marks it and the planar-only affordances stay off.
    func curvedFaceContext(
        body: Body, triangles: [Int], seedTriangle: Int
    ) -> ToolContext {
        let render = body.render
        let i0 = Int(render.indices[seedTriangle * 3])
        let i1 = Int(render.indices[seedTriangle * 3 + 1])
        let i2 = Int(render.indices[seedTriangle * 3 + 2])
        let a = SIMD3<Double>(render.positions[i0])
        let b = SIMD3<Double>(render.positions[i1])
        let c = SIMD3<Double>(render.positions[i2])
        let transform = body.transform
        let originWorld = transform.applying(to: (a + b + c) / 3)
        var xAxis = simd_normalize(b - a)
        let n = simd_normalize(simd_cross(b - a, c - a))
        if !xAxis.x.isFinite { xAxis = SIMD3(1, 0, 0) }
        let yAxis = simd_normalize(simd_cross(n, xAxis))
        let plane = SketchPlane(origin: originWorld,
                                xAxis: transform.rotation.act(xAxis),
                                yAxis: transform.rotation.act(yAxis))
        return ToolContext(
            profile: Profile(loop: [], kind: .polygonal, sourceEntityIDs: []),
            holes: [], plane: plane, sketchID: nil, sourceBody: body.id,
            faceTriangles: triangles, curvedRegion: true, kind: .extrude(distance: 0))
    }

    /// After a face move/scale reshapes the body, re-select the SAME face on the
    /// rebuilt mesh so the active tool stays on the face (the
    /// transform stays live for repeated drags) instead of falling back to the whole
    /// body. Finds the planar face whose world normal matches `worldNormal` and
    /// whose centroid is nearest `worldCentroid` (a move shifts the centroid by
    /// the drag; a scale about the centroid leaves it put). Returns false when
    /// no matching planar face survives — the caller then settles on the body.
    func reselectDeformedFace(
        bodyID: BodyID, worldNormal: SIMD3<Double>, worldCentroid: SIMD3<Double>
    ) -> Bool {
        guard let body = session.document.body(with: bodyID) else { return false }
        let mesh = body.render
        let transform = body.transform
        let targetN = simd_normalize(worldNormal)

        // Nearest triangle (by world centroid) whose world normal aligns with the
        // face we just edited; its index seeds the coplanar flood-fill.
        var bestSeed = -1
        var bestDist = Double.greatestFiniteMagnitude
        for t in 0..<mesh.triangleCount {
            let i0 = Int(mesh.indices[t * 3]), i1 = Int(mesh.indices[t * 3 + 1]), i2 = Int(mesh.indices[t * 3 + 2])
            let a = mesh.positions[i0], b = mesh.positions[i1], c = mesh.positions[i2]
            let cross = simd_cross(b - a, c - a)
            let len = simd_length(cross)
            guard len > 1e-12 else { continue }
            let localN = SIMD3<Double>(cross / len)
            let worldN = simd_normalize(transform.rotation.act(localN))
            guard simd_dot(worldN, targetN) > 0.999 else { continue }
            let localCentroid = SIMD3<Double>((a + b + c) / 3)
            let worldC = transform.applying(to: localCentroid)
            let d = simd_length_squared(worldC - worldCentroid)
            if d < bestDist { bestDist = d; bestSeed = t }
        }
        guard bestSeed >= 0,
              let face = FaceTopology.planarFace(in: mesh, seedTriangle: bestSeed)
        else { return false }

        selection = [bodyID]
        toolContext = faceContext(body: body, face: face)
        mode = .faceSelected(bodyID)
        return true
    }

    /// Begin a face move: snapshot the source body in world space so the drag
    /// deforms the same immutable geometry every frame. Returns false (and
    /// leaves `faceMoveSession` nil) when the selection isn't a movable face.
    func beginFaceMove() -> Bool {
        guard case .faceSelected(let bodyID) = mode,
              let context = toolContext, context.cylinderFace == nil,
              let source = session.document.body(with: bodyID)
        else { return false }
        let local = source.euclidMesh()
        faceMoveLastDelta = .zero
        let worldMesh = local.transformed(by: source.transform.euclid)
        let worldFace = selectedFaceWorld(context)
        let pivot = source.transform.translation
        // Preview buffers, resolved once for the whole gesture. Classification
        // runs on WORLD positions (the face lives in world space); the stored
        // positions are the same vertices shifted into body-local space, so
        // the indices line up.
        let worldRender = EuclidBridge.renderMesh(from: worldMesh)
        let movedVertices = KernelOps.faceVertexIndices(
            in: worldRender.positions, face: worldFace)
        let pivotF = SIMD3<Float>(Float(pivot.x), Float(pivot.y), Float(pivot.z))
        let previewRender = RenderMesh(
            positions: worldRender.positions.map { $0 - pivotF },
            normals: worldRender.normals,
            indices: worldRender.indices)
        faceMoveSession = FaceMoveSession(
            bodyID: bodyID,
            source: source,
            context: context,
            sourceLocalMesh: local,
            pivot: pivot,
            worldMesh: worldMesh,
            worldFace: worldFace,
            faceMask: KernelOps.faceVertexMask(mesh: worldMesh, face: worldFace),
            previewRender: previewRender,
            previewMovedVertices: movedVertices,
            previewEdges: FeatureEdgeExtractor.edges(from: previewRender)
        )
        return true
    }

    enum FaceMoveCommitOutcome: Equatable {
        case exact
        case meshFallback
        case negligible
        case failed
    }

    /// Apply the fast vertex-shift preview for the active face move session.
    func applyFaceMovePreview(delta: SIMD3<Float>) {
        guard let s = faceMoveSession else { return }
        faceMoveLastDelta = delta
        var positions = s.previewRender.positions
        let d = SIMD3<Float>(delta)
        for i in s.previewMovedVertices { positions[i] += d }
        faceMovePreviewRevision &+= 1
        let revision = (UInt64(1) << 60) | faceMovePreviewRevision
        var transform = Transform3D.identity
        transform.translation = s.pivot
        let render = RenderMesh(positions: positions,
                                normals: s.previewRender.normals,
                                indices: s.previewRender.indices)
        session.preview { document in
            guard let index = document.bodyIndex(of: s.bodyID) else { return }
            var preview = Body(
                id: s.bodyID,
                name: document.bodies[index].name,
                transform: transform,
                render: render,
                edges: s.previewEdges,
                revision: revision
            )
            // The fresh body has no material: carry the source's, or a
            // painted part turns the default grey for the whole drag.
            preview.material = document.bodies[index].material
            preview.faceMaterials = document.bodies[index].faceMaterials
            document.bodies[index] = preview
        }
    }

    /// Cancel an active face move preview and restore its source body.
    func restoreFaceMovePreview() {
        guard let s = faceMoveSession else { return }
        faceMoveSession = nil
        faceMoveLastDelta = .zero
        let before = s.source
        session.preview { document in
            if let index = document.bodyIndex(of: s.bodyID) {
                document.bodies[index] = before.keepingAppearance(of: document.bodies[index])
            }
        }
    }

    /// Commit a face move as one undoable step. A negligible drag reverts the
    /// live preview and pushes nothing. The reshaped body replaces the source
    /// (mesh baked, pivot preserved) exactly like `commitFaceOperation`; a
    /// `.moveFace` feature node is recorded when the body is feature-produced so
    /// the move replays after upstream edits (parametric, like push/pull).
    func commitFaceMove(worldDelta: SIMD3<Float>) {
        commitFaceMove(worldDelta: SIMD3<Double>(Double(worldDelta.x), Double(worldDelta.y), Double(worldDelta.z)))
    }

    @discardableResult
    func commitFaceMove(
        worldDelta: SIMD3<Double>,
        warnOnMeshFallback: Bool = false,
        keepToolOpen: Bool = true,
        minDistance: Double = 1e-4
    ) -> FaceMoveCommitOutcome {
        guard let s = faceMoveSession else { return .failed }
        faceMoveSession = nil
        faceMoveLastDelta = .zero

        // The body as it was, B-rep and transform included — undo must give
        // back the exact solid, not a mesh rebuilt from it.
        let before = s.source
        var beforeTransform = Transform3D.identity
        beforeTransform.translation = s.pivot

        // Negligible drag (a tap, or a wobble): restore the source and do
        // nothing undoable. An analytic body stays analytic; the mesh deform
        // is the fallback (and the only path for brep-less bodies).
        guard simd_length(worldDelta) > minDistance else {
            session.preview { document in
                if let index = document.bodyIndex(of: s.bodyID) {
                    document.bodies[index] = before.keepingAppearance(of: document.bodies[index])
                }
            }
            return .negligible
        }

        let hadBRep = before.brep != nil
        var usedMeshFallback = false
        let exact = analyticFaceDeform(
            s.source, context: s.context, deform: .move(bodyLocalVector(worldDelta, of: s.source)))
        let after: Body?
        if let exact {
            after = exact
        } else if let mesh = faceMovedLocalMesh(s, worldDelta: worldDelta) {
            usedMeshFallback = true
            after = Body(id: s.bodyID, name: before.name, transform: beforeTransform,
                         primitive: nil, euclidMesh: mesh, revision: 0)
        } else {
            after = nil
        }
        guard let after else {
            session.preview { document in
                if let index = document.bodyIndex(of: s.bodyID) {
                    document.bodies[index] = before.keepingAppearance(of: document.bodies[index])
                }
            }
            return .failed
        }

        let replace = ReplaceBodyCommand(title: L("Move Face"), before: before, after: after)

        if let node = moveFaceFeatureNode(session: s, worldDelta: worldDelta) {
            session.perform(CompositeCommand(
                title: L("Move Face"), commands: [replace, AppendFeatureCommand(node: node)]))
        } else {
            session.perform(replace)
        }
        // Keep the Move tool live on the SAME face (it stays active for
        // repeated shears): re-resolve the face — shifted by the drag — against
        // the reshaped mesh. If it can't be found, fall back to the whole body.
        if keepToolOpen {
            let oldCentroid = s.context.plane.toWorld(s.context.profile.centroid)
            let newCentroid = oldCentroid + worldDelta
            if reselectDeformedFace(bodyID: s.bodyID,
                                    worldNormal: s.context.plane.normal,
                                    worldCentroid: newCentroid) {
                faceMoveActive = true
                beginFaceTranslate(bodyID: s.bodyID)
            } else {
                toolContext = nil
                faceMoveActive = false
                deselectAfterModification()
            }
        } else {
            faceMoveActive = false
            toolContext = nil
            selection = [s.bodyID]
            mode = .selected(s.bodyID)
        }
        session.save()
        if usedMeshFallback && hadBRep {
            if warnOnMeshFallback { showNotice(BooleanToolText.meshWarning) }
            return .meshFallback
        }
        return .exact
    }

    /// A `.moveFace` feature node for a face move on a feature-produced body, or
    /// nil when the body isn't parametric (import/seed/copy) or the face can't be
    /// pinned — in which case the move commits as a plain mesh replacement.
    ///
    /// The world drag is stored as (u, v, n) in the face's own basis (divided by
    /// the body's scale to land in local units), so the replay reconstructs the
    /// same intrinsic move against the re-resolved face after an upstream edit —
    /// exactly how `pushPull` pins its distance to the face normal.
    func moveFaceFeatureNode(
        session s: FaceMoveSession, worldDelta: SIMD3<Double>
    ) -> FeatureNode? {
        guard let owner = featureNode(owning: s.bodyID),
              let faceRef = pushPullFaceRef(
                  context: s.context, source: s.source, creator: owner.id)
        else { return nil }
        let scale = max(s.source.transform.scale, 1e-9)
        let n = simd_normalize(s.context.plane.normal)
        let components = SIMD3<Double>(
            simd_dot(worldDelta, s.context.plane.xAxis) / scale,
            simd_dot(worldDelta, s.context.plane.yAxis) / scale,
            simd_dot(worldDelta, n) / scale
        )
        return FeatureNode(
            name: L("Move Face"),
            kind: .moveFace(face: faceRef, delta: PointWrapper(components)),
            outputBodyIDs: [s.bodyID])
    }

    /// Deform the source by moving the selected face by `worldDelta`, returning
    /// the body-local mesh (pivot re-centred, like `commitFaceOperation`). Takes
    /// the session explicitly so `commitFaceMove` can call it AFTER it has
    /// cleared `faceMoveSession` (else the commit would recompute against a nil
    /// session, fall into the "negligible drag" branch, and revert the shear).
    func faceMovedLocalMesh(_ s: FaceMoveSession, worldDelta: SIMD3<Double>) -> Euclid.Mesh? {
        let movedWorld = KernelOps.moveFace(mesh: s.worldMesh, mask: s.faceMask, delta: worldDelta)
        guard !movedWorld.polygons.isEmpty else { return nil }
        return movedWorld.translated(by: Vector(-s.pivot.x, -s.pivot.y, -s.pivot.z))
    }

    /// Begin a face scale: snapshot the source body so the drag re-scales the
    /// same immutable geometry every frame. Returns false when the selection
    /// isn't a scalable face.
    func beginFaceScale() -> Bool {
        guard case .faceSelected(let bodyID) = mode,
              let context = toolContext, context.cylinderFace == nil,
              let source = session.document.body(with: bodyID)
        else { return false }
        let local = source.euclidMesh()
        faceScaleLastFactor = 1
        let worldMesh = local.transformed(by: source.transform.euclid)
        let worldFace = selectedFaceWorld(context)
        let pivot = source.transform.translation
        let worldRender = EuclidBridge.renderMesh(from: worldMesh)
        let movedVertices = KernelOps.faceVertexIndices(
            in: worldRender.positions, face: worldFace)
        let pivotF = SIMD3<Float>(Float(pivot.x), Float(pivot.y), Float(pivot.z))
        let previewRender = RenderMesh(
            positions: worldRender.positions.map { $0 - pivotF },
            normals: worldRender.normals,
            indices: worldRender.indices)
        let centre = KernelOps.faceCentroid(worldFace)
        faceScaleSession = FaceScaleSession(
            bodyID: bodyID,
            source: source,
            context: context,
            sourceLocalMesh: local,
            pivot: pivot,
            worldMesh: worldMesh,
            worldFace: worldFace,
            faceMask: KernelOps.faceVertexMask(mesh: worldMesh, face: worldFace),
            previewRender: previewRender,
            previewMovedVertices: movedVertices,
            previewEdges: FeatureEdgeExtractor.edges(from: previewRender),
            previewCenter: SIMD3<Float>(Float(centre.x), Float(centre.y), Float(centre.z)) - pivotF
        )
        return true
    }

    /// Deform the source by scaling the selected face by `factor` (pivot
    /// re-centred). Session passed explicitly so the commit can recompute after
    /// clearing `faceScaleSession`.
    func faceScaledLocalMesh(_ s: FaceScaleSession, factor: Double) -> Euclid.Mesh? {
        let scaledWorld = KernelOps.scaleFace(mesh: s.worldMesh, mask: s.faceMask, factor: factor)
        guard !scaledWorld.polygons.isEmpty else { return nil }
        return scaledWorld.translated(by: Vector(-s.pivot.x, -s.pivot.y, -s.pivot.z))
    }

    /// Live preview of the face scale (bumping revision so the GPU re-uploads).
    func updateFaceScale(factor: Double) {
        guard let s = faceScaleSession else { return }
        faceScaleLastFactor = factor
        // Render-buffer preview, exactly as in `updateMove` — see the note
        // there for why a face drag must not deform through Euclid per frame.
        var positions = s.previewRender.positions
        let f = Float(factor)
        let c = s.previewCenter
        for i in s.previewMovedVertices { positions[i] = c + (positions[i] - c) * f }
        faceScalePreviewRevision &+= 1
        let revision = (UInt64(1) << 59) | faceScalePreviewRevision
        var transform = Transform3D.identity
        transform.translation = s.pivot
        let render = RenderMesh(positions: positions,
                                normals: s.previewRender.normals,
                                indices: s.previewRender.indices)
        session.preview { document in
            guard let index = document.bodyIndex(of: s.bodyID) else { return }
            var preview = Body(
                id: s.bodyID, name: document.bodies[index].name,
                transform: transform, render: render,
                edges: s.previewEdges, revision: revision)
            preview.material = document.bodies[index].material   // not grey mid-drag
            preview.faceMaterials = document.bodies[index].faceMaterials
            document.bodies[index] = preview
        }
    }

    /// Commit the face scale (uses the last previewed factor).
    func endFaceScale() {
        guard faceScaleSession != nil else { return }
        commitFaceScale(factor: faceScaleLastFactor)
    }

    func commitFaceScale(factor: Double) {
        guard let s = faceScaleSession else { return }
        faceScaleSession = nil
        faceScaleLastFactor = 1

        let before = s.source   // exact, for undo — see commitFaceMove
        var beforeTransform = Transform3D.identity
        beforeTransform.translation = s.pivot

        guard abs(factor - 1) > 1e-4,
              let after = analyticFaceDeform(s.source, context: s.context, deform: .scale(factor))
                  ?? faceScaledLocalMesh(s, factor: factor).map({
                      Body(id: s.bodyID, name: before.name, transform: beforeTransform,
                           primitive: nil, euclidMesh: $0, revision: 0)
                  }) else {
            session.preview { document in
                if let index = document.bodyIndex(of: s.bodyID) {
                    document.bodies[index] = before.keepingAppearance(of: document.bodies[index])
                }
            }
            return
        }

        let replace = ReplaceBodyCommand(title: L("Scale Face"), before: before, after: after)

        if let node = scaleFaceFeatureNode(session: s, factor: factor) {
            session.perform(CompositeCommand(
                title: L("Scale Face"), commands: [replace, AppendFeatureCommand(node: node)]))
        } else {
            session.perform(replace)
        }
        // Keep the Scale tool live on the SAME face (repeated tapers): scaling
        // about the face centroid leaves that centroid put, so re-resolve there.
        let centroid = s.context.plane.toWorld(s.context.profile.centroid)
        if reselectDeformedFace(bodyID: s.bodyID,
                                worldNormal: s.context.plane.normal,
                                worldCentroid: centroid) {
            faceScaleActive = true
        } else {
            toolContext = nil
            faceScaleActive = false
            deselectAfterModification()
        }
        session.save()
    }

    /// A `.scaleFace` feature node for a scale on a feature-produced body, or nil
    /// when the body isn't parametric — then it commits as a plain mesh replace.
    func scaleFaceFeatureNode(
        session s: FaceScaleSession, factor: Double
    ) -> FeatureNode? {
        guard let owner = featureNode(owning: s.bodyID),
              let faceRef = pushPullFaceRef(
                  context: s.context, source: s.source, creator: owner.id)
        else { return nil }
        return FeatureNode(
            name: L("Scale Face"),
            kind: .scaleFace(face: faceRef, factor: Expr(value: factor)),
            outputBodyIDs: [s.bodyID])
    }

    /// Rodrigues rotation of world unit vector `n` about unit `axis` by `angle`.
    func rotateVector(_ n: SIMD3<Double>, about axis: SIMD3<Double>, by angle: Double) -> SIMD3<Double> {
        let a = simd_normalize(axis)
        return n * cos(angle) + simd_cross(a, n) * sin(angle) + a * simd_dot(a, n) * (1 - cos(angle))
    }

    /// Begin a face rotate: snapshot the source body so each drag frame rotates
    /// the same immutable geometry. Returns false when the selection isn't a
    /// rotatable planar face.
    func beginFaceRotate() -> Bool {
        guard case .faceSelected(let bodyID) = mode,
              let context = toolContext, context.cylinderFace == nil,
              let source = session.document.body(with: bodyID)
        else { return false }
        let local = source.euclidMesh()
        faceRotateLastAngle = 0
        faceRotateSession = FaceRotateSession(
            bodyID: bodyID,
            source: source,
            context: context,
            sourceLocalMesh: local,
            pivot: source.transform.translation,
            worldMesh: local.transformed(by: source.transform.euclid),
            worldFace: selectedFaceWorld(context))
        return true
    }

    /// Deform the source by rotating the selected face by `angle` about world
    /// `axis` (through the centroid), pivot re-centred. Session passed explicitly
    /// so the commit can recompute after clearing `faceRotateSession`.
    func faceRotatedLocalMesh(
        _ s: FaceRotateSession, angle: Double, axis: SIMD3<Double>
    ) -> Euclid.Mesh? {
        let rotatedWorld = KernelOps.rotateFace(
            mesh: s.worldMesh, face: s.worldFace, angle: angle, axis: axis)
        guard !rotatedWorld.polygons.isEmpty else { return nil }
        return rotatedWorld.translated(by: Vector(-s.pivot.x, -s.pivot.y, -s.pivot.z))
    }

    /// Live preview of the face rotation (bumping revision so the GPU re-uploads).
    func updateFaceRotate(angle: Double, axis: SIMD3<Double>) {
        guard let s = faceRotateSession else { return }
        setRotationOrbitAngle(radians: angle)
        faceRotateLastAngle = angle
        faceRotateLastAxis = axis
        guard let rotated = faceRotatedLocalMesh(s, angle: angle, axis: axis) else { return }
        faceRotatePreviewRevision &+= 1
        let revision = (UInt64(1) << 58) | faceRotatePreviewRevision
        var transform = Transform3D.identity
        transform.translation = s.pivot
        session.preview { document in
            guard let index = document.bodyIndex(of: s.bodyID) else { return }
            var preview = Body(
                id: s.bodyID, name: document.bodies[index].name,
                transform: transform, primitive: nil,
                euclidMesh: rotated, revision: revision)
            preview.material = document.bodies[index].material   // not grey mid-drag
            preview.faceMaterials = document.bodies[index].faceMaterials
            document.bodies[index] = preview
        }
    }

    /// Commit the face rotation (uses the last previewed angle/axis).
    func endFaceRotate() {
        endRotationOrbit()
        guard faceRotateSession != nil else { return }
        commitFaceRotate(angle: faceRotateLastAngle, axis: faceRotateLastAxis)
    }

    func commitFaceRotate(angle: Double, axis: SIMD3<Double>) {
        guard let s = faceRotateSession else { return }
        faceRotateSession = nil
        faceRotateLastAngle = 0

        let before = s.source   // exact, for undo — see commitFaceMove
        var beforeTransform = Transform3D.identity
        beforeTransform.translation = s.pivot

        guard abs(angle) > 1e-4,
              let after = analyticFaceDeform(
                  s.source, context: s.context,
                  deform: .rotate(angle: angle, axis: bodyLocalVector(axis, of: s.source)))
                  ?? faceRotatedLocalMesh(s, angle: angle, axis: axis).map({
                      Body(id: s.bodyID, name: before.name, transform: beforeTransform,
                           primitive: nil, euclidMesh: $0, revision: 0)
                  }) else {
            session.preview { document in
                if let index = document.bodyIndex(of: s.bodyID) {
                    document.bodies[index] = before.keepingAppearance(of: document.bodies[index])
                }
            }
            return
        }

        let replace = ReplaceBodyCommand(title: L("Rotate Face"), before: before, after: after)

        if let node = rotateFaceFeatureNode(session: s, angle: angle, axis: axis) {
            session.perform(CompositeCommand(
                title: L("Rotate Face"), commands: [replace, AppendFeatureCommand(node: node)]))
        } else {
            session.perform(replace)
        }
        // Keep the Rotate tool live on the SAME face (repeated tilts): rotating
        // about the centroid leaves it put, but the face NORMAL rotates with it —
        // re-resolve against the tilted normal.
        let centroid = s.context.plane.toWorld(s.context.profile.centroid)
        let newNormal = rotateVector(s.context.plane.normal, about: axis, by: angle)
        if reselectDeformedFace(bodyID: s.bodyID,
                                worldNormal: newNormal,
                                worldCentroid: centroid) {
            faceRotateActive = true
        } else {
            toolContext = nil
            faceRotateActive = false
            deselectAfterModification()
        }
        session.save()
    }

    /// A `.rotateFace` feature node for a rotate on a feature-produced body, or
    /// nil when the body isn't parametric — then it commits as a plain mesh
    /// replace. The axis is stored in the face's own (u, v, n) basis so the tilt /
    /// twist replays intrinsically after an upstream edit.
    func rotateFaceFeatureNode(
        session s: FaceRotateSession, angle: Double, axis: SIMD3<Double>
    ) -> FeatureNode? {
        guard let owner = featureNode(owning: s.bodyID),
              let faceRef = pushPullFaceRef(
                  context: s.context, source: s.source, creator: owner.id)
        else { return nil }
        let a = simd_normalize(axis)
        let n = simd_normalize(s.context.plane.normal)
        let components = SIMD3<Double>(
            simd_dot(a, s.context.plane.xAxis),
            simd_dot(a, s.context.plane.yAxis),
            simd_dot(a, n))
        return FeatureNode(
            name: L("Rotate Face"),
            kind: .rotateFace(face: faceRef, angle: Expr(value: angle),
                              axis: PointWrapper(components)),
            outputBodyIDs: [s.bodyID])
    }

    func beginMove() {
        // A Move step reopened from History: only its pending delta moves.
        if beginMoveStepDrag() { return }
        // Selected inserted image (plan §B10): the gizmo drags it in-plane.
        if selectedImage != nil {
            axisEntryPart = nil
            scaleEntryActive = false
            moveDragDelta = nil
            // Copy stays on: every drag while it is on adds another copy.
            if copyOnDrag {
                var copy = DragCopy(selection: selection, selectionOrder: selectionOrder, pick: mixedPick,
                                mode: mode, selectedImageID: selectedImageID)
                duplicateSelectedImageForDrag()
                copy.image = selectedImageID
                dragCopy = copy
            }
            beginImageInteraction()
            return
        }
        // Selected face: the gizmo deforms the solid by moving the face.
        if case .faceSelected = mode {
            axisEntryPart = nil
            scaleEntryActive = false
            moveDragDelta = nil
            copyOnDrag = false // Copy-on-drag is a whole-body affordance.
            _ = beginFaceMove()
            return
        }
        // Sketch entities selected in model mode: the gizmo moves them
        // (QA-24); the Copy badge makes the drag add moved copies instead.
        if selection.isEmpty, beginModelSketchMove() {
            axisEntryPart = nil
            scaleEntryActive = false
            moveDragDelta = nil
            return
        }
        // Selected construction plane: drag or rotate it with the gizmo.
        if selection.isEmpty, selectedImage == nil, !hasModelSketchSelection,
           let plane = selectedPlane {
            axisEntryPart = nil
            scaleEntryActive = false
            moveDragDelta = nil
            planeMoveBefore = plane
            moveRotationPivot = plane.plane.origin
            moveGizmoBasis = gizmoBasis
            return
        }
        guard !selection.isEmpty else { return }
        axisEntryPart = nil
        scaleEntryActive = false
        moveDragDelta = nil
        if copyOnDrag {
            var copy = DragCopy(selection: selection, selectionOrder: selectionOrder, pick: mixedPick,
                                mode: mode, selectedImageID: selectedImageID)
            duplicateSelectionForDrag()
            copy.bodies = selection
            dragCopy = copy
        }
        var before = [BodyID: Transform3D]()
        for id in selection {
            if let body = session.document.body(with: id) {
                before[id] = body.transform
            }
        }
        moveBefore = before
        moveRotationPivot = gizmoOrigin.map { SIMD3(Double($0.x), Double($0.y), Double($0.z)) }
        moveGizmoBasis = gizmoBasis
    }

    /// Copy badge: clone each selected body in place (AddBodyCommand, new id,
    /// shared CoW buffers) and switch the selection so the drag moves the copy.
    func duplicateSelectionForDrag() {
        var copies: Set<BodyID> = []
        for id in selection {
            guard let body = session.document.body(with: id) else { continue }
            var clone = Body(
                id: BodyID(),
                name: session.document.uniqueBodyName(base: body.name),
                transform: body.transform,
                primitive: body.primitive,
                render: body.render,
                revision: body.meshRevision
            )
            clone.euclid = body.euclid
            // Carry the analytic solid: a copy of a smooth cylinder must not
            // degrade to its tessellation (review C4). Handles are shared
            // read-only; downstream ops derive new handles, never mutate.
            clone.brep = body.brep
            session.perform(AddBodyCommand(body: clone, title: L("Copy \(body.name)")))
            copies.insert(clone.id)
        }
        guard !copies.isEmpty else { return }
        selection = copies
        if copies.count == 1, let id = copies.first {
            mode = session.document.body(with: id)?.primitive != nil
                ? .editingPrimitive(id)
                : .selected(id)
        }
    }

    func updateMove(delta: SIMD3<Float>) {
        // Feeds the distance pill riding the gizmo (the travelled
        // distance shows on the handle as you drag).
        moveDragDelta = delta
        if updateMoveStepDrag(delta: delta) { return }
        if imageInteractionBaseline != nil {
            updateImageMove(delta: delta)
            return
        }
        // Face move: deform the source and preview the reshaped body. The
        // revision must CHANGE every frame — the GPU cache re-uploads a mesh only
        // when meshRevision differs (GPUResourceCache), so a constant revision
        // would freeze the preview on the first frame. A high tag bit keeps these
        // transient revisions from colliding with real ones (like blend/shell).
        if faceMoveSession != nil {
            applyFaceMovePreview(delta: delta)
            return
        }
        if let move = modelSketchMove {
            let worldDelta = SIMD3<Double>(Double(delta.x), Double(delta.y), Double(delta.z))
            previewModelSketchMotion(
                ModelSketchMotion(translation: worldDelta, pivot: move.pivot), title: L("Move"))
            return
        }
        if let before = planeMoveBefore {
            let worldDelta = SIMD3<Double>(Double(delta.x), Double(delta.y), Double(delta.z))
            session.preview { document in
                if let index = document.planes.firstIndex(where: { $0.id == before.id }) {
                    var updated = before
                    updated.plane.origin = before.plane.origin + worldDelta
                    document.planes[index] = updated
                }
            }
            return
        }
        guard let moveBefore else { return }
        let worldDelta = SIMD3<Double>(Double(delta.x), Double(delta.y), Double(delta.z))
        session.preview { document in
            for (id, original) in moveBefore {
                if let index = document.bodyIndex(of: id) {
                    var transform = original
                    transform.translation += worldDelta
                    document.bodies[index].transform = transform
                }
            }
        }
    }

    /// Ring drag: rotate about the ring axis through each body's own pivot
    /// (quaternion delta pre-multiplied; translation unchanged). Snaps in
    /// 5° increments while dragging (spec §5.3).
    func updateRotation(part: GizmoPart, deltaRadians: Float) {
        guard part.isRing else { return }
        // Drags snap to 5° (spec §5.3); a TYPED angle goes through
        // `applyRotation` directly and is honoured exactly.
        let degrees = GridScale.snapRotation(Double(deltaRadians) * 180 / .pi, snapToGrid: AppSettings.shared.snapToGrid)
        rotationOrbit?.degrees = degrees
        applyRotation(part: part, degrees: degrees)
    }

    /// Rotate the captured selection by an exact angle about `part`'s axis.
    func applyRotation(part: GizmoPart, degrees: Double) {
        guard part.isRing else { return }
        if rotateMoveStepDrag(axis: gizmoBasis.axis(part), degrees: degrees) { return }
        if let move = modelSketchMove {
            let axis = gizmoBasis.axis(part)
            let q = simd_quatd(angle: degrees * .pi / 180,
                               axis: SIMD3(Double(axis.x), Double(axis.y), Double(axis.z)))
            previewModelSketchMotion(
                ModelSketchMotion(rotation: q, pivot: move.pivot), title: L("Rotate"))
            return
        }
        if let before = planeMoveBefore {
            let axis = gizmoBasis.axis(part)
            let q = simd_quatd(angle: degrees * .pi / 180,
                               axis: simd_normalize(SIMD3(Double(axis.x), Double(axis.y), Double(axis.z))))
            let pivot = moveRotationPivot ?? before.plane.origin
            let isIdentity = degrees.truncatingRemainder(dividingBy: 360) == 0
            session.preview { document in
                if let index = document.planes.firstIndex(where: { $0.id == before.id }) {
                    guard !isIdentity else {
                        document.planes[index] = before
                        return
                    }
                    var updated = before
                    updated.plane = SketchPlane(
                        origin: pivot + q.act(before.plane.origin - pivot),
                        xAxis: q.act(before.plane.xAxis),
                        yAxis: q.act(before.plane.yAxis)
                    )
                    document.planes[index] = updated
                }
            }
            return
        }
        guard let moveBefore else { return }
        let axis = gizmoBasis.axis(part)
        let q = simd_quatd(
            angle: degrees * .pi / 180,
            axis: SIMD3(Double(axis.x), Double(axis.y), Double(axis.z))
        )
        // The body spins about the gizmo: the centre of its bounding box, or
        // wherever the pivot was dropped (a corner, say). Captured when the
        // move began (`moveRotationPivot`), so the centre does not creep as
        // the box of a turning asymmetric body shifts frame to frame.
        let pivot: SIMD3<Double>? = moveRotationPivot ?? gizmoOrigin.map {
            SIMD3(Double($0.x), Double($0.y), Double($0.z))
        }
        // Back at the start (or a full turn): the original placement itself,
        // not one rounded through the pivot, so `endMove` sees nothing moved.
        let isIdentity = degrees.truncatingRemainder(dividingBy: 360) == 0
        session.preview { document in
            for (id, original) in moveBefore {
                if let index = document.bodyIndex(of: id) {
                    guard !isIdentity else {
                        document.bodies[index].transform = original
                        continue
                    }
                    var transform = original
                    transform.rotation = simd_normalize(q * original.rotation)
                    if let pivot {
                        transform.translation = pivot + q.act(original.translation - pivot)
                    }
                    document.bodies[index].transform = transform
                }
            }
        }
    }

    /// Commit a transform tool's result. A body the feature graph produced
    /// gets a `.transform` node (delta = after ∘ before⁻¹), appended and
    /// rebuilt in ONE undo step, so the move survives every later rebuild —
    /// the graph owns the placement now; `RebuildPlanner` deliberately resets
    /// document-level transforms (they used to vanish on the next parameter
    /// edit). A body with no producing feature (an import) keeps the direct
    /// `TransformBodiesCommand`; scale rides in the node too. The live preview
    /// mutated `transform` outside the undo stack; for the node path it is put
    /// back first, so the rebuild's snapshot of "before" is the true before
    /// and undo lands the body where it started.
    func commitTransforms(title: String,
                                  before: [BodyID: Transform3D],
                                  after: [BodyID: Transform3D]) {
        var nodes: [FeatureNode] = []
        var directBefore: [BodyID: Transform3D] = [:]
        var directAfter: [BodyID: Transform3D] = [:]
        for (id, new) in after {
            guard let old = before[id], old != new else { continue }
            let producer = session.producer(of: id)
            if let producer, new.scale > 1e-12, old.scale > 1e-12 {
                session.preview { document in
                    if let index = document.bodyIndex(of: id) {
                        document.bodies[index].transform = old
                    }
                }
                nodes.append(FeatureNode(
                    name: title,
                    kind: .transform(body: BodyRef(producer: producer.id, bodyID: id),
                                     delta: Transform3D.delta(from: old, to: new)),
                    outputBodyIDs: [BodyID()]))
            } else {
                directBefore[id] = old
                directAfter[id] = new
            }
        }
        if !directAfter.isEmpty {
            session.perform(TransformBodiesCommand(title: title, before: directBefore, after: directAfter))
        }
        if !nodes.isEmpty {
            // Inline: the gizmo's live transform is already on screen, and a
            // detached replay would show the body snap back until it lands.
            session.recordAndRebuild(nodes, title: title, mode: .inline)
        }
    }

    func endMove() {
        moveDragDelta = nil
        endRotationOrbit()
        if endMoveStepDrag() { return }
        if modelSketchMove != nil {
            endModelSketchMove()
            return
        }
        if let before = planeMoveBefore {
            planeMoveBefore = nil
            moveRotationPivot = nil
            moveGizmoBasis = nil
            guard let after = session.document.planes.first(where: { $0.id == before.id }),
                  after != before else { return }
            session.preview { document in
                if let index = document.planes.firstIndex(where: { $0.id == before.id }) {
                    document.planes[index] = before
                }
            }
            session.perform(UpdateConstructionPlaneCommand(
                title: L("Move"), id: before.id, before: before, after: after))
            session.save()
            return
        }
        if imageInteractionBaseline != nil {
            let moved = imageInteractionPerformed
            endImageInteraction()
            if !moved { takeBackDragCopy() }
            dragCopy = nil
            return
        }
        if faceMoveSession != nil {
            commitFaceMove(worldDelta: faceMoveLastDelta)
            return
        }
        guard let before = moveBefore else { return }
        moveBefore = nil
        moveRotationPivot = nil
        moveGizmoBasis = nil
        var after = [BodyID: Transform3D]()
        var changed = false
        for (id, original) in before {
            if let body = session.document.body(with: id) {
                after[id] = body.transform
                if body.transform != original { changed = true }
            }
        }
        guard changed else {
            takeBackDragCopy()
            return
        }
        dragCopy = nil
        commitTransforms(title: L("Move"), before: before, after: after)
    }

    /// The drag moved nothing (a touch, or a snap back to the start): its
    /// duplicates would sit unseen on the originals, so take them back and
    /// select the originals again.
    func takeBackDragCopy() {
        guard let copy = dragCopy else { return }
        dragCopy = nil
        let steps = copy.bodies.count + (copy.image == nil ? 0 : 1)
        // Only this drag's own Add steps, still on top.
        let top = session.undoStack.undoCommands.suffix(steps)
        guard steps > 0, top.count == steps, top.allSatisfy({ command in
            if let add = command as? AddBodyCommand { return copy.bodies.contains(add.body.id) }
            if let add = command as? AddImageCommand { return add.image.id == copy.image }
            return false
        }) else { return }
        // The originals first, so Copy never sees an empty selection; with
        // the edges and faces picked beside them, in the order picked.
        mixedPickWriting = true
        selection = copy.selection
        selectionOrder = copy.selectionOrder
        mixedPick = copy.pick
        mode = copy.mode
        mixedPickWriting = false
        selectedImageID = copy.selectedImageID
        session.rollBackTopSteps(steps)
    }

    /// A ring drag started: put the orbit up, anchored where it was grabbed.
    func beginRingRotation(part: GizmoPart, startAngle: Double) {
        guard part.isRing else { return }
        angleEntryPart = nil
        rotationOrbit = RotationOrbit(part: part, startAngle: startAngle,
                                      degrees: 0, isEditing: false)
    }

    /// The face-rotate path drives its own angle (unsnapped radians) — keep the
    /// orbit in step with it.
    func setRotationOrbitAngle(radians: Double) {
        rotationOrbit?.degrees = radians * 180 / .pi
    }

    func endRotationOrbit() {
        guard rotationOrbit?.isEditing != true else { return }
        rotationOrbit = nil
    }

    func beginAngleEntry(_ part: GizmoPart) {
        guard part.isRing, gizmoOrigin != nil else { return }
        axisEntryPart = nil
        scaleEntryActive = false
        angleEntryPart = part
        rotationOrbit = RotationOrbit(part: part, startAngle: 0, degrees: 0, isEditing: true)
    }

    func cancelAngleEntry() {
        angleEntryPart = nil
        rotationOrbit = nil
    }

    /// Rotate by exactly `degrees` about the tapped ring's axis. No 5° snap —
    /// a typed angle is meant literally.
    func commitAngleRotate(degrees: Double) {
        guard let part = angleEntryPart else { return }
        angleEntryPart = nil
        rotationOrbit = nil
        guard abs(degrees) > 1e-9 else { return }
        let a = gizmoBasis.axis(part)
        let axis = SIMD3<Double>(Double(a.x), Double(a.y), Double(a.z))
        // Rotate tool armed on a FACE: spin the face, deforming the solid.
        if faceRotateActive {
            guard beginFaceRotate() else { return }
            updateFaceRotate(angle: degrees * .pi / 180, axis: axis)
            endFaceRotate()
            return
        }
        beginMove()                       // captures the pre-rotation transforms
        applyRotation(part: part, degrees: degrees)
        endMove()                         // one undoable TransformBodies step
    }

    /// Commit a typed angle (supports "45/2" like the other inline fields).
    func commitRotationAngle(_ text: String) {
        guard let typed = ExpressionEvaluator.evaluate(text) else {
            cancelAngleEntry()
            return
        }
        commitAngleRotate(degrees: typed)
    }

    func beginAxisDistanceEntry(_ part: GizmoPart) {
        guard part.isArrow, gizmoOrigin != nil else { return }
        // One value entry at a time, as in `beginAngleEntry`: an open angle
        // field stayed up behind the distance one.
        cancelAngleEntry()
        scaleEntryActive = false
        axisEntryPart = part
    }

    func cancelAxisDistanceEntry() {
        axisEntryPart = nil
    }

    /// Commit a distance typed into the pill (supports "25.4/2" like the other
    /// inline fields); the value is in the display unit.
    func commitMoveDistance(_ text: String) {
        guard let typed = ExpressionEvaluator.evaluate(text) else {
            cancelAxisDistanceEntry()
            return
        }
        commitAxisMove(distance: AppSettings.shared.unit.mm(fromDisplay: typed))
    }

    /// Move the selection by exactly `distance` along the tapped arrow's axis.
    func commitAxisMove(distance: Double) {
        guard let part = axisEntryPart else { return }
        axisEntryPart = nil
        guard abs(distance) > 1e-9 else { return }
        let a = gizmoBasis.axis(part)
        let axis = SIMD3(Double(a.x), Double(a.y), Double(a.z))
        if moveStepAxisMove(axis, distance: distance) { return }
        // Selected image (plan §B10): exact in-plane move along the axis.
        // The Copy badge applies to a typed move as it does to a drag
        // (iPad, 2026-09-14): duplicate first, then move the duplicate.
        if selectedImage != nil, copyOnDrag {
            duplicateSelectedImageForDrag()
        }
        if let image = selectedImage {
            let plane = image.plane
            let delta = axis * distance
            var after = image
            after.plane.origin = plane.origin
                + plane.xAxis * simd_dot(delta, plane.xAxis)
                + plane.yAxis * simd_dot(delta, plane.yAxis)
            commitImageEdit(after, title: L("Move Image"))
            return
        }
        // Selected face: move the face by exactly `distance` along the axis,
        // deforming the solid (the typed-distance twin of the gizmo drag).
        if case .faceSelected = mode {
            copyOnDrag = false // Copy is a whole-body affordance (as for drags).
            guard beginFaceMove() else { return }
            commitFaceMove(worldDelta: axis * distance)
            return
        }
        // Selected construction plane: exact move along the arrow's axis.
        if selection.isEmpty, !hasModelSketchSelection, let plane = selectedPlane {
            var after = plane
            after.plane.origin += axis * distance
            if copyOnDrag {
                let clone = ConstructionPlane(plane: after.plane, size: plane.size)
                session.perform(AddConstructionPlaneCommand(plane: clone, title: L("Copy")))
                selectedPlaneID = clone.id
            } else {
                session.perform(UpdateConstructionPlaneCommand(
                    title: L("Move"), id: plane.id, before: plane, after: after))
            }
            session.save()
            return
        }
        // Sketch entities selected in model mode (QA-24): the typed distance
        // moves them along the arrow, the way the native probe did.
        if selection.isEmpty, let origin = gizmoOrigin {
            let targets = modelSketchSelection
            guard !targets.isEmpty else { return }
            let copy = copyOnDrag
            let pivot = SIMD3(Double(origin.x), Double(origin.y), Double(origin.z))
            switch transformedModelSketches(
                ModelSketchMotion(translation: axis * distance, pivot: pivot), baselines: targets, copy: copy) {
            case let .sketches(updated, added):
                commitModelSketchTransform(updated: updated, added: added, baselines: targets,
                                           title: copy ? L("Copy") : L("Move"), copy: copy)
            case .refused(let reason):
                modelSketchSplitIdentities.removeAll()
                showNotice(reason)
            }
            return
        }
        // Copy badge on: the typed distance moves a duplicate, exactly as
        // a drag would (beginMove) — the original stays put. Copy stays
        // on, and the selection is the copy from here on.
        if copyOnDrag {
            duplicateSelectionForDrag()
        }
        var before = [BodyID: Transform3D]()
        var after = [BodyID: Transform3D]()
        for id in selection {
            guard let body = session.document.body(with: id) else { continue }
            before[id] = body.transform
            var transform = body.transform
            transform.translation += axis * distance
            after[id] = transform
        }
        guard !after.isEmpty else { return }
        commitTransforms(title: L("Move"), before: before, after: after)
        session.save()
    }
}
