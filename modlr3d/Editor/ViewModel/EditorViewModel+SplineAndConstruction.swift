//
//  EditorViewModel+SplineAndConstruction.swift
//  modlr3d
//
//  Extracted from EditorViewModel.swift: Spline design editing, construction axes and planes.
//

import Foundation
import SwiftData
import Observation
import os
import simd
import Euclid
import ImageIO

extension EditorViewModel {
    /// Idle tap on a selected spline's design point: toggle its pick.
    func handleModelSplinePointTap(ray: Ray) -> Bool {
        guard let sketch = modelSplineEditSketch, let raw = rawPoint(from: ray, on: sketch.plane)
        else { return false }
        return selectSplineDesignPoint(at: raw, in: sketch)
    }

    /// Press on a selected spline's design point or knob outside sketch
    /// mode: drag it (and the other picked points) like in sketch mode.
    /// Read-only: would a drag at `ray` grab a selected spline's design
    /// point outside sketch mode? (The press-and-hold gate asks.)
    func modelSplineDesignHit(ray: Ray) -> Bool {
        guard !mode.isSketching, let sketch = modelSplineEditSketch,
              let raw = rawPoint(from: ray, on: sketch.plane) else { return false }
        return splineDesignControl(at: raw, in: sketch) != nil
            && splineExtensionTarget(at: raw, in: sketch) == nil
    }

    func beginModelSplineDesignDrag(ray: Ray) -> Bool {
        guard !mode.isSketching, let sketch = modelSplineEditSketch,
              let raw = rawPoint(from: ray, on: sketch.plane) else { return false }
        return beginSplineDesignDrag(at: raw, in: sketch)
    }

    func updateModelSplineDesignDrag(ray: Ray) {
        guard !mode.isSketching, var drag = sketchEntityDrag,
              let design = drag.splineDesign, let control = drag.control,
              let sketch = session.document.sketches.first(where: { $0.id == drag.sketchID }),
              let raw = rawPoint(from: ray, on: sketch.plane) else { return }
        updateSplineDesignDrag(&drag, design: design, control: control, raw: raw, sketch: sketch)
    }

    func endModelSplineDesignDrag() {
        guard !mode.isSketching, let drag = sketchEntityDrag else { return }
        sketchEntityDrag = nil
        activeGuides = []
        guard drag.pushed else { return }
        session.finishLiveSketchRebuild(sketchID: drag.sketchID) { [weak self] in
            self?.session.save()
        }
    }

    /// The selected `.rect` corner, in sketch coordinates.
    func selectedRectangleCornerPoint(in sketch: Sketch) -> SIMD2<Double>? {
        guard let pick = selectedRectangleCorner,
              selectedSketchEntityIDs.isEmpty, selectedSketchPoints.isEmpty,
              case let .rect(_, lo, hi)? = sketchEntity(pick.id, in: sketch) else { return nil }
        return [lo, SIMD2(hi.x, lo.y), hi, SIMD2(lo.x, hi.y)][pick.index]
    }

    /// A Pen drag with the Diagonal / Center Rectangle armed that starts on
    /// what is explicitly selected — a picked edge, corner or centre — edits
    /// it instead of drawing a new rectangle.
    func strokeStartsOnPickedRectanglePart(_ raw: SIMD2<Double>, in sketch: Sketch) -> Bool {
        if let corner = selectedRectangleCornerPoint(in: sketch) {
            return simd_distance(corner, raw) <= controlPointTolerance
        }
        if let pick = selectedAxisRectangleEdge, selectedSketchEntityIDs == [pick.id],
           let entity = sketchEntity(pick.id, in: sketch),
           let edge = RectangleConstruction.axisEdge(entity, index: pick.index) {
            return SketchHitTester.nearestEntity(
                to: raw, in: [.line(id: pick.id, a: edge.a, b: edge.b)], tolerance: entityPickTolerance) != nil
        }
        if let point = selectedSketchPoints.first, selectedSketchPoints.count == 1,
           let local = localPoint(.init(entityID: point.entityID, role: point.role), in: sketch) {
            return simd_distance(local, raw) <= controlPointTolerance
        }
        if !selectedSketchEntityIDs.isEmpty,
           let hit = SketchHitTester.nearestEntity(to: raw, in: sketch.entities, tolerance: entityPickTolerance) {
            return selectedSketchEntityIDs.contains(hit.entity.id)
        }
        return false
    }

    /// The shape-drawing tools. With one armed, a tap on existing geometry
    /// selects it (the user's pick wins over placing a point).
    nonisolated static func isShapeDrawingTool(_ tool: SketchTool?) -> Bool {
        switch tool {
        case .line?, .spline?, .rect?, .circle?, .arc?, .ellipse?, .polygon?: true
        default: false
        }
    }

    /// Is there sketch geometry (a point, centre, corner or curve) under `raw`?
    func sketchGeometryHit(at raw: SIMD2<Double>, in sketch: Sketch) -> Bool {
        migratedRectangleCenter(at: raw, in: sketch) != nil
            || SketchHitTester.nearestControlPoint(to: raw, in: sketch.entities,
                                                   tolerance: controlPointTolerance) != nil
            || SketchHitTester.nearestEntity(to: raw, in: sketch.entities,
                                             tolerance: entityPickTolerance) != nil
    }

    func updateRectangleEdgeDrag(delta: Double) {
        if rectangleEdgeDrag == nil, let pick = selectedAxisRectangleEdge,
           let sketch = activeSketch, let edge = sketch.entities.first(where: { $0.id == pick.id }),
           let geometry = rectangleHandleGeometry {
            rectangleEdgeDrag = .init(sketch: sketch, edge: edge, oppositeID: edge.id,
                                      axisEdge: pick.index, normal: geometry.normal)
        }
        if rectangleEdgeDrag == nil {
            guard let sketch = activeSketch, let edge = selectedRectangleEdge,
                  case let .line(_, a, b) = edge,
                  let loop = RectangleConstruction.dimensionEdges(containing: edge.id, in: sketch),
                  let index = loop.firstIndex(of: edge.id),
                  let opposite = sketch.entities.first(where: { $0.id == loop[(index + 2) % 4] }),
                  case let .line(_, c, d) = opposite else { return }
            var normal = simd_normalize(SIMD2(-(b - a).y, (b - a).x))
            if simd_dot((a + b - c - d) / 2, normal) < 0 { normal = -normal }
            rectangleEdgeDrag = .init(sketch: sketch, edge: edge, oppositeID: opposite.id, normal: normal)
        }
        guard var drag = rectangleEdgeDrag else { return }
        let targets = SketchTransform.translate(entities: [drag.edge], by: drag.normal * delta)
        let outcome: [SketchEntity]?
        if let edge = drag.axisEdge {
            outcome = SketchSolverBridge.solveAxisRectangleEdge(drag.sketch, id: drag.edge.id, edge: edge, delta: delta)
        } else {
            outcome = SketchSolverBridge.solveLineTransform(drag.sketch, targets: targets,
                preservingLineID: drag.oppositeID)
        }
        guard let solved = outcome else {
            if !drag.showedBlockedNotice {
                showNotice(L("Locked or constrained sketch parts can't be moved."))
                drag.showedBlockedNotice = true; rectangleEdgeDrag = drag
            }
            return
        }
        if solved == drag.sketch.entities, abs(delta) > 1e-6, !drag.showedBlockedNotice {
            showNotice(L("Locked or constrained sketch parts can't be moved."))
            drag.showedBlockedNotice = true
        }
        if solved != drag.sketch.entities || drag.pushed {
            let command = UpdateSketchEntitiesCommand(sketchID: drag.sketch.id,
                before: drag.sketch.entities, after: solved)
            if drag.pushed { session.amend(command) }
            else { session.perform(command); drag.pushed = true }
        }
        rectangleEdgeDrag = drag
    }

    func endRectangleEdgeDrag() {
        if let drag = rectangleEdgeDrag, drag.pushed {
            session.rebuildForSketchChange(drag.sketch.id) { [weak self] in
                self?.session.save()
            }
        }
        rectangleEdgeDrag = nil
    }

    func updateRadialRadiusDrag(delta: Double) {
        if sketchRadialDrag == nil {
            guard let sketch = activeSketch, let entity = selectedSingleRadialEntity else { return }
            let radius: Double
            switch entity {
            case let .arc(_, _, r, _, _), let .circle(_, _, r): radius = r
            default: return
            }
            editingDimension = nil
            sketchRadialDrag = .init(sketch: sketch, entityID: entity.id, radius: radius)
        }
        guard var drag = sketchRadialDrag else { return }
        guard let entities = SketchRadialDrag.solve(drag.sketch, entityID: drag.entityID,
                  radius: max(1e-3 + 1e-8, drag.radius + delta)) else {
            if !drag.showedBlockedNotice, abs(delta) > 1e-6 {
                showNotice(L("Locked or constrained sketch parts can't be moved."))
                drag.showedBlockedNotice = true
                sketchRadialDrag = drag
            }
            return
        }
        guard entities != drag.sketch.entities || drag.pushed else { return }
        let command = UpdateSketchEntitiesCommand(sketchID: drag.sketch.id,
            before: drag.sketch.entities, after: entities)
        if drag.pushed { session.amend(command) }
        else { session.perform(command); drag.pushed = true }
        sketchRadialDrag = drag
    }

    func endRadialRadiusDrag() {
        if let drag = sketchRadialDrag, drag.pushed {
            session.rebuildForSketchChange(drag.sketch.id) { [weak self] in
                self?.session.save()
            }
        }
        sketchRadialDrag = nil
    }

    nonisolated static func entityCenter(_ entity: SketchEntity) -> SIMD2<Double> {
        switch entity {
        case let .line(_, a, b): (a + b) / 2
        case let .rect(_, lo, hi): (lo + hi) / 2
        case let .circle(_, center, _), let .arc(_, center, _, _, _),
             let .ellipse(_, center, _, _, _), let .polygon(_, center, _, _, _):
            center
        case let .spline(_, points, _):
            points.isEmpty
                ? .zero
                : points.reduce(SIMD2<Double>.zero, +) / Double(points.count)
        }
    }

    /// A drag that starts on an already-selected entity while 2+ entities
    /// are selected rigidly translates the whole selection (one undo step,
    /// solver-aware). Anything else falls through to the single-entity drag.
    func beginSketchSelectionMove(at raw: SIMD2<Double>) -> Bool {
        guard case .sketching(let sketchID, _) = mode,
              selectedSketchEntityIDs.count >= 2,
              let sketch = activeSketch else { return false }
        let hit = SketchHitTester.nearestControlPoint(
            to: raw, in: sketch.entities, tolerance: controlPointTolerance)?.entity
            ?? SketchHitTester.nearestEntity(
                to: raw, in: sketch.entities, tolerance: entityPickTolerance)?.entity
        guard let hit, selectedSketchEntityIDs.contains(hit.id) else { return false }
        let entities = sketch.entities.filter { selectedSketchEntityIDs.contains($0.id) }
        guard entities.count >= 2 else { return false }
        let sum = entities.reduce(SIMD2<Double>.zero) { $0 + Self.entityCenter($1) }
        sketchGizmoDrag = SketchGizmoDrag(
            kind: .move, sketchID: sketchID, originals: entities,
            baselineSketch: sketch, pivot: sum / Double(entities.count), grabPoint: raw)
        sketchStrokeStart = nil
        pendingEntity = nil
        return true
    }

    func updateSketchGizmoDrag(raw: SIMD2<Double>, quantize: Bool = true) {
        guard var drag = sketchGizmoDrag else { return }
        let after: [SketchEntity]
        switch drag.kind {
        case .move:
            // Grid-capture each axis, like single-entity translates.
            var delta = raw - drag.grabPoint
            let snapped = SIMD2(
                GridScale.snap(delta.x, step: gridSpacingMM),
                GridScale.snap(delta.y, step: gridSpacingMM)
            )
            if quantize, AppSettings.shared.snapToGrid, abs(delta.x - snapped.x) < gridCaptureWindow { delta.x = snapped.x }
            if quantize, AppSettings.shared.snapToGrid, abs(delta.y - snapped.y) < gridCaptureWindow { delta.y = snapped.y }
            after = SketchTransform.translate(entities: drag.originals, by: delta)
        case .rotate:
            // 5° steps while dragging (matches the body rings).
            let anchorAngle = atan2(
                drag.grabPoint.y - drag.pivot.y, drag.grabPoint.x - drag.pivot.x
            )
            let currentAngle = atan2(raw.y - drag.pivot.y, raw.x - drag.pivot.x)
            let rawDegrees = (currentAngle - anchorAngle) * 180 / .pi
            let degrees = quantize && !drag.directRectangleCorner ? (rawDegrees / 5).rounded() * 5 : rawDegrees
            after = SketchTransform.rotate(
                entities: drag.originals, about: drag.pivot, angle: degrees * .pi / 180
            )
        }
        // Rects were pre-decomposed, so the mapping is always one-to-one.
        guard after.count == drag.originals.count else { return }
        if drag.originals.allSatisfy({
            switch $0 { case .line, .circle, .arc: return true; default: return false }
        }) {
            guard let solved = SketchSolverBridge.solvePointTransform(drag.baselineSketch, targets: after)
            else {
                showNotice(L("Locked or constrained sketch parts can't be moved."))
                return
            }
            if solved == drag.baselineSketch.entities, after != drag.originals,
               !drag.showedBlockedNotice {
                showNotice(L("Locked or constrained sketch parts can't be moved."))
                drag.showedBlockedNotice = true
                sketchGizmoDrag = drag
            }
            guard solved != (drag.undoEntities ?? drag.baselineSketch.entities) || drag.pushed else { return }
            let command: DocumentCommand
            if let before = drag.replacementBefore {
                var migrated = drag.baselineSketch
                migrated.entities = solved
                command = ReplaceSketchGeometryCommand(title: L("Rotate"), before: before, after: migrated)
            } else {
                command = UpdateSketchEntitiesCommand(sketchID: drag.sketchID,
                    before: drag.undoEntities ?? drag.baselineSketch.entities, after: solved)
            }
            if drag.pushed { session.amend(command) }
            else {
                session.perform(command)
                drag.pushed = true
                if drag.replacementBefore != nil { selectedSketchEntityIDs = Set(drag.originals.map(\.id)) }
                sketchGizmoDrag = drag
            }
            return
        }
        guard after != drag.originals || drag.pushed else { return }
        let updates: [DocumentCommand] = zip(drag.originals, after).map {
            UpdateSketchEntityCommand(sketchID: drag.sketchID, before: $0.0, after: $0.1)
        }
        let command: DocumentCommand = updates.count == 1
            ? updates[0]
            : CompositeCommand(
                title: drag.kind == .move ? L("Move") : L("Rotate"), commands: updates
            )
        if drag.pushed {
            session.amend(command)
        } else {
            session.perform(command)
            drag.pushed = true
            sketchGizmoDrag = drag
        }
    }

    /// Tap while sketching: Trim cuts the span under the tap; Offset picks the
    /// entities to offset; other tools toggle entity selection, or finalize/
    /// clear pending state on empty space.
    func handleSketchTap(ray: Ray, tool: SketchTool?) {
        if isPickingSketchHostPlane {
            completeMoveSketchToPlane(ray: ray)
            return
        }
        if isPickingSketchMirrorAxis {
            // Any line in the sketch, construction lines included; a miss
            // keeps waiting (Cancel on the prompt, or Undo, leaves).
            if let raw = rawSketchPoint(from: ray), let sketch = activeSketch,
               let hit = SketchHitTester.nearestEntity(to: raw, in: sketch.entities.filter {
                   if case .line = $0 { return true }; return false
               }, tolerance: entityPickTolerance) {
                completeSketchMirrorPick(axis: hit.entity.id)
            }
            return
        }
        if isPickingSymmetryAxis {
            if let raw = rawSketchPoint(from: ray), let sketch = activeSketch,
               let hit = SketchHitTester.nearestEntity(to: raw, in: sketch.entities.filter {
                   if case .line = $0 { return true }; return false
               }, tolerance: entityPickTolerance) {
                completeSymmetryAxisPick(hit.entity.id)
            }
            return
        }
        // Native click-away accepts the value; the same tap must not also
        // place a point or trim geometry underneath the editor.
        if editingDimension != nil {
            finishDimensionEditOnClickAway()
            return
        }
        if let raw = rawSketchPoint(from: ray), let sketch = activeSketch,
           selectSplineDesignPoint(at: raw, in: sketch) {
            return
        }
        if !selectedSplinePoints.isEmpty { selectedSplinePoints = [] }
        // Seen in 3D, a tap inside one of this sketch's filled regions (off
        // every line and point, nothing part-drawn) leaves the sketch and
        // arms Extrude on that region, as the same tap does outside it.
        if sketchRegionsShown, tool == nil || Self.isShapeDrawingTool(tool),
           !sketchTapPlacementPending, splinePreviewPoints.isEmpty,
           let sketch = activeSketch, let raw = rawSketchPoint(from: ray),
           !sketchGeometryHit(at: raw, in: sketch),
           let fill = profileHit(ray: ray), fill.sketchID == sketch.id {
            finishSketch()
            selectedImageID = nil
            startExtrude(with: fill)
            return
        }
        // A drawing tool armed and nothing part-placed: a tap on existing
        // geometry SELECTS it (shape, edge, corner or centre) — the user's
        // pick has priority over starting a new shape there.
        if Self.isShapeDrawingTool(tool), !sketchTapPlacementPending,
           let sketch = activeSketch, let raw = rawSketchPoint(from: ray),
           sketchGeometryHit(at: raw, in: sketch) {
            selectSketchGeometryTap(at: raw, in: sketch)
            return
        }
        // …and a tap inside a closed shape (off every line and point) picks
        // the whole shape.
        if Self.isShapeDrawingTool(tool), !sketchTapPlacementPending,
           let sketch = activeSketch, let raw = rawSketchPoint(from: ray),
           toggleSketchRegionSelection(at: raw, in: sketch) {
            return
        }
        if tool == .rect {
            handleRectangleTap(ray: ray)
            return
        }
        if Self.isCenterDrawnTool(tool) {
            handleCenterShapeTap(ray: ray)
            return
        }
        if tool == .spline {
            handleSplineTap()
            return
        }
        if tool == .trim {
            performTrim(ray: ray)
            return
        }
        if tool == .offset {
            // A tap that hits no entity ends the action, like an empty-grid
            // tap completes Extrude: a non-zero previewed offset commits,
            // then the tool is deselected (nothing picked: just deselected).
            if !handleSketchOffsetTap(ray: ray) {
                // A tap on the arrow itself is not a tap away.
                if let raw = rawSketchPoint(from: ray), let handle = sketchOffsetHandle,
                   SketchOffsetHandle.hitDistance(
                       from: raw, placement: handle, distance: sketchOffsetDistance,
                       worldPerPoint: worldPerPoint) <= sketchOffsetHandleTolerance {
                    return
                }
                if canCommitSketchOffset, abs(sketchOffsetDistance) > 1e-9 {
                    commitSketchOffset()
                }
                deselectSketchTool()
            }
            return
        }
        if tool == .text {
            clearChain()
            // Tap-to-place (spec §1.12): the tapped point anchors the text
            // dialog's glyph baseline.
            if let point = sketchPoint(from: ray) {
                textPlacement = point
            }
            return
        }
        if tool == .project {
            clearChain()
            projectTappedBody(ray: ray)
            return
        }
        if pendingSymbolID != nil {
            // Insert Symbol armed (plan §B16): the tap stamps an instance.
            clearChain()
            placePendingSymbol(ray: ray)
            return
        }
        // Drawing tools draw by drag only: a tap never places a point, an
        // anchor or the first step of a shape. It only selects (above) or
        // clears the selection (below).
        clearChain() // a tap ends line chaining (other tools)
        guard let sketch = activeSketch, let raw = rawSketchPoint(from: ray) else { return }
        if !selectSketchGeometryTap(at: raw, in: sketch) {
            // Inside a closed shape: toggle the whole shape.
            if toggleSketchRegionSelection(at: raw, in: sketch) { return }
            // Other sketches' entities aren't pickable here; hitting one is
            // not an empty tap, so the current picks stay.
            if otherSketchEntityUnder(ray: ray) { return }
            // Empty tap: clear the current sketch selection.
            selectedSketchEntityIDs.removeAll()
            selectedSketchPoints.removeAll()
            selectedRectangleCorner = nil
        }
    }

    /// Toggle-select the sketch point or entity under `raw` (the constraint /
    /// dimension pick, plan §C3). A tap near a model point (endpoint/center)
    /// selects that POINT; the tight point tolerance means the body of a
    /// line/curve still selects the whole entity. Returns true when something
    /// was hit, false on an empty tap so the caller can decide what an empty
    /// tap means (clear the selection, or extend a line chain).
    @discardableResult
    func selectSketchGeometryTap(
        at raw: SIMD2<Double>, in sketch: Sketch
    ) -> Bool {
        lastSketchGeometryTap = SketchHitTester.nearestEntity(
            to: raw, in: sketch.entities, tolerance: entityPickTolerance)
            .map { (entityID: $0.entity.id, sketchID: sketch.id, time: Date()) }
        editingDimension = nil
        // Tapping geometry clears any constraint/dimension glyph selection.
        selectedConstraintID = nil
        selectedDimensionID = nil
        sketchSelectionPicked = true
        let previousCorner = selectedRectangleCorner
        selectedRectangleCorner = nil
        // A `.rect` corner: select THAT corner (orange), so it can be dragged.
        if let control = SketchHitTester.nearestControlPoint(
            to: raw, in: sketch.entities, tolerance: controlPointTolerance),
           case .rect = control.entity, case let .rectCorner(index) = control.kind {
            let same = previousCorner.map { $0.id == control.entity.id && $0.index == index } ?? false
            selectedSketchEntityIDs.removeAll()
            selectedSketchPoints.removeAll()
            selectedAxisRectangleEdge = nil
            selectedRectangleCorner = same ? nil : (control.entity.id, index)
            return true
        }
        if let (id, _) = migratedRectangleCenter(at: raw, in: sketch) {
            let point = SketchPointSelection(entityID: id, role: .center)
            let wasSelected = selectedSketchPoints == [point]
            selectedSketchEntityIDs = []
            selectedSketchPoints = wasSelected ? [] : [point]
            return true
        }
        if let control = SketchHitTester.nearestControlPoint(
            to: raw, in: sketch.entities, tolerance: controlPointTolerance),
           control.kind == .center, case .rect = control.entity {
            let point = SketchPointSelection(entityID: control.entity.id, role: .center)
            let wasSelected = selectedSketchPoints == [point]
            selectedSketchEntityIDs.removeAll()
            selectedAxisRectangleEdge = nil
            selectedSketchPoints = wasSelected ? [] : [point]
            return true
        }
        if let pt = SketchHitTester.nearestPoint(
            to: raw, in: sketch.entities, tolerance: controlPointTolerance,
            preservingLineInterior: true
        ) {
            let sel = SketchPointSelection(entityID: pt.entityID, role: pt.role)
            if selectedSketchPoints.contains(sel) {
                selectedSketchPoints.remove(sel)
            } else {
                selectedSketchPoints.insert(sel)
            }
            return true
        }
        if let hit = SketchHitTester.nearestEntity(
            to: raw, in: sketch.entities, tolerance: entityPickTolerance
        ) {
            if case .rect = hit.entity,
               let index = RectangleConstruction.nearestAxisEdge(hit.entity, to: raw) {
                selectedSketchPoints.remove(SketchPointSelection(entityID: hit.entity.id, role: .center))
                if selectedSketchEntityIDs.contains(hit.entity.id),
                   selectedAxisRectangleEdge?.id == hit.entity.id,
                   selectedAxisRectangleEdge?.index == index {
                    selectedSketchEntityIDs.remove(hit.entity.id)
                } else {
                    selectedSketchEntityIDs.insert(hit.entity.id)
                    selectedAxisRectangleEdge = (hit.entity.id, index)
                }
            } else if selectedSketchEntityIDs.contains(hit.entity.id) {
                selectedSketchEntityIDs.remove(hit.entity.id)
            } else {
                selectedSketchEntityIDs.insert(hit.entity.id)
            }
            return true
        }
        return false
    }

    /// Tap inside a closed region of the active sketch (off its lines and
    /// points): add every boundary entity of the region to the selection, or
    /// remove them all when they were already selected. The ray was already
    /// intersected with the sketch plane, so any camera angle works.
    @discardableResult
    func toggleSketchRegionSelection(at raw: SIMD2<Double>, in sketch: Sketch) -> Bool {
        guard let profile = ProfileDetector.profiles(at: raw, in: sketch).first,
              !profile.sourceEntityIDs.isEmpty else { return false }
        let ids = profile.sourceEntityIDs
        editingDimension = nil
        selectedConstraintID = nil
        selectedDimensionID = nil
        selectedRectangleCorner = nil
        sketchSelectionPicked = true
        if ids.isSubset(of: selectedSketchEntityIDs) {
            selectedSketchEntityIDs.subtract(ids)
        } else {
            selectedSketchEntityIDs.formUnion(ids)
        }
        return true
    }

    /// True when the ray lands on an entity of a visible sketch other than
    /// the one being edited.
    func otherSketchEntityUnder(ray: Ray) -> Bool {
        guard case .sketching(let active, _) = mode else { return false }
        let others = session.document.sketches.filter { $0.id != active }
        // A line hidden behind a solid or an image doesn't count.
        let occluder = min(HitTester.pickBody(ray: ray, in: scene)?.distance ?? .infinity,
                           imageHit(ray: ray)?.distance ?? .infinity)
        return SketchHitTester.nearestEntity(
            along: ray, in: others, tolerance: modelSketchPickTolerance,
            maximumDepth: occluder) != nil
    }

    /// The sketch and entity whose outline is under the ray, not hidden
    /// behind `occluderDepth`.
    func sketchOutlineHit(
        ray: Ray, occluderDepth: Float
    ) -> (sketchID: SketchID, entityID: UUID)? {
        // Lines of used-up regions are not drawn, so they can't be tapped.
        let pickable = session.document.sketches.map { sketch -> Sketch in
            let consumed = consumedEntityIDs(of: sketch)
            guard !consumed.isEmpty else { return sketch }
            var visible = sketch
            visible.entities.removeAll { consumed.contains($0.id) }
            return visible
        }
        guard let hit = SketchHitTester.nearestEntity(
            along: ray, in: pickable,
            tolerance: modelSketchPickTolerance, maximumDepth: occluderDepth
        ), let owner = session.document.sketches.first(where: { sketch in
            sketch.entities.contains { $0.id == hit.entity.id }
        }) else { return nil }
        return (owner.id, hit.entity.id)
    }

    /// Body mode: enter the sketch owning the tapped outline with no tool
    /// armed and the camera where it is, selecting the entity (or, for a
    /// Pencil double-tap, its whole connected contour).
    func enterSketchSelecting(
        _ hit: (sketchID: SketchID, entityID: UUID), contour: Bool
    ) {
        openItemSketch(hit.sketchID, moveCamera: false)
        guard let sketch = activeSketch else { return }
        selectedSketchEntityIDs = contour
            ? ProfileDetector.connectedEntityIDs(from: hit.entityID, in: sketch.entities)
            : [hit.entityID]
        sketchSelectionPicked = true
    }

    /// Trim (spec §1.14): delete the tapped span between the entity's nearest
    /// intersections with the other entities.
    func performTrim(ray: Ray) {
        guard case .sketching(let sketchID, _) = mode,
              let sketch = activeSketch,
              let raw = rawSketchPoint(from: ray),
              let hit = SketchHitTester.nearestEntity(
                  to: raw, in: sketch.entities, tolerance: entityPickTolerance
              ),
              let fragments = SketchTrimmer.trim(entity: hit.entity, at: raw, in: sketch),
              let index = sketch.entities.firstIndex(where: { $0.id == hit.entity.id })
        else { return }
        selectedSketchEntityIDs.remove(hit.entity.id)
        // Phase D: trimming edits sketch geometry — the dependent-feature
        // rebuild lands in the SAME undo step (S6). The sketch-aware init
        // re-anchors constraints/dimensions onto the surviving fragments and
        // drops what can't transfer (R2-2) — say so when it does, since a
        // silently vanished dimension reads as data loss.
        let command = TrimCommand(
            sketch: sketch, index: index, removed: hit.entity, fragments: fragments)
        session.performWithSketchRebuild(command, sketchID: sketchID)
        let droppedCount = command.droppedConstraints.count + command.droppedDimensions.count
        if droppedCount > 0 {
            showNotice(droppedCount == 1
                ? L("1 constraint on the trimmed span was removed")
                : L("\(droppedCount) constraints on the trimmed span were removed"))
        }
    }

    func beginAxisTool(_ construction: AxisConstruction = .automatic) {
        cancelTransientPicks()
        axisConstruction = construction
        axisPicks = []
        pendingAxisPreview = nil
        axisLength = Self.defaultAxisLength(for: session.document)
        mode = .pickingAxisReferences
    }

    func cancelAxisTool() {
        resetAxisState()
        if case .pickingAxisReferences = mode { mode = .idle }
    }

    /// State only — never writes `selection` (gotcha 7).
    func resetAxisState() {
        axisPicks = []
        pendingAxisPreview = nil
    }

    /// Scale the default display length to the model so the axis is visible on
    /// a 3 mm part and not absurd on a 3 m one.
    static func defaultAxisLength(for document: DesignDocument) -> Double {
        var extent = 0.0
        for body in document.bodies {
            extent = max(extent, Self.worldBounds(of: body).size.length)
        }
        return extent > 1e-6 ? extent * 1.5 : 100
    }

    /// Tap while Add Axis is armed: pick an edge or a face off the tapped body.
    func handleAxisReferenceTap(ray: Ray) {
        if axisConstruction != .automatic {
            handleExplicitAxisTap(ray: ray)
            return
        }
        guard let hit = HitTester.pickBody(ray: ray, in: scene),
              let body = session.document.body(with: hit.bodyID)
        else { return }
        let matrix = body.transform.matrixFloat
        func world(_ p: SIMD3<Double>) -> SIMD3<Double> {
            let w = matrix * SIMD4(SIMD3<Float>(p), 1)
            return SIMD3(Double(w.x), Double(w.y), Double(w.z))
        }
        func worldDirection(_ d: SIMD3<Double>) -> SIMD3<Double> {
            // A direction is not a point: translation must not apply.
            let w = matrix * SIMD4(SIMD3<Float>(d), 0)
            return SIMD3(Double(w.x), Double(w.y), Double(w.z))
        }

        // An edge near the tap wins over the face behind it: "Along Edge" is
        // only reachable by aiming at an edge, whereas a face can always be hit
        // in its middle.
        if let edge = nearestStraightEdge(on: body, worldHit: hit.worldPoint) {
            appendAxisPick(.edge(
                start: world(SIMD3<Double>(edge.start)),
                end: world(SIMD3<Double>(edge.end))))
            return
        }

        // A round face gives its own fitted axis, so it wins outright.
        if let cylinder = FaceTopology.cylindricalFace(
            in: body.render, seedTriangle: hit.triangleIndex
        ) {
            appendAxisPick(.cylindrical(
                origin: world(cylinder.axisPoint),
                direction: worldDirection(cylinder.axisDir),
                length: max(cylinder.height, 1e-6)
            ))
            return
        }
        if let face = FaceTopology.planarFace(
            in: body.render, seedTriangle: hit.triangleIndex
        ) {
            appendAxisPick(.planarFace(
                origin: world(face.origin),
                normal: worldDirection(SIMD3<Double>(face.normal))
            ))
            return
        }
        errorMessage = L("Tap a flat face, a round face, or an edge to define an axis.")
    }

    /// A tap under an explicit Construct ▸ Axis entry: read the tap as the one
    /// kind of reference that construction asks for, and say so when it isn't.
    func handleExplicitAxisTap(ray: Ray) {
        switch axisConstruction {
        case .automatic:
            return
        case .twoPoints:
            guard case let .point(p)? = constructionPick(.point, ray: ray) else { return }
            appendAxisPick(.point(p))
        case .twoPlanes:
            guard case let .face(origin, normal)? = constructionPick(.face, ray: ray) else {
                showNotice(L("Tap a flat face or a construction plane"))
                return
            }
            appendAxisPick(.planarFace(origin: origin, normal: normal))
        case .alongEdge:
            guard case let .edge(start, end, _)? = constructionPick(.edge, ray: ray) else {
                showNotice(L("Tap a straight edge"))
                return
            }
            appendAxisPick(.edge(start: start, end: end))
        case .perpendicularToFaceAtPoint:
            guard case let .face(origin, normal)? = constructionPick(.face, ray: ray) else {
                showNotice(L("Tap a flat face or a construction plane"))
                return
            }
            // A notable point under the finger (a corner, a sketch point)
            // places the axis exactly; otherwise it goes where the tap landed.
            let at = nearestNotablePoint(to: ray).map { p -> SIMD3<Double> in
                // Keep it on the face's plane so the axis starts on the face.
                let n = simd_normalize(normal)
                return p - n * simd_dot(p - origin, n)
            } ?? origin
            appendAxisPick(.planarFace(origin: at, normal: normal))
        case .cylinder:
            guard let hit = HitTester.pickBody(ray: ray, in: scene),
                  let body = session.document.body(with: hit.bodyID),
                  let cylinder = FaceTopology.cylindricalFace(
                      in: body.render, seedTriangle: hit.triangleIndex)
            else {
                showNotice(L("Tap a round face — a cylinder or cone"))
                return
            }
            let matrix = body.transform.matrixFloat
            let p = matrix * SIMD4(SIMD3<Float>(cylinder.axisPoint), 1)
            let d = matrix * SIMD4(SIMD3<Float>(cylinder.axisDir), 0)
            appendAxisPick(.cylindrical(
                origin: SIMD3(Double(p.x), Double(p.y), Double(p.z)),
                direction: SIMD3(Double(d.x), Double(d.y), Double(d.z)),
                length: max(cylinder.height, 1e-6)))
        }
    }

    /// The straight edge near a tap on `body`, in the body's LOCAL space, or
    /// nil when the tap is out in the middle of a face.
    ///
    /// Two filters matter here, and they are the whole reason this is not just
    /// `edges.min(by: distance)` the way Chamfer/Fillet does it:
    ///
    /// * **Proximity.** Blend only ever wants an edge, so it takes the nearest
    ///   one unconditionally. This tool has to choose between the edge and the
    ///   face behind it, so an edge has to be genuinely near the tap — within a
    ///   band scaled to the body, so the same gesture works at any model size.
    /// * **Straightness.** A tessellated rim is dozens of short segments, and
    ///   one segment of a circle is a meaningless axis. `smoothChain` is the
    ///   honest test: a straight edge is its own chain, a curved one is not.
    func nearestStraightEdge(
        on body: Body, worldHit: SIMD3<Float>
    ) -> SelectableEdge? {
        let inverse = simd_inverse(body.transform.matrixFloat)
        let local4 = inverse * SIMD4(worldHit, 1)
        let localPoint = SIMD3<Float>(local4.x, local4.y, local4.z)

        let aabb = body.render.localAABB
        let diagonal = Double(simd_length(aabb.max - aabb.min))
        guard diagonal > 1e-9 else { return nil }
        let tolerance = Float(diagonal * Self.axisEdgePickFraction)

        let edges = EdgeTopology.selectableEdges(from: body.render)
        guard let nearest = edges.min(by: {
            Self.pointSegmentDistance(localPoint, $0.start, $0.end)
                < Self.pointSegmentDistance(localPoint, $1.start, $1.end)
        }) else { return nil }
        guard Self.pointSegmentDistance(localPoint, nearest.start, nearest.end) <= tolerance
        else { return nil }
        guard EdgeTopology.smoothChain(containing: nearest, in: edges).count == 1
        else { return nil }
        return nearest
    }

    /// Picks are capped at two: every construction the tool derives needs one
    /// reference or two, so a third tap starts over rather than silently
    /// ignoring the user.
    func appendAxisPick(_ pick: AxisPick) {
        if axisPicks.contains(pick) {
            axisPicks.removeAll { $0 == pick }
        } else if axisPicks.count >= axisConstruction.pickCount {
            axisPicks = [pick]
        } else {
            axisPicks.append(pick)
        }
        recomputeAxisPreview()
    }

    func recomputeAxisPreview() {
        pendingAxisPreview = Self.deriveAxis(
            from: axisPicks, construction: axisConstruction, length: axisLength)
    }

    /// Pure derivation, so it is unit-testable without an `EditorViewModel`
    /// (gotcha 1: an in-process `ModelContainer` crashes XCTest).
    nonisolated static func deriveAxis(
        from picks: [AxisPick], construction: AxisConstruction = .automatic, length: Double
    ) -> ConstructionAxis? {
        func sized(_ axis: ConstructionAxis?) -> ConstructionAxis? {
            guard var axis else { return nil }
            axis.length = length
            return axis
        }
        if construction == .twoPoints {
            guard picks.count == 2, case let .point(a) = picks[0], case let .point(b) = picks[1]
            else { return nil }
            // Centred on the two points, like Along Edge, so it straddles them.
            return sized(ConstructionAxisKit.alongEdge(start: a, end: b))
        }
        guard picks.count == construction.pickCount || construction == .automatic else { return nil }
        switch picks.count {
        case 1:
            switch picks[0] {
            case let .edge(start, end):
                return sized(ConstructionAxisKit.alongEdge(start: start, end: end))
            case let .planarFace(origin, normal):
                return sized(ConstructionAxisKit.perpendicular(toFaceNormal: normal, at: origin))
            case let .cylindrical(origin, direction, _):
                return sized(ConstructionAxis(origin: origin, direction: direction))
            case .point:
                return nil
            }
        case 2:
            guard case let .planarFace(originA, normalA) = picks[0],
                  case let .planarFace(originB, normalB) = picks[1]
            else { return nil }
            return sized(ConstructionAxisKit.intersection(
                planeAOrigin: originA, planeANormal: normalA,
                planeBOrigin: originB, planeBNormal: normalB
            ))
        default:
            return nil
        }
    }

    func commitAxis() {
        guard case .pickingAxisReferences = mode, var axis = pendingAxisPreview else { return }
        axis.name = L("Axis \(session.document.axes.count + 1)")
        session.perform(AddConstructionAxisCommand(
            axis: axis,
            title: axisConstruction == .automatic ? L("Add Axis") : axisConstruction.title))
        resetAxisState()
        mode = .idle
    }

    /// Dashed world segments for a drawn axis — dashed so a construction axis
    /// never reads as model geometry.
    nonisolated static func axisSegments(_ axis: ConstructionAxis) -> [SIMD3<Float>] {
        let (start, end) = axis.endpoints
        let dashes = 24
        var out: [SIMD3<Float>] = []
        for i in stride(from: 0, to: dashes, by: 2) {
            let t0 = Double(i) / Double(dashes)
            let t1 = Double(i + 1) / Double(dashes)
            out.append(SIMD3<Float>(simd_mix(start, end, SIMD3(repeating: t0))))
            out.append(SIMD3<Float>(simd_mix(start, end, SIMD3(repeating: t1))))
        }
        return out
    }

    func beginPlaneTool(_ construction: PlaneConstruction) {
        // A face already selected seeds a face-first construction, the
        // manual's "select, then choose the tool" route. A curved region has
        // no plane to offer, and an open offset step's face is where it was
        // before the step.
        var seed: ConstructionPick?
        var seedReference: PlaneOffsetReference?
        if construction.slots.first == .face, case .faceSelected = mode, let context = toolContext,
           context.stepEdit == nil, !context.curvedRegion, let bodyID = context.sourceBody,
           let body = session.document.body(with: bodyID) {
            let reference = Self.bodyFaceReference(context: context, body: body)
            seed = .face(origin: reference.origin, normal: reference.normal)
            seedReference = reference
        }
        cancelTool()
        cancelTransientPicks()
        planeConstruction = construction
        planePicks = seed.map { [$0] } ?? []
        planeOffsetReference = construction == .offset ? seedReference : nil
        // Whichever tool's pill was open: its field must not carry over.
        editingExtrudeArrow = false
        planeOffsetDragAnchor = nil
        planeOffsetDragStart = nil
        planeOffsetDistance = Self.defaultPlaneOffset(gridSpacingMM: cameraControl != nil ? gridSpacingMM : nil)
        planeDisplaySize = Self.defaultAxisLength(for: session.document) / 1.5 * 0.8
        if planeDisplaySize < 1e-6 || session.document.bodies.isEmpty { planeDisplaySize = 80 }
        selection.removeAll()
        mode = .pickingPlaneReferences
        recomputePlanePreview()
    }

    /// Offset Plane opens a few grid steps off its reference, never at 0:
    /// five grid spacings with a viewport, 10 mm without one.
    nonisolated static func defaultPlaneOffset(gridSpacingMM: Double?) -> Double {
        guard let grid = gridSpacingMM, grid > 0, grid.isFinite else { return 10 }
        return grid * 5
    }

    func cancelPlaneTool() {
        resetPlaneState()
        if case .pickingPlaneReferences = mode { mode = .idle }
    }

    /// Start the picks over without leaving the tool.
    func clearPlanePicks() {
        planePicks = []
        planeOffsetReference = nil
        endPlaneArrowEdit()
        recomputePlanePreview()
    }

    /// Call before deleting or hiding `items`: Offset Plane lets go of a
    /// reference among them and asks for another, rather than offsetting
    /// from something no longer there.
    func dropPlaneOffsetReference(among items: some Sequence<DocumentItemKey>) {
        let key: DocumentItemKey
        switch planeOffsetReference?.source {
        case .constructionPlane(let id): key = .plane(id)
        case .bodyFace(let id, _, _): key = .body(id)
        case .originPlane, nil: return
        }
        if items.contains(key) { clearPlanePicks() }
    }

    /// State only — never writes `selection` (gotcha 7).
    func resetPlaneState() {
        planePicks = []
        planeOffsetReference = nil
        planeOffsetDragAnchor = nil
        planeOffsetDragStart = nil
        pendingPlanePreview = nil
        endPlaneArrowEdit()
    }

    /// The on-arrow pill is shared with the other tools: only the plane
    /// tool's own edit is dropped here.
    func endPlaneArrowEdit() {
        if case .pickingPlaneReferences = mode { editingExtrudeArrow = false }
    }

    func handlePlaneReferenceTap(ray: Ray) {
        // Every slot filled: a further tap starts a fresh set when it lands
        // on something the first slot takes; a miss changes nothing (the
        // same rule as Add Axis, without losing the plane on a stray tap).
        let full = planeNextSlot == nil
        guard let kind = full ? planeConstruction.slots.first : planeNextSlot else { return }
        var reference: PlaneOffsetReference?
        let pick: ConstructionPick?
        if planeConstruction == .offset, kind == .face {
            // Anchored on the reference itself, not on the tapped point.
            reference = faceReferenceHit(ray: ray)?.reference
            pick = reference.map { .face(origin: $0.origin, normal: $0.normal) }
        } else {
            pick = constructionPick(kind, ray: ray)
        }
        guard let pick else {
            switch kind {
            // A hint, not an alert: a near miss is part of picking.
            case .point: showNotice(L("Tap a corner, a sketch point, or a surface"))
            // The origin planes count too, so the prompt's own words.
            case .face: showNotice(kind.prompt)
            case .edge: showNotice(L("Tap a straight edge"))
            case .curve: showNotice(L("Tap an edge or a curve on a body"))
            }
            return
        }
        if full {
            planePicks = []
            endPlaneArrowEdit()
        }
        // A new reference keeps the distance already chosen.
        planeOffsetReference = reference
        planePicks.append(pick)
        if case let .curve(points, at) = pick {
            planeCurveFraction = ConstructionPlaneKit.fraction(of: at, along: points)
        }
        recomputePlanePreview()
    }

    func recomputePlanePreview() {
        guard let plane = ConstructionPlaneKit.derive(
            planeConstruction, picks: planePicks,
            offset: planeOffsetDistance, degrees: planeAngleDegrees,
            curveFraction: planeCurveFraction
        ) else {
            pendingPlanePreview = nil
            return
        }
        let size = planeConstruction == .offset
            ? (planeOffsetReference?.size ?? planeDisplaySize) : planeDisplaySize
        pendingPlanePreview = ConstructionPlane(plane: plane, size: size)
    }

    func commitPlane() {
        guard case .pickingPlaneReferences = mode, canCommitPlane,
              let plane = pendingPlanePreview else { return }
        session.perform(AddConstructionPlaneCommand(plane: plane, title: planeConstruction.title))
        resetPlaneState()
        mode = .idle
        session.save()
    }

    // MARK: Offset Plane reference, arrow and drag

    /// The face or plane under a tap, with the tapped world point: the
    /// nearest origin tile or construction plane that no body hides, else
    /// the body's flat face. The plane tool draws the origin tiles over the
    /// model (as for a sketch plane), so there no body hides them; the axis
    /// tool doesn't draw them. Never a free point or the grid.
    func faceReferenceHit(ray: Ray) -> (reference: PlaneOffsetReference, tapped: SIMD3<Double>)? {
        func double(_ p: SIMD3<Float>) -> SIMD3<Double> { SIMD3(Double(p.x), Double(p.y), Double(p.z)) }
        let bodyHit = HitTester.pickBody(ray: ray, in: scene)
        func hidden(_ distance: Float) -> Bool { bodyHit.map { distance > $0.distance + 1e-3 } ?? false }
        let tilesOnTop = mode == .pickingPlaneReferences
        let originHit = PlanePicking.pick(ray: ray, tiles: worldPlaneTiles)
            .flatMap { tilesOnTop || !hidden($0.distance) ? $0 : nil }
        let planeHit = PlanePicking.pick(ray: ray, tiles: constructionPlaneTiles)
            .flatMap { hidden($0.distance) ? nil : $0 }
        if let origin = originHit, planeHit == nil || origin.distance < planeHit!.distance {
            // `localMax` is the tile's outer edge, resolved on screen: twice
            // it spans the tile's own reach about the origin. The model's
            // extent only counts when there is one; the fixed size of an
            // empty design would bury the other tiles.
            let span = 2 * origin.tile.localMax.x
            let size = session.document.bodies.isEmpty ? span : max(planeDisplaySize, span)
            return (PlaneOffsetReference(
                origin: .zero, normal: simd_normalize(origin.tile.plane.normal),
                size: size, source: .originPlane),
                double(ray.point(at: origin.distance)))
        }
        if let planeHit, let id = planeHit.tile.planeID,
           let plane = session.document.planes.first(where: { $0.id == id }) {
            return (PlaneOffsetReference(
                origin: plane.plane.origin, normal: simd_normalize(plane.plane.normal),
                size: plane.size, source: .constructionPlane(id)),
                double(ray.point(at: planeHit.distance)))
        }
        guard let bodyHit, let body = session.document.body(with: bodyHit.bodyID),
              worldFacePlane(bodyID: bodyHit.bodyID, triangleIndex: bodyHit.triangleIndex) != nil,
              let face = FaceTopology.planarFace(in: body.render, seedTriangle: bodyHit.triangleIndex)
        else { return nil }
        let reference = Self.bodyFaceReference(context: faceContext(body: body, face: face), body: body)
        return (reference, double(bodyHit.worldPoint))
    }

    /// A body face as an offset reference: centred on its outline's
    /// centroid, normal outward, drawn 2.5 times the outline's radius.
    static func bodyFaceReference(context: ToolContext, body: Body) -> PlaneOffsetReference {
        let centroid = context.profile.centroid
        var radius = 1.0
        for p in context.profile.loop {
            radius = max(radius, simd_length(p - centroid))
        }
        return PlaneOffsetReference(
            origin: context.plane.toWorld(centroid), normal: simd_normalize(context.plane.normal),
            size: radius * 2.5,
            source: .bodyFace(body.id, triangles: context.faceTriangles, meshRevision: body.meshRevision))
    }

    /// Offset Plane's pull arrow: from its reference along the normal to
    /// the distance. Nil until a reference is picked.
    var planeOffsetArrowState: PullArrowState? {
        guard case .pickingPlaneReferences = mode, planeConstruction == .offset,
              let reference = planeOffsetReference else { return nil }
        let n = reference.normal
        let tip = reference.origin + n * planeOffsetDistance
        return PullArrowState(
            origin: SIMD3<Float>(tip),
            direction: SIMD3<Float>(n),
            base: SIMD3<Float>(reference.origin))
    }

    func beginPlaneOffsetDrag(ray: Ray) -> Bool {
        guard let reference = planeOffsetReference, planeOffsetArrowState != nil else { return false }
        planeOffsetDragAnchor = Self.pullDragAnchor(origin: reference.origin, direction: reference.normal, ray: ray)
        planeOffsetDragStart = planeOffsetDistance
        return true
    }

    /// `screenDeltaWorld` as for `updateToolDrag`: the head-on fallback.
    /// Signed and free to cross zero; whole grid steps.
    func updatePlaneOffsetDrag(ray: Ray, screenDeltaWorld: Double) {
        guard let start = planeOffsetDragStart, let reference = planeOffsetReference else { return }
        guard let raw = Self.pullDragValue(
            start: start, anchor: planeOffsetDragAnchor, origin: reference.origin,
            direction: reference.normal, ray: ray, screenDeltaWorld: screenDeltaWorld)
        else { return }
        planeOffsetDistance = gridSnappedLength(raw)
    }

    func endPlaneOffsetDrag() {
        planeOffsetDragAnchor = nil
        planeOffsetDragStart = nil
    }

    /// A typed value from the arrow's pill, in the display unit, its sign as
    /// typed; then applied (a typed 0 only sets it, like Shell's).
    func commitPlaneOffsetArrowEdit(_ text: String) {
        guard let typed = ExpressionEvaluator.evaluate(text) else { return }
        let value = AppSettings.shared.unit.mm(fromDisplay: typed)
        planeOffsetDistance = value == 0 ? 0 : value
        guard abs(planeOffsetDistance) >= 1e-4 else { return }
        applyBodyTool()
    }

    /// The picked reference drawn as selected: a body face filled like
    /// Shell's open faces, a construction plane as a blue quad, an origin
    /// tile in the selection blue.
    func appendPlaneOffsetReferenceHighlight(into scene: inout ViewportScene) {
        guard planeConstruction == .offset, let reference = planeOffsetReference else { return }
        let blue = SIMD4<Float>(0.16, 0.55, 1.0, 0.72)
        switch reference.source {
        case .originPlane:
            let n = reference.normal
            if let index = scene.planePickers.firstIndex(where: {
                $0.planeID == nil && simd_length(simd_normalize($0.plane.normal) - n) < 1e-6
            }) {
                scene.planePickers[index].color = SIMD4(0.0, 0.52, 1.0, 0.6)
            }
        case .constructionPlane(let id):
            guard let plane = session.document.planes.first(where: { $0.id == id }) else { return }
            appendPlaneQuad(plane.plane, size: plane.size,
                            fill: SIMD4(0.0, 0.52, 1.0, 0.32), border: SIMD4(0.0, 0.52, 1.0, 1),
                            into: &scene)
        case let .bodyFace(bodyID, triangles, revision):
            guard let body = session.document.body(with: bodyID), body.meshRevision == revision else { return }
            let world = Self.worldTriangles(of: body, triangles: triangles)
            if !world.isEmpty {
                scene.profileFills.append(SketchFillBatch(triangles: world, color: blue))
            }
        }
    }

    /// World-space corners of `triangles` (indices into the body's render
    /// mesh), three per triangle, for a face highlight fill.
    nonisolated static func worldTriangles(of body: Body, triangles: [Int]) -> [SIMD3<Float>] {
        let matrix = body.transform.matrixFloat
        var out: [SIMD3<Float>] = []
        out.reserveCapacity(triangles.count * 3)
        for t in triangles where t >= 0 && t < body.render.triangleCount {
            for k in 0..<3 {
                let index = Int(body.render.indices[t * 3 + k])
                let world = matrix * SIMD4(body.render.positions[index], 1)
                out.append(SIMD3(world.x, world.y, world.z))
            }
        }
        return out
    }

    /// A pull drag's grab on its axis, or nil head-on (the screen-space
    /// fallback then drives it). Shared by the extrude and plane arrows.
    nonisolated static func pullDragAnchor(origin: SIMD3<Double>, direction: SIMD3<Double>, ray: Ray) -> Float? {
        let d = SIMD3<Float>(direction)
        guard abs(simd_dot(ray.direction, d)) < 0.95 else { return nil }
        return LineMath.closestParamOnLine(origin: SIMD3<Float>(origin), direction: d, to: ray)
    }

    /// The raw (unsnapped) value a pull drag reaches: along the axis from
    /// the grab, or by the screen delta when it began head-on. Nil when the
    /// ray has no closest point on the axis.
    nonisolated static func pullDragValue(
        start: Double, anchor: Float?, origin: SIMD3<Double>, direction: SIMD3<Double>,
        ray: Ray, screenDeltaWorld: Double
    ) -> Double? {
        guard let anchor else { return start + screenDeltaWorld }
        guard let param = LineMath.closestParamOnLine(
            origin: SIMD3<Float>(origin), direction: SIMD3<Float>(direction), to: ray
        ) else { return nil }
        return start + Double(param - anchor)
    }

    /// Reads a tap as one kind of construction reference, in world space, or
    /// nil when nothing of that kind is under the finger. Shared by
    /// Construct ▸ Plane and the explicit Construct ▸ Axis entries.
    func constructionPick(_ kind: ConstructionPickKind, ray: Ray) -> ConstructionPick? {
        let bodyHit = HitTester.pickBody(ray: ray, in: scene)
        let tileHit = PlanePicking.pick(ray: ray, tiles: constructionPlaneTiles)
        let tileFirst = tileHit != nil && (bodyHit == nil || tileHit!.distance <= bodyHit!.distance + 1e-3)
        func double(_ p: SIMD3<Float>) -> SIMD3<Double> { SIMD3(Double(p.x), Double(p.y), Double(p.z)) }

        switch kind {
        case .point:
            if let notable = nearestNotablePoint(to: ray) { return .point(notable) }
            if let tileHit, tileFirst { return .point(double(ray.point(at: Float(tileHit.distance)))) }
            if let bodyHit { return .point(double(bodyHit.worldPoint)) }
            // The grid: snapped to its spacing, like Translate's free point.
            return translateSnapPoint(to: ray).map(ConstructionPick.point)
        case .face:
            // The tapped point on the face or plane (Offset anchors on the
            // reference instead, in `handlePlaneReferenceTap`).
            guard let hit = faceReferenceHit(ray: ray) else { return nil }
            return .face(origin: hit.tapped, normal: hit.reference.normal)
        case .edge, .curve:
            guard let bodyHit, let body = session.document.body(with: bodyHit.bodyID),
                  let chain = edgeChain(on: body, worldHit: bodyHit.worldPoint,
                                        maxTurnDegrees: kind == .edge ? 1 : 20)
            else { return nil }
            let hit = double(bodyHit.worldPoint)
            if kind == .curve {
                return .curve(points: chain, at: hit)
            }
            // Straight: every chain point on the line through its ends.
            guard let start = chain.first, let end = chain.last, chain.count >= 2 else { return nil }
            let dir = end - start
            let len = simd_length(dir)
            guard len > 1e-9 else { return nil }
            let u = dir / len
            let tolerance = max(1e-6, len * 1e-3)
            for p in chain {
                let off = (p - start) - u * simd_dot(p - start, u)
                if simd_length(off) > tolerance { return nil }
            }
            let t = min(max(simd_dot(hit - start, u), 0), len)
            return .edge(start: start, end: end, at: start + u * t)
        }
    }

    /// The edge chain nearest a tap on `body`, as an ordered WORLD polyline:
    /// the tapped edge plus its smooth continuation (so a tessellated arc or
    /// a split straight edge comes back whole). Nil when the tap is out in
    /// the middle of a face, away from every edge.
    func edgeChain(
        on body: Body, worldHit: SIMD3<Float>, maxTurnDegrees: Float
    ) -> [SIMD3<Double>]? {
        let inverse = simd_inverse(body.transform.matrixFloat)
        let local4 = inverse * SIMD4(worldHit, 1)
        let localPoint = SIMD3<Float>(local4.x, local4.y, local4.z)
        let aabb = body.render.localAABB
        let diagonal = Double(simd_length(aabb.max - aabb.min))
        guard diagonal > 1e-9 else { return nil }
        let edges = EdgeTopology.selectableEdges(from: body.render)
        guard let nearest = edges.min(by: {
            Self.pointSegmentDistance(localPoint, $0.start, $0.end)
                < Self.pointSegmentDistance(localPoint, $1.start, $1.end)
        }) else { return nil }
        // Generous next to Add Axis's band: here the slot already says
        // "an edge", so there's no face to confuse it with.
        guard Self.pointSegmentDistance(localPoint, nearest.start, nearest.end)
                <= Float(diagonal * Self.axisEdgePickFraction * 2.5)
        else { return nil }
        // A straight pick follows only collinear pieces (so the flat run of a
        // rounded-rectangle outline stays a straight edge); a curve pick
        // follows the smooth continuation round the bends.
        let chain = EdgeTopology.smoothChain(containing: nearest, in: edges, maxTurnDegrees: maxTurnDegrees)
        let matrix = body.transform.matrixFloat
        func world(_ p: SIMD3<Float>) -> SIMD3<Double> {
            let w = matrix * SIMD4(p, 1)
            return SIMD3(Double(w.x), Double(w.y), Double(w.z))
        }
        let scale = max(diagonal, 1)
        return ConstructionPlaneKit.polyline(
            from: chain.map { (world($0.start), world($0.end)) }, tolerance: scale * 1e-6)
    }
}

/// Offset Plane's reference: what the new plane is offset from, where it is
/// anchored, and how big it is drawn.
nonisolated struct PlaneOffsetReference: Equatable {
    enum Source: Equatable {
        /// One of the three origin planes (its normal says which).
        case originPlane
        case constructionPlane(ConstructionPlaneID)
        /// A flat face of a body: its triangles, valid for that mesh.
        case bodyFace(BodyID, triangles: [Int], meshRevision: UInt64)
    }
    var origin: SIMD3<Double>
    /// Unit normal (outward on a body face).
    var normal: SIMD3<Double>
    var size: Double
    var source: Source
}
