//
//  EditorViewModel+ViewsAndChrome.swift
//  modlr3d
//
//  Extracted from EditorViewModel.swift: Profile fills, toolbar actions, viewport events, views popover/menu, flat/plane view, display modes.
//

import Foundation
import SwiftData
import Observation
import os
import simd
import Euclid
import ImageIO

extension EditorViewModel {
    /// Seed points of the regions live features were built from.
    func featureSeeds(of sketchID: SketchID) -> [SIMD2<Double>] {
        let cc = session.changeCount
        if let index = featureSeedIndex, index.changeCount == cc {
            return index.seeds[sketchID] ?? []
        }
        var seeds: [SketchID: [SIMD2<Double>]] = [:]
        for node in session.document.features.nodes where !node.suppressed {
            for ref in node.kind.profileRefs {
                if let seed = ref.seedPoint { seeds[ref.sketchID, default: []].append(seed) }
            }
        }
        featureSeedIndex = (cc, seeds)
        return seeds[sketchID] ?? []
    }

    /// Outside the sketch, a region a feature was built from is used up: it
    /// no longer fills, and the lines that bound only used regions are not
    /// drawn, so moving the body does not uncover its old shape (a used
    /// sketch hides; the plane's other shapes stay visible).
    func fillBatches(for sketch: Sketch, excluding armed: [Profile] = []) -> [SketchFillBatch] {
        let entries = sketchFill(for: sketch).entries
        guard !armed.isEmpty else { return entries.map(\.batch) }
        return entries.compactMap { entry in
            // Profile.id is generated per detectProfiles pass: match by id within
            // the same pass, falling back to (sourceEntityIDs, area, centroid) across passes.
            let isArmed = armed.contains { profile in
                entry.id == profile.id
                    || (entry.sourceEntityIDs == profile.sourceEntityIDs
                        && abs(entry.area - profile.area) < 1e-4
                        && simd_length(entry.centroid - profile.centroid) < 1e-3)
            }
            return isArmed ? nil : entry.batch
        }
    }

    func consumedEntityIDs(of sketch: Sketch) -> Set<UUID> {
        sketchFill(for: sketch).consumed
    }

    func sketchFill(for sketch: Sketch) -> (entries: [(id: UUID, sourceEntityIDs: Set<UUID>, area: Double, centroid: SIMD2<Double>, batch: SketchFillBatch)], consumed: Set<UUID>) {
        let seeds = featureSeeds(of: sketch.id)
        if let cached = fillCache[sketch.id], cached.entities == sketch.entities,
           cached.construction == sketch.constructionEntityIDs, cached.seeds == seeds {
            return (cached.entries, cached.consumed)
        }
        let all = ProfileDetector.detectProfiles(in: sketch)
        let seeded = Set(seeds.compactMap { seed in
            all.filter { $0.contains(seed) }.min { abs($0.area) < abs($1.area) }?.id
        })
        var bounding: [UUID: Bool] = [:] // entity → bounds only used regions
        for profile in all {
            for id in profile.sourceEntityIDs {
                bounding[id] = (bounding[id] ?? true) && seeded.contains(profile.id)
            }
        }
        let consumed = Set(bounding.filter(\.value).keys)
        let profiles = all.filter { !seeded.contains($0.id) }
        var entries: [(id: UUID, sourceEntityIDs: Set<UUID>, area: Double, centroid: SIMD2<Double>, batch: SketchFillBatch)] = []
        let fillColor = SIMD4<Float>(0.36, 0.58, 0.92, 0.28)
        for profile in profiles {
            let holes = ProfileDetector.holes(of: profile, among: profiles)
            let triangles = SketchTessellator.fillTriangles(
                for: profile, holes: holes, on: sketch.plane
            )
            if !triangles.isEmpty {
                entries.append((
                    id: profile.id,
                    sourceEntityIDs: profile.sourceEntityIDs,
                    area: profile.area,
                    centroid: profile.centroid,
                    batch: SketchFillBatch(triangles: triangles, color: fillColor)
                ))
            }
        }
        fillCache[sketch.id] = (sketch.entities, sketch.constructionEntityIDs, seeds, entries, consumed)
        return (entries, consumed)
    }

    func deleteSelection() {
        if case .sketching = mode {
            // A selected constraint/dimension glyph deletes first (undoable).
            if let cid = selectedConstraintID {
                deleteConstraint(cid)
                return
            }
            if let did = selectedDimensionID {
                deleteDimension(did)
                return
            }
            guard !selectedSketchEntityIDs.isEmpty, let sketch = activeSketch else { return }
            // Phase D: deleting sketch entities changes referenced profiles —
            // the dependent-feature rebuild lands in the SAME undo step (S6).
            session.performWithSketchRebuild(
                RemoveSketchEntitiesCommand(ids: selectedSketchEntityIDs, sketch: sketch),
                sketchID: sketch.id)
            selectedSketchEntityIDs.removeAll()
            return
        }
        if let image = selectedImage {
            deleteImage(image.id)
            return
        }
        if let plane = selectedPlane {
            selectedPlaneID = nil
            deleteItem(.plane(plane.id))
            return
        }
        // Sketch entities picked with the Select tool (tap or marquee) delete
        // OUTSIDE sketch mode too — one undo step across their owning sketches.
        if !selectedSketchEntityIDs.isEmpty {
            var commands: [DocumentCommand] = []
            var touchedSketchIDs: [SketchID] = []
            for sketch in session.document.sketches {
                let ids = Set(sketch.entities.map(\.id)).intersection(selectedSketchEntityIDs)
                guard !ids.isEmpty else { continue }
                commands.append(RemoveSketchEntitiesCommand(ids: ids, sketch: sketch))
                touchedSketchIDs.append(sketch.id)
            }
            if !selection.isEmpty { cancelTransientPicks() }
            guard !commands.isEmpty || !selection.isEmpty else { return }
            // Delete + dependent-feature rebuild in ONE undo step (S6). One
            // rebuild covers every touched sketch — the replay is whole-graph.
            // The bodies go through `deleteBodies`, which records the delete
            // in the history so a later rebuild does not bring them back.
            session.deleteBodies(
                selection,
                with: commands.isEmpty ? nil
                    : commands.count == 1 ? commands[0]
                    : CompositeCommand(title: L("Delete"), commands: commands),
                sketchIDs: Set(touchedSketchIDs))
            selectedSketchEntityIDs.removeAll()
            selection.removeAll()
            cancelTool()
            mode = .idle
            return
        }
        guard !selection.isEmpty else { return }
        // Revert any transient preview first (the rotate preview mutates
        // transforms outside undo) so the delete captures clean state.
        cancelTransientPicks()
        session.deleteBodies(selection)
        selection.removeAll()
        // Clear any active extrude/face tool so its on-screen pill + pull arrow
        // disappear with the deleted body (they key off toolContext, not mode).
        cancelTool()
        mode = .idle
    }

    func undo() {
        if isPickingSymmetryAxis { cancelSymmetryAxisPick(); return }
        if isPickingSketchMirrorAxis { cancelSketchMirrorPick(); return }
        if isPickingSketchHostPlane { cancelMoveSketchToPlane(); return }
        if hasPendingRectangle { clearRectanglePlacement(); return }
        // Native three-point construction leaves drawing mode when Undo
        // changes committed history. Pending-placement cancellation above
        // remains separate and does not consume document history.
        if mode.sketchTool == .rect && rectangleType == .threePoint {
            deselectSketchTool()
        } else if mode.sketchTool == .circle && selectedCircleCenterID != nil {
            // Only the armed, freshly selected center workflow is live-proven
            // to disarm and clear on Undo. Ordinary radial/transform history
            // retains its existing selection/readout lifecycle.
            deselectSketchTool()
            selectedSketchPoints.removeAll()
            selectedSketchEntityIDs.removeAll()
            selectedDimensionID = nil
            selectedConstraintID = nil
            editingDimension = nil
        }
        cancelRotateAxisHoldingADone()
        // Behind a queued rebuild the command being undone is not yet the
        // last one: read it inside the slot, right before the undo runs.
        session.enqueueRebuild(.inline, undoes: true, then: { [weak self] in
            self?.sanitizeAfterHistoryChange()
        }) { [weak self] in
            guard let self else { return nil }
            // Direct radius Unlock while Circle is armed clears/disarms on native
            // Undo. Keep this scoped to that command, not radial drag/transform history.
            if self.mode.sketchTool == .circle,
               let removal = self.session.undoStack.undoCommands.last as? RemoveSketchDimensionCommand,
               removal.sketchID == self.activeSketch?.id, removal.dimension.kind == .radius,
               removal.dimension.refs.count == 1,
               let id = removal.dimension.refs.first?.entityID,
               self.selectedSketchEntityIDs.contains(id), let sketch = self.activeSketch,
               case .circle? = self.sketchEntity(id, in: sketch) {
                self.deselectSketchTool()
                self.clearCircleNumericSelection()
            }
            self.clearCircleNumericSelection(for: self.session.undoStack.undoCommands.last)
            self.clearLineDimensionSelection(for: self.session.undoStack.undoCommands.last)
            self.clearItemRenameSelection(for: self.session.undoStack.undoCommands.last)
            self.prepareForHistoryChange()
            self.session.undo()
            return nil
        }
    }

    /// A Done waits for Rotate around Axis to close, and an undo or redo
    /// waits for the Done: close the tool now, not in the undo's turn.
    private func cancelRotateAxisHoldingADone() {
        if (rotateAxisState != nil || rotateAroundAxisState != nil), session.isRebuildPending { cancelRotateAxis() }
    }

    func redo() {
        cancelRotateAxisHoldingADone()
        session.enqueueRebuild(.inline, then: { [weak self] in
            self?.sanitizeAfterHistoryChange()
        }) { [weak self] in
            guard let self else { return nil }
            self.clearCircleNumericSelection(for: self.session.undoStack.redoCommands.last)
            self.clearLineDimensionSelection(for: self.session.undoStack.redoCommands.last)
            self.clearItemRenameSelection(for: self.session.undoStack.redoCommands.last)
            self.prepareForHistoryChange()
            self.session.redo()
            return nil
        }
    }

    func clearItemRenameSelection(for command: DocumentCommand?) {
        guard let rename = command as? RenameItemCommand,
              let item = rename.item else { return }
        if case .sketch = item {
            // Native model-mode sketch-name history drops its item selection.
            // Active sketch/tool history retains its existing semantics.
            if case .idle = mode {
                itemSelectedSketchID = nil
                selectedSketchEntityIDs.removeAll()
                selectedSketchPoints.removeAll()
            }
            return
        }
        guard case .body = item else { return }
        // Native body-name history deselects; do not change active tool history.
        switch mode {
        case .selected, .editingPrimitive, .idle:
            // A size still being typed is dropped: committed here, it would be
            // the step this Undo takes back, and would empty Redo.
            loadPrimitiveDraft()
            selection.removeAll()
            mode = .idle
        default:
            break
        }
    }

    func clearLineDimensionSelection(for command: DocumentCommand?) {
        guard let change = command as? SetLineDimensionKindCommand,
              change.sketchID == activeSketch?.id else { return }
        selectedSketchEntityIDs.removeAll()
        selectedSketchPoints.removeAll()
        selectedDimensionID = nil
        selectedConstraintID = nil
        editingDimension = nil
    }

    /// The paired disarmed-circle numeric workflow clears its rim/readout on
    /// commit and history. Do not apply this to free radial drags or transforms.
    func clearCircleNumericSelection(for command: DocumentCommand?) {
        guard mode.isSketching, mode.sketchTool == nil,
              let sketch = activeSketch, let command else { return }
        func affectsSelectedCircle(_ command: DocumentCommand) -> Bool {
            if let group = command as? CompositeCommand {
                return group.commands.contains(where: affectsSelectedCircle)
            }
            let dimension: SketchDimension
            let sketchID: SketchID
            if let add = command as? AddSketchDimensionCommand {
                dimension = add.dimension; sketchID = add.sketchID
            } else if let update = command as? UpdateSketchDimensionCommand {
                dimension = update.after; sketchID = update.sketchID
            } else { return false }
            guard sketchID == sketch.id, dimension.refs.count == 1,
                  dimension.kind == .radius || dimension.kind == .diameter,
                  let id = dimension.refs.first?.entityID,
                  selectedSketchEntityIDs.contains(id) || selectedSketchPoints.contains(where: { $0.entityID == id }),
                  case .circle? = sketchEntity(id, in: sketch) else { return false }
            return true
        }
        if affectsSelectedCircle(command) { clearCircleNumericSelection() }
    }

    func clearCircleNumericSelection() {
        selectedSketchEntityIDs.removeAll()
        selectedSketchPoints.removeAll()
        selectedDimensionID = nil
        selectedConstraintID = nil
        retainedCircleCenterReadoutID = nil
        editingDimension = nil
    }

    /// MUST run BEFORE any history mutation (undo/redo/rollback). An armed
    /// rotate-axis tool has applied its preview to the document via
    /// `session.preview` (outside the undo stack) and holds `before`
    /// transforms captured against the CURRENT document. Restoring that
    /// baseline now — while the document still matches it — cleanly reverts
    /// the preview; restoring it AFTER the history change would silently
    /// re-apply pre-change transforms the undo/rollback just removed
    /// (2026-08-25 review, finding C3).
    ///
    /// A step being edited in its tool holds geometry from before the
    /// change, and its old values (a variable's among them), so it closes
    /// with nothing changed. An Apply has read what it needs before this.
    func prepareForHistoryChange() {
        if toolContext?.stepEdit != nil { cancelTool() }
        cancelBodyStepEdit()
        if blendEditingFeature != nil || shellEditingFeature != nil || deleteFaceEditingFeature != nil {
            resetBlendState()
            resetShellState()
            resetDeleteFaceState()
            selection = []
        }
        settleFacePreviewJobs()
        cancelSymmetryAxisPick()
        retainedCircleCenterReadoutID = nil
        if selectedSketchPoints.count == 1,
           let point = selectedSketchPoints.first, point.role == .center,
           let sketch = activeSketch, sketch.rotatedRectangleEdges[point.entityID] != nil,
           sketch.rectangleSizingAnchors[point.entityID] == nil {
            selectedSketchPoints.removeAll()
            selectedSketchEntityIDs.removeAll()
            selectedDimensionID = nil
            selectedConstraintID = nil
            editingDimension = nil
        }
        // Direct migrated-corner history clears the endpoint/readouts in
        // native, just as explicit transform history clears its selection.
        if selectedMigratedRectangleCornerEdges != nil {
            selectedSketchPoints.removeAll()
            selectedDimensionID = nil
            selectedConstraintID = nil
            editingDimension = nil
        }
        clearRectanglePlacement()
        if case .rotatingAroundAxis = mode { cancelRotateAxis() }
        if case .pickingBlendEdges = mode {
            blendSelectedEdges = []
            blendSelectionBRepID = nil
            blendPreview = nil
        }
    }

    /// A drag, or Rotate around Axis, is changing the document live: with a
    /// step it amends per move, or a preview over a baseline it will put back.
    /// A handle's drag ends with its sketch, and the opacity slider's with its
    /// image, even if a lift is missed.
    var isDraggingDocument: Bool {
        guard !isClosing else { return false }
        return moveBefore != nil || modelSketchMove != nil || rotateAxisState != nil || rotateAroundAxisState != nil
            || faceMoveSession != nil || faceScaleSession != nil || faceRotateSession != nil
            || sketchEntityDrag?.pushed == true || sketchGizmoDrag?.pushed == true
            || (mode.isSketching && (rectangleEdgeDrag?.pushed == true || sketchRadialDrag?.pushed == true))
            || (imageInteractionPerformed && selectedImageID == imageInteractionBaseline?.id)
    }

    /// Invoked by `DocumentSession.onWillUndoOrRedo` right before `undo()` /
    /// `redo()` rolls back `document`, so any open drag/preview restores its
    /// baseline and clears its in-flight state cleanly.
    func cancelActiveDragsForHistoryChange() {
        dragCopy = nil
        if let before = moveBefore {
            moveBefore = nil
            moveRotationPivot = nil
            moveGizmoBasis = nil
            moveDragDelta = nil
            session.preview { document in
                for (id, original) in before {
                    if let index = document.bodyIndex(of: id) {
                        document.bodies[index].transform = original
                    }
                }
            }
        }
        if let move = modelSketchMove {
            modelSketchMove = nil
            restoreModelSketchBaselines(move.baselines)
            modelSketchSplitIdentities.removeAll()
        }
        var faceRestores: [(BodyID, Body)] = []
        if let s = faceMoveSession {
            faceMoveSession = nil
            faceMoveLastDelta = .zero
            faceRestores.append((s.bodyID, s.source))
        }
        if let s = faceScaleSession {
            faceScaleSession = nil
            faceScaleLastFactor = 1
            faceRestores.append((s.bodyID, s.source))
        }
        if let s = faceRotateSession {
            faceRotateSession = nil
            faceRotateLastAngle = 0
            faceRestores.append((s.bodyID, s.source))
        }
        if !faceRestores.isEmpty {
            session.preview { document in
                for (bodyID, source) in faceRestores {
                    if let index = document.bodyIndex(of: bodyID) {
                        document.bodies[index] = source.keepingAppearance(of: document.bodies[index])
                    }
                }
            }
        }
        endRotationOrbit()
        sketchEntityDrag = nil
        sketchGizmoDrag = nil
        rectangleEdgeDrag = nil
        sketchRadialDrag = nil
        imageInteractionBaseline = nil
        imageInteractionPerformed = false
    }

    func sanitizeAfterHistoryChange() {
        // The selected History row goes with its node (deleted, undone away),
        // never merely because its step was edited.
        if let id = historySelection, session.document.features.node(id) == nil { historySelection = nil }
        // Face/tool contexts reference geometry that may have changed.
        cancelTool()
        // A blend/shell/offset/axis pick references geometry that may have changed.
        resetBlendState()
        resetShellState()
        resetDeleteFaceState()
        resetReplaceFaceState()
        resetSketchOffsetState()
        resetAxisState()
        resetPlaneState()
        clearSplinePlacement()
        axisEntryPart = nil
        cancelAngleEntry()
        scaleEntryActive = false
        // Pending sketch state may reference entities that no longer exist.
        clearChain()
        sketchEntityDrag = nil
        sketchGizmoDrag = nil
        selectedSplinePoints = []
        let liveEntityIDs = Set(session.document.sketches.flatMap { $0.entities.map(\.id) })
        selectedSketchEntityIDs = selectedSketchEntityIDs.intersection(liveEntityIDs)
        selectedSketchPoints = selectedSketchPoints.filter { liveEntityIDs.contains($0.entityID) }
        // A selected constraint/dimension may have been undone away.
        let liveConstraintIDs = Set(session.document.sketches.flatMap { $0.constraints.map(\.id) })
        let liveDimensionIDs = Set(session.document.sketches.flatMap { $0.dimensions.map(\.id) })
        if let cid = selectedConstraintID, !liveConstraintIDs.contains(cid) { selectedConstraintID = nil }
        if let did = selectedDimensionID, !liveDimensionIDs.contains(did) { selectedDimensionID = nil }
        // Selection/mode may reference bodies that no longer exist.
        let liveIDs = Set(session.document.bodies.map(\.id))
        selection = selection.intersection(liveIDs)
        // The selected image (and any pending drag baseline) may be undone away.
        imageInteractionBaseline = nil
        imageInteractionPerformed = false
        if let imageID = selectedImageID, session.document.imageIndex(of: imageID) == nil {
            selectedImageID = nil
        }
        if let planeID = selectedPlaneID, !session.document.planes.contains(where: { $0.id == planeID }) {
            selectedPlaneID = nil
        }
        // Isolation over undone-away bodies would blank the scene — drop the
        // dead ids, and the whole override once nothing is left isolated.
        if let isolated = isolatedBodyIDs {
            let alive = isolated.intersection(liveIDs)
            isolatedBodyIDs = alive.isEmpty ? nil : alive
        }
        // The armed boolean's picks can be bodies only its edited step reads.
        pruneBooleanTool()
        switch mode {
        case .editingPrimitive(let id) where !liveIDs.contains(id),
             .selected(let id) where !liveIDs.contains(id),
             .pickingSplitCutter(let id) where !liveIDs.contains(id),
             .pickingImprintSketch(let id) where !liveIDs.contains(id):
            mode = .idle
        case .sketching(let id, _)
            where !session.document.sketches.contains(where: { $0.id == id }):
            mode = .idle
        case .patterning:
            // The pattern source (body or sketch) may have been undone away.
            let valid: Bool
            if patternState?.linear != nil {
                pruneLinearPattern(live: liveIDs)
                valid = true
            } else if patternState?.circular != nil {
                pruneCircularPattern(live: liveIDs)
                valid = true
            } else if patternState?.path != nil {
                prunePathPattern(live: liveIDs)
                valid = true
            } else if let bodyID = patternState?.bodyID {
                valid = liveIDs.contains(bodyID)
            } else if let sketchID = patternState?.sketchID {
                valid = session.document.sketches.contains { $0.id == sketchID }
            } else {
                valid = false
            }
            if !valid {
                patternState = nil
                mode = .idle
            }
        case .rotatingAroundAxis:
            // Unreachable from undo/redo/rollback (prepareForHistoryChange
            // cancelled the tool BEFORE the change). Defensive only: drop the
            // state WITHOUT writing the baseline back — post-change it is
            // stale, and re-applying it would corrupt the document (C3).
            rotateAxisState = nil
            clearRotateAroundAxisState()
            mode = .idle
        case .translating:
            pruneTranslateTool(live: liveIDs)
        case .faceSelected where isFaceTranslateActive:
            pruneTranslateTool(live: liveIDs)
        case .aligning:
            cancelAlign()
        default:
            break
        }
    }

    func handle(_ event: ViewportEvent) {
        switch event {
        case .tap(let ray):
            if tapHitsNothing(ray) { emptyCanvasTapCount &+= 1 }
            handleTap(ray: ray)
        case .doubleTap(let ray):
            handleDoubleTap(ray: ray)
        }
    }

    func fitView() {
        cameraControl?.fitScene()
    }

    func tapHitsNothing(_ ray: Ray) -> Bool {
        if HitTester.pickBody(ray: ray, in: scene) != nil { return false }
        if profileHit(ray: ray) != nil { return false }
        if sketchOutlineHit(ray: ray, occluderDepth: .infinity) != nil { return false }
        if let sketch = activeSketch, let raw = rawSketchPoint(from: ray) {
            if sketchGeometryHit(at: raw, in: sketch) { return false }
            if !ProfileDetector.profiles(at: raw, in: sketch).isEmpty { return false }
        }
        return true
    }

    func applyStandardView(_ view: StandardView) {
        // A named view that is
        // not the active sketch's head-on view or its underside ends the
        // sketch — Front, Right and the oblique home view all did; Top and
        // Bottom on a ground sketch did not, and free rotation never does.
        // Without this the sketch stayed open edge-on, where taps place
        // nothing. Free orbit keeps the sketch and offers Normal to Sketch.
        if case .sketching = mode, let plane = activeSketch?.plane,
           !view.isHeadOn(to: plane) {
            finishSketch()
        }
        // Outside a sketch a named view also defines the sketch plane (§2.3).
        if let eye = SketchPlaneNavigation.eyeDirection(of: view) {
            enterStandardPlaneView(facing: eye)
        } else {
            endPlaneView()
        }
        cameraControl?.animateToStandardView(view)
    }

    func setOrthographic(_ enabled: Bool) {
        if enabled {
            if fieldOfViewDegrees >= 1 { lastPerspectiveFOV = fieldOfViewDegrees }
            orthographicEnabled = true
            fieldOfViewDegrees = 0
            cameraControl?.setFieldOfView(degrees: 0)
        } else {
            let restored = lastPerspectiveFOV >= 1 ? lastPerspectiveFOV : 40
            orthographicEnabled = false
            fieldOfViewDegrees = restored
            cameraControl?.setFieldOfView(degrees: restored)
        }
    }

    func setFieldOfView(_ degrees: Double) {
        let clamped = min(max(degrees, 0), 100)
        if clamped >= 1 { lastPerspectiveFOV = clamped }
        fieldOfViewDegrees = clamped
        orthographicEnabled = clamped < 1
        cameraControl?.setFieldOfView(degrees: clamped)
    }

    /// View ▸ Rotate View ▸ Left/Right/Up/Down by 15° or 45°.
    func rotateView(yaw: Double = 0, pitch: Double = 0) {
        cameraControl?.rotateView(yawDegrees: yaw, pitchDegrees: pitch)
    }

    /// View ▸ Nearest Ortho View: square up to the closest of the six views.
    func nearestOrthoView() {
        if case .sketching = mode { finishSketch() }
        endPlaneView()
        cameraControl?.animateToNearestOrthoView()
    }

    /// A cube face or named view: that origin plane becomes the sketch plane
    /// and the view flattens. Nothing is cut; the view names a direction.
    func enterStandardPlaneView(facing eye: SIMD3<Double>) {
        guard !mode.isSketching else { return }
        guard let plane = SketchPlaneNavigation.originPlane(facing: eye) else {
            endPlaneView()
            return
        }
        workPlane = plane
        // The cube and Views are ways to define the plane Sketch is asking for.
        if case .pickingSketchPlane(let tool) = mode {
            beginSketch(on: plane, tool: tool)
            return
        }
        beginPlaneView(plane, standard: true, cut: false)
    }

    /// A double-clicked face or construction plane becomes the sketch plane.
    func enterPlane(_ plane: SketchPlane) {
        workPlane = plane
        beginPlaneView(plane, standard: false, cut: AppSettings.shared.sketchHidesFront)
        cameraControl?.moveCameraHeadOn(to: plane)
    }

    /// A double-tap on the orientation cube: back to the home view, with the
    /// grid on its default plane. An open sketch ends, as any
    /// named view that is not head-on to it does.
    func resetToDefaultView() {
        if case .sketching = mode, let plane = activeSketch?.plane,
           !StandardView.isometric.isHeadOn(to: plane) {
            finishSketch()
        }
        endPlaneView()
        workPlane = nil
        cameraControl?.animateToStandardView(.isometric)
    }

    /// Views ▸ Reset View & Grid: the home view, with the grid back on the
    /// ground and no sketch plane defined.
    func resetViewAndGrid() {
        if mode.isSketching { finishSketch() }
        endPlaneView()
        gridPosition = .xy
        cameraControl?.animateToStandardView(.isometric)
    }

    func toggleLockGridSize() {
        lockedGridSpacing = lockedGridSpacing == nil ? cameraControl?.currentGridSpacing : nil
    }

    /// A dragged length, in whole (absolute) multiples of the tool step
    /// (`dragStepMM`, `GridScale.toolStep`). Typed values are not snapped.
    /// Settings ▸ Snapping ▸ Grid off leaves the drag continuous.
    func gridSnappedLength(_ raw: Double) -> Double {
        guard AppSettings.shared.snapToGrid else { return raw }
        return GridScale.snap(raw, step: dragStepMM)
    }

    /// A gizmo move, in whole grid steps along each gizmo axis.
    func gridSnappedMoveDelta(_ delta: SIMD3<Float>) -> SIMD3<Float> {
        guard AppSettings.shared.snapToGrid else { return delta }
        let step = dragStepMM
        let local = SIMD3<Double>(gizmoBasis.local(delta))
        let snapped = SIMD3<Float>(Float(GridScale.snap(local.x, step: step)),
                                   Float(GridScale.snap(local.y, step: step)),
                                   Float(GridScale.snap(local.z, step: step)))
        return gizmoBasis.world(snapped)
    }

    /// Lock the grid at a given size (the grid-size button's menu), mm.
    func lockGridSize(_ spacingMM: Double) {
        lockedGridSpacing = spacingMM
    }

    /// Let the grid follow the zoom again.
    func unlockGridSize() {
        lockedGridSpacing = nil
    }

    /// The viewport reports the camera's angle off the open sketch's plane.
    func sketchCameraMoved(offAxisDegrees: Double) {
        guard let plane = activeSketch?.plane else { return }
        var next = sketchFlat
        next.cameraMoved(offAxisDegrees: offAxisDegrees, leaveDegrees: Self.lookAtSketchThresholdDegrees)
        guard next != sketchFlat else { return }
        let flatChanged = next.isFlat != sketchFlat.isFlat
        sketchFlat = next
        guard flatChanged else { return }
        // Landing again may be from the other side: cut toward this eye.
        if next.isFlat, sketchKeptNormal != nil {
            sketchKeptNormal = Self.keptSide(of: plane, eye: cameraControl?.cameraEyePosition)
        }
        if let before = orthographicBeforeSketch {
            let wanted = next.isFlat || before
            if wanted != orthographicEnabled { setOrthographic(wanted) }
        }
    }

    func sketchViewChanged() {
        // A sketch takes over from a plane view (it restores the projection
        // first, so leaving the sketch later goes back to the user's own).
        if activeSketch != nil, planeView != nil { endPlaneView() }
        guard let plane = activeSketch?.plane else {
            sketchKeptNormal = nil
            if let before = orthographicBeforeSketch {
                orthographicBeforeSketch = nil
                if before != orthographicEnabled { setOrthographic(before) }
            }
            return
        }
        let settings = AppSettings.shared
        // Entering flies head-on into the flat view; an orbit
        // leaves it for good and only Normal to Sketch brings it back.
        // Entered where the camera already is (a sketch-line tap seen from
        // 3D, a Pencil drag): that exact view is kept until Normal to Sketch.
        sketchFlat = sketchEntryKeepsCamera ? .keepingView : .init(relands: false)
        if settings.flatSketchView {
            if orthographicBeforeSketch == nil { orthographicBeforeSketch = orthographicEnabled }
            if sketchFlat.isFlat, !orthographicEnabled { setOrthographic(true) }
        }
        sketchKeptNormal = settings.sketchHidesFront
            ? Self.keptSide(of: plane, eye: cameraControl?.cameraEyePosition)
            : nil
    }

    /// Enter a plane view. `standard` for the cube's standard views, which
    /// name a direction, not a place (never cut). A face view always faces
    /// the camera's side of the plane, cut or not.
    func beginPlaneView(_ plane: SketchPlane, standard: Bool, cut: Bool) {
        if planeView != nil { endPlaneView() }
        guard !mode.isSketching else { return }   // a sketch has its own flat view
        let before = orthographicEnabled
        if !orthographicEnabled { setOrthographic(true) }
        let side = standard ? nil : Self.keptSide(of: plane, eye: cameraControl?.cameraEyePosition)
        planeView = PlaneView(
            plane: plane,
            isStandard: standard,
            keep: cut ? side : nil,
            orthographicBefore: before,
            facing: side.map { -$0 } ?? simd_normalize(plane.normal))
    }

    func spinPlaneView(clockwise: Bool) {
        guard canSpinPlaneView else { return }
        cameraControl?.spinView(degrees: clockwise ? -90 : 90)
    }

    func endPlaneView() {
        guard let view = planeView else { return }
        planeView = nil
        if view.orthographicBefore != orthographicEnabled { setOrthographic(view.orthographicBefore) }
    }

    /// The viewport reports the camera's angle off the plane view's normal
    /// as it moves: head-on settles the view, turning away ends it.
    func planeViewCameraMoved(offAxisDegrees: Double) {
        guard var view = planeView else { return }
        let tracked = view.tracker
        view.tracker.cameraMoved(offAxisDegrees: offAxisDegrees, leaveDegrees: Self.lookAtSketchThresholdDegrees)
        guard view.tracker != tracked else { return }
        if view.tracker.isFlat { planeView = view } else { endPlaneView() }
    }

    /// The unit normal of `plane` pointing away from `eye` — the side a
    /// "hide what's in front" cut keeps. nil without a camera.
    nonisolated static func keptSide(of plane: SketchPlane, eye: SIMD3<Double>?) -> SIMD3<Double>? {
        guard let eye else { return nil }
        let n = simd_normalize(plane.normal)
        return simd_dot(n, eye - plane.origin) >= 0 ? -n : n
    }

    /// The cut plane for the flat sketch view: just in front of the sketch,
    /// so faces lying ON the sketch plane (a sketch on a face) stay drawn.
    /// nil when no body reaches past the sketch plane into the kept side —
    /// sketching on the ground under a part must not erase the part.
    nonisolated static func sketchCut(
        plane: SketchPlane, keep: SIMD3<Double>,
        sceneBounds: (min: SIMD3<Float>, max: SIMD3<Float>)?
    ) -> (point: SIMD3<Double>, keep: SIMD3<Double>)? {
        guard let bounds = sceneBounds else { return nil }
        let lo = SIMD3<Double>(bounds.min), hi = SIMD3<Double>(bounds.max)
        var reach = -Double.infinity
        for i in 0..<8 {
            let corner = SIMD3(i & 1 == 0 ? lo.x : hi.x,
                               i & 2 == 0 ? lo.y : hi.y,
                               i & 4 == 0 ? lo.z : hi.z)
            reach = max(reach, simd_dot(corner - plane.origin, keep))
        }
        guard reach > 0.01 else { return nil }
        return (plane.origin - keep * 0.01, keep)
    }

    /// Re-aim the camera head-on at the active sketch plane.
    func lookAtSketch() {
        guard let plane = activeSketch?.plane else { return }
        if !sketchFlat.isFlat {
            sketchFlat.requestFlat()
            if orthographicBeforeSketch != nil, !orthographicEnabled { setOrthographic(true) }
            // The camera flies head-on on the side it is on now: cut the
            // model on that side, not the side the sketch was opened from.
            if sketchKeptNormal != nil {
                sketchKeptNormal = Self.keptSide(of: plane, eye: cameraControl?.cameraEyePosition)
            }
        }
        cameraControl?.moveCameraHeadOn(to: plane)
    }
}
