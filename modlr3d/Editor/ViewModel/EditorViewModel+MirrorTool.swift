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
        enum Kind {
            case targetBody(BodyID)
            case targetPlane(ConstructionPlaneID)
            case plane
        }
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
        let preMirrorSource: MirrorToolState.MirrorPlaneSource? = preSelectedPlane.map { .constructionPlane($0.id) }
        cancelTransientPicks()
        cancelTool()

        let hasTargets = !preBodies.isEmpty || sketchTarget != nil || planeTarget != nil
        let state = MirrorToolState(
            bodies: preBodies,
            sketchTarget: sketchTarget.map { .init(sketchID: $0.sketchID, entityIDs: $0.ids) },
            planeTargets: planeTarget.map { [$0] } ?? [],
            mirrorPlane: preMirrorPlane,
            mirrorPlaneSource: preMirrorSource,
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
        let restorePlaneID = armedMirrorTool?.planeTargets.first ?? mirrorPlaneTargetID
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

    func removeMirrorToolPlaneTarget(_ id: ConstructionPlaneID) {
        guard var state = armedMirrorTool else { return }
        state.removePlaneTarget(id)
        if !state.hasTargets {
            state.pickMode = .targets
            mode = .pickingMirrorSource
        }
        armedMirrorTool = state
        mirrorPlaneTargetID = state.planeTargets.first
        rebuildMirrorToolPreview()
    }

    func setMirrorToolPlane(
        _ plane: SketchPlane,
        label: String? = nil,
        source: MirrorToolState.MirrorPlaneSource = .worldPlane,
        displaySize: Double? = nil,
        anchor: SIMD3<Double>? = nil
    ) {
        guard var state = armedMirrorTool else { return }
        let resolvedLabel = label ?? mirrorPlaneLabel(for: plane)
        state.setPlane(plane, label: resolvedLabel, source: source, displaySize: displaySize, anchor: anchor)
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

    /// Handles a tap on the mirror-plane badge: clears the active mirror plane
    /// and converts a body-face or construction-plane source into a mirror
    /// target when it is not already in the target lists.
    func tapMirrorPlaneBadge() {
        guard var state = armedMirrorTool else { return }
        state.cycleMirrorPlaneBadge()
        armedMirrorTool = state
        mirrorTargets = Set(state.bodies)
        mirrorPlaneTargetID = state.planeTargets.first
        selection = Set(state.bodies)
        mirrorSketchTarget = state.sketchTarget.map { ($0.sketchID, $0.entityIDs) }
        mirrorPreviewGeneration &+= 1
        mirrorPreviewEntries.removeAll()
        mode = state.hasTargets ? .pickingMirrorPlane : .pickingMirrorSource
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

    /// Centered plane and margin-padded quad size covering a tapped planar face.
    private func mirrorToolFacePlane(bodyID: BodyID, triangleIndex: Int) -> (plane: SketchPlane, size: Double)? {
        guard let body = session.document.body(with: bodyID),
              let face = FaceTopology.planarFace(in: body.render, seedTriangle: triangleIndex)
        else { return nil }
        if let smooth = FaceTopology.smoothRegion(in: body.render, seedTriangle: triangleIndex),
           smooth.isCurved, face.triangles.count < smooth.triangles.count {
            return nil
        }
        let transform = body.transform
        let basePlane = SketchPlane.readable(
            origin: transform.applying(to: face.origin),
            normal: transform.rotation.act(simd_cross(face.basisX, face.basisY))
        )
        let positions = body.render.positions
        let indices = body.render.indices
        var minU = Double.greatestFiniteMagnitude
        var maxU = -Double.greatestFiniteMagnitude
        var minV = Double.greatestFiniteMagnitude
        var maxV = -Double.greatestFiniteMagnitude
        var found = false
        for tri in face.triangles {
            let base = tri * 3
            guard base + 2 < indices.count else { continue }
            for offset in 0..<3 {
                let vi = Int(indices[base + offset])
                guard vi < positions.count else { continue }
                let p = positions[vi]
                let world = transform.applying(to: SIMD3<Double>(Double(p.x), Double(p.y), Double(p.z)))
                let local = basePlane.toLocal(world)
                minU = min(minU, local.x)
                maxU = max(maxU, local.x)
                minV = min(minV, local.y)
                maxV = max(maxV, local.y)
                found = true
            }
        }
        guard found else { return (basePlane, 20.0) }
        let centeredOrigin = basePlane.toWorld(SIMD2((minU + maxU) * 0.5, (minV + maxV) * 0.5))
        let centeredPlane = SketchPlane(origin: centeredOrigin, xAxis: basePlane.xAxis, yAxis: basePlane.yAxis)
        let span = max(maxU - minU, maxV - minV)
        let size = max(span * 1.6, 4.0)
        return (centeredPlane, size)
    }

    /// Unified tap handler while `armedMirrorTool` is active:
    /// - World planes and construction planes become the mirror plane.
    /// - Planar faces of a body become the mirror plane (convertible to a body
    ///   target by tapping the mirror-plane badge).
    /// - Non-planar body surfaces add the whole body to the mirror targets.
    func handleMirrorToolTap(ray: Ray) {
        guard var state = armedMirrorTool else { return }
        let tiles = worldPlaneTiles + constructionPlaneTiles
        let tileHit = PlanePicking.pick(ray: ray, tiles: tiles)
        let bodyHit = HitTester.pickBody(ray: ray, in: scene)

        if let bodyHit, mirrorPreviewEntries.contains(where: { $0.previewID == bodyHit.bodyID }) {
            return
        }

        let tileWins: Bool = {
            guard let tileHit else { return false }
            guard let bodyHit else { return true }
            let tolerance = max(Float(0.05), bodyHit.distance * 1e-3)
            return tileHit.distance <= bodyHit.distance + tolerance
        }()

        if tileWins, let tileHit {
            let hitF = ray.point(at: tileHit.distance)
            let anchor = SIMD3<Double>(Double(hitF.x), Double(hitF.y), Double(hitF.z))
            let source: MirrorToolState.MirrorPlaneSource
            let displaySize: Double?
            if let planeID = tileHit.tile.planeID {
                source = .constructionPlane(planeID)
                displaySize = session.document.planes.first(where: { $0.id == planeID })?.size
            } else {
                source = .worldPlane
                displaySize = nil
            }
            setMirrorToolPlane(
                tileHit.tile.plane,
                label: tileLabel(for: tileHit.tile),
                source: source,
                displaySize: displaySize,
                anchor: anchor
            )
            return
        }

        if !state.hasTargets {
            let shapeHit = profileHit(ray: ray).flatMap { $0.profile.sourceEntityIDs.isEmpty ? nil : $0 }
            let shapeWins: Bool = {
                guard let shapeHit else { return false }
                guard let bodyHit else { return true }
                let tolerance = max(Float(0.05), bodyHit.distance * 1e-3)
                return shapeHit.distance <= bodyHit.distance + tolerance
            }()

            if shapeWins, let shapeHit {
                state.bodies = []
                state.planeTargets = []
                state.failureMessage = nil
                state.sketchTarget = .init(sketchID: shapeHit.sketchID, entityIDs: shapeHit.profile.sourceEntityIDs)
                state.pickMode = .plane
                armedMirrorTool = state
                mirrorTargets = []
                mirrorPlaneTargetID = nil
                mirrorSketchTarget = (shapeHit.sketchID, shapeHit.profile.sourceEntityIDs)
                selectedSketchEntityIDs = shapeHit.profile.sourceEntityIDs
                mode = .pickingMirrorPlane
                rebuildMirrorToolPreview()
                return
            }
        }

        if let bodyHit {
            if let faceResult = mirrorToolFacePlane(bodyID: bodyHit.bodyID, triangleIndex: bodyHit.triangleIndex) {
                let hitF = ray.point(at: bodyHit.distance)
                let anchor = SIMD3<Double>(Double(hitF.x), Double(hitF.y), Double(hitF.z))
                setMirrorToolPlane(
                    faceResult.plane,
                    label: L("Face"),
                    source: .bodyFace(bodyHit.bodyID),
                    displaySize: faceResult.size,
                    anchor: anchor
                )
            } else {
                state.addBody(bodyHit.bodyID)
                armedMirrorTool = state
                mirrorTargets = Set(state.bodies)
                mirrorSketchTarget = nil
                selection = Set(state.bodies)
                mode = .pickingMirrorPlane
                rebuildMirrorToolPreview()
            }
            return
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
        let targetPlanes = state.planeTargets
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
        if targetPlanes.isEmpty {
            selection = targetBodies
            mirrorPlaneTargetID = nil
            mode = .idle
            mirrorSelection(across: plane)
            return
        }
        if targetBodies.isEmpty, targetPlanes.count == 1 {
            selection = []
            mirrorPlaneTargetID = targetPlanes[0]
            mode = .idle
            mirrorSelection(across: plane)
            return
        }

        // Mirror both bodies and construction planes (or multiple planes) as
        // a single undo step.
        cancelTransientPicks()
        var commands: [DocumentCommand] = []
        var resultingBodies: Set<BodyID> = []
        if !targetBodies.isEmpty {
            let bodyBuilt = mirrorBodyCommands(
                sources: targetBodies, across: plane, keepOriginals: state.keepOriginal)
            if bodyBuilt.commands.isEmpty {
                mirrorPlaneTargetID = nil
                reportFailure(L("Mirror produced no geometry."))
                mode = .idle
                return
            }
            commands.append(contentsOf: bodyBuilt.commands)
            resultingBodies = bodyBuilt.resultIDs
        }
        var lastResultPlaneID: ConstructionPlaneID?
        for planeID in targetPlanes {
            if let planeBuilt = mirrorPlaneCommands(
                targetID: planeID, across: plane, keepOriginals: state.keepOriginal) {
                commands.append(contentsOf: planeBuilt.commands)
                lastResultPlaneID = planeBuilt.resultID
            }
        }
        mirrorPlaneTargetID = nil
        guard !commands.isEmpty else {
            reportFailure(L("Mirror produced no geometry."))
            mode = .idle
            return
        }
        session.perform(commands.count == 1
            ? commands[0]
            : CompositeCommand(title: L("Mirror"), commands: commands))
        selection = resultingBodies
        if resultingBodies.isEmpty, let lastResultPlaneID {
            selectedPlaneID = lastResultPlaneID
        }
        updateModeForSelection()
        session.save()
    }

    /// Mirror plane center and quad size used for drawing the purple highlight plane.
    /// Finite sources (body faces and construction planes) keep their own center and size;
    /// infinite world planes project onto the target bounds.
    func mirrorToolCenteredPlane(for state: MirrorToolState) -> (plane: SketchPlane, size: Double)? {
        guard let rawPlane = state.mirrorPlane else { return nil }
        if case .bodyFace = state.mirrorPlaneSource {
            return (rawPlane, state.mirrorPlaneDisplaySize ?? 20.0)
        }
        if case .constructionPlane(let planeID) = state.mirrorPlaneSource {
            let size = state.mirrorPlaneDisplaySize
                ?? session.document.planes.first(where: { $0.id == planeID })?.size
                ?? 20.0
            return (rawPlane, size)
        }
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
        for planeID in state.planeTargets {
            guard let cp = session.document.planes.first(where: { $0.id == planeID }) else { continue }
            minP = simd_min(minP, cp.plane.origin - SIMD3(repeating: cp.size * 0.5))
            maxP = simd_max(maxP, cp.plane.origin + SIMD3(repeating: cp.size * 0.5))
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
        if let mirrorPlane = state.mirrorPlane {
            for planeID in state.planeTargets {
                guard let cp = session.document.planes.first(where: { $0.id == planeID }) else { continue }
                let reflected = Self.reflectedPlane(cp.plane, across: mirrorPlane)
                appendPlaneQuad(
                    reflected,
                    size: cp.size,
                    fill: SIMD4(0.45, 0.58, 0.80, 0.25),
                    border: SIMD4(0.60, 0.76, 0.96, 0.95),
                    into: &scene
                )
            }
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
            raw.append((MirrorBadge(id: "body-\(id)", kind: .targetBody(id), center: pt, label: body.name), pt))
        }
        for planeID in state.planeTargets {
            guard let cp = session.document.planes.first(where: { $0.id == planeID }),
                  let pt = camera.worldToScreenPoint(cp.plane.origin) else { continue }
            let label = mirrorToolPlaneName(planeID)
            raw.append((MirrorBadge(id: "plane-target-\(planeID)", kind: .targetPlane(planeID), center: pt, label: label), pt))
        }
        if let centered = mirrorToolCenteredPlane(for: state) {
            let anchor = state.mirrorPlaneAnchor ?? centered.plane.origin
            if let pt = camera.worldToScreenPoint(anchor) {
                let label = state.mirrorPlaneLabel ?? L("Mirror Plane")
                raw.append((MirrorBadge(id: "mirror-plane", kind: .plane, center: pt, label: label), pt))
            }
        }
        let placed = BooleanBadgeLayout.layout(raw.map(\.1))
        return zip(raw, placed).map { item, pt in
            MirrorBadge(id: item.0.id, kind: item.0.kind, center: pt, label: item.0.label)
        }
    }

    func mirrorToolBodyNames(_ ids: [BodyID]) -> [String] {
        ids.map { session.document.body(with: $0)?.name ?? L("Body") }
    }

    func mirrorToolPlaneName(_ id: ConstructionPlaneID) -> String {
        guard let index = session.document.planes.firstIndex(where: { $0.id == id }) else {
            return L("Plane")
        }
        return L("Plane \(index + 1)")
    }

    func mirrorToolPlaneNames(_ ids: [ConstructionPlaneID]) -> [String] {
        ids.map { mirrorToolPlaneName($0) }
    }

    func mirrorPlaneSource(for plane: SketchPlane) -> MirrorToolState.MirrorPlaneSource {
        if let cp = session.document.planes.first(where: { planesMatch($0.plane, plane) }) {
            return .constructionPlane(cp.id)
        }
        return .worldPlane
    }
}
