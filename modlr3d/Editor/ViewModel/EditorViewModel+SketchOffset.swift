//
//  EditorViewModel+SketchOffset.swift
//  modlr3d
//
//  Extracted from EditorViewModel.swift: Sketch Offset Edge.
//

import Foundation
import SwiftData
import Observation
import os
import simd
import Euclid
import ImageIO

extension EditorViewModel {
    func requestSketchOffsetEntry() { sketchOffsetEntryRequest &+= 1 }

    /// Offset Edge just armed: a sketch selection becomes the source at once.
    func armSketchOffsetFromSelection() {
        guard case .sketching(_, .offset) = mode, let sketch = activeSketch else { return }
        let picked = selectedSketchEntityIDs.intersection(Set(sketch.entities.map(\.id)))
        guard !picked.isEmpty else { return }
        guard SketchOffsetHandle.formsSingleChain(picked, in: sketch.entities) else {
            showNotice(L("Selected edges must form a single chain."))
            return
        }
        setSketchOffsetSource(picked, near: nil)
    }

    /// Tap while the Offset tool is armed: Chain takes the tapped edge's
    /// whole chain (another chain replaces it); Single toggles the edge
    /// within its chain.
    @discardableResult
    func handleSketchOffsetTap(ray: Ray) -> Bool {
        guard case .sketching(_, .offset) = mode,
              let sketch = activeSketch,
              let raw = rawSketchPoint(from: ray),
              let hit = SketchHitTester.nearestEntity(
                  to: raw, in: sketch.entities, tolerance: entityPickTolerance
              )
        else { return false }
        var seeds: Set<UUID> = [hit.entity.id]
        if sketchOffsetType == .single, !sketchOffsetSeedIDs.isEmpty {
            var toggled = sketchOffsetSeedIDs
            if toggled.contains(hit.entity.id) { toggled.remove(hit.entity.id) } else { toggled.insert(hit.entity.id) }
            if toggled.isEmpty {
                cancelSketchOffsetSource()
                return true
            }
            if SketchOffsetHandle.formsSingleChain(toggled, in: sketch.entities) { seeds = toggled }
        }
        setSketchOffsetSource(seeds, near: raw)
        return true
    }

    /// Replace the source; the arrow lands at `point` (or the midpoint).
    func setSketchOffsetSource(_ seeds: Set<UUID>, near point: SIMD2<Double>?) {
        sketchOffsetSeedIDs = seeds
        sketchOffsetTapPoint = point
        let sources = sketchOffsetSourceEntities
        let at = point ?? SketchOffsetHandle.midpoint(of: sources)
        sketchOffsetHandle = at.flatMap { SketchOffsetHandle.placement(for: sources, near: $0) }
        recomputeSketchOffsetPreview()
    }

    /// A drag starting on the arrow scrubs the distance. False = not on it.
    func beginSketchOffsetHandleDrag(raw: SIMD2<Double>) -> Bool {
        guard case .sketching(_, .offset) = mode, let handle = sketchOffsetHandle else { return false }
        // What is drawn is grabbable: the shaft from the source to the tip
        // and the double arrow centred on the tip.
        let d = SketchOffsetHandle.hitDistance(
            from: raw, placement: handle, distance: sketchOffsetDistance, worldPerPoint: worldPerPoint)
        guard d <= sketchOffsetHandleTolerance else { return false }
        sketchOffsetDrag = (sketchOffsetDistance, raw, false)
        return true
    }

    func updateSketchOffsetHandleDrag(raw: SIMD2<Double>) {
        guard let drag = sketchOffsetDrag, let handle = sketchOffsetHandle else { return }
        sketchOffsetDistance = SketchOffsetHandle.draggedDistance(
            start: drag.start, grab: drag.grab, current: raw, placement: handle,
            snap: gridSnappedLength)
        if sketchOffsetFailed, !drag.noticed {
            showNotice(L("Can't offset edges at this distance."))
            sketchOffsetDrag?.noticed = true
        }
    }

    func endSketchOffsetHandleDrag() { sketchOffsetDrag = nil }

    func recomputeSketchOffsetPreview() {
        let sources = sketchOffsetSourceEntities
        guard !sources.isEmpty, abs(sketchOffsetDistance) > 1e-9 else {
            sketchOffsetPreview = []
            sketchOffsetFailed = false
            return
        }
        sketchOffsetPreview = KernelOps.offsetSketchEntities(sources, by: sketchOffsetDistance)
        let failed = sketchOffsetPreview.isEmpty
        // A typed value that fails says so at once; a drag says so once.
        if failed, !sketchOffsetFailed, sketchOffsetDrag == nil {
            showNotice(L("Can't offset edges at this distance."))
        }
        sketchOffsetFailed = failed
    }

    /// Commit the previewed offset as new sketch entities (Done). The tool
    /// stays armed, ready for the next source.
    func commitSketchOffset() {
        guard case .sketching(let sketchID, .offset) = mode,
              canCommitSketchOffset
        else { return }
        // Offsetting ADDS geometry, so downstream profiles keep resolving; the
        // sketch rebuild still runs so a dependent feature sees the new loop.
        session.performWithSketchRebuild(asDrawnGeometry(AddSketchEntitiesCommand(
            sketchID: sketchID,
            entities: sketchOffsetPreview,
            title: L("Offset Edge")
        ), sketchID: sketchID), sketchID: sketchID)
        resetSketchOffsetState()
    }

    /// Cancel: drop the source and preview; the tool stays armed.
    func cancelSketchOffsetSource() {
        resetSketchOffsetState()
    }

    func cancelSketchOffset() {
        resetSketchOffsetState()
        deselectSketchTool()
    }

    /// State only — never touches `selection` (gotcha 7: internal cleanup
    /// paths that write to `selection` make Delete delete the wrong thing).
    func resetSketchOffsetState() {
        sketchOffsetSeedIDs = []
        sketchOffsetTapPoint = nil
        sketchOffsetPreview = []
        sketchOffsetHandle = nil
        sketchOffsetFailed = false
        sketchOffsetDrag = nil
    }

    /// A drag landing on an entity edits it instead of drawing: control
    /// points (endpoints/centers/handles) win, then the entity body
    /// (translate). Selects the grabbed entity.
    func beginSketchEntityDrag(at raw: SIMD2<Double>, in sketch: Sketch) -> Bool {
        if let (id, center) = migratedRectangleCenter(at: raw, in: sketch),
           let edges = RectangleConstruction.dimensionEdges(containing: id, in: sketch) {
            selectedSketchEntityIDs = []
            selectedSketchPoints = [.init(entityID: id, role: .center)]
            sketchGizmoDrag = SketchGizmoDrag(kind: .move, sketchID: sketch.id,
                originals: sketch.entities.filter { edges.contains($0.id) }, baselineSketch: sketch,
                pivot: center, grabPoint: raw)
            sketchStrokeStart = nil
            pendingEntity = nil
            return true
        }
        // Coincident centers have equal hit distances. Keep the explicitly
        // selected circle as the drag target instead of choosing entity order.
        let selectedCenterControl: SketchHitTester.ControlHit? = {
            guard let id = selectedCircleCenterID,
                  let entity = sketchEntity(id, in: sketch),
                  case let .circle(_, center, _) = entity,
                  simd_distance(raw, center) <= controlPointTolerance else { return nil }
            return .init(entity: entity, kind: .center, point: center,
                         distance: simd_distance(raw, center))
        }()
        let control = selectedCenterControl ?? SketchHitTester.nearestControlPoint(
            to: raw, in: sketch.entities, tolerance: controlPointTolerance
        )
        let body = control == nil ? SketchHitTester.nearestEntity(
            to: raw, in: sketch.entities, tolerance: entityPickTolerance
        ) : nil
        guard let entity = control?.entity ?? body?.entity else { return false }
        if case .rectCorner? = control?.kind,
           sketch.constraints.contains(where: { $0.kind == .fixed && $0.refs == [.init(entityID: entity.id, role: .center)] }),
           Set(sketch.dimensions.filter { $0.refs.contains(where: { $0.entityID == entity.id }) }.map(\.kind)) == [.horizontal, .vertical],
           let prepared = RectangleConstruction.prepareCenterRotation(sketch, id: entity.id,
                edgeIDs: [entity.id, UUID(), UUID(), UUID()]),
           let edges = RectangleConstruction.dimensionEdges(containing: entity.id, in: prepared) {
            selectedSketchPoints = []
            selectedSketchEntityIDs = [entity.id]
            sketchGizmoDrag = SketchGizmoDrag(kind: .rotate, sketchID: sketch.id,
                originals: prepared.entities.filter { edges.contains($0.id) }, baselineSketch: prepared,
                pivot: Self.entityCenter(entity), grabPoint: raw,
                replacementBefore: sketch, directRectangleCorner: true)
            sketchStrokeStart = nil
            pendingEntity = nil
            return true
        }
        if (control?.kind == .lineStart || control?.kind == .lineEnd),
           (sketch.rotatedRectangleEdges.values.contains(where: { $0.contains(entity.id) })
            || selectedSketchPoints.contains(.init(entityID: entity.id,
                role: control?.kind == .lineStart ? .endpointA : .endpointB))) {
            // Keep the grabbed endpoint, not its entire edge, selected.
            // This also applies to a directly selected ordinary endpoint after
            // Disconnect. Adding its parent creates a false zero-distance label.
            selectedSketchEntityIDs.removeAll()
            selectedSketchPoints = [.init(entityID: entity.id,
                role: control?.kind == .lineStart ? .endpointA : .endpointB)]
        } else if mode.sketchTool == nil, control?.kind == .center, case .circle = entity,
                  selectedSketchPoints.contains(.init(entityID: entity.id, role: .center)) {
            // A disarmed selected center remains point-only while translating.
            // Armed Circle retains its creation readout during center movement.
            selectedSketchEntityIDs.removeAll()
            selectedSketchPoints = [.init(entityID: entity.id, role: .center)]
        } else if control?.kind == .center, case .rect = entity {
            selectedSketchEntityIDs.removeAll()
            selectedAxisRectangleEdge = nil
            selectedSketchPoints = [.init(entityID: entity.id, role: .center)]
        } else {
            if case .rect = entity {
                selectedSketchPoints.remove(.init(entityID: entity.id, role: .center))
                if let index = RectangleConstruction.nearestAxisEdge(entity, to: raw) {
                    selectedAxisRectangleEdge = (entity.id, index)
                }
            }
            if !selectedSketchEntityIDs.contains(entity.id) {
                selectedSketchEntityIDs = [entity.id]
            }
        }
        sketchEntityDrag = SketchEntityDrag(
            sketchID: sketch.id,
            control: control?.kind,
            before: entity,
            grabPoint: raw,
            baseline: sketch.entities
        )
        sketchStrokeStart = nil
        pendingEntity = nil
        return true
    }

    func updateSketchEntityDrag(raw: SIMD2<Double>) {
        guard var drag = sketchEntityDrag, let sketch = activeSketch else { return }
        if let design = drag.splineDesign, let control = drag.control {
            updateSplineDesignDrag(&drag, design: design, control: control, raw: raw, sketch: sketch)
            return
        }

        if drag.control == .center, case let .rect(id, lo, hi) = drag.before {
            var baseline = sketch
            baseline.entities = drag.baseline
            let others = Sketch(plane: sketch.plane,
                entities: drag.baseline.filter { $0.id != id })
            let center = (lo + hi) / 2
            let target = SnapEngine.snap(center + raw - drag.grabPoint, in: others,
                options: sketchSnapOptions, tolerance: sketchSnapTolerance).point
            let solved = SketchSolverBridge.solveAxisRectangleTranslation(
                baseline, id: id, delta: target - center)
            if (solved == nil || solved == drag.baseline),
               simd_distance(target, center) > 2 * worldPerPoint, !drag.showedBlockedNotice {
                showNotice(L("Locked or constrained sketch parts can't be moved."))
                drag.showedBlockedNotice = true
                sketchEntityDrag = drag
            }
            guard let solved else { return }
            guard solved != drag.baseline || drag.pushed else { return }
            let command = UpdateSketchEntitiesCommand(sketchID: drag.sketchID,
                before: drag.baseline, after: solved)
            if drag.pushed { session.amend(command) }
            else { session.perform(command); drag.pushed = true }
            sketchEntityDrag = drag
            session.scheduleLiveSketchRebuild(sketchID: drag.sketchID)
            return
        }

        // Solve-on-edit (plan §C1): when the sketch carries constraints or
        // dimensions, route a control-point drag through the solver so
        // constrained geometry holds and under-constrained geometry follows.
        if drag.control != nil,
           !(sketch.constraints.isEmpty && sketch.dimensions.isEmpty) {
            updateSolvedSketchEntityDrag(&drag, raw: raw, sketch: sketch)
            return
        }

        // Body drag: when this entity has constraints, dimensions, or
        // non-disconnected proximity welds, translate it rigidly through the
        // solver so welded and tangent neighbours follow instead of tearing off.
        if drag.control == nil {
            var baseline = sketch
            baseline.entities = drag.baseline
            if SketchSolverBridge.hasBodyLinks(for: drag.before.id, in: baseline) {
                var delta = raw - drag.grabPoint
                let snapped = SIMD2(
                    GridScale.snap(delta.x, step: gridSpacingMM),
                    GridScale.snap(delta.y, step: gridSpacingMM)
                )
                if AppSettings.shared.snapToGrid, abs(delta.x - snapped.x) < gridCaptureWindow { delta.x = snapped.x }
                if AppSettings.shared.snapToGrid, abs(delta.y - snapped.y) < gridCaptureWindow { delta.y = snapped.y }
                let solved = SketchSolverBridge.solveEntityTranslation(
                    baseline, id: drag.before.id, delta: delta)
                if (solved == nil || solved == drag.baseline),
                   simd_length(delta) > 2 * worldPerPoint, !drag.showedBlockedNotice {
                    showNotice(L("Locked or constrained sketch parts can't be moved."))
                    drag.showedBlockedNotice = true
                    sketchEntityDrag = drag
                }
                guard let solved else { return }
                guard solved != drag.baseline || drag.pushed else { return }
                let command = UpdateSketchEntitiesCommand(
                    sketchID: drag.sketchID, before: drag.baseline, after: solved)
                if drag.pushed { session.amend(command) }
                else { session.perform(command); drag.pushed = true }
                sketchEntityDrag = drag
                session.scheduleLiveSketchRebuild(sketchID: drag.sketchID)
                return
            }
        }

        let after: SketchEntity
        if let control = drag.control {
            // Snap against the rest of the sketch (not the dragged entity —
            // its own points would pin the handle in place).
            let others = Sketch(
                plane: sketch.plane,
                entities: sketch.entities.filter { $0.id != drag.before.id }
            )
            // Points first, else each axis catches the rest of the sketch's
            // key points or a grid line, with violet guides (as a spline
            // point drag does).
            if let last = drag.lastRaw {
                let move = raw - last
                if abs(move.x) > 1e-9 { drag.heading.x = move.x > 0 ? 1 : -1 }
                if abs(move.y) > 1e-9 { drag.heading.y = move.y > 0 ? 1 : -1 }
            }
            drag.lastRaw = raw
            sketchEntityDrag = drag
            let guided = axisGuideSnappedPoint(raw: raw, in: others, heading: drag.heading)
            activeGuides = guided.guides
            after = SketchHitTester.applying(control, at: guided.point, to: drag.before)
        } else {
            // Body translate: grid-capture each axis, like the extrude drag.
            var delta = raw - drag.grabPoint
            let snapped = SIMD2(
                GridScale.snap(delta.x, step: gridSpacingMM),
                GridScale.snap(delta.y, step: gridSpacingMM)
            )
            if AppSettings.shared.snapToGrid, abs(delta.x - snapped.x) < gridCaptureWindow { delta.x = snapped.x }
            if AppSettings.shared.snapToGrid, abs(delta.y - snapped.y) < gridCaptureWindow { delta.y = snapped.y }
            after = SketchHitTester.translated(drag.before, by: delta)
        }
        let current = sketch.entities.first { $0.id == drag.before.id }
        guard after != current else { return }
        let command = UpdateSketchEntityCommand(
            sketchID: drag.sketchID, before: drag.before, after: after
        )
        if drag.pushed {
            session.amend(command)
        } else {
            session.perform(command)
            drag.pushed = true
            sketchEntityDrag = drag
        }
        session.scheduleLiveSketchRebuild(sketchID: drag.sketchID)
    }

    /// Solver point role a grabbed control moves; nil keeps the nearest-point pull.
    static func solverRole(for control: SketchHitTester.ControlKind?) -> PointRole? {
        switch control {
        case .center: return .center
        case .arcStart, .lineStart: return .endpointA
        case .arcEnd, .lineEnd: return .endpointB
        default: return nil
        }
    }

    /// Solve-on-edit drag frame (plan §C1): pull the grabbed control point
    /// toward the drag target through the constraint solver, then coalesce the
    /// whole solved sketch into ONE amendable `UpdateSketchEntitiesCommand`.
    /// Fully-defined (zero-DOF) geometry refuses to move — the solve is a
    /// no-op and the geometry springs back to its baseline.
    func updateSolvedSketchEntityDrag(
        _ drag: inout SketchEntityDrag, raw: SIMD2<Double>, sketch: Sketch
    ) {
        // Target for the grabbed point: snap against the OTHER entities (its own
        // points would pin the handle in place), matching the direct path.
        let others = Sketch(
            plane: sketch.plane,
            entities: drag.baseline.filter { $0.id != drag.before.id }
        )
        let target = SnapEngine.snap(raw, in: others, options: sketchSnapOptions, tolerance: sketchSnapTolerance).point

        // Always solve from the fixed pre-drag baseline so the target is
        // absolute and the result is deterministic across frames.
        var baselineSketch = sketch
        baselineSketch.entities = drag.baseline
        let outcome = SketchSolverBridge.solveOutcome(
            baselineSketch, movingEntity: drag.before.id, dragTarget: target,
            knownDOF: drag.structuralDOF,
            dragRole: Self.solverRole(for: drag.control)
        )
        // Conflicting constraint system: the solver's output is a best-fit
        // COMPROMISE that satisfies nothing, and amending it into the
        // document every drag frame was review R2-3 — the sketch visibly
        // "melted" toward the compromise. Hold the baseline (spring back)
        // and badge the conflict instead, the same gate planegcs applies
        // before updating geometry (docs/FREECAD_PLAYBOOK.md S1).
        guard outcome.structuralResidual <= Self.overConstraintTolerance else {
            // Attribute once per conflict episode: the structural system does
            // not change while dragging (only geometry moves), so the guilty
            // set is stable until the flag clears.
            if !sketchSolveConflict {
                sketchConflictAttribution = SketchSolverBridge.conflictAttribution(
                    baselineSketch, tolerance: Self.overConstraintTolerance)
            }
            sketchSolveConflict = true
            return
        }
        sketchSolveConflict = false
        if !sketchConflictAttribution.isEmpty { sketchConflictAttribution = .init() }
        let (solved, dof) = (outcome.entities, outcome.dof)
        if drag.structuralDOF == nil {
            drag.structuralDOF = dof
            sketchEntityDrag = drag // remembered even when the sketch is rigid
        }

        // Rigid sketch: refuse to move (no-op / spring back to baseline).
        guard dof > 0 else { return }
        guard solved != drag.baseline || drag.pushed else { return }

        let command = UpdateSketchEntitiesCommand(
            sketchID: drag.sketchID, before: drag.baseline, after: solved
        )
        if drag.pushed {
            session.amend(command)
        } else {
            session.perform(command)
            drag.pushed = true
        }
        sketchEntityDrag = drag
        session.scheduleLiveSketchRebuild(sketchID: drag.sketchID)
    }

    func resetLineArcStrokeState() {
        strokeRawSamples = []
        strokeTangentAnchor = nil
        strokeFrozenTangent = nil
        automaticStrokeDrawsArc = false
        lastShakeToggleSampleCount = 0
        strokeGuideHeading = SIMD2(1, 1)
        strokeGuideLastRaw = nil
    }

    /// Automatic Line/Arc detection distances, in screen points only. Fixed
    /// millimetre floors (2 mm chord, 1 mm bow, 0.5 mm legs) made arcs
    /// impossible when zoomed in on a fine grid: a fresh design at a 0.05 mm
    /// grid draws sub-millimetre strokes, so a bowed stroke never switched.
    nonisolated static func lineArcThresholds(worldPerPoint: Double)
        -> (minLeg: Double, minChord: Double, minBow: Double, minTangent: Double) {
        let w = max(worldPerPoint, 1e-9)
        return (8 * w, 24 * w, 12 * w, 6 * w)
    }

    func syncLineArcMode(for tool: SketchTool?) {
        if tool == .arc {
            lineArcMode = .arc
        } else if tool == .line, lineArcMode == .arc {
            lineArcMode = .automatic
        }
    }

    func setLineArcMode(_ newMode: LineArcMode) {
        lineArcMode = newMode
        guard case .sketching(let id, let currentTool) = mode,
              currentTool == .line || currentTool == .arc else { return }
        clearChain()
        resetLineArcStrokeState()
        mode = .sketching(id, tool: newMode == .arc ? .arc : .line)
    }

    /// Escape abandons only the unfinished line continuation. A second Escape
    /// disarms Line, matching the native two-stage workflow; committed segments
    /// and the document's undo stack are untouched.
    func cancelLineInput() {
        guard mode.sketchTool == .line, editingDimension == nil else { return }
        if chainAnchor != nil {
            clearChain()
        } else {
            deselectSketchTool()
        }
    }

    /// Rectangle Escape first discards unfinished placement, then disarms the
    /// tool. Neither step mutates committed geometry or creates history.
    func cancelRectangleInput() {
        guard mode.sketchTool == .rect, editingDimension == nil else { return }
        if hasPendingRectangle {
            clearRectanglePlacement()
        } else {
            deselectSketchTool()
        }
    }

    /// Native Delete finishes Line without deleting the last committed segment.
    /// Numeric editing owns its own Delete key and must not disarm the tool.
    func deleteLineInput() {
        guard mode.sketchTool == .line, editingDimension == nil else { return }
        deselectSketchTool()
    }

    /// Return finishes the current open polyline without placing another
    /// segment. Native keeps Line armed, so the next empty or endpoint tap can
    /// start a new chain while the committed geometry and history remain.
    func finishLineInput() {
        guard mode.sketchTool == .line, editingDimension == nil else { return }
        clearChain()
    }

    /// Escape disarms the Arc tool; a following Escape may leave sketch mode.
    func cancelArcInput() {
        guard case .sketching(let id, tool: .arc) = mode,
              editingDimension == nil else { return }
        resetLineArcStrokeState()
        activeGuides = []
        activeSnap = nil
        mode = .sketching(id, tool: nil)
    }

    /// Native Circle Escape disarms while retaining the completed size selection.
    /// Dimension-field cancellation owns Escape first; no document history here.
    func cancelCircleInput() {
        guard mode.sketchTool == .circle, editingDimension == nil else { return }
        pendingEntity = nil
        sketchStrokeStart = nil
        sketchStrokeCurrent = nil
        activeGuides = []
        activeSnap = nil
        pendingInferredConstraints = []
        deselectSketchTool()
    }

    func clearChain() {
        freshLineSizingID = nil
        chainAnchor = nil
        chainStart = nil
        chainStartEntityID = nil
        _ = clearLinePreviewIfNeeded()
    }

    /// The pointer moved. True when the grid moved with it.
    func updateHoveredSketchTile(ray: Ray?) -> Bool {
        var plane: SketchPlane?
        if case .pickingSketchPlane = mode, let ray,
           let hit = PlanePicking.pick(ray: ray, tiles: worldPlaneTiles) {
            plane = hit.tile.plane
        }
        guard plane != hoveredSketchTile else { return false }
        hoveredSketchTile = plane
        return true
    }

    /// Space (help article, "Keyboard and mouse"): start a sketch on what is
    /// under the pointer. While the plane rectangles are up that includes
    /// them, and keeps the chosen tool; otherwise a construction plane,
    /// planar face or the grid, with Line armed. The pointed-at plane wins
    /// over a selection or an earlier plane. Nothing hovered, or a curved
    /// wall, is a no-op.
    func sketchOnHoveredPlane() -> Bool {
        guard let ray = hoverRay, !mode.isSketching else { return false }
        let tool: SketchTool?
        let picking: Bool
        if case .pickingSketchPlane(let armed) = mode {
            tool = armed
            picking = true
        } else {
            tool = .line
            picking = false
        }
        guard case .plane(let plane) = sketchTarget(under: ray, originTiles: picking) else { return false }
        sketch(on: plane, tool: tool)
        return true
    }

    /// Pointer/Pencil-hover previews for tap-built sketch tools. An arc's third
    /// point is the hovered point after its two endpoints; Line and Rectangle
    /// retain their existing rubber-band previews below. A nil ray keeps an
    /// arc's last valid shape and clears only the transient line preview.
    @discardableResult
    func updateLinePreview(ray: Ray?) -> Bool {
        if mode.sketchTool == .spline { return false }
        // Before the first click, identify the point the line would start on.
        // This is feedback only: do not create an anchor, segment or undo entry.
        if mode.sketchTool == .line, sketchStrokeStart == nil {
            let previous = activeSnap
            if let ray, let sketch = activeSketch, let raw = rawSketchPoint(from: ray) {
                let snap = SnapEngine.snap(raw, in: sketch,
                    faceLoops: activeFaceSnapLoops(), distant: activeDistantSnap(), options: sketchSnapOptions, tolerance: sketchSnapTolerance)
                activeSnap = snap.snappedToPoint ? (snap.kind, snap.point) : nil
            } else {
                activeSnap = nil
            }
            lineSnapHoverActive = activeSnap != nil
            return previous?.kind != activeSnap?.kind || previous?.point != activeSnap?.point
        }
        if mode.sketchTool == .rect, hasPendingRectangle {
            let before = rectanglePreview
            let previousEntity = pendingEntity
            if let ray, var point = sketchPoint(from: ray) {
                // The height point snaps like a drawing stroke (violet axis
                // guides); the tap in `handleRectangleTap` commits the same.
                if let raw = rawSketchPoint(from: ray) {
                    let guided = strokeGuideSnappedPoint(raw: raw, start: rectangleBaseline?.b)
                    point = guided.point
                    activeGuides = guided.guides
                }
                sketchStrokeCurrent = point
                if rectangleType == .threePoint, let start = rectangleBaseline?.a {
                    updateRectanglePreview(from: start, to: point)
                }
            } else {
                pendingEntity = nil
                activeGuides = []
                rectanglePreview = rectangleBaseline.map {
                    [.line(id: rectangleIDs[0], a: $0.a, b: $0.b)]
                } ?? []
            }
            return before != rectanglePreview || previousEntity != pendingEntity
        }
        return clearLinePreviewIfNeeded()
    }

    @discardableResult
    func clearLinePreviewIfNeeded() -> Bool {
        guard lineSnapHoverActive else { return false }
        lineSnapHoverActive = false
        pendingEntity = nil
        sketchStrokeStart = nil
        sketchStrokeCurrent = nil
        activeSnap = nil
        activeGuides = []
        return true
    }

    /// A small "+" marker (world-space segment pairs) at a rectangle's first
    /// corner while it is being drawn.
    nonisolated static func anchorMarkerSegments(
        at anchor: SIMD2<Double>, on plane: SketchPlane
    ) -> [SIMD3<Float>] {
        let arm = 0.22
        let pts = [
            anchor + SIMD2(-arm, 0), anchor + SIMD2(arm, 0),
            anchor + SIMD2(0, -arm), anchor + SIMD2(0, arm),
        ]
        return pts.map {
            let w = plane.toWorld($0)
            return SIMD3(Float(w.x), Float(w.y), Float(w.z))
        }
    }
}
