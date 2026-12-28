//
//  EditorViewModel+MirrorTool.swift
//  modlr3d
//
//  Interactive Mirror tool runtime: live mirrored preview meshes, purple
//  mirror plane highlight, badge positions, pick-mode tap routing, and commit
//  reusing the exact OCCT/mesh/History mirror helpers.
//

import CoreGraphics
import Euclid
import Foundation
import simd

extension EditorViewModel {
    /// One on-canvas badge for the active Mirror tool.
    struct MirrorBadge: Identifiable {
        enum Kind { case target(BodyID), plane }
        let id: String
        let kind: Kind
        let center: CGPoint
        let label: String
    }

    /// Cached live preview mesh for a single mirrored body.
    struct MirrorPreviewEntry {
        let sourceID: BodyID
        let previewID: BodyID
        let renderMesh: RenderMesh
        let edges: FeatureEdgeSet
        let meshRevision: UInt64
        let modelMatrix: simd_float4x4
    }

    /// Arm the modern Mirror tool using whatever is currently selected (or
    /// empty targets if nothing is selected).
    func openMirrorTool(preferPlanePick: Bool = false) {
        let preBodies = Array(selection)
        let sketchTarget = preBodies.isEmpty ? modelSketchMirrorTarget : nil
        let preSelectedPlane = (!preBodies.isEmpty || sketchTarget != nil) ? selectedPlane : nil
        let planeTarget = (preBodies.isEmpty && sketchTarget == nil) ? selectedPlane?.id : nil
        let preMirrorPlane = preSelectedPlane?.plane
        let preMirrorLabel = preMirrorPlane.map { mirrorPlaneLabel(for: $0) }
        cancelTransientPicks()
        cancelTool()

        let hasTargets = !preBodies.isEmpty || sketchTarget != nil || planeTarget != nil
        let state = MirrorToolState(
            bodies: preBodies,
            sketchTarget: sketchTarget.map { .init(sketchID: $0.sketchID, entityIDs: $0.ids) },
            planeTargetID: planeTarget,
            mirrorPlane: preMirrorPlane,
            mirrorPlaneLabel: preMirrorLabel,
            keepOriginal: mirrorKeepsOriginals,
            pickMode: (hasTargets || preferPlanePick) ? .plane : .targets
        )
        if preSelectedPlane != nil {
            selectedPlaneID = nil
        }
        armedMirrorTool = state
        mirrorTargets = Set(state.bodies)
        mirrorSketchTarget = sketchTarget
        mirrorPlaneTargetID = planeTarget
        selection = Set(state.bodies)
        if let sketchTarget {
            selectedSketchEntityIDs = sketchTarget.ids
        }
        rebuildMirrorToolPreview()
        mode = state.hasTargets ? .pickingMirrorPlane : .pickingMirrorSource
    }

    func cancelMirrorTool() {
        let restorePlaneID = armedMirrorTool?.planeTargetID ?? mirrorPlaneTargetID
        let restoreBodies = armedMirrorTool.map { Set($0.bodies) } ?? mirrorTargets
        armedMirrorTool = nil
        mirrorPreviewGeneration &+= 1
        mirrorPreviewEntries.removeAll()
        mirrorTargets = []
        mirrorSketchTarget = nil
        mirrorPlaneTargetID = nil
        selection = restoreBodies
        updateModeForSelection()
        if selection.isEmpty, let restorePlaneID { selectedPlaneID = restorePlaneID }
    }

    func setMirrorToolPickMode(_ pickMode: MirrorToolState.PickMode) {
        guard var state = armedMirrorTool else { return }
        state.pickMode = pickMode
        armedMirrorTool = state
        mode = pickMode == .targets ? .pickingMirrorSource : .pickingMirrorPlane
    }

    func removeMirrorToolBody(_ id: BodyID) {
        guard var state = armedMirrorTool else { return }
        state.removeBody(id)
        if !state.hasTargets {
            state.pickMode = .targets
            mode = .pickingMirrorSource
        }
        armedMirrorTool = state
        mirrorTargets = Set(state.bodies)
        selection = Set(state.bodies)
        rebuildMirrorToolPreview()
    }

    func setMirrorToolPlane(_ plane: SketchPlane, label: String? = nil) {
        guard var state = armedMirrorTool else { return }
        let resolvedLabel = label ?? mirrorPlaneLabel(for: plane)
        state.setPlane(plane, label: resolvedLabel)
        armedMirrorTool = state
        mode = .pickingMirrorPlane
        rebuildMirrorToolPreview()
    }

    func clearMirrorToolPlane() {
        guard var state = armedMirrorTool else { return }
        state.clearPlane()
        armedMirrorTool = state
        mirrorPreviewGeneration &+= 1
        mirrorPreviewEntries.removeAll()
        mode = .pickingMirrorPlane
    }

    func setMirrorToolKeepsOriginal(_ keep: Bool) {
        mirrorKeepsOriginals = keep
        guard var state = armedMirrorTool else { return }
        state.keepOriginal = keep
        armedMirrorTool = state
    }

    func mirrorPlaneLabel(for plane: SketchPlane) -> String {
        for option in mirrorPlaneOptions where planesMatch(option.plane, plane) {
            return option.label
        }
        return L("Face")
    }

    private func planesMatch(_ a: SketchPlane, _ b: SketchPlane) -> Bool {
        let na = simd_normalize(a.normal)
        let nb = simd_normalize(b.normal)
        guard abs(simd_dot(na, nb)) > 0.999 else { return false }
        return abs(simd_dot(a.origin - b.origin, na)) < 1e-3
    }

    /// Tap handler while `armedMirrorTool` is active.
    func handleMirrorToolTap(ray: Ray) {
        guard var state = armedMirrorTool else { return }
        let tiles = worldPlaneTiles + constructionPlaneTiles
        let tileHit = PlanePicking.pick(ray: ray, tiles: tiles)
        let bodyHit = HitTester.pickBody(ray: ray, in: scene)

        if state.pickMode == .targets {
            // If the user explicitly taps a plane tile and already has targets,
            // accept it straight away so the flow feels effortless.
            if state.hasTargets, let tileHit {
                let label = tileLabel(for: tileHit.tile)
                state.setPlane(tileHit.tile.plane, label: label)
                state.pickMode = .plane
                armedMirrorTool = state
                mode = .pickingMirrorPlane
                rebuildMirrorToolPreview()
                return
            }
            let shapeHit = profileHit(ray: ray).flatMap { $0.profile.sourceEntityIDs.isEmpty ? nil : $0 }
            let shapeWins: Bool = {
                guard let shapeHit else { return false }
                guard let bodyHit else { return true }
                let tolerance = max(Float(0.05), bodyHit.distance * 1e-3)
                return shapeHit.distance <= bodyHit.distance + tolerance
            }()
            if !shapeWins, let bodyHit {
                // Ignore taps on our own preview meshes.
                if mirrorPreviewEntries.contains(where: { $0.previewID == bodyHit.bodyID }) { return }
                state.tapBody(bodyHit.bodyID)
                armedMirrorTool = state
                mirrorTargets = Set(state.bodies)
                mirrorSketchTarget = nil
                selection = Set(state.bodies)
                rebuildMirrorToolPreview()
                return
            }
            if let shapeHit {
                state.bodies = []
                state.planeTargetID = nil
                state.failureMessage = nil
                state.sketchTarget = .init(sketchID: shapeHit.sketchID, entityIDs: shapeHit.profile.sourceEntityIDs)
                state.pickMode = .plane
                armedMirrorTool = state
                mirrorTargets = []
                mirrorSketchTarget = (shapeHit.sketchID, shapeHit.profile.sourceEntityIDs)
                selectedSketchEntityIDs = shapeHit.profile.sourceEntityIDs
                mode = .pickingMirrorPlane
                rebuildMirrorToolPreview()
            }
            return
        }

        // `.plane` pick mode: tiles win over body faces.
        if let tileHit {
            let label = tileLabel(for: tileHit.tile)
            setMirrorToolPlane(tileHit.tile.plane, label: label)
            return
        }
        if let bodyHit {
            if mirrorPreviewEntries.contains(where: { $0.previewID == bodyHit.bodyID }) { return }
            guard let facePlane = worldFacePlane(bodyID: bodyHit.bodyID, triangleIndex: bodyHit.triangleIndex) else {
                return
            }
            setMirrorToolPlane(facePlane, label: L("Face"))
        }
    }

    private func tileLabel(for tile: PlanePickerTile) -> String {
        mirrorPlaneLabel(for: tile.plane)
    }

    func rebuildMirrorToolPreview() {
        mirrorPreviewGeneration &+= 1
        let generation = mirrorPreviewGeneration
        mirrorPreviewEntries.removeAll()
        armedMirrorTool?.failureMessage = nil
        guard let state = armedMirrorTool, let plane = state.mirrorPlane else { return }
        guard !state.bodies.isEmpty else { return }

        let inputs: [(BodyID, Euclid.Mesh, Transform3D)] = state.bodies.compactMap { id in
            guard let body = session.document.body(with: id) else { return nil }
            return (id, body.euclidMesh(), body.transform)
        }
        guard !inputs.isEmpty else { return }

        Task.detached(priority: .userInitiated) { [weak self] in
            let n = simd_normalize(plane.normal)
            var computed: [(sourceID: BodyID, render: RenderMesh, matrix: simd_float4x4)] = []
            for (id, mesh, bodyTransform) in inputs {
                let world = mesh.transformed(by: bodyTransform.euclid)
                let mirrored = KernelOps.mirror(mesh: world, across: plane)
                guard !mirrored.polygons.isEmpty else { continue }
                let t = bodyTransform.translation
                let pivot = t - 2 * simd_dot(t - plane.origin, n) * n
                var transform = Transform3D.identity
                transform.translation = pivot
                let localMesh = mirrored.translated(by: Vector(-pivot.x, -pivot.y, -pivot.z))
                let render = EuclidBridge.renderMesh(from: localMesh)
                computed.append((id, render, transform.matrixFloat))
            }
            await MainActor.run { [weak self] in
                guard let self,
                      self.mirrorPreviewGeneration == generation,
                      self.armedMirrorTool != nil
                else { return }
                var entries: [MirrorPreviewEntry] = []
                for item in computed {
                    self.mirrorStepPreviewRevision &+= 1
                    let rev = (UInt64(1) << 60) | self.mirrorStepPreviewRevision
                    entries.append(MirrorPreviewEntry(
                        sourceID: item.sourceID,
                        previewID: BodyID(),
                        renderMesh: item.render,
                        edges: FeatureEdgeSet(segments: []),
                        meshRevision: rev,
                        modelMatrix: item.matrix
                    ))
                }
                if entries.isEmpty {
                    self.armedMirrorTool?.failureMessage = L("Mirror produced no geometry.")
                } else {
                    self.armedMirrorTool?.failureMessage = nil
                }
                self.mirrorPreviewEntries = entries
            }
        }
    }

    func applyMirrorTool() {
        guard let state = armedMirrorTool, let plane = state.mirrorPlane, state.canApply else { return }
        mirrorKeepsOriginals = state.keepOriginal
        let sketchTarget = state.sketchTarget.map { ($0.sketchID, $0.entityIDs) }
        let planeTarget = state.planeTargetID
        let targetBodies = Set(state.bodies)

        // Clear tool state before committing.
        armedMirrorTool = nil
        mirrorPreviewGeneration &+= 1
        mirrorPreviewEntries.removeAll()
        mirrorTargets = []
        mirrorSketchTarget = nil

        if let sketchTarget {
            mirrorPlaneTargetID = nil
            mode = .idle
            mirrorSketchShapes(sketchTarget, across: plane)
            return
        }
        if targetBodies.isEmpty, let planeTarget {
            selection = []
            mirrorPlaneTargetID = planeTarget
            mode = .idle
            mirrorSelection(across: plane)
            return
        }
        selection = targetBodies
        mirrorPlaneTargetID = nil
        mode = .idle
        mirrorSelection(across: plane)
    }

    /// Mirror plane center used both for drawing the purple highlight plane and
    /// positioning its on-canvas badge.
    func mirrorToolCenteredPlane(for state: MirrorToolState) -> (plane: SketchPlane, size: Double)? {
        guard let rawPlane = state.mirrorPlane else { return nil }
        var minP = SIMD3<Double>(repeating: .greatestFiniteMagnitude)
        var maxP = SIMD3<Double>(repeating: -.greatestFiniteMagnitude)
        var found = false
        for id in state.bodies {
            guard let body = session.document.body(with: id) else { continue }
            let b = Self.worldBounds(of: body)
            minP = simd_min(minP, SIMD3(b.min.x, b.min.y, b.min.z))
            maxP = simd_max(maxP, SIMD3(b.max.x, b.max.y, b.max.z))
            found = true
        }
        if !found, let planeID = state.planeTargetID,
           let cp = session.document.planes.first(where: { $0.id == planeID }) {
            minP = cp.plane.origin - SIMD3(repeating: cp.size * 0.5)
            maxP = cp.plane.origin + SIMD3(repeating: cp.size * 0.5)
            found = true
        }
        var plane = rawPlane
        var size = 20.0
        if found {
            let centre = (minP + maxP) * 0.5
            let extent = max(maxP.x - minP.x, max(maxP.y - minP.y, maxP.z - minP.z))
            let n = simd_normalize(plane.normal)
            plane.origin = centre - simd_dot(centre - plane.origin, n) * n
            size = max(extent * 1.5, 10)
        }
        return (plane, size)
    }

    func appendMirrorToolDrawables(to scene: inout ViewportScene) {
        guard let state = armedMirrorTool else { return }
        if !state.keepOriginal {
            for id in state.bodies {
                if let index = scene.bodies.firstIndex(where: { $0.id == id }) {
                    scene.bodies[index].isTranslucent = true
                    scene.bodies[index].isGhost = true
                }
            }
        }
        for entry in mirrorPreviewEntries {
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
        if let centered = mirrorToolCenteredPlane(for: state) {
            // Purple highlight matching the Mirror tool's active plane visual.
            appendPlaneQuad(
                centered.plane,
                size: centered.size,
                fill: SIMD4(0.62, 0.28, 0.96, 0.30),
                border: SIMD4(0.68, 0.36, 1.0, 1.0),
                into: &scene
            )
        }
    }

    func mirrorBadges() -> [MirrorBadge] {
        guard let state = armedMirrorTool, let camera = cameraControl else { return [] }
        var raw: [(MirrorBadge, CGPoint)] = []
        for id in state.bodies {
            guard let body = session.document.body(with: id) else { continue }
            let center = Self.worldBounds(of: body).center
            guard let pt = camera.worldToScreenPoint(SIMD3(center.x, center.y, center.z)) else { continue }
            raw.append((MirrorBadge(id: "body-\(id)", kind: .target(id), center: pt, label: body.name), pt))
        }
        if let centered = mirrorToolCenteredPlane(for: state),
           let pt = camera.worldToScreenPoint(centered.plane.origin) {
            let label = state.mirrorPlaneLabel ?? L("Mirror Plane")
            raw.append((MirrorBadge(id: "mirror-plane", kind: .plane, center: pt, label: label), pt))
        }
        let placed = BooleanBadgeLayout.layout(raw.map(\.1))
        return zip(raw, placed).map { item, pt in
            MirrorBadge(id: item.0.id, kind: item.0.kind, center: pt, label: item.0.label)
        }
    }

    func mirrorToolBodyNames(_ ids: [BodyID]) -> [String] {
        ids.map { session.document.body(with: $0)?.name ?? L("Body") }
    }
}
