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
        // Read the selection before the cancels below clear it.
        let seed = readConstructionSeed()
        cancelTool()
        cancelTransientPicks()
        axisConstruction = construction
        resetAxisState()
        axisLength = Self.defaultAxisLength(for: session.document)
        if let picked = seed.axisPick(for: construction) {
            axisPicks = [picked.pick]
            axisPickSources = [picked.source]
        }
        selection.removeAll()
        mode = .pickingAxisReferences
        recomputeAxisPreview()
    }

    func cancelAxisTool() {
        resetAxisState()
        if case .pickingAxisReferences = mode { mode = .idle }
    }

    /// State only — never writes `selection` (gotcha 7).
    func resetAxisState() {
        axisPicks = []
        axisPickSources = []
        axisSnappedSpot = nil
        pendingAxisPreview = nil
    }

    /// Start the picks over without leaving the tool.
    func clearAxisPicks() {
        resetAxisState()
        recomputeAxisPreview()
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

    /// How far a tap may be from a point pick and still mean it.
    var constructionPickTolerance: Double {
        SketchHitTester.screenPickTolerance(worldUnitsPerPoint: worldPerPoint)
    }

    /// Tap while Add Axis is armed.
    func handleAxisReferenceTap(ray: Ray) {
        lastAxisSnappedSpot = nil
        guard let slots = axisConstruction.slots else {
            handleAutomaticAxisTap(ray: ray)
            return
        }
        // A snapped spot compares by the corner itself: its place on the face
        // is worked out from each tap and differs a little every time.
        func spot(_ pick: AxisPick, snapped: SIMD3<Double>?) -> ConstructionSource? {
            guard case let .planarFace(origin, _) = pick else { return nil }
            return snapped.map { .point($0, snapped: true) } ?? .point(origin)
        }
        let pickedSpots = axisPicks.map { spot($0, snapped: axisSnappedSpot) }
        switch ConstructionPicker.slotTap(
            slots: slots, picked: axisPickSources, tolerance: constructionPickTolerance,
            spotRule: axisConstruction == .perpendicularToFaceAtPoint ? .own : .none,
            pickedSpots: pickedSpots, spot: { spot($0, snapped: self.lastAxisSnappedSpot) },
            resolve: { self.resolveAxisTap($0, ray: ray) }
        ) {
        case let .append(pick, source):
            axisPicks.append(pick)
            axisPickSources.append(source)
            axisSnappedSpot = lastAxisSnappedSpot
        case let .move(index, pick, source):
            axisPicks[index] = pick
            axisPickSources[index] = source
            axisSnappedSpot = lastAxisSnappedSpot
        case let .restart(pick, source):
            axisPicks = [pick]
            axisPickSources = [source]
            axisSnappedSpot = lastAxisSnappedSpot
        case let .remove(index):
            removeAxisPicks(at: [index])
            return
        case let .miss(kind):
            // A hint, not an alert: a near miss is part of picking.
            switch kind {
            case .point: return
            case .face: showNotice(L("Tap a flat face or a construction plane"))
            case .edge: showNotice(kind.prompt)
            case .roundFace: showNotice(L("Tap a round face — a cylinder or cone"))
            case .curve: showNotice(kind.prompt)
            }
            return
        }
        recomputeAxisPreview()
    }

    /// Automatic: an edge, sketch line or axis under the tap, else a round
    /// face, else a flat face or construction plane. A re-tap on a picked
    /// reference removes it; a third reference starts over.
    func handleAutomaticAxisTap(ray: Ray) {
        guard let hit = automaticAxisHit(ray: ray) else {
            errorMessage = L("Tap an edge, a line, an axis, a face or a plane to define an axis.")
            return
        }
        let tolerance = constructionPickTolerance
        if let index = axisPickSources.firstIndex(where: { $0.isSame(as: hit.source, tolerance: tolerance) }) {
            removeAxisPicks(at: [index])
            return
        }
        if axisPicks.count >= axisConstruction.pickCount {
            axisPicks = [hit.pick]
            axisPickSources = [hit.source]
        } else {
            axisPicks.append(hit.pick)
            axisPickSources.append(hit.source)
        }
        recomputeAxisPreview()
    }

    func automaticAxisHit(ray: Ray) -> (pick: AxisPick, source: ConstructionSource)? {
        // 6 pt, as Measure's edge reach: on a thin part most of a narrow face
        // lies within a finger of an edge, so a wider reach took the edge
        // when the face was meant.
        if let line = constructionLineHit(.edge, ray: ray, tolerance: 6 * worldPerPoint, includeWorldAxes: false,
                                           hidden: .allHidden),
           case let .edge(start, end, _) = line.pick {
            return (.edge(start: start, end: end), line.source)
        }
        if let round = roundFaceHit(ray: ray) { return round }
        guard let face = faceReferenceHit(ray: ray) else { return nil }
        // At the face's own centre, so the axis stands in its middle.
        return (.planarFace(origin: face.reference.origin, normal: face.reference.normal),
                face.reference.constructionSource)
    }

    /// Reads a tap as one kind of axis reference.
    func resolveAxisTap(_ kind: ConstructionPickKind, ray: Ray) -> (AxisPick, ConstructionSource)? {
        switch kind {
        case .point:
            guard let resolved = resolveConstructionTap(.point, ray: ray),
                  case let .point(p) = resolved.pick else { return nil }
            return (.point(p), resolved.source)
        case .face:
            guard let resolved = resolveConstructionTap(.face, ray: ray),
                  case let .face(origin, normal) = resolved.pick else { return nil }
            guard axisConstruction == .perpendicularToFaceAtPoint else {
                return (.planarFace(origin: origin, normal: normal), resolved.source)
            }
            // A notable point under the finger (a corner, a sketch point)
            // places the axis exactly; otherwise it goes where the tap landed.
            let notable = nearestNotablePoint(to: ray)
            lastAxisSnappedSpot = notable
            let at = notable.map { p -> SIMD3<Double> in
                // Keep it on the face's plane so the axis starts on the face.
                let n = simd_normalize(normal)
                return p - n * simd_dot(p - origin, n)
            } ?? origin
            return (.planarFace(origin: at, normal: normal), resolved.source)
        case .edge:
            guard let resolved = resolveConstructionTap(.edge, ray: ray),
                  case let .edge(start, end, _) = resolved.pick else { return nil }
            return (.edge(start: start, end: end), resolved.source)
        case .roundFace:
            return roundFaceHit(ray: ray)
        case .curve:
            return nil
        }
    }

    /// Drop the picks at `indices`, or all of them when what is left would
    /// no longer sit in the construction's slots in order.
    func removeAxisPicks(at indices: Set<Int>) {
        let count = min(axisPicks.count, axisPickSources.count)
        guard let kept = ConstructionPicker.remaining(
            slots: axisConstruction.slots, count: count, removing: indices), !kept.isEmpty
        else {
            clearAxisPicks()
            return
        }
        axisPicks = kept.map { axisPicks[$0] }
        axisPickSources = kept.map { axisPickSources[$0] }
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
        axis.name = session.document.uniqueAxisName()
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
        // A selected face, plane or edge seeds a construction whose first
        // slot takes it: "select, then choose the tool". Read before the
        // cancels below clear the selection.
        let seed = readConstructionSeed()
        cancelTool()
        cancelTransientPicks()
        planeConstruction = construction
        clearPlanePicks()
        let seedable = construction.fillsInAnyOrder ? construction.slots : Array(construction.slots.prefix(1))
        for slot in seedable where planePicks.isEmpty {
            guard let picked = seed.planePick(for: slot) else { continue }
            planePicks = [picked.pick]
            planePickSources = [picked.source]
            if construction == .offset { planeOffsetReference = picked.reference }
            if case let .curve(points, at) = picked.pick {
                planeCurveFraction = ConstructionPlaneKit.fraction(of: at, along: points)
            }
        }
        // Whichever tool's pill was open: its field must not carry over.
        editingExtrudeArrow = false
        planeOffsetDragAnchor = nil
        planeOffsetDragStart = nil
        planeOffsetDistance = Self.defaultPlaneOffset(gridSpacingMM: cameraControl != nil ? gridSpacingMM : nil)
        planeAngleDegrees = Self.defaultPlaneAngle
        planeSizeOverride = nil
        planeDisplaySize = Self.defaultAxisLength(for: session.document) / 1.5 * 0.8
        if planeDisplaySize < 1e-6 || session.document.bodies.isEmpty { planeDisplaySize = 80 }
        selection.removeAll()
        mode = .pickingPlaneReferences
        completePlaneSeed()
        recomputePlanePreview()
    }

    /// Plane Through Edge at Angle opens turned, never lying on its
    /// reference face where it couldn't be told from it.
    nonisolated static let defaultPlaneAngle: Double = 45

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
        planePickSources = []
        planeOffsetReference = nil
        resetPlaneHandles()
        endPlaneArrowEdit()
        recomputePlanePreview()
    }

    /// Drop the picks at `indices`, or all of them when what is left would
    /// no longer sit in the construction's slots in order. Where the slots
    /// fill in any order, the others always stay.
    func removePlanePicks(at indices: Set<Int>) {
        let count = min(planePicks.count, planePickSources.count)
        let left = planeConstruction.fillsInAnyOrder
            ? (0..<count).filter { !indices.contains($0) }
            : ConstructionPicker.remaining(slots: planeConstruction.slots, count: count, removing: indices)
        guard let kept = left, !kept.isEmpty else {
            clearPlanePicks()
            return
        }
        planePicks = kept.map { planePicks[$0] }
        planePickSources = kept.map { planePickSources[$0] }
        planePointDrag = nil
        planeAngleDrag = nil
        editingPlaneAngle = false
        refreshPlaneHosts()
        recomputePlanePreview()
    }

    /// Call before deleting or hiding `items`: both construction tools let
    /// go of the picks that came from them and ask again, rather than
    /// building from something no longer there.
    func dropConstructionPicks(among items: some Sequence<DocumentItemKey>) {
        let keys = Set(items)
        func doomed(_ sources: [ConstructionSource]) -> Set<Int> {
            Set(sources.indices.filter { sources[$0].item.map(keys.contains) ?? false })
        }
        let planes = doomed(planePickSources)
        if !planes.isEmpty { removePlanePicks(at: planes) }
        let axes = doomed(axisPickSources)
        if !axes.isEmpty { removeAxisPicks(at: axes) }
    }

    /// State only — never writes `selection` (gotcha 7).
    func resetPlaneState() {
        planePicks = []
        planePickSources = []
        planeOffsetReference = nil
        planeOffsetDragAnchor = nil
        planeOffsetDragStart = nil
        pendingPlanePreview = nil
        planeSizeOverride = nil
        resetPlaneHandles()
        endPlaneArrowEdit()
    }

    /// The on-arrow pill is shared with the other tools: only the plane
    /// tool's own edit is dropped here.
    func endPlaneArrowEdit() {
        if case .pickingPlaneReferences = mode { editingExtrudeArrow = false }
    }

    func handlePlaneReferenceTap(ray: Ray) {
        if planeConstruction == .offset {
            // Anchored on the reference itself, not on the tapped point. A
            // tap on anything else switches the reference; a miss changes
            // nothing, and the distance already chosen is kept.
            guard let reference = faceReferenceHit(ray: ray)?.reference else {
                // The origin planes count too, so the prompt's own words.
                showNotice(ConstructionPickKind.face.prompt)
                return
            }
            if planeNextSlot == nil {
                planePicks = []
                planePickSources = []
                endPlaneArrowEdit()
            }
            planeOffsetReference = reference
            planePicks.append(.face(origin: reference.origin, normal: reference.normal))
            planePickSources.append(reference.constructionSource)
            recomputePlanePreview()
            return
        }
        switch planeConstruction {
        case .parallelToFaceAtPoint: return handleParallelPlaneTap(ray: ray)
        case .throughEdgeAtAngle: return handleAnglePlaneTap(ray: ray)
        default: break
        }
        let spotRule: ConstructionPicker.SpotRule
        switch planeConstruction {
        case .onCurveAtPoint: spotRule = .own
        case .perpendicularToEdgeAtPoint: spotRule = .trailingPoint
        default: spotRule = .none
        }
        // Only Plane on Curve at Point compares spots by position (points
        // compare through their sources); a spot on a curve is never snapped.
        func spot(_ pick: ConstructionPick) -> ConstructionSource? {
            switch pick {
            case let .point(p): return .point(p)
            case let .face(origin, _): return .point(origin)
            case let .edge(_, _, at): return .point(at)
            // Where it is now: the position may have been typed since.
            case let .curve(points, _): return Self.point(along: points, fraction: planeCurveFraction).map { .point($0) }
            }
        }
        func tappedSpot(_ pick: ConstructionPick) -> ConstructionSource? {
            if case let .curve(_, at) = pick { return .point(at) }
            return spot(pick)
        }
        switch ConstructionPicker.slotTap(
            slots: planeConstruction.slots, picked: planePickSources,
            tolerance: constructionPickTolerance, spotRule: spotRule,
            pickedSpots: planePicks.map(spot), spot: tappedSpot,
            resolve: { kind in
                // Midplane sits between the faces' middles, wherever on
                // them the taps fell.
                kind == .face
                    ? self.faceReferenceHit(ray: ray).map { ($0.reference.pick, $0.reference.constructionSource) }
                    : self.resolveConstructionTap(kind, ray: ray).map { ($0.pick, $0.source) }
            }
        ) {
        case let .move(index, pick, source):
            planePicks[index] = pick
            planePickSources[index] = source
            if case let .curve(points, at) = pick {
                planeCurveFraction = ConstructionPlaneKit.fraction(of: at, along: points)
            }
        case let .append(pick, source):
            planePicks.append(pick)
            planePickSources.append(source)
            if case let .curve(points, at) = pick {
                planeCurveFraction = ConstructionPlaneKit.fraction(of: at, along: points)
            }
        case let .restart(pick, source):
            planePicks = [pick]
            planePickSources = [source]
            endPlaneArrowEdit()
            if case let .curve(points, at) = pick {
                planeCurveFraction = ConstructionPlaneKit.fraction(of: at, along: points)
            }
        case let .remove(index):
            removePlanePicks(at: [index])
            return
        case let .miss(kind):
            // A hint, not an alert: a near miss is part of picking.
            switch kind {
            case .point: showNotice(L("Tap a corner, a sketch point, or a surface"))
            case .face, .edge, .curve, .roundFace: showNotice(kind.prompt)
            }
            return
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
        pendingPlanePreview = ConstructionPlane(plane: plane, size: planeSize)
    }

    /// How big the plane is drawn: as chosen, else to suit the model.
    var planeSize: Double {
        planeSizeOverride ?? (planeConstruction == .offset ? planeOffsetReference?.size : nil) ?? planeDisplaySize
    }

    func setPlaneSize(_ size: Double) {
        guard size.isFinite, size >= Self.minimumPlaneSize else { return }
        planeSizeOverride = size
    }

    /// One grid step, landing on multiples of it. The smallest is one step,
    /// or the size it has when that is less.
    func stepPlaneSize(up: Bool) {
        let step = dragStepMM
        setPlaneSize(max(Self.steppedRevolveElevation(planeSize, up: up, step: step), min(step, planeSize)))
    }

    /// Below this a plane could not be seen or tapped again.
    nonisolated static let minimumPlaneSize = 0.1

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
    /// the body's flat face. Origin tiles count only while they are drawn
    /// (`originTilesActive`), and then over the model, as for a sketch
    /// plane. Never a free point or the grid.
    func faceReferenceHit(ray: Ray) -> (reference: PlaneOffsetReference, tapped: SIMD3<Double>)? {
        func double(_ p: SIMD3<Float>) -> SIMD3<Double> { SIMD3(Double(p.x), Double(p.y), Double(p.z)) }
        let bodyHit = HitTester.pickBody(ray: ray, in: scene)
        func hidden(_ distance: Float) -> Bool { bodyHit.map { distance > $0.distance + 1e-3 } ?? false }
        let originHit = originTilesActive ? PlanePicking.pick(ray: ray, tiles: worldPlaneTiles) : nil
        let planeHit = PlanePicking.pick(ray: ray, tiles: constructionPlaneTiles)
            .flatMap { hidden($0.distance) ? nil : $0 }
        if let origin = originHit, planeHit == nil || origin.distance < planeHit!.distance {
            // Twice the tile's reach, as resolved on screen, spans it about
            // the origin. The model's extent only counts when there is one;
            // the fixed size of an empty design would bury the other tiles.
            let span = 2 * origin.tile.reach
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

    /// Every pick of the open construction tool drawn as selected, whole: a
    /// body face filled like Shell's open faces, a construction plane as a
    /// blue quad, an origin tile in the selection blue, and edges, curves,
    /// lines and axes as blue lines. Points get the pick marker instead.
    func appendConstructionPickHighlights(into scene: inout ViewportScene) {
        var entries: [(line: [SIMD3<Double>]?, source: ConstructionSource)] = []
        switch mode {
        case .pickingPlaneReferences:
            for (pick, source) in zip(planePicks, planePickSources) {
                switch pick {
                case let .edge(start, end, _): entries.append(([start, end], source))
                case let .curve(points, _): entries.append((points, source))
                case .point, .face: entries.append((nil, source))
                }
            }
        case .pickingAxisReferences:
            for (pick, source) in zip(axisPicks, axisPickSources) {
                if case let .edge(start, end) = pick {
                    entries.append(([start, end], source))
                } else {
                    entries.append((nil, source))
                }
            }
        default:
            return
        }
        // Turning the angle ring: only the plane, not what it hangs on.
        if planeAngleDrag != nil { return }
        appendPlanePointHostTint(into: &scene)
        let blue = SIMD4<Float>(0.16, 0.55, 1.0, 0.72)
        var segments: [SIMD3<Float>] = []
        func addLine(_ points: [SIMD3<Double>]) {
            guard points.count >= 2 else { return }
            for i in 1..<points.count {
                segments.append(SIMD3<Float>(points[i - 1]))
                segments.append(SIMD3<Float>(points[i]))
            }
        }
        func current(_ id: BodyID, _ revision: UInt64) -> Body? {
            // A changed mesh no longer has these triangles or edges.
            guard let body = session.document.body(with: id), !body.isHidden,
                  body.meshRevision == revision else { return nil }
            return body
        }
        for (line, source) in entries {
            switch source {
            case let .bodyFace(id, triangles, revision):
                guard let body = current(id, revision) else { continue }
                let world = Self.worldTriangles(of: body, triangles: triangles)
                if !world.isEmpty {
                    scene.profileFills.append(SketchFillBatch(triangles: world, color: blue, showsThrough: true))
                }
            case let .bodyEdge(id, points, revision):
                if current(id, revision) != nil { addLine(line ?? points) }
            case .constructionPlane(let id):
                guard let plane = session.document.planes.first(where: { $0.id == id }) else { continue }
                appendPlaneQuad(plane.plane, size: plane.size,
                                fill: SIMD4(0.0, 0.52, 1.0, 0.32), border: SIMD4(0.0, 0.52, 1.0, 1),
                                into: &scene)
            case .originPlane(let n):
                let color = SIMD4<Float>(0.0, 0.52, 1.0, 0.6)
                func matches(_ tile: PlanePickerTile) -> Bool {
                    tile.planeID == nil && simd_length(simd_normalize(tile.plane.normal) - n) < 1e-6
                }
                if let index = scene.planePickers.firstIndex(where: matches) {
                    scene.planePickers[index].color = color
                } else if var tile = PlanePicking.originTiles.first(where: matches) {
                    // Tiles aren't offered now: show the picked one only.
                    tile.color = color
                    scene.planePickers.append(tile)
                }
            case .sketchEntity, .constructionAxis, .worldAxis:
                if let line { addLine(line) }
            case .point:
                break
            }
        }
        if !segments.isEmpty {
            scene.sketchLines.append(SketchLineBatch(segments: segments, color: SIMD4(0.0, 0.52, 1.0, 1)))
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

    // MARK: Reading a tap as a construction reference

    /// Reads a tap as one kind of construction reference, in world space, or
    /// nil when nothing of that kind is under the finger. Shared by
    /// Construct ▸ Plane and the explicit Construct ▸ Axis entries.
    func constructionPick(_ kind: ConstructionPickKind, ray: Ray) -> ConstructionPick? {
        resolveConstructionTap(kind, ray: ray)?.pick
    }

    /// `constructionPick` with where the pick came from.
    func resolveConstructionTap(
        _ kind: ConstructionPickKind, ray: Ray
    ) -> (pick: ConstructionPick, source: ConstructionSource)? {
        func double(_ p: SIMD3<Float>) -> SIMD3<Double> { SIMD3(Double(p.x), Double(p.y), Double(p.z)) }
        switch kind {
        case .point:
            let bodyHit = HitTester.pickBody(ray: ray, in: scene)
            let tileHit = PlanePicking.pick(ray: ray, tiles: constructionPlaneTiles)
            let tileFirst = tileHit != nil && (bodyHit == nil || tileHit!.distance <= bodyHit!.distance + 1e-3)
            let p: SIMD3<Double>?
            let notable = nearestNotablePoint(to: ray)
            if let notable {
                p = notable
            } else if let tileHit, tileFirst {
                p = double(ray.point(at: Float(tileHit.distance)))
            } else if let bodyHit {
                p = double(bodyHit.worldPoint)
            } else {
                // The grid: snapped to its spacing, like Translate's free point.
                p = translateSnapPoint(to: ray)
            }
            return p.map { (.point($0), .point($0, snapped: notable != nil)) }
        case .face:
            // The tapped point on the face or plane (Offset anchors on the
            // reference instead, in `handlePlaneReferenceTap`).
            guard let hit = faceReferenceHit(ray: ray) else { return nil }
            return (.face(origin: hit.tapped, normal: hit.reference.normal), hit.reference.constructionSource)
        case .edge, .curve:
            return constructionLineHit(kind, ray: ray, tolerance: constructionPickTolerance,
                                       includeWorldAxes: kind == .edge, hidden: .visibleFirst)
        case .roundFace:
            return nil
        }
    }

    /// The straight line (`.edge`) or curve (`.curve`) a tap takes, by its
    /// distance from the tap ray: straight body edges or edge chains,
    /// sketch lines and curves, construction axes, and the world axes.
    /// Body edges behind a nearer surface, and hidden items, never pick;
    /// other lines behind one as `hidden` says.
    func constructionLineHit(
        _ kind: ConstructionPickKind, ray: Ray, tolerance: Double, includeWorldAxes: Bool,
        hidden: ConstructionPicker.HiddenLines
    ) -> (pick: ConstructionPick, source: ConstructionSource)? {
        typealias Candidate = ConstructionPicker.LineCandidate
        var candidates: [Candidate] = []
        let origin = SIMD3<Double>(ray.origin), direction = simd_normalize(SIMD3<Double>(ray.direction))

        if kind == .edge {
            for axis in session.document.axes where !axis.isHidden {
                let (start, end) = axis.endpoints
                candidates.append(Candidate(kind: .constructionAxis, points: [start, end],
                                            source: .constructionAxis(axis.id)))
            }
        }
        for sketch in session.document.sketches where !sketch.isHidden {
            for entity in sketch.entities {
                let lineKind: RevolveAxisPicker.Kind = sketch.isConstruction(entity.id) ? .constructionLine : .sketchLine
                let polylines = kind == .edge
                    ? RevolveAxisPicker.straightSides(of: entity).map { [sketch.plane.toWorld($0.0), sketch.plane.toWorld($0.1)] }
                    : ConstructionPicker.curvePolylines(of: entity, on: sketch.plane)
                for (side, points) in polylines.enumerated() {
                    candidates.append(Candidate(kind: lineKind, points: points,
                                                source: .sketchEntity(sketch.id, entity: entity.id, side: side)))
                }
            }
        }
        let bodyIDs = Set(scene.bodies.map(\.id))
        for body in sceneBodies where !body.isHidden && bodyIDs.contains(body.id) {
            let render = body.render
            if kind == .edge, let ids = render.kernelEdgeIDs, !ids.isEmpty {
                for edge in RevolveAxisPicker.straightEdges(
                    kernelSegments: render.kernelEdgeSegments, kernelIDs: ids,
                    meshSegments: [], transform: body.transform.matrixFloat) {
                    candidates.append(Candidate(
                        kind: .bodyEdge, points: [edge.0, edge.1],
                        source: .bodyEdge(body.id, points: [edge.0, edge.1], meshRevision: body.meshRevision)))
                }
                continue
            }
            // Only segments within reach of the ray, and each one's run or
            // chain walked once: a refused rim settles all its facets.
            let edges = EdgeTopology.selectableEdges(from: render)
            let matrix = body.transform.matrixFloat
            func world(_ p: SIMD3<Double>) -> SIMD3<Double> {
                let w = matrix * SIMD4(SIMD3<Float>(p), 1)
                return SIMD3(Double(w.x), Double(w.y), Double(w.z))
            }
            var graph: ConstructionEdgeGraph?
            var settled = Set<Int>()
            for (i, edge) in edges.enumerated() where !settled.contains(i) {
                guard let near = RevolveAxisPicker.rayDistance(
                    origin: origin, direction: direction, start: world(SIMD3<Double>(edge.start)),
                    end: world(SIMD3<Double>(edge.end)), bounded: true),
                      near.distance <= tolerance else { continue }
                if graph == nil { graph = ConstructionEdgeGraph(edges: edges) }
                constructionChainWalks += 1
                let meaning = graph!.meaning(of: i, kind: kind)
                settled.formUnion(meaning.covered)
                settled.insert(i)
                guard let run = meaning.run else { continue }
                let points = run.map(world)
                guard let first = points.first, let last = points.last, points.count >= 2 else { continue }
                let line = kind == .edge ? [first, last] : points
                candidates.append(Candidate(kind: .bodyEdge, points: line,
                                            source: .bodyEdge(body.id, points: line, meshRevision: body.meshRevision)))
            }
        }
        if kind == .edge, includeWorldAxes {
            let half = Self.defaultAxisLength(for: session.document) / 2
            for axis in RevolveAxisPicker.worldAxes {
                candidates.append(Candidate(kind: .worldAxis, points: [-axis.end * half, axis.end * half],
                                            bounded: false, source: .worldAxis(axis.end)))
            }
        }

        // A line is hidden when a surface lies clearly in front of its own
        // nearest point, seen from the eye (perspective) or along the view
        // direction (parallel projection). A line on the surface, or on the
        // silhouette, does not hide itself.
        let orthographic = orthographicEnabled
        let pixel = worldPerPoint
        func occluded(_ p: SIMD3<Double>) -> Bool {
            let from = orthographic ? p - direction * simd_dot(p - origin, direction) : origin
            let distance = simd_length(p - from)
            guard distance > 1e-9 else { return false }
            let probe = Ray(origin: SIMD3<Float>(from), direction: SIMD3<Float>((p - from) / distance))
            guard let hit = HitTester.pickBody(ray: probe, in: scene) else { return false }
            return Double(hit.distance) < distance - max(2e-3 * distance, 3 * pixel)
        }
        guard let hit = ConstructionPicker.pickLine(
            rayOrigin: origin, rayDirection: direction, candidates: candidates,
            tolerance: tolerance, hidden: hidden, isOccluded: occluded) else { return nil }
        let points = hit.candidate.points
        switch kind {
        case .edge:
            return (.edge(start: points[0], end: points[points.count - 1], at: hit.at), hit.candidate.source)
        default:
            return (.curve(points: points, at: hit.at), hit.candidate.source)
        }
    }

    /// The point `fraction` (0…1, by length) along a polyline.
    nonisolated static func point(along points: [SIMD3<Double>], fraction: Double) -> SIMD3<Double>? {
        guard let first = points.first else { return nil }
        var total = 0.0
        for i in 1..<max(points.count, 1) { total += simd_length(points[i] - points[i - 1]) }
        var remaining = min(max(fraction, 0), 1) * total
        for i in 1..<max(points.count, 1) {
            let step = simd_length(points[i] - points[i - 1])
            if remaining <= step, step > 0 { return points[i - 1] + (points[i] - points[i - 1]) * (remaining / step) }
            remaining -= step
        }
        return points.last ?? first
    }

    /// The round face under a tap with its axis, unless a construction
    /// plane in front of it takes the tap.
    func roundFaceHit(ray: Ray) -> (pick: AxisPick, source: ConstructionSource)? {
        guard let hit = HitTester.pickBody(ray: ray, in: scene),
              let body = session.document.body(with: hit.bodyID) else { return nil }
        if let plane = PlanePicking.pick(ray: ray, tiles: constructionPlaneTiles),
           plane.distance < hit.distance - 1e-3 { return nil }
        return roundFaceAxis(body: body, seedTriangle: hit.triangleIndex)
    }

    /// The axis of the cylinder or cone face around `seedTriangle`, in
    /// world space, centred on the face's extent along it. Exact from the
    /// kernel when the body has a B-rep; otherwise fitted to the mesh. Nil
    /// for a flat, spherical, toroidal or freeform face.
    func roundFaceAxis(body: Body, seedTriangle: Int) -> (pick: AxisPick, source: ConstructionSource)? {
        let mesh = body.render
        guard let region = FaceTopology.smoothRegion(in: mesh, seedTriangle: seedTriangle),
              region.isCurved else { return nil }
        func corners(_ t: Int) -> [SIMD3<Double>] {
            (0..<3).map { SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3 + $0])]) }
        }
        var line: (point: SIMD3<Double>, direction: SIMD3<Double>)?
        if let brep = body.brep {
            let seed = corners(seedTriangle)
            let centroid = (seed[0] + seed[1] + seed[2]) / 3
            let diagonal = Double(simd_length(mesh.localAABB.max - mesh.localAABB.min))
            if let index = OCCTKernel.nearestFaceIndex(brep, to: centroid, tolerance: max(0.05, diagonal * 0.01)),
               case let .surface(surface, _, _, _)? = OCCTKernel.measureGeometry(brep, kind: .face, index: index) {
                switch Self.kernelRoundAxis(surface) {
                case let .axis(point, axis): line = (point, axis)
                case .notRound: return nil
                // Stored as a general surface: the mesh fit decides.
                case .unknown: break
                }
            }
        }
        if line == nil {
            var points: [SIMD3<Double>] = []
            var normals: [SIMD3<Double>] = []
            for t in region.triangles {
                let c = corners(t)
                let n = simd_cross(c[1] - c[0], c[2] - c[0])
                guard simd_length(n) > 1e-18 else { continue }
                points.append((c[0] + c[1] + c[2]) / 3)
                normals.append(simd_normalize(n))
            }
            // The fit first: it knows a cone from a cylinder. The cylinder
            // recogniser fits through a tilted axis to absorb a shallow
            // cone, so it is only a fallback, and only when every facet is
            // really square to its axis.
            if let fitted = ConstructionAxisKit.axisOfRevolution(points: points, normals: normals) {
                line = (fitted.origin, fitted.direction)
            } else if let cylinder = FaceTopology.cylindricalFace(in: mesh, seedTriangle: seedTriangle) {
                let d = simd_normalize(cylinder.axisDir)
                if normals.allSatisfy({ abs(simd_dot($0, d)) < 0.02 }) {
                    line = (cylinder.axisPoint, d)
                }
            }
        }
        guard let line, simd_length(line.direction) > 1e-12 else { return nil }
        let d = simd_normalize(line.direction)
        var lo = Double.infinity, hi = -Double.infinity
        for t in region.triangles {
            for p in corners(t) {
                let h = simd_dot(p - line.point, d)
                lo = min(lo, h)
                hi = max(hi, h)
            }
        }
        guard lo <= hi else { return nil }
        let centre = line.point + d * ((lo + hi) / 2)
        let transform = body.transform
        return (.cylindrical(origin: transform.applying(to: centre),
                             direction: transform.rotation.act(d),
                             length: max((hi - lo) * transform.scale, 1e-6)),
                .bodyFace(body.id, triangles: region.triangles, meshRevision: body.meshRevision))
    }

    enum KernelRoundAxis: Equatable {
        case axis(SIMD3<Double>, SIMD3<Double>)
        /// The kernel knows it is no cylinder or cone.
        case notRound
        /// A general surface: it may still be a cylinder or cone.
        case unknown
    }

    /// What the kernel's surface says about a face's axis.
    nonisolated static func kernelRoundAxis(_ surface: MeasureSurface) -> KernelRoundAxis {
        switch surface {
        case let .cylinder(point, axis, _): return .axis(point, axis)
        case let .cone(apex, axis, _, _): return .axis(apex, axis)
        case .plane, .sphere: return .notRound
        case .other: return .unknown
        }
    }

    // MARK: Seeding from the selection

    /// What is selected as a tool starts, read before anything clears it:
    /// a flat or round face, a construction plane, or one edge picked for
    /// a blend.
    struct ConstructionSeed {
        var face: PlaneOffsetReference?
        var round: (pick: AxisPick, source: ConstructionSource)?
        var edge: (start: SIMD3<Double>, end: SIMD3<Double>, source: ConstructionSource)?
        var curve: (points: [SIMD3<Double>], source: ConstructionSource)?

        /// The seed for a plane construction whose first slot is `kind`.
        func planePick(for kind: ConstructionPickKind)
            -> (pick: ConstructionPick, source: ConstructionSource, reference: PlaneOffsetReference?)? {
            switch kind {
            case .face:
                guard let face else { return nil }
                return (.face(origin: face.origin, normal: face.normal), face.constructionSource, face)
            case .edge:
                guard let edge else { return nil }
                return (.edge(start: edge.start, end: edge.end, at: (edge.start + edge.end) / 2), edge.source, nil)
            case .curve:
                guard let curve, let at = MeasureItem.middle(of: curve.points) else { return nil }
                return (.curve(points: curve.points, at: at), curve.source, nil)
            case .point, .roundFace:
                return nil
            }
        }

        /// The seed for an axis construction, when its first slot takes it
        /// (automatic takes any of them).
        func axisPick(for construction: AxisConstruction) -> (pick: AxisPick, source: ConstructionSource)? {
            let edgePick = edge.map { (AxisPick.edge(start: $0.start, end: $0.end), $0.source) }
            let facePick = face.map {
                (AxisPick.planarFace(origin: $0.origin, normal: $0.normal), $0.constructionSource)
            }
            switch construction {
            case .automatic: return edgePick ?? round ?? facePick
            case .alongEdge: return edgePick
            case .cylinder: return round
            case .twoPlanes, .perpendicularToFaceAtPoint: return facePick
            case .twoPoints: return nil
            }
        }
    }

    func readConstructionSeed() -> ConstructionSeed {
        var seed = ConstructionSeed()
        // An open History step's face is where it was before the step.
        if case .faceSelected = mode, let context = toolContext, context.stepEdit == nil,
           let bodyID = context.sourceBody, let body = session.document.body(with: bodyID), !body.isHidden {
            if !context.curvedRegion {
                seed.face = Self.bodyFaceReference(context: context, body: body)
            } else if let triangle = context.faceTriangles.first {
                seed.round = roundFaceAxis(body: body, seedTriangle: triangle)
            }
        }
        if let plane = selectedPlane, !plane.isHidden {
            seed.face = PlaneOffsetReference(
                origin: plane.plane.origin, normal: simd_normalize(plane.plane.normal),
                size: plane.size, source: .constructionPlane(plane.id))
        }
        // A selected edge is one picked for a blend; not while a blend step
        // is open from History, whose edges belong to the body before it.
        if case .pickingBlendEdges = mode, blendEditingFeature == nil,
           let body = blendSource, !body.isHidden, !blendSelectedEdges.isEmpty {
            let matrix = body.transform.matrixFloat
            func world(_ p: SIMD3<Double>) -> SIMD3<Double> {
                let w = matrix * SIMD4(SIMD3<Float>(p), 1)
                return SIMD3(Double(w.x), Double(w.y), Double(w.z))
            }
            // Ordered as a tap orders it, so a position or an angle means
            // the same whether the edge was selected or tapped.
            var graph = ConstructionEdgeGraph(edges: blendSelectedEdges)
            let meaning = graph.meaning(of: 0, kind: .curve)
            if let points = meaning.run?.map(world), meaning.covered.count == blendSelectedEdges.count {
                if ConstructionPicker.isStraight(points), var start = points.first, var end = points.last {
                    let near = simd_length(end - start) * 1e-4
                    if let exact = RevolveAxisPicker.straightEdges(
                        kernelSegments: body.render.kernelEdgeSegments, kernelIDs: body.render.kernelEdgeIDs,
                        meshSegments: [], transform: matrix).first(where: {
                            simd_length($0.0 - end) <= near && simd_length($0.1 - start) <= near
                        }) {
                        (start, end) = exact
                    }
                    seed.edge = (start, end, .bodyEdge(body.id, points: [start, end], meshRevision: body.meshRevision))
                }
                seed.curve = (points, .bodyEdge(body.id, points: points, meshRevision: body.meshRevision))
            }
        }
        return seed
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

extension PlaneOffsetReference {
    /// The reference as a plane tool's pick, anchored at its middle.
    var pick: ConstructionPick { .face(origin: origin, normal: normal) }

    /// The reference as a construction pick's source.
    var constructionSource: ConstructionSource {
        switch source {
        case .originPlane: return .originPlane(normal: normal)
        case .constructionPlane(let id): return .constructionPlane(id)
        case let .bodyFace(id, triangles, revision): return .bodyFace(id, triangles: triangles, meshRevision: revision)
        }
    }
}
