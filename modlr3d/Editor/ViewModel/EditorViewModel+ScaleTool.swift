//
//  EditorViewModel+ScaleTool.swift
//  modlr3d
//
//  Interactive Scale tool runtime: uniform and non-uniform 3D arrow drags,
//  draggable pivot, live scaled preview with translucent original ghost, and
//  undoable OCCT/mesh/History commits.
//

import CoreGraphics
import Euclid
import Foundation
import simd

extension EditorViewModel {
    struct ScaleArrow {
        let index: Int // 0=X, 1=Y, 2=Z
        let axisName: String
        let direction: SIMD3<Double>
        let centre: SIMD3<Double>
        let factor: Double
        let isActive: Bool
    }

    struct ScaleDragState {
        let axisIndex: Int
        let axisDir: SIMD3<Double>
        let baseOrigin: SIMD3<Double>
        let baseFactor: Double
        let referenceSize: Double
    }

    struct ScalePreviewEntry {
        let sourceID: BodyID
        let previewID: BodyID
        let renderMesh: RenderMesh
        let edges: FeatureEdgeSet
        let meshRevision: UInt64
        let modelMatrix: simd_float4x4
    }

    /// World-space pivot for the active Scale tool.
    var scaleToolPivot: SIMD3<Double>? { scaleTool?.pivot }

    /// The arrows drawn and grabbed by `ScaleGizmoOverlay`.
    func scaleToolArrows(unit: Double) -> [ScaleArrow] {
        guard let state = scaleTool else { return [] }
        let pivot = state.pivot
        let offset = max(unit * 0.72, 2.0)
        if state.mode == .uniform || !state.supportsNonUniform {
            let dir = SIMD3<Double>(0, 1, 0)
            return [
                ScaleArrow(
                    index: 1,
                    axisName: "Y",
                    direction: dir,
                    centre: pivot + dir * offset,
                    factor: state.uniformFactor,
                    isActive: true
                ),
            ]
        }
        let axes: [(Int, String, SIMD3<Double>)] = [
            (0, "X", SIMD3(1, 0, 0)),
            (1, "Y", SIMD3(0, 1, 0)),
            (2, "Z", SIMD3(0, 0, 1)),
        ]
        return axes.map { idx, name, dir in
            ScaleArrow(
                index: idx,
                axisName: name,
                direction: dir,
                centre: pivot + dir * offset,
                factor: state.factors[idx],
                isActive: state.activeAxis == idx
            )
        }
    }

    func computeScaleDefaultPivot(bodies: [BodyID], plane: ConstructionPlane?) -> SIMD3<Double> {
        if !bodies.isEmpty {
            var minP = SIMD3<Double>(repeating: .greatestFiniteMagnitude)
            var maxP = SIMD3<Double>(repeating: -.greatestFiniteMagnitude)
            var found = false
            for id in bodies {
                guard let body = session.document.body(with: id) else { continue }
                let b = Self.worldBounds(of: body)
                minP = simd_min(minP, SIMD3(b.min.x, b.min.y, b.min.z))
                maxP = simd_max(maxP, SIMD3(b.max.x, b.max.y, b.max.z))
                found = true
            }
            if found { return (minP + maxP) * 0.5 }
        }
        if let plane { return plane.plane.origin }
        return .zero
    }

    func referenceExtentForScale(bodies: [BodyID], plane: ConstructionPlane?) -> Double {
        if !bodies.isEmpty {
            var minP = SIMD3<Double>(repeating: .greatestFiniteMagnitude)
            var maxP = SIMD3<Double>(repeating: -.greatestFiniteMagnitude)
            var found = false
            for id in bodies {
                guard let body = session.document.body(with: id) else { continue }
                let b = Self.worldBounds(of: body)
                minP = simd_min(minP, SIMD3(b.min.x, b.min.y, b.min.z))
                maxP = simd_max(maxP, SIMD3(b.max.x, b.max.y, b.max.z))
                found = true
            }
            if found {
                let d = maxP - minP
                return max(d.x, max(d.y, d.z), 5.0)
            }
        }
        if let plane { return max(plane.size, 5.0) }
        return 10.0
    }

    func openScaleTool() {
        let target: ScaleToolState.ScaleTarget
        let plane = selection.isEmpty ? selectedPlane : nil
        if !selection.isEmpty {
            target = .bodies(Array(selection))
        } else if let plane {
            target = .plane(plane.id)
        } else {
            return
        }
        let bodyIDs: [BodyID] = if case .bodies(let ids) = target { ids } else { [] }
        let pivot = computeScaleDefaultPivot(bodies: bodyIDs, plane: plane)
        gizmoPivotArmed = false
        axisEntryPart = nil
        angleEntryPart = nil
        scaleTool = ScaleToolState(target: target, pivot: pivot)
        scaleDragState = nil
        scalePivotDragActive = false
        scalePendingFactor = 1
        scaleCopyOnCommit = false
        scaleEntryActive = true
        rebuildScaleToolPreview()
    }

    func closeScaleTool() {
        scaleTool = nil
        scaleDragState = nil
        scalePivotDragActive = false
        scalePreviewEntries.removeAll()
        scaleEntryActive = false
        scaleCopyOnCommit = false
    }

    func setScaleToolMode(_ mode: ScaleToolState.ScaleMode) {
        guard var state = scaleTool else { return }
        state.setMode(mode)
        scaleTool = state
        scalePendingFactor = state.uniformFactor
        rebuildScaleToolPreview()
    }

    func setScaleToolFactor(_ value: Double, axis: Int) {
        guard var state = scaleTool else { return }
        state.setFactor(value, axis: axis)
        scaleTool = state
        scalePendingFactor = state.uniformFactor
        rebuildScaleToolPreview()
    }

    func toggleScaleToolCopy() {
        guard var state = scaleTool else { return }
        state.copy.toggle()
        scaleTool = state
        scaleCopyOnCommit = state.copy
        rebuildScaleToolPreview()
    }

    func setScaleToolCopy(_ copy: Bool) {
        guard var state = scaleTool else { return }
        state.copy = copy
        scaleTool = state
        scaleCopyOnCommit = copy
        rebuildScaleToolPreview()
    }

    func resetScaleToolPivot() {
        guard var state = scaleTool else { return }
        state.resetPivot()
        scaleTool = state
        rebuildScaleToolPreview()
    }

    func beginScaleArrowDrag(axisIndex: Int, ray: Ray) -> Bool {
        guard var state = scaleTool, let control = cameraControl else { return false }
        let unit = Double(control.gizmoWorldScale(at: SIMD3<Float>(state.pivot)))
        let arrows = scaleToolArrows(unit: unit)
        guard let arrow = arrows.first(where: { $0.index == axisIndex }) else { return false }
        state.activeAxis = axisIndex
        state.editingAxis = nil
        scaleTool = state
        let bodyIDs: [BodyID] = if case .bodies(let ids) = state.target { ids } else { [] }
        let plane: ConstructionPlane? = if case .plane(let pid) = state.target {
            session.document.planes.first(where: { $0.id == pid })
        } else { nil }
        let refSize = referenceExtentForScale(bodies: bodyIDs, plane: plane)
        let origin = rayClosestPointOnAxis(ray: ray, axisOrigin: state.pivot, axisDir: arrow.direction) ?? arrow.centre
        scaleDragState = ScaleDragState(
            axisIndex: axisIndex,
            axisDir: arrow.direction,
            baseOrigin: origin,
            baseFactor: state.factors[axisIndex],
            referenceSize: refSize
        )
        return true
    }

    func updateScaleArrowDrag(ray: Ray) {
        guard let drag = scaleDragState, var state = scaleTool else { return }
        guard let hit = rayClosestPointOnAxis(ray: ray, axisOrigin: state.pivot, axisDir: drag.axisDir) else { return }
        let delta = simd_dot(hit - drag.baseOrigin, drag.axisDir)
        let next = ScaleToolState.factor(
            forDragDelta: delta,
            referenceSize: drag.referenceSize,
            baseFactor: drag.baseFactor
        )
        state.setFactor(next, axis: drag.axisIndex)
        scaleTool = state
        scalePendingFactor = state.uniformFactor
        rebuildScaleToolPreview()
    }

    func endScaleArrowDrag() {
        scaleDragState = nil
    }

    func beginScalePivotDrag(ray: Ray) -> Bool {
        guard scaleTool != nil else { return false }
        scalePivotDragActive = true
        return true
    }

    func updateScalePivotDrag(ray: Ray) {
        guard scalePivotDragActive, var state = scaleTool,
              let control = cameraControl,
              let eye = control.cameraEyePosition else { return }
        let normal = simd_normalize(eye - state.pivot)
        let denom = simd_dot(SIMD3<Double>(ray.direction), normal)
        guard abs(denom) > 1e-6 else { return }
        let t = simd_dot(state.pivot - SIMD3<Double>(ray.origin), normal) / denom
        guard t > 0 else { return }
        state.pivot = SIMD3<Double>(ray.origin) + SIMD3<Double>(ray.direction) * t
        scaleTool = state
        rebuildScaleToolPreview()
    }

    func endScalePivotDrag() {
        scalePivotDragActive = false
    }

    private func rayClosestPointOnAxis(
        ray: Ray,
        axisOrigin: SIMD3<Double>,
        axisDir: SIMD3<Double>
    ) -> SIMD3<Double>? {
        let d1 = simd_normalize(SIMD3<Double>(ray.direction))
        let d2 = simd_normalize(axisDir)
        let r = SIMD3<Double>(ray.origin) - axisOrigin
        let a = simd_dot(d1, d1)
        let e = simd_dot(d2, d2)
        let f = simd_dot(d2, r)
        let b = simd_dot(d1, d2)
        let c = simd_dot(d1, r)
        let denom = a * e - b * b
        guard abs(denom) > 1e-8 else { return nil }
        let t2 = (a * f - b * c) / denom
        return axisOrigin + d2 * t2
    }

    func rebuildScaleToolPreview() {
        scalePreviewEntries.removeAll()
        guard let state = scaleTool, state.hasChange else { return }
        guard case .bodies(let ids) = state.target else { return }
        let pivot = state.pivot
        let factors = state.factors
        var entries: [ScalePreviewEntry] = []
        for id in ids {
            guard let body = session.document.body(with: id) else { continue }
            if state.isUniform {
                let s = factors.x
                var nextTransform = body.transform
                nextTransform.scale *= s
                nextTransform.translation = pivot + (body.transform.translation - pivot) * s
                scalePreviewRevision &+= 1
                entries.append(ScalePreviewEntry(
                    sourceID: id,
                    previewID: BodyID(),
                    renderMesh: body.render,
                    edges: body.edges,
                    meshRevision: (UInt64(1) << 62) | scalePreviewRevision,
                    modelMatrix: nextTransform.matrixFloat
                ))
            } else {
                // Transform-only non-uniform preview: T(pivot) * S(factors) * T(-pivot) * M
                // avoids rebuilding Euclid meshes on the MainActor during drag frames.
                let toOrigin = simd_double4x4(columns: (
                    SIMD4(1, 0, 0, 0),
                    SIMD4(0, 1, 0, 0),
                    SIMD4(0, 0, 1, 0),
                    SIMD4(-pivot.x, -pivot.y, -pivot.z, 1)
                ))
                let scaleMat = simd_double4x4(columns: (
                    SIMD4(factors.x, 0, 0, 0),
                    SIMD4(0, factors.y, 0, 0),
                    SIMD4(0, 0, factors.z, 0),
                    SIMD4(0, 0, 0, 1)
                ))
                let fromOrigin = simd_double4x4(columns: (
                    SIMD4(1, 0, 0, 0),
                    SIMD4(0, 1, 0, 0),
                    SIMD4(0, 0, 1, 0),
                    SIMD4(pivot.x, pivot.y, pivot.z, 1)
                ))
                let m = fromOrigin * scaleMat * toOrigin * body.transform.matrix
                let modelMatrix = simd_float4x4(
                    SIMD4<Float>(m.columns.0),
                    SIMD4<Float>(m.columns.1),
                    SIMD4<Float>(m.columns.2),
                    SIMD4<Float>(m.columns.3)
                )
                scalePreviewRevision &+= 1
                entries.append(ScalePreviewEntry(
                    sourceID: id,
                    previewID: BodyID(),
                    renderMesh: body.render,
                    edges: body.edges,
                    meshRevision: (UInt64(1) << 62) | scalePreviewRevision,
                    modelMatrix: modelMatrix
                ))
            }
        }
        scalePreviewEntries = entries
    }

    func appendScaleToolDrawables(to scene: inout ViewportScene) {
        guard let state = scaleTool, state.hasChange else { return }
        guard case .bodies(let ids) = state.target else { return }
        for id in ids {
            if let index = scene.bodies.firstIndex(where: { $0.id == id }) {
                scene.bodies[index].isTranslucent = true
                scene.bodies[index].isGhost = true
            }
        }
        for entry in scalePreviewEntries {
            scene.bodies.append(BodyDrawable(
                id: entry.previewID,
                renderMesh: entry.renderMesh,
                edges: entry.edges,
                meshRevision: entry.meshRevision,
                modelMatrix: entry.modelMatrix,
                baseColor: SIMD4(0.72, 0.74, 0.78, 1),
                selectionState: SelectionStatePreview.rawValue
            ))
        }
    }

    func applyScaleTool() {
        guard let state = scaleTool else { return }
        let pivot = state.pivot
        let factors = state.factors
        let copy = state.copy
        let target = state.target
        guard state.factors.x > 0.001, state.factors.y > 0.001, state.factors.z > 0.001 else {
            errorMessage = L("Scale factor must be greater than 0.001.")
            return
        }
        switch target {
        case .plane(let planeID):
            closeScaleTool()
            guard let plane = session.document.planes.first(where: { $0.id == planeID }) else { return }
            let factor = factors.x
            let newSize = max(0.1, plane.size * factor)
            if copy {
                let clone = ConstructionPlane(plane: plane.plane, size: newSize)
                session.perform(AddConstructionPlaneCommand(plane: clone, title: L("Scale Copy")))
                selectedPlaneID = clone.id
                session.save()
                return
            }
            guard abs(factor - 1) > 1e-9 else { return }
            var after = plane
            after.size = newSize
            session.perform(UpdateConstructionPlaneCommand(
                title: L("Scale"), id: plane.id, before: plane, after: after))
            session.save()

        case .bodies(let ids):
            if state.isUniform {
                closeScaleTool()
                let factor = factors.x
                if copy {
                    commitScaleCopy(ids: ids, factor: factor, pivot: pivot)
                    return
                }
                guard abs(factor - 1) > 1e-9 else { return }
                var before = [BodyID: Transform3D]()
                var after = [BodyID: Transform3D]()
                for id in ids {
                    guard let body = session.document.body(with: id) else { continue }
                    before[id] = body.transform
                    var transform = body.transform
                    transform.scale *= factor
                    transform.translation = pivot + (body.transform.translation - pivot) * factor
                    after[id] = transform
                }
                guard !after.isEmpty else { return }
                commitTransforms(title: L("Scale"), before: before, after: after)
                session.save()
            } else {
                guard !isCommittingScale else { return }
                commitNonUniformScale(ids: ids, factors: factors, pivot: pivot, copy: copy)
            }
        }
    }

    private func commitScaleCopy(ids: [BodyID], factor: Double, pivot: SIMD3<Double>) {
        var document = session.document
        var commands: [DocumentCommand] = []
        var newIDs: Set<BodyID> = []
        for id in ids {
            guard let body = session.document.body(with: id) else { continue }
            var transform = body.transform
            transform.scale *= factor
            transform.translation = pivot + (body.transform.translation - pivot) * factor
            var clone = Body(
                id: BodyID(),
                name: document.uniqueBodyName(base: body.name),
                transform: transform,
                primitive: body.primitive,
                render: body.render,
                revision: document.nextRevision()
            )
            clone.euclid = body.euclid
            clone.brep = body.brep
            document.bodies.append(clone)
            commands.append(AddBodyCommand(body: clone, title: L("Scale Copy")))
            newIDs.insert(clone.id)
        }
        guard !commands.isEmpty else { return }
        session.perform(commands.count == 1
            ? commands[0]
            : CompositeCommand(title: L("Scale Copy"), commands: commands))
        selection = newIDs
        if newIDs.count == 1, let only = newIDs.first {
            mode = .selected(only)
        }
        session.save()
    }

    private func commitNonUniformScale(
        ids: [BodyID],
        factors: SIMD3<Double>,
        pivot: SIMD3<Double>,
        copy: Bool
    ) {
        let useOCCT = OCCTKernel.useOCCTAsSourceOfTruth
        let items: [(id: BodyID, body: Body, ownerID: FeatureID?)] = ids.compactMap { id in
            guard let body = session.document.body(with: id) else { return nil }
            return (id, body, featureNode(owning: id)?.id)
        }
        guard !items.isEmpty else {
            reportFailure(L("Scale produced no geometry."))
            return
        }
        isCommittingScale = true

        Task.detached(priority: .userInitiated) { [weak self] in
            enum Built {
                case failure(String)
                case success([(source: Body, ownerID: FeatureID?, localMesh: Euclid.Mesh, transform: Transform3D, brep: BRepHandle?, render: RenderMesh?, edges: FeatureEdgeSet?)])
            }
            var built: [(source: Body, ownerID: FeatureID?, localMesh: Euclid.Mesh, transform: Transform3D, brep: BRepHandle?, render: RenderMesh?, edges: FeatureEdgeSet?)] = []
            var outcome: Built?
            for item in items {
                let body = item.body
                let world = body.euclidMesh().transformed(by: body.transform.euclid)
                let scaled = KernelOps.scale(mesh: world, about: pivot, factors: factors)
                guard !scaled.polygons.isEmpty else {
                    outcome = .failure(L("Scale produced no geometry."))
                    break
                }
                let newOrigin = pivot + (body.transform.translation - pivot) * factors
                var transform = Transform3D.identity
                transform.translation = newOrigin
                let localMesh = scaled.translated(by: Vector(-newOrigin.x, -newOrigin.y, -newOrigin.z))
                var outBrep: BRepHandle?
                var outRender: RenderMesh?
                var outEdges: FeatureEdgeSet?
                if useOCCT, let sourceBrep = body.brep {
                    var toLocal = Transform3D.identity
                    toLocal.translation = -newOrigin
                    guard let placed = OCCTKernel.transformed(sourceBrep, by: body.transform),
                          let scaledBrep = OCCTKernel.nonUniformlyScaled(placed, about: pivot, factors: factors),
                          let localBrep = OCCTKernel.transformed(scaledBrep, by: toLocal)
                    else {
                        // Never silently degrade an OCCT-owned B-rep body to mesh-only,
                        // and abort the whole commit so multi-body selections stay consistent.
                        outcome = .failure(L("Could not scale solid geometry."))
                        break
                    }
                    outBrep = localBrep
                    let m = OCCTKernel.renderMesh(from: localBrep)
                    if !m.positions.isEmpty {
                        let render = RenderMesh(positions: m.positions, normals: m.normals, indices: m.indices)
                        outRender = render
                        outEdges = FeatureEdgeExtractor.edges(from: render)
                    }
                }
                built.append((body, item.ownerID, localMesh, transform, outBrep, outRender, outEdges))
            }
            let finalOutcome = outcome ?? .success(built)

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isCommittingScale = false
                switch finalOutcome {
                case .failure(let message):
                    self.reportFailure(message)
                case .success(let entries):
                    guard self.scaleTool != nil else { return }
                    for entry in entries {
                        guard let current = self.session.document.body(with: entry.source.id),
                              current.meshRevision == entry.source.meshRevision,
                              current.transform == entry.source.transform
                        else {
                            self.reportFailure(L("The selected body changed while scaling. Please try again."))
                            return
                        }
                    }
                    var document = self.session.document
                    var commands: [DocumentCommand] = []
                    var resultIDs: Set<BodyID> = []
                    for entry in entries {
                        let body = entry.source
                        var outBody = Body(
                            id: copy ? BodyID() : body.id,
                            name: copy ? document.uniqueBodyName(base: body.name) : body.name,
                            transform: entry.transform,
                            primitive: nil,
                            euclidMesh: entry.localMesh,
                            revision: document.nextRevision()
                        )
                        if let brep = entry.brep { outBody.brep = brep }
                        if let render = entry.render { outBody.render = render }
                        if let edges = entry.edges { outBody.edges = edges }
                        // Scaled copies are independent bodies (matching `commitScaleCopy`
                        // and Move/Rotate Copy) rather than owned by an in-place `.scale` node.
                        if copy {
                            document.bodies.append(outBody)
                            commands.append(AddBodyCommand(body: outBody, title: L("Scale Copy")))
                            resultIDs.insert(outBody.id)
                        } else {
                            commands.append(ReplaceBodyCommand(
                                title: L("Scale"), before: body, after: outBody
                            ))
                            if let ownerID = entry.ownerID {
                                let node = FeatureNode(
                                    name: L("Scale"),
                                    kind: .scale(
                                        body: BodyRef(producer: ownerID, bodyID: body.id),
                                        factors: PointWrapper(factors),
                                        pivot: PointWrapper(pivot)
                                    ),
                                    outputBodyIDs: [body.id]
                                )
                                commands.append(AppendFeatureCommand(node: node))
                            }
                            resultIDs.insert(body.id)
                        }
                    }
                    guard !commands.isEmpty else {
                        self.reportFailure(L("Scale produced no geometry."))
                        return
                    }
                    self.session.perform(commands.count == 1
                        ? commands[0]
                        : CompositeCommand(title: copy ? L("Scale Copy") : L("Scale"), commands: commands))
                    self.selection = resultIDs
                    if resultIDs.count == 1, let only = resultIDs.first {
                        self.mode = .selected(only)
                    }
                    self.closeScaleTool()
                    self.session.save()
                }
            }
        }
    }
}
