//
//  EditorViewModel+Appearance.swift
//  modlr3d
//
//  Extracted from EditorViewModel.swift: Deviation preview, decals, face materials, materials, section view.
//

import Foundation
import SwiftData
import Observation
import os
import simd
import Euclid
import ImageIO

extension EditorViewModel {
    /// Measure `reference` against `model` off the main actor and colour it
    /// in the viewport; the preview is also returned.
    @discardableResult
    func showDeviationPreview(reference: BodyID, model: BodyID, toleranceMM: Double,
                              maxMM: Double? = nil) async -> DeviationPreview? {
        guard let ref = session.document.body(with: reference),
              let mdl = session.document.body(with: model), ref.id != mdl.id else { return nil }
        deviationPreviewComputing = true
        let limit = maxMM ?? max(toleranceMM * 5, 1)
        let preview = await Task.detached(priority: .userInitiated) {
            DeviationPreview.make(reference: ref, model: mdl, toleranceMM: toleranceMM, maxMM: limit)
        }.value
        deviationPreviewComputing = false
        deviationPreview = preview
        return preview
    }

    func endDeviationPreview() {
        deviationPreview = nil
        deviationPreviewComputing = false
        deviationPanelHidden = false
    }

    /// The pair a one-tap preview compares, the way the Accuracy Report
    /// sheet picks its defaults: two selected bodies, else the first mesh
    /// body (a scan has no B-rep) against the first analytic one.
    func deviationPreviewDefaults() -> (reference: BodyID, model: BodyID)? {
        let bodies = session.document.bodies
        let selected = bodies.filter { selection.contains($0.id) }
        if selected.count >= 2 {
            let meshFirst = selected.sorted { ($0.brep == nil ? 0 : 1) < ($1.brep == nil ? 0 : 1) }
            return (meshFirst[0].id, meshFirst[1].id)
        }
        // No mesh body (two modelled parts compared): the first body is the
        // reference and the next analytic one the model.
        guard let reference = bodies.first(where: { $0.brep == nil }) ?? bodies.first,
              let model = bodies.first(where: { $0.brep != nil && $0.id != reference.id })
                ?? bodies.first(where: { $0.id != reference.id }) else { return nil }
        return (reference.id, model.id)
    }

    func enterVisualize() {
        guard !visualizeActive else { return }
        // Leave any tool first: Visualization dresses the model, it does not
        // edit it.
        if mode.isSketching { finishSketch() }
        cancelTool()
        visualizeActive = true
    }

    func exitVisualize() {
        commitEnvironment()
        commitDecals()
        pendingDecal = nil
        movingDecalID = nil
        visualizePicksFocus = false
        visualizePicksFaces = false
        visualizeActive = false
        visualizePanelHidden = false
    }

    /// Change the environment. `live` keeps it as a draft (a slider still
    /// moving); otherwise it is saved as one undoable step.
    func setEnvironment(_ environment: VisualizationEnvironment, live: Bool = false) {
        let value = environment.clamped
        if live {
            environmentDraft = value
            return
        }
        environmentDraft = nil
        let old = session.document.visualization
        guard value != old else { return }
        session.perform(SetVisualizationEnvironmentCommand(old: old, new: value))
    }

    func visualizeFocusTap(_ hit: PickHit?) {
        visualizePicksFocus = false
        guard let hit else { return }
        var environment = visualizationEnvironment
        environment.focusPoint = SIMD3<Double>(hit.worldPoint)
        environment.depthOfField = true
        setEnvironment(environment)
    }

    /// Focus back on what the view orbits.
    func resetFocusPoint() {
        var environment = visualizationEnvironment
        environment.focusPoint = nil
        setEnvironment(environment)
    }

    /// Save a dragged slider's value.
    func commitEnvironment() {
        guard let draft = environmentDraft else { return }
        setEnvironment(draft)
    }

    /// Apply a preset with its own sun, keeping the background and shadow.
    func applyEnvironmentPreset(_ preset: EnvironmentPreset) {
        var environment = visualizationEnvironment
        environment.preset = preset.name
        environment.lightRotation = preset.lightRotation
        environment.sunElevation = preset.sunElevation
        environment.lightIntensity = 1
        setEnvironment(environment)
    }

    /// Reset the selected bodies to the default look — or, picking faces,
    /// the picked faces to their body's material.
    func resetMaterial() {
        if visualizePicksFaces { setFaceMaterial(nil); return }
        guard !selection.isEmpty else { return }
        session.perform(SetMaterialCommand(bodyIDs: selection, material: nil, document: session.document))
    }

    /// A tap while picking faces: the face under it (Shift/⌘ adds or
    /// removes it); empty space clears the pick.
    func visualizeFaceTap(_ hit: PickHit?) {
        guard let hit, let body = session.document.body(with: hit.bodyID),
              let triangles = FaceMaterialKit.region(in: body.render, seedTriangle: hit.triangleIndex),
              let anchor = FaceMaterialKit.anchor(in: body.render, triangle: hit.triangleIndex) else {
            if !selectionAdditive { visualizeFaces = [] }
            return
        }
        let face = VisualizeFace(bodyID: body.id, point: anchor.point, normal: anchor.normal, triangles: triangles)
        if let i = visualizeFaces.firstIndex(where: { $0.bodyID == body.id && $0.triangles.contains(hit.triangleIndex) }) {
            if selectionAdditive { visualizeFaces.remove(at: i) } else { visualizeFaces = [face] }
        } else {
            visualizeFaces = selectionAdditive ? visualizeFaces + [face] : [face]
        }
    }

    /// Put `material` on the picked faces (nil: back to the body's own), one undo step.
    func setFaceMaterial(_ material: BodyMaterialSpec?) {
        guard !visualizeFaces.isEmpty else { return }
        var after: [BodyID: [FaceMaterial]] = [:]
        for face in visualizeFaces where after[face.bodyID] == nil {
            guard let body = session.document.body(with: face.bodyID) else { continue }
            let targets = visualizeFaces.filter { $0.bodyID == body.id }.map { ($0.point, $0.normal, $0.triangles) }
            after[body.id] = FaceMaterialKit.setting(material, on: targets, in: body.faceMaterials, mesh: body.render)
        }
        let changed = after.filter { session.document.body(with: $0.key)?.faceMaterials != $0.value }
        guard !changed.isEmpty else { return }
        session.perform(SetFaceMaterialsCommand(after: changed, document: session.document))
    }

    /// Each face material's triangles on `body`, worked out once per mesh revision.
    func faceMaterialTriangles(_ body: Body) -> [[Int]] {
        faceMaterialEntry(body).triangles
    }

    /// The triangles the viewport draws of `body`: all but the faces that
    /// wear their own material (their patches draw them); nil for all.
    func faceMaterialDrawnIndices(_ body: Body) -> (indices: [UInt32], revision: UInt64)? {
        guard !body.faceMaterials.isEmpty else { return nil }
        return faceMaterialEntry(body).drawn
    }

    func faceMaterialEntry(_ body: Body) -> (triangles: [[Int]], drawn: (indices: [UInt32], revision: UInt64)?) {
        if let cached = faceMaterialCache[body.id], cached.revision == body.meshRevision,
           cached.faces == body.faceMaterials {
            return (cached.triangles, cached.drawn)
        }
        let triangles = FaceMaterialKit.resolve(body.faceMaterials, in: body.render)
        let drawn = FaceMaterialKit.drawnIndices(of: body.render, without: triangles.flatMap { $0 },
                                                 revision: body.meshRevision)
        faceMaterialCache[body.id] = (body.meshRevision, body.faceMaterials, triangles, drawn)
        return (triangles, drawn)
    }

    /// A body's face materials as patches over it: one per material.
    func facePatches(_ body: Body, selectionState: UInt32) -> [FacePatchDrawable] {
        guard !body.faceMaterials.isEmpty else { return [] }
        let resolved = faceMaterialTriangles(body)
        var groups: [(material: BodyMaterialSpec, triangles: [Int])] = []
        for (face, triangles) in zip(body.faceMaterials, resolved) where !triangles.isEmpty {
            if let i = groups.firstIndex(where: { $0.material == face.material }) {
                groups[i].triangles += triangles
            } else {
                groups.append((face.material, triangles))
            }
        }
        let mesh = body.render
        return groups.map { group in
            var positions: [SIMD3<Float>] = [], normals: [SIMD3<Float>] = []
            positions.reserveCapacity(group.triangles.count * 3)
            normals.reserveCapacity(group.triangles.count * 3)
            for t in group.triangles.sorted() {
                for k in 0..<3 {
                    let index = Int(mesh.indices[t * 3 + k])
                    positions.append(mesh.positions[index])
                    normals.append(index < mesh.normals.count ? mesh.normals[index] : SIMD3(0, 0, 1))
                }
            }
            var hasher = Hasher()
            hasher.combine(group.triangles.sorted())
            return FacePatchDrawable(
                bodyID: body.id, key: "\(body.id.raw.uuidString):\(body.meshRevision):\(hasher.finalize())",
                positions: positions, normals: normals, modelMatrix: body.transform.matrixFloat,
                material: BodyMaterial(spec: group.material, meshHasTexcoords: false),
                selectionState: selectionState)
        }
    }

    /// Material editor Apply, or a library swatch: one undo step over the whole selection — or
    /// over the picked faces.
    func applyMaterial(_ spec: BodyMaterialSpec) {
        if visualizeActive, visualizePicksFaces { setFaceMaterial(spec.clamped); return }
        guard !selection.isEmpty else { return }
        session.perform(SetMaterialCommand(
            bodyIDs: selection, material: spec.clamped, document: session.document
        ))
    }

    /// Hide everything except the current selection.
    func enterIsolate() {
        guard !selection.isEmpty else { return }
        isolatedBodyIDs = selection
        pruneBooleanTool()
    }

    func exitIsolate() {
        isolatedBodyIDs = nil
    }

    /// "Section" in the Views menu: show the plane tiles; the next tap on a
    /// tile or a planar face becomes the section plane.
    func beginSectionPlanePick() {
        cancelTool()
        cancelTransientPicks()
        selection.removeAll()
        mode = .pickingSectionPlane
    }

    func cancelSectionPlanePick() {
        if case .pickingSectionPlane = mode {
            mode = .idle
        }
    }

    /// Flip badge: switch which side of the plane stays visible.
    func flipSection() {
        sectionState?.flipped.toggle()
        if sectionState?.isTwoD == true { lookNormalToSection() }
    }

    /// Section off: restore the full model.
    func endSection() {
        if let before = sectionState?.orthographicBefore2D, before != orthographicEnabled {
            setOrthographic(before)
        }
        sectionState = nil
        sectionDragAnchor = nil
        sectionCapCache = nil
        cancelSectionPlanePick()
    }

    /// Tools ▸ Section View: pick a plane, or turn the section off.
    func toggleSectionView() {
        if sectionState == nil {
            beginSectionPlanePick()
        } else {
            endSection()
        }
    }

    /// Edit Section View: pick a new plane; the current cut stays until then.
    func editSectionView() {
        guard sectionState != nil else { return }
        beginSectionPlanePick()
    }

    /// Section Only: hide the bodies and keep only their cut faces.
    func toggleSectionOnly() {
        sectionState?.sectionOnly.toggle()
    }

    /// 2D Section View: look straight at the cut, orthographic; again to
    /// return to the previous projection.
    func toggle2DSectionView() {
        guard var section = sectionState else { return }
        if let before = section.orthographicBefore2D {
            section.orthographicBefore2D = nil
            sectionState = section
            if before != orthographicEnabled { setOrthographic(before) }
            return
        }
        section.orthographicBefore2D = orthographicEnabled
        sectionState = section
        if !orthographicEnabled { setOrthographic(true) }
        lookNormalToSection()
    }

    /// Normal to Section: the camera faces the cut from the removed side.
    func lookNormalToSection() {
        guard let section = sectionState else { return }
        // A plane whose +normal points at the removed side, so the head-on
        // camera sits there looking at the cut.
        let keep = section.keptNormal
        var facing = section.plane
        if simd_dot(facing.normal, keep) > 0 { facing.yAxis = -facing.yAxis }
        cameraControl?.moveCameraHeadOn(to: facing, fromFront: true)
    }

    func sectionCaps(plane: SketchPlane, bodies: [BodyDrawable]) -> [(id: BodyID, cap: SectionCapKit.Cap)] {
        let key = ["\(plane.origin)\(plane.normal)"] + bodies.map {
            "\($0.id)/\($0.meshRevision)/\($0.modelMatrix)"
        }
        if let cache = sectionCapCache, cache.key == key { return cache.caps }
        let caps = bodies.map { body in
            (id: body.id, cap: SectionCapKit.cap(
                positions: body.renderMesh.positions, indices: body.renderMesh.indices,
                matrix: simd_double4x4(columns: (
                    SIMD4<Double>(body.modelMatrix.columns.0), SIMD4<Double>(body.modelMatrix.columns.1),
                    SIMD4<Double>(body.modelMatrix.columns.2), SIMD4<Double>(body.modelMatrix.columns.3))),
                plane: plane))
        }
        sectionCapCache = (key, caps)
        return caps
    }

    /// Tap routing while Section View waits for its plane: a world or
    /// construction plane tile, or a planar body face (spec §16.1).
    func handleSectionPlanePick(ray: Ray) {
        let tiles = worldPlaneTiles + constructionPlaneTiles
        let tileHit = PlanePicking.pick(ray: ray, tiles: tiles)
        let bodyHit = HitTester.pickBody(ray: ray, in: scene)

        let picked: SketchPlane?
        if let tileHit, bodyHit == nil || tileHit.distance <= bodyHit!.distance + 1e-3 {
            picked = tileHit.tile.plane
        } else if let bodyHit {
            picked = worldFacePlane(bodyID: bodyHit.bodyID, triangleIndex: bodyHit.triangleIndex)
        } else {
            picked = nil
        }
        // Taps that miss keep the picker armed (Cancel dismisses it).
        guard let plane = picked else { return }
        applySectionPlane(plane)
    }

    /// Section the model by `plane` (a pick, or the agent's `view.section`).
    func applySectionPlane(_ plane: SketchPlane) {
        // Rectangle sized to cover the model from wherever the plane sits.
        var size = 8.0
        if let bounds = scene.worldBounds {
            size = max(size, Double(simd_length(bounds.max - bounds.min)) * 1.4)
        }
        var section = SectionState(basePlane: plane, size: size)
        if let previous = sectionState {
            // Edit Section View keeps the display options.
            section.sectionOnly = previous.sectionOnly
            section.orthographicBefore2D = previous.orthographicBefore2D
        }
        sectionState = section
        mode = .idle
        if section.isTwoD { lookNormalToSection() }
    }

    /// A drag starting near the section pull arrow moves the plane along its
    /// normal; anywhere else orbits. Claim test mirrors the extrude anchor
    /// math with a screen-space tolerance around the arrow's axis.
    func beginSectionDrag(ray: Ray) -> Bool {
        guard let param = sectionArrowHit(ray: ray), let section = sectionState else { return false }
        sectionDragAnchor = param
        sectionDragStartOffset = section.offset
        return true
    }

    /// Read-only: is `ray` on the section pull arrow's grab zone? Returns the
    /// axis parameter of the grab. Shared by `beginSectionDrag` and the
    /// press-and-hold gate.
    func sectionArrowHit(ray: Ray) -> Float? {
        // Offset Plane's arrow takes over while it is up.
        guard let section = sectionState, toolContext == nil, planeOffsetArrowState == nil else { return nil }
        let plane = section.plane
        let n = simd_normalize(section.basePlane.normal)
        let axisOrigin = SIMD3<Float>(
            Float(plane.origin.x), Float(plane.origin.y), Float(plane.origin.z)
        )
        let axisDirection = SIMD3<Float>(Float(n.x), Float(n.y), Float(n.z))
        // Head-on views have no stable axis anchor and the arrow points at
        // the camera — let the drag orbit instead.
        guard abs(simd_dot(ray.direction, axisDirection)) < 0.95,
              let param = LineMath.closestParamOnLine(
                  origin: axisOrigin, direction: axisDirection, to: ray
              )
        else { return nil }
        let closest = axisOrigin + axisDirection * param
        let along = max(simd_dot(closest - ray.origin, ray.direction), 0)
        let gap = simd_length(ray.origin + ray.direction * along - closest)
        // Forgiving grab: within ~36pt of the axis, ~220pt of the origin.
        guard gap <= Float(36 * worldPerPoint),
              abs(param) <= Float(220 * worldPerPoint)
        else { return nil }
        return param
    }

    func updateSectionDrag(ray: Ray, screenDeltaWorld: Double) {
        guard var section = sectionState else { return }
        let n = simd_normalize(section.basePlane.normal)
        let originAtStart = section.basePlane.origin + n * sectionDragStartOffset
        let axisOrigin = SIMD3<Float>(
            Float(originAtStart.x), Float(originAtStart.y), Float(originAtStart.z)
        )
        let axisDirection = SIMD3<Float>(Float(n.x), Float(n.y), Float(n.z))
        let raw: Double
        if let anchor = sectionDragAnchor,
           let param = LineMath.closestParamOnLine(
               origin: axisOrigin, direction: axisDirection, to: ray
           ) {
            raw = sectionDragStartOffset + Double(param - anchor)
        } else {
            raw = sectionDragStartOffset + screenDeltaWorld
        }
        // Whole steps of the grid size, like the extrude pull.
        section.offset = gridSnappedLength(raw)
        sectionState = section
    }

    func endSectionDrag() {
        sectionDragAnchor = nil
    }

    func handleTap(ray: Ray) {
        // Any viewport tap dismisses pending gizmo numeric entry.
        axisEntryPart = nil
        cancelAngleEntry()
        editingExtrudeArrow = false
        mixedPickBeforeTap = nil
        switchingSelection { routeTap(ray: ray) }
    }

    private func routeTap(ray: Ray) {
        // A reopened Move step takes taps on its gizmo only; a Mirror step
        // takes a plane. Neither selects anything.
        if case .editingMoveStep = mode { return }
        // A reopened offset step: faces of its body join or leave, nothing else.
        if isEditingOffsetFaceStep {
            toggleOffsetFaceStepFace(ray: ray)
            return
        }
        if case .editingMirrorStep = mode {
            handleMirrorStepTap(ray: ray)
            return
        }
        // Shift-click a second face while one is selected: a quick
        // face-to-face measurement in the info bar (spec §16.3), without
        // Measure mode. Any other tap ends it.
        if tapShiftHeld, handleQuickFaceMeasure(ray: ray) { return }
        quickFaceMeasure = []
        // Selection Extension (spec §8.1): Shift-click — or, set to "Click
        // Adds", a plain click — extends the selection the way the Select
        // chip does, and so does one just off a body beside its edge. A click
        // on empty space still clears, unless Shift asks to extend.
        var extending = false
        switch mode {
        case .idle, .editingPrimitive, .selected, .faceSelected:
            extending = AppSettings.shared.selectionExtension.extends(shift: tapShiftHeld)
                && (tapShiftHeld || HitTester.pickBody(ray: ray, in: scene) != nil
                    || (!visualizeActive && bodyToExtendBeside(ray: ray) != nil)
                    || (!visualizeActive && PlanePicking.pick(ray: ray, tiles: constructionPlaneTiles) != nil))
        default:
            break
        }
        let savedAdditive = selectionAdditive
        if extending { selectionAdditive = true }
        defer { selectionAdditive = savedAdditive }
        // Visualization dresses whole bodies (spec §14): a tap selects the
        // body under it (Shift/⌘ adds or removes it) — or, picking faces, the
        // face — and empty space clears the selection.
        if visualizeActive {
            if pendingDecal != nil || movingDecalID != nil {
                decalTap(HitTester.pickBody(ray: ray, in: scene))
                return
            }
            if visualizePicksFocus {
                visualizeFocusTap(HitTester.pickBody(ray: ray, in: scene))
                return
            }
            if visualizePicksFaces {
                visualizeFaceTap(HitTester.pickBody(ray: ray, in: scene))
                return
            }
            if let hit = HitTester.pickBody(ray: ray, in: scene) {
                if selectionAdditive {
                    if selection.contains(hit.bodyID) { selection.remove(hit.bodyID) } else { selection.insert(hit.bodyID) }
                } else {
                    selection = [hit.bodyID]
                }
            } else if !selectionAdditive {
                selection = []
            }
            mode = selection.count == 1 ? .selected(selection.first!) : .idle
            return
        }
        // A Modify-group operation armed from the palette consumes the next tap.
        if let tool = pendingCreateTool {
            applyPendingCreate(tool, ray: ray)
            return
        }
        if scaleEntryActive {
            if scaleTool != nil {
                // Tapping empty space commits when valid, or dismisses Scale
                // and clears selection when nothing changed.
                if HitTester.pickBody(ray: ray, in: scene) == nil {
                    if scaleTool?.canApply == true {
                        applyScaleTool()
                    } else {
                        closeScaleTool()
                        selection = []
                        selectedPlaneID = nil
                        mode = .idle
                    }
                    return
                }
                return
            }
            // Spec §5.4: tapping an empty grid area commits the pending
            // scale; tapping a body just dismisses the field.
            if HitTester.pickBody(ray: ray, in: scene) == nil {
                commitScale(factor: scalePendingFactor)
                return
            }
            scaleEntryActive = false
            scaleCopyOnCommit = false
        }
        // Sizes typed in the options window, before the tap ends the edit.
        commitPrimitiveDraft()
        // Several bodies, edges and faces picked together.
        if handleMixedPickTap(ray: ray) { return }
        switch mode {
        case .idle, .editingPrimitive, .selected, .faceSelected:
            if isFaceTranslateActive {
                handleTranslateToolTap(ray: ray)
                return
            }
            // One finger tap on the canvas does nothing — on a solid,
            // on empty space, with or without a selection. The finger
            // navigates (a double-tap sketches); the Pencil selects.
            if fingerTapIgnored { return }
            if handleModelSplinePointTap(ray: ray) { return }
            selectFaceOrBody(ray: ray)
        case .extruding:
            // Tapping another fill adds its profile to the tool; anywhere
            // else — "select an empty area of the grid to complete the tool."
            if addProfileToExtrude(ray: ray) { return }
            commitTool()
        case .pickingRevolveAxis:
            pickRevolveAxis(ray: ray)
        case .pickingSweepPath:
            pickSweepPathEntity(ray: ray)
        case .pickingLoftProfiles:
            pickLoftSection(ray: ray)
        case .pickingBooleanTool:
            handleBooleanToolTap(ray: ray)
        case .pickingFeatureBody(let featureID):
            handleFeatureBodyTap(featureID: featureID, ray: ray)
        case .pickingFeatureFace(let featureID):
            handleFeatureFaceTap(featureID: featureID, ray: ray)
        case .pickingFeatureProfile(let featureID):
            handleFeatureProfileTap(featureID: featureID, ray: ray)
        case .pickingSplitCutter(let target):
            handleSplitCutterTap(target: target, ray: ray)
        case .pickingImprintSketch(let target):
            handleImprintTap(target: target, ray: ray)
        case .patterning:
            // Linear / Circular / Along Path: taps edit bodies, center, or path;
            // empty space applies. Sketch patterns keep their values in the options.
            if patternState?.linear != nil { handleLinearPatternTap(ray: ray) }
            else if patternState?.circular != nil { handleCircularPatternTap(ray: ray) }
            else if patternState?.path != nil { handlePathPatternTap(ray: ray) }
        case .editingMoveStep, .editingMirrorStep:
            break // routed before the mixed pick (`routeTap`)
        case .rotatingAroundAxis:
            handleRotateAxisTap(ray: ray)
        case .translating:
            handleTranslateToolTap(ray: ray)
        case .aligning:
            handleAlignTap(ray: ray)
        case .pickingSketchPlane(let tool):
            handlePlanePick(ray: ray, tool: tool)
        case .sketching(_, let tool):
            handleSketchTap(ray: ray, tool: tool)
        case .measuring:
            handleMeasureTap(ray: ray)
        case .pickingSectionPlane:
            handleSectionPlanePick(ray: ray)
        case .pickingMirrorPlane:
            handleMirrorPlanePick(ray: ray)
        case .pickingMirrorSource:
            handleMirrorSourcePick(ray: ray)
        case .pickingImagePlane:
            handleImagePlanePick(ray: ray)
        case .pickingBlendEdges(let kind):
            handleBlendEdgeTap(ray: ray, kind: kind)
        case .pickingShellFaces:
            handleShellFaceTap(ray: ray)
        case .pickingDeleteFaces:
            handleDeleteFaceTap(ray: ray)
        case .pickingReplaceFace:
            handleReplaceFaceTap(ray: ray)
        case .pickingAxisReferences:
            handleAxisReferenceTap(ray: ray)
        case .pickingPlaneReferences:
            handlePlaneReferenceTap(ray: ray)
        }
    }

    /// A finger double-tap starts a sketch (help article, "Touch and pen").
    /// A mouse or Pencil double-tap selects the whole body and, on a flat
    /// face, looks straight at it in a plane view; a construction plane gets
    /// the same view. On empty space, fit view. While sketching, double-tap
    /// selects the tapped entity's whole connected chain (spec §1.10,
    /// endpoint adjacency).
    func handleDoubleTap(ray: Ray) {
        switchingSelection { routeDoubleTap(ray: ray) }
    }

    private func routeDoubleTap(ray: Ray) {
        if isRotateAroundAxisOpen {
            handleRotateAroundAxisDoubleTap(ray: ray)
            return
        }
        if case .translating = mode {
            handleTranslateToolDoubleTap(ray: ray)
            return
        }
        if isFaceTranslateActive {
            handleTranslateToolDoubleTap(ray: ray)
            return
        }
        // A step open in its tool stays open, and so does Pattern – Linear /
        // Circular with its values: a body or a preview copy does nothing,
        // empty space fits the view.
        if bodyStepEdit != nil || isEditingOffsetFaceStep || isLinearPatternOpen || isCircularPatternOpen || isPathPatternOpen {
            let scene = scene
            if HitTester.pickBody(ray: ray, in: scene) == nil,
               !HitTester.previewIsNearest(ray: ray, in: scene) { cameraControl?.fitScene() }
            return
        }
        // Measure keeps double-taps to itself: Object Measurements takes the
        // whole body; a point pick treats it as one more tap (two corners
        // tapped quickly can land inside the double-tap window).
        if case .measuring = mode {
            if measureType == .object { handleObjectMeasureDoubleTap(ray: ray) } else { handleMeasureTap(ray: ray) }
            return
        }
        if case .sketching = mode {
            guard let sketch = activeSketch,
                  let raw = rawSketchPoint(from: ray),
                  let hit = SketchHitTester.nearestEntity(
                      to: raw, in: sketch.entities, tolerance: entityPickTolerance
                  )
            else { return }
            selectedSketchEntityIDs.formUnion(ProfileDetector.connectedEntityIDs(
                from: hit.entity.id, in: sketch.entities
            ))
            sketchSelectionPicked = true
            return
        }
        // "You can also double-tap on the rectangle."
        if case .pickingSketchPlane(let tool) = mode {
            handlePlanePick(ray: ray, tool: tool)
            return
        }
        // Extending: the whole body joins or leaves the pick.
        if handleMixedPickDoubleTap(ray: ray) { return }
        // A Pencil double-tap on a sketch line enters that sketch (no tool, the
        // camera stays) with its whole contour selected.
        if tapInput == .pencil, !selectionAdditive {
            switch mode {
            case .idle, .selected, .faceSelected, .editingPrimitive:
                let occluder = min(HitTester.pickBody(ray: ray, in: scene)?.distance ?? .infinity,
                                   imageHit(ray: ray)?.distance ?? .infinity)
                if let hit = sketchOutlineHit(ray: ray, occluderDepth: occluder) {
                    cancelTool()
                    selectedImageID = nil
                    enterSketchSelecting(hit, contour: true)
                    return
                }
            default: break
            }
        }
        // Double-tap an existing sketch (its region or its lines): edit THAT
        // sketch. Only empty plane makes a new one.
        if reopenSketchFromDoubleTap(ray: ray) { return }
        if startSketchFromFingerDoubleTap(ray: ray) { return }
        let bodyHit = HitTester.pickBody(ray: ray, in: scene)
        // Double-tap a construction plane (in front of any body): look
        // straight at it (spec §7.1, "double-tap a face = zoom to face").
        if let planeHit = PlanePicking.pick(ray: ray, tiles: constructionPlaneTiles),
           bodyHit == nil || planeHit.distance <= bodyHit!.distance + 1e-3 {
            enterPlane(planeHit.tile.plane)
            return
        }
        if let hit = bodyHit {
            cancelTool()
            selection = [hit.bodyID]
            if let body = session.document.body(with: hit.bodyID), body.primitive != nil {
                mode = .editingPrimitive(hit.bodyID)
            } else {
                mode = .selected(hit.bodyID)
            }
            // …and, with a mouse, a flat face turns the camera head-on to it,
            // from the side the user is looking at it from. A curved face
            // only selects. A Pencil double-tap only selects the body:
            // the Pencil picks, it doesn't move the view.
            if tapInput != .pencil,
               let plane = worldFacePlane(bodyID: hit.bodyID, triangleIndex: hit.triangleIndex) {
                enterPlane(plane)
            }
        } else if tapInput == .pencil {
            // A Pencil double-tap on empty space clears, like its single tap.
            cancelTool()
            selection.removeAll()
            mode = .idle
        } else {
            cameraControl?.fitScene()
        }
    }

    /// A single tap on a body selects the planar face under it.
    func selectFaceOrBody(ray: Ray) {
        let bodyHit = HitTester.pickBody(ray: ray, in: scene)

        // Multi-select chip (plan §B13, spec §8.1): additive taps toggle
        // whole bodies in and out of the selection; an empty tap keeps the
        // selection (Shift-click convention) instead of clearing it.
        if selectionAdditive {
            let hit = bodyHit ?? bodyToExtendBeside(ray: ray)
            let depth = hit?.distance ?? .infinity
            let sketchInFront = sketchOutlineHit(ray: ray, occluderDepth: depth) != nil
            let fillInFront = profileHit(ray: ray).map { $0.distance <= depth * 1.001 + 1e-2 } ?? false
            let imageInFront = imageHit(ray: ray).map { $0.distance < depth } ?? false
            if mode.holdsMixedPick, !sketchInFront, !fillInFront, !imageInFront,
               let planeHit = PlanePicking.pick(ray: ray, tiles: constructionPlaneTiles),
               let planeID = planeHit.tile.planeID,
               hit == nil || planeHit.distance < hit!.distance - 1e-3 {
                selectedPlaneID = selectedPlaneID == planeID ? nil : planeID
                return
            }
            if let hit, toggleOffsetFace(hit: hit) {
                return
            }
            if let hit {
                toggleSelection(of: hit.bodyID)
            } else {
                // Select-mode taps also gather sketch entities (spec §8.2),
                // matching what the marquee offers.
                _ = toggleSketchEntityUnderRay(ray)
            }
            return
        }

        // Plain (non-additive) taps drop any sketch-entity or plane selection
        // left over, so the highlight can't get stuck.
        selectedPlaneID = nil
        selectedSketchEntityIDs.removeAll()
        selectedSketchPoints.removeAll()
        selectedConstraintID = nil
        selectedDimensionID = nil
        editingDimension = nil

        if bodyHit == nil, case .faceSelected = mode, let context = toolContext,
           let distance = context.distance, abs(distance) > 1e-4 {
            // Spec §4.1/§18: tapping empty grid commits a nonzero face pull
            // (same rule as profile extrudes); a zero pull cancels below.
            commitTool()
            return
        }

        // Outline taps select sketch geometry; profile interiors still start
        // extrusion. Respect depth so hidden-behind-body sketches cannot steal taps.
        let imageDepth = imageHit(ray: ray)?.distance
        let occluderDepth = min(bodyHit?.distance ?? .infinity, imageDepth ?? .infinity)
        if let hit = sketchOutlineHit(ray: ray, occluderDepth: occluderDepth) {
            cancelTool()
            selection.removeAll()
            selectedImageID = nil
            enterSketchSelecting(hit, contour: false)
            return
        }

        // Fills win over coincident (or farther) body faces, so a profile
        // sketched ON a face stays tappable for extrude.
        if let fill = profileHit(ray: ray),
           bodyHit == nil || fill.distance <= bodyHit!.distance * 1.001 + 1e-2 {
            selectedImageID = nil
            startExtrude(with: fill)
            return
        }

        // Inserted images (plan §B10): nearer than any body hit → select the
        // image (gizmo + image bar). Fills stay on top so tracing sketches
        // drawn OVER an image remain extrudable.
        if let imageHit = imageHit(ray: ray),
           bodyHit == nil || imageHit.distance < bodyHit!.distance {
            cancelTool()
            selection.removeAll()
            mode = .idle
            selectedImageID = imageHit.id
            return
        }
        selectedImageID = nil

        if let planeHit = PlanePicking.pick(ray: ray, tiles: constructionPlaneTiles),
           let planeID = planeHit.tile.planeID,
           bodyHit == nil || planeHit.distance < bodyHit!.distance - 1e-3 {
            selectItemPlane(planeID)
            return
        }

        if let hit = bodyHit {
            cancelTool()
            selection = [hit.bodyID]
            guard let body = session.document.body(with: hit.bodyID) else {
                mode = .selected(hit.bodyID)
                return
            }

            // An EDGE under the finger selects the edge and offers
            // Chamfer/Fillet — adaptive tool for an edge selection
            // (observed 2026-09-13: "1 edge", length and radius readouts,
            // "Chamfer/Fillet (F)"). Here that is the blend pick with the edge
            // already chosen; the info bar reads the edge count and length.
            if tapIsNearBodyEdge(hit: hit, body: body) {
                selectTappedBodyEdge(body: body, hit: hit, ray: ray)
                return
            }

            // Offset Face (spec §4.2) — tool for a picked face. An
            // analytic body offsets any face it can pick, planar or curved:
            // the face moves along its normal, the neighbours extend or trim,
            // tangent faces come along, and there is no Boolean. Extrude is
            // one switch away in the bar. A fillet's round opens on its
            // radius (the round is re-made, still tangent) and a chamfer's
            // bevel on Offset, each selected whole; Edit Fillet / Edit
            // Chamfer in the bar reopens the feature.
            // A mesh body has no surfaces to offset and keeps the push/pull
            // below.
            if let context = offsetFaceContext(body: body, seedTriangle: hit.triangleIndex) {
                toolContext = context
                faceMoveActive = false
                faceScaleActive = false
                faceRotateActive = false
                mode = .faceSelected(body.id)
                return
            }

            // On a mesh body, a fillet's round or a chamfer's bevel reopens
            // that feature with its edges and drag handle, so its size changes
            // in place. Before the cylinder test: a fillet on a box IS a
            // cylindrical face.
            if beginBlendEditFromFace(body: body, seedTriangle: hit.triangleIndex) {
                return
            }

            // Curved side surface? A plain cylinder's wall push/pulls radially
            // (edits the diameter); other curved surfaces just select the body,
            // so a single tessellation facet can never be extruded into a tab.
            if let cyl = FaceTopology.cylindricalFace(in: body.render, seedTriangle: hit.triangleIndex) {
                if cyl.matchesWholeBody {
                    beginCylinderRadial(body: body, cylinder: cyl, hit: hit)
                } else {
                    mode = .selected(hit.bodyID) // curved but compound → whole body
                }
                return
            }

            let face = FaceTopology.planarFace(in: body.render, seedTriangle: hit.triangleIndex)
            let smooth = FaceTopology.smoothRegion(in: body.render, seedTriangle: hit.triangleIndex)

            // A CURVED smooth face (a twisted wall, a blend): `planarFace` only
            // ever returns the coplanar sliver under the finger there, because no
            // two facets of a curved surface are coplanar. Select the whole
            // smooth region instead — tapping a twisted wall should grab the
            // wall, not one of its polygons.
            if let smooth, smooth.isCurved,
               face.map({ $0.triangles.count < smooth.triangles.count }) ?? true {
                toolContext = curvedFaceContext(body: body, triangles: smooth.triangles,
                                                seedTriangle: hit.triangleIndex)
                faceMoveActive = false
                faceScaleActive = false
                faceRotateActive = false
                mode = .faceSelected(body.id)
                return
            }

            guard let face else {
                // Unrecognized region → whole body.
                mode = .selected(hit.bodyID)
                return
            }

            toolContext = faceContext(body: body, face: face)
            faceMoveActive = false // a fresh face selection shows extrude only
            faceScaleActive = false
            faceRotateActive = false
            mode = .faceSelected(body.id)
            return
        }

        // Just off a body, beside one of its edges: that edge, as if the
        // tap had landed on the body by it (half a silhouette edge's target
        // lies outside the body). The moved ray may land on a curved wall
        // (a rim seen from the side), so the face test is not asked again.
        if let beside = edgeBesideBody(ray: ray),
           let body = session.document.body(with: beside.hit.bodyID) {
            cancelTool()
            selection = [body.id]
            selectTappedBodyEdge(body: body, hit: beside.hit, ray: beside.ray)
            return
        }

        cancelTool()
        selection.removeAll()
        mode = .idle
    }

    /// The body an extending tap just off it, beside one of its edges, adds
    /// or takes away. Nil when the tap means something else there: a sketch
    /// line, a fill or an image under it, or finishing a face pull.
    func bodyToExtendBeside(ray: Ray) -> PickHit? {
        if case .faceSelected = mode, let distance = toolContext?.distance, abs(distance) > 1e-4 {
            return nil
        }
        guard imageHit(ray: ray) == nil, profileHit(ray: ray) == nil,
              sketchOutlineHit(ray: ray, occluderDepth: .infinity) == nil
        else { return nil }
        return edgeBesideBody(ray: ray)?.hit
    }

    /// A tap on (or just beside) a body edge: the blend pick armed with that
    /// edge, or the fillet it belongs to reopened.
    func selectTappedBodyEdge(body: Body, hit: PickHit, ray: Ray) {
        // The edge where a fillet meets its neighbour is that
        // fillet's: reopen it to resize (to zero removes it), as a
        // tap on its round does — not a new blend that can't build.
        if beginBlendEditFromTangentEdge(body: body, hit: hit) { return }
        beginBlend(.fillet)
        handleBlendEdgeTap(ray: ray, kind: .fillet)
        // Picked straight off the body: the first drag decides
        // between fillet and chamfer (see `blendKindOpen`), so
        // nothing is cut until then.
        if case .pickingBlendEdges = mode, !blendSelectedEdges.isEmpty {
            blendKindOpen = true
            blendValue = 0
        }
    }
}
