//
//  EditorViewModel+SketchTools.swift
//  modlr3d
//
//  Extracted from EditorViewModel.swift: Spline tool/strokes, circle/ellipse/polygon, live dims, auto-constraint, sketch selection/drag.
//

import Foundation
import SwiftData
import Observation
import os
import simd
import Euclid
import ImageIO

extension EditorViewModel {
    func setSplineType(_ type: SplineType) {
        guard splineType != type else { return }
        clearSplinePlacement()
        splineType = type
    }

    /// Escape with Spline armed: drop a stroke in flight, else disarm.
    func cancelSplineInput() {
        guard mode.sketchTool == .spline, editingDimension == nil else { return }
        if splineStroke != nil {
            clearSplinePlacement()
        } else {
            deselectSketchTool()
        }
    }

    /// Drops a stroke in flight and its preview (a stroke cut short by a
    /// tool switch or leaving the sketch leaves nothing behind).
    func clearSplinePlacement() {
        splinePreviewPoints = []
        splineStroke = nil
        if case let .spline(id, _, _)? = pendingEntity, id == splinePreviewID { pendingEntity = nil }
        if case let .line(id, _, _)? = pendingEntity, id == splinePreviewID { pendingEntity = nil }
    }

    /// A tap with Spline armed on empty canvas places nothing: it clears the
    /// picked design points.
    func handleSplineTap() {
        selectedSplinePoints = []
    }

    /// The open spline of the current type whose first or last point is
    /// under `raw` (the nearest design control) and not picked, which a
    /// Spline stroke extends. A picked end is dragged instead.
    func splineExtensionTarget(
        at raw: SIMD2<Double>, in sketch: Sketch
    ) -> (entity: SketchEntity, design: SplineDesign, atStart: Bool)? {
        guard mode.sketchTool == .spline,
              let hit = splineDesignControl(at: raw, in: sketch),
              case let .splinePoint(index) = hit.kind,
              !hit.design.closed, hit.design.type == splineType,
              hit.design.points.count >= 2,
              index == 0 || index == hit.design.points.count - 1,
              !selectedSplinePoints.contains(.init(entityID: hit.entity.id, index: index))
        else { return nil }
        return (hit.entity, hit.design, index == 0)
    }

    /// Starts a Spline stroke; returns the point it draws from.
    func beginSplineStroke(at point: SIMD2<Double>, raw: SIMD2<Double>) -> SIMD2<Double> {
        splineStroke = nil
        if let sketch = activeSketch, let target = splineExtensionTarget(at: raw, in: sketch) {
            let stroke = SplineStroke(entityID: target.entity.id, design: target.design,
                                      storedDesign: sketch.splineDesigns[target.entity.id],
                                      startRaw: raw, atStart: target.atStart)
            splineStroke = stroke
            refreshSplineStrokePreview(pen: nil)
            return stroke.design.points[stroke.endIndex]
        }
        splineStroke = SplineStroke(
            entityID: nil, design: SplineDesign(type: splineType, points: [point], closed: false),
            storedDesign: nil, startRaw: raw)
        refreshSplineStrokePreview(pen: nil)
        return point
    }

    func updateSplineStroke(pen: SIMD2<Double>, raw: SIMD2<Double>?) {
        if var stroke = splineStroke, stroke.entityID == nil, stroke.design.type == .fit,
           stroke.startDirection == nil, let raw {
            let heading = raw - stroke.startRaw
            if simd_length(heading) > 12 * worldPerPoint {
                stroke.startDirection = simd_normalize(heading)
                splineStroke = stroke
            }
        }
        refreshSplineStrokePreview(pen: pen)
    }

    /// The live segment: the spline through the design points plus the pen.
    func refreshSplineStrokePreview(pen: SIMD2<Double>?) {
        guard let stroke = splineStroke else { return }
        let design = pen.map(stroke.design(endingAt:)) ?? stroke.design
        splinePreviewPoints = design.points
        pendingEntity = design.points.count >= 2
            ? .spline(id: splinePreviewID, points: SplineConstruction.bake(design), closed: false)
            : nil
    }

    func endSplineStroke(at releaseEnd: SIMD2<Double>, raw: SIMD2<Double>?,
                                 sketchID: SketchID, in sketch: Sketch) {
        guard let stroke = splineStroke else { return }
        // Commit the end the live preview showed (same snap), when it showed one.
        let previewEnd = stroke.atStart ? splinePreviewPoints.first : splinePreviewPoints.last
        let end = splinePreviewPoints.count == stroke.design.points.count + 1
            ? previewEnd ?? releaseEnd : releaseEnd
        splineStroke = nil
        splinePreviewPoints = []
        let tolerance = sketchSnapTolerance
        // A press on a spline's end that barely moved is a tap: select that
        // point (a fit point shows its tangent handle).
        if let id = stroke.entityID, simd_length((raw ?? end) - stroke.startRaw) < tolerance {
            selectedSplinePoints = [.init(entityID: id, index: stroke.endIndex)]
            return
        }
        // `from` is the end drawn from, `other` the opposite end (landing on
        // it closes the spline).
        let points = stroke.design.points
        guard let from = points.indices.contains(stroke.endIndex) ? points[stroke.endIndex] : nil,
              let other = stroke.atStart ? points.last : points.first,
              simd_length(end - from) > tolerance else { return }
        var design = stroke.design
        if stroke.entityID != nil, design.points.count >= 3, simd_length(end - other) <= tolerance {
            design.closed = true
        } else {
            design = stroke.design(endingAt: end)
        }
        let baked = SplineConstruction.bake(design)
        if let id = stroke.entityID {
            guard let before = sketch.entities.first(where: { $0.id == id }) else { return }
            // Extending makes the old end interior (its role now names the
            // new end); closing leaves no ends at all. References to those
            // ends go in the same undo step, or the next solve would pull the
            // spline back.
            let staleRoles: Set<PointRole> = design.closed ? [.endpointA, .endpointB]
                : stroke.atStart ? [.endpointA] : [.endpointB]
            let isStale: (ConstraintRef) -> Bool = { $0.entityID == id && staleRoles.contains($0.role) }
            var commands: [DocumentCommand] = []
            let keptConstraints = sketch.constraints.filter { !$0.refs.contains(where: isStale) }
            let keptEndpoints = sketch.disconnectedEndpoints.filter { !isStale($0) }
            if keptConstraints.count != sketch.constraints.count
                || keptEndpoints.count != sketch.disconnectedEndpoints.count {
                commands.append(DisconnectSketchEndpointsCommand(
                    sketchID: sketchID,
                    beforeConstraints: sketch.constraints, afterConstraints: keptConstraints,
                    beforeEndpoints: sketch.disconnectedEndpoints, afterEndpoints: keptEndpoints))
            }
            for (index, dimension) in sketch.dimensions.enumerated().reversed()
            where dimension.refs.contains(where: isStale) {
                commands.append(RemoveSketchDimensionCommand(
                    sketchID: sketchID, dimension: dimension, index: index))
            }
            commands.append(UpdateSketchEntityCommand(
                sketchID: sketchID, before: before,
                after: .spline(id: id, points: baked, closed: design.closed),
                splineDesignChange: .init(before: stroke.storedDesign, after: design),
                title: L("Edit Spline")))
            session.perform(commands.count == 1
                ? commands[0] : CompositeCommand(title: L("Edit Spline"), commands: commands))
            session.rebuildForSketchChange(sketchID)
            return
        }
        // A new spline is a `.spline` even with two points (consumers draw,
        // profile and build it as a straight span), so it keeps its design
        // and the next stroke can extend it.
        pendingInferredConstraints = []
        commitDrawnEntity(.spline(id: UUID(), points: baked, closed: false),
                          sketchID: sketchID, in: sketch, splineDesign: design)
    }

    func setRectangleType(_ type: RectangleType) {
        clearRectanglePlacement()
        editingDimension = nil
        rectangleType = type
    }

    /// The tools drawn by a drag from the centre.
    nonisolated static func isCenterDrawnTool(_ tool: SketchTool?) -> Bool {
        tool == .circle || tool == .ellipse || tool == .polygon
    }

    /// Circle, Ellipse and Polygon are DRAWN (a drag from the centre), never
    /// placed by two taps. A tap on geometry selects it before reaching
    /// here; a tap on empty space clears the selection and draws nothing.
    func handleCenterShapeTap(ray: Ray) {
        guard case .sketching = mode else { return }
        clearChain()
        selectedSketchEntityIDs.removeAll()
        selectedSketchPoints.removeAll()
        selectedRectangleCorner = nil
        selectedConstraintID = nil
        selectedDimensionID = nil
    }

    func clearRectanglePlacement() {
        rectangleBaseline = nil
        rectangleBaselineDimension = nil
        rectanglePreview = []
        rectangleIDs = (0..<4).map { _ in UUID() }
        if mode.sketchTool == .rect {
            pendingEntity = nil
            sketchStrokeStart = nil
            sketchStrokeCurrent = nil
            activeSnap = nil
            activeGuides = []
            pendingInferredConstraints = []
        }
    }

    func updateRectanglePreview(from start: SIMD2<Double>, to end: SIMD2<Double>) {
        if let base = rectangleBaseline {
            rectanglePreview = RectangleConstruction.threePoint(
                a: base.a, b: base.b, heightPoint: end, ids: rectangleIDs)
            if rectanglePreview.isEmpty {
                rectanglePreview = [.line(id: rectangleIDs[0], a: base.a, b: base.b)]
            }
        } else {
            rectanglePreview = [.line(id: rectangleIDs[0], a: start, b: end)]
        }
    }

    func placeThreePointRectangle(from start: SIMD2<Double>, to end: SIMD2<Double>,
                                          sketchID: SketchID) {
        guard let base = rectangleBaseline else {
            guard simd_length(end - start) > 1e-3 else { return }
            rectangleBaseline = (start, end)
            rectanglePreview = [.line(id: rectangleIDs[0], a: start, b: end)]
            return
        }
        let edges = RectangleConstruction.threePoint(a: base.a, b: base.b,
                                                    heightPoint: end, ids: rectangleIDs)
        guard edges.count == 4 else { return }
        let constraints = RectangleConstruction.constraints(for: edges)
        guard let before = activeSketch, before.id == sketchID else { return }
        var after = before
        after.entities += edges
        after.constraints += constraints
        // Persist the ordered rectangle identity without center-sizing intent.
        // Its center is a control, not a new geometric entity or default Lock.
        after.rotatedRectangleEdges[edges[0].id] = edges.map(\.id)
        if let dimension = rectangleBaselineDimension {
            after.dimensions.append(dimension)
        }
        session.perform(asDrawnGeometry(
            ReplaceSketchGeometryCommand(title: L("Draw Rectangle"), before: before, after: after),
            sketchID: sketchID))
        clearRectanglePlacement()
        // Keep the whole completed rectangle selected, exposing its two
        // adjacent lengths without automatically opening a keypad.
        selectedSketchEntityIDs = Set(edges.map(\.id))
        selectedSketchPoints = [.init(entityID: edges[0].id, role: .center)]
        session.save()
    }

    func handleRectangleTap(ray: Ray) {
        guard case .sketching(let sketchID, _) = mode,
              let point = sketchPoint(from: ray), let sketch = activeSketch else { return }
        editingDimension = nil
        // Three-Point: once a DRAGGED baseline is down, a tap sets the height
        // (as a second drag would). A tap never starts a rectangle.
        if rectangleType == .threePoint, let base = rectangleBaseline {
            var height = point
            if let raw = rawSketchPoint(from: ray) {
                height = strokeGuideSnappedPoint(raw: raw, start: base.b).point
            }
            activeGuides = []
            resetLineArcStrokeState()
            placeThreePointRectangle(from: base.a, to: height, sketchID: sketchID)
            return
        }
        // Otherwise a tap with the tool armed selects the corner, edge or
        // centre under it so it can be resized right away, with the tool
        // still armed for the next rectangle. An empty tap clears
        // the selection.
        clearRectanglePlacement()
        if let raw = rawSketchPoint(from: ray), selectSketchGeometryTap(at: raw, in: sketch) { return }
        selectedSketchEntityIDs.removeAll()
        selectedSketchPoints.removeAll()
        selectedRectangleCorner = nil
    }

    func inferSketchInput(tool: SketchTool, anchor: SIMD2<Double>,
                                  current: SIMD2<Double>, existing: [SketchEntity],
                                  settings: AutoConstraintSettings) -> AutoConstraintEngine.Result {
        if tool == .line {
            return AutoConstraintEngine.inferLineInput(anchor: anchor, current: current,
                existing: existing, settings: settings,
                guideLines: AppSettings.shared.snapToSketchGuidelines,
                guideDistanceTolerance: 4 * worldPerPoint)
        }
        return AutoConstraintEngine.infer(tool: tool, anchor: anchor, current: current,
                                         existing: existing, settings: settings)
    }

    func saveAutoConstrainSettings() {
        if let data = try? JSONEncoder().encode(autoConstrainSettings) {
            UserDefaults.standard.set(data, forKey: Self.autoConstrainDefaultsKey)
        }
    }

    func loadAutoConstrainSettings() {
        guard let data = UserDefaults.standard.data(forKey: Self.autoConstrainDefaultsKey),
              let decoded = try? JSONDecoder().decode(AutoConstraintSettings.self, from: data)
        else { return }
        autoConstrainSettings = decoded
    }

    /// DOF markers for every point of the ACTIVE sketch (empty when not
    /// sketching or no active sketch). Reuses `SketchSolverBridge.pointStates`
    /// (a full solve + null-space eigen decomposition), memoized per document
    /// revision; the overlay reprojects each cached marker on camera moves.
    func migratedRectangleEdgeIDs(in sketch: Sketch) -> Set<UUID> {
        let lineIDs = Set(sketch.entities.compactMap { entity -> UUID? in
            if case .line = entity { return entity.id }
            return nil
        })
        return Set(sketch.rotatedRectangleEdges.values.filter {
            $0.count == 4 && Set($0).count == 4 && Set($0).isSubset(of: lineIDs)
        }.flatMap { $0 })
    }

    /// An arc is solved as centre, radius and sweep, so its ends are not
    /// solver points of their own; they still get the dot every other end
    /// shows. An end already marked (a joined line or spline end) keeps that
    /// marker. Green once the arc is fully defined (the memoised report, so
    /// not cached with the solver points: the report lands later).
    func arcEndMarkers(in sketch: Sketch, besides existing: [SketchPointMarker]) -> [SketchPointMarker] {
        let defined = definitionMemo.flatMap { $0.sketch == sketch ? $0.report.states : nil } ?? [:]
        // Where the ends are changes only with the document; only their
        // colour waits on the memoised definition report.
        let cc = session.changeCount
        let ends: [(id: UUID, role: PointRole, world: SIMD3<Float>)]
        if let cache = arcEndCache, cache.changeCount == cc, cache.sketchID == sketch.id {
            ends = cache.ends
        } else {
            var found: [(id: UUID, role: PointRole, world: SIMD3<Float>)] = []
            for case let .arc(id, center, radius, start, end) in sketch.entities {
                for (role, angle) in [(PointRole.endpointA, start), (.endpointB, end)] {
                    let w = SIMD3<Float>(sketch.plane.toWorld(
                        SketchEntity.arcPoint(center: center, radius: radius, angle: angle)))
                    if existing.contains(where: { simd_distance($0.world, w) < 1e-4 })
                        || found.contains(where: { simd_distance($0.world, w) < 1e-4 }) { continue }
                    found.append((id, role, w))
                }
            }
            arcEndCache = (cc, sketch.id, found)
            ends = found
        }
        return ends.map {
            SketchPointMarker(id: "\($0.id):\($0.role.rawValue)", world: $0.world,
                              state: defined[$0.id] == true ? .constrained : .free,
                              isRectangleCorner: false)
        }
    }

    /// Shared projected bounds for direct-touch delivery through the viewport.
    /// Mouse/accessibility delivery may instead invoke the SwiftUI button.
    func toggleRectangleCenterLock(at point: CGPoint) -> Bool {
        let half = Self.rectangleCenterLockHitSize / 2
        for marker in sketchRectangleCenterLockMarkers {
            guard let center = cameraControl?.worldToScreenPoint(SIMD3<Double>(marker.world)),
                  abs(point.x - center.x) <= half,
                  abs(point.y - center.y - Self.rectangleCenterLockOffset) <= half else { continue }
            toggleRectangleCenterLock()
            return true
        }
        return false
    }

    /// Native direct Lock finishes the point selection; direct Unlock leaves
    /// it selected so the now-free center is immediately available to move.
    func toggleRectangleCenterLock() {
        guard !sketchRectangleCenterLockMarkers.isEmpty else { return }
        // Release may retain the rectangle's edges to show its two sizes.
        // The direct padlock acts on the selected center, not those edges.
        let circleID = selectedCircleCenterID
        selectedSketchEntityIDs.removeAll()
        let unlocking = canUnlockSketchSelection
        toggleSketchSelectionLock()
        if !unlocking && canUnlockSketchSelection {
            selectedSketchPoints = []
            selectedSketchEntityIDs = []
            selectedConstraintID = nil
            retainedCircleCenterReadoutID = circleID
        }
    }

    func migratedRectangleCenter(at raw: SIMD2<Double>, in sketch: Sketch) -> (UUID, SIMD2<Double>)? {
        sketch.rotatedRectangleEdges.keys.compactMap { id -> (UUID, SIMD2<Double>)? in
            guard RectangleConstruction.centerDiagonalReferences(id, in: sketch) != nil,
                  let center = localPoint(.init(entityID: id, role: .center), in: sketch),
                  simd_distance(center, raw) <= controlPointTolerance else { return nil }
            return (id, center)
        }.min { simd_distance($0.1, raw) < simd_distance($1.1, raw) }
    }

    func reconcileSketchSelectionOrder(added: Set<UUID>) {
        let live = selectedSketchEntityIDs.union(selectedSketchPoints.map(\.entityID))
        selectedSketchEntityOrder.removeAll { !live.contains($0) }
        let documentOrder = activeSketch?.entities.map(\.id) ?? []
        let additions = added.filter { live.contains($0) && !selectedSketchEntityOrder.contains($0) }
            .sorted {
                (documentOrder.firstIndex(of: $0) ?? .max) <
                (documentOrder.firstIndex(of: $1) ?? .max)
            }
        selectedSketchEntityOrder.append(contentsOf: additions)
    }

    /// Deterministic seam for multi-select routes and acceptance tests. Normal
    /// canvas taps still build the same order incrementally via the observers.
    func selectSketchEntitiesInOrder(_ ids: [UUID]) {
        selectedSketchEntityIDs.removeAll()
        selectedSketchPoints.removeAll()
        selectedSketchEntityOrder = []
        for id in ids { selectedSketchEntityIDs.insert(id) }
    }

    /// A tap on a design point toggles it; a point of another spline starts
    /// a new selection (multi-point picks stay on one spline).
    nonisolated static func togglingSplinePoint(
        _ point: SplinePointSelection, in current: Set<SplinePointSelection>
    ) -> Set<SplinePointSelection> {
        if current.contains(point) { return current.subtracting([point]) }
        guard current.allSatisfy({ $0.entityID == point.entityID }) else { return [point] }
        return current.union([point])
    }

    /// Every spline in `sketch` with a design (in step with its entity).
    func sketchSplineDesigns(in sketch: Sketch) -> [(entity: SketchEntity, design: SplineDesign)] {
        sketch.entities.compactMap { entity in
            guard case .spline = entity, let design = sketch.splineDesign(for: entity.id) else { return nil }
            return (entity, design)
        }
    }

    /// Splines whose design points are editable now: every spline with a
    /// design (no selection needed), with the select tool or an idle Spline
    /// tool armed.
    func editableSplineDesigns(in sketch: Sketch) -> [(entity: SketchEntity, design: SplineDesign)] {
        // Outside sketch mode only the selected splines are editable.
        guard mode.isSketching else {
            return sketchSplineDesigns(in: sketch).filter { selectedSketchEntityIDs.contains($0.entity.id) }
        }
        let tool = mode.sketchTool
        guard tool == nil || tool == .spline else { return [] }
        return sketchSplineDesigns(in: sketch)
    }

    func splineDesignControl(
        at raw: SIMD2<Double>, in sketch: Sketch
    ) -> (entity: SketchEntity, design: SplineDesign, kind: SketchHitTester.ControlKind)? {
        // The nearest hit across all splines wins; a knob of a picked point
        // (only the picked spline can report one) takes priority.
        var best: (entity: SketchEntity, design: SplineDesign, kind: SketchHitTester.ControlKind)?
        var bestDistance = Double.infinity
        for (entity, design) in editableSplineDesigns(in: sketch) {
            let picked = design.type == .fit
                ? selectedSplinePoints.filter { $0.entityID == entity.id }.map(\.index).sorted() : []
            guard let hit = SketchHitTester.nearestSplineDesignControl(
                to: raw, design: design, selectedPoints: picked, tolerance: controlPointTolerance)
            else { continue }
            if case .splineTangent = hit.kind { return (entity, design, hit.kind) }
            let distance = simd_length(hit.point - raw)
            if distance < bestDistance {
                bestDistance = distance
                best = (entity, design, hit.kind)
            }
        }
        return best
    }

    /// A tap on a spline's design point toggles it in the picked points
    /// (a single picked fit point shows its tangent handle).
    func selectSplineDesignPoint(at raw: SIMD2<Double>, in sketch: Sketch) -> Bool {
        guard let hit = splineDesignControl(at: raw, in: sketch) else { return false }
        if case let .splinePoint(index) = hit.kind {
            selectedSplinePoints = Self.togglingSplinePoint(
                .init(entityID: hit.entity.id, index: index), in: selectedSplinePoints)
        }
        return true
    }

    /// Press on a spline's design point or tangent knob: drag it. An unpicked
    /// end of a spline the armed Spline tool extends is left to the stroke.
    func beginSplineDesignDrag(at raw: SIMD2<Double>, in sketch: Sketch) -> Bool {
        guard let hit = splineDesignControl(at: raw, in: sketch),
              splineExtensionTarget(at: raw, in: sketch) == nil else { return false }
        // Pressing a picked point moves every picked point with it; any
        // other point becomes the only pick.
        var group: Set<Int>?
        if case let .splinePoint(index) = hit.kind {
            let point = SplinePointSelection(entityID: hit.entity.id, index: index)
            if selectedSplinePoints.contains(point), selectedSplinePoints.count > 1 {
                group = Set(selectedSplinePoints.map(\.index))
            } else {
                selectedSplinePoints = [point]
            }
        }
        sketchEntityDrag = SketchEntityDrag(
            sketchID: sketch.id, control: hit.kind, before: hit.entity, grabPoint: raw,
            baseline: sketch.entities, splineDesign: hit.design,
            storedSplineDesign: sketch.splineDesigns[hit.entity.id], splineGroup: group)
        sketchStrokeStart = nil
        pendingEntity = nil
        return true
    }

    /// One frame of a design drag: move the point / knob, re-bake the curve.
    func updateSplineDesignDrag(_ drag: inout SketchEntityDrag, design: SplineDesign,
                                        control: SketchHitTester.ControlKind, raw: SIMD2<Double>,
                                        sketch: Sketch) {
        // A press that has not moved yet changes nothing (it would release
        // the stroke's drawn tangent and reshape the curve on a mere touch).
        guard drag.pushed || simd_length(raw - drag.grabPoint) > 2 * worldPerPoint else { return }
        if let last = drag.lastRaw {
            let move = raw - last
            if abs(move.x) > 1e-9 { drag.heading.x = move.x > 0 ? 1 : -1 }
            if abs(move.y) > 1e-9 { drag.heading.y = move.y > 0 ? 1 : -1 }
        }
        drag.lastRaw = raw
        sketchEntityDrag = drag
        // Existing geometry first (a point drag onto another entity's point
        // or edge); otherwise each axis catches the spline's other points or
        // a grid line on its own — a point slides along a line and settles
        // on a corner, as in the reference.
        var target = raw
        var caught = false
        if case .splinePoint = control {
            let others = Sketch(plane: sketch.plane,
                                entities: sketch.entities.filter { $0.id != drag.before.id })
            var options = sketchSnapOptions
            options.grid = false
            let snap = SnapEngine.snap(raw, in: others, options: options, tolerance: sketchSnapTolerance)
            if snap.snappedToPoint {
                target = snap.point
                caught = true
                activeGuides = []
            }
        }
        if case let .splineTangent(index, outgoing) = control, design.points.indices.contains(index) {
            // A knob turns about its fit point: the handle snaps to the
            // horizontal, the vertical, the diagonals and the direction it had
            // when the drag began — never to grid corners or other points.
            let knobs = SplineConstruction.tangentKnobs(of: design, at: index)
            let snap = Self.splineKnobSnap(
                raw, pivot: design.points[index], original: outgoing ? knobs.outgoing : knobs.incoming,
                window: sketchSnapTolerance, reach: 4000 * worldPerPoint)
            target = snap.point
            activeGuides = snap.guide.map { [$0] } ?? []
        } else if !caught {
            let references: [SIMD2<Double>]
            if case let .splinePoint(index) = control {
                let moving = drag.splineGroup ?? [index]
                references = design.points.indices.filter { !moving.contains($0) }.map { design.points[$0] }
            } else {
                references = []
            }
            let snap = Self.splineDragSnap(
                raw, references: references,
                gridStep: AppSettings.shared.snapToGrid ? gridSpacingMM : nil,
                gridWindow: gridCaptureWindow, referenceWindow: sketchSnapTolerance,
                heading: drag.heading, reach: 4000 * worldPerPoint)
            target = snap.point
            activeGuides = snap.guides
        }
        let edited: SplineDesign
        if let group = drag.splineGroup, case let .splinePoint(grabbed) = control,
           design.points.indices.contains(grabbed) {
            edited = SplineConstruction.translating(SplineConstruction.releasingDrawnTangents(design),
                                                    indices: group, by: target - design.points[grabbed])
        } else {
            edited = SplineConstruction.applying(control, at: target, to: design)
        }
        let after = SketchEntity.spline(id: drag.before.id, points: SplineConstruction.bake(edited),
                                        closed: edited.closed)
        // Before the first push, compare with the reconciled design the drag
        // started from (not the raw stored one, which a move/rotate or a
        // solver-moved end leaves behind): a press without movement pushes
        // nothing. Afterwards, skip frames that change nothing.
        if drag.pushed {
            guard after != sketch.entities.first(where: { $0.id == drag.before.id })
                || sketch.splineDesigns[drag.before.id] != edited else { return }
        } else {
            guard edited != design else { return }
        }
        let command = UpdateSketchEntityCommand(
            sketchID: drag.sketchID, before: drag.before, after: after,
            splineDesignChange: .init(before: drag.storedSplineDesign, after: edited),
            title: L("Edit Spline"))
        if drag.pushed {
            session.amend(command)
        } else {
            session.perform(command)
            drag.pushed = true
            sketchEntityDrag = drag
        }
        session.scheduleLiveSketchRebuild(sketchID: drag.sketchID)
    }

    /// Where a dragged tangent knob settles, and the one violet guide that
    /// shows why. The handle (pivot → knob) snaps when the knob comes within
    /// `window` of a line through the pivot: horizontal, vertical, either
    /// diagonal, or the handle's direction at the start of the drag
    /// (`original`, which also catches the knob back onto its old spot). The
    /// knob slides along the line, free in length; the guide is the whole
    /// line through the pivot, out to `reach` both ways.
    nonisolated static func splineKnobSnap(
        _ raw: SIMD2<Double>, pivot: SIMD2<Double>, original: SIMD2<Double>?,
        window: Double, reach: Double
    ) -> (point: SIMD2<Double>, guide: AutoConstraintEngine.Guide?) {
        let v = raw - pivot
        guard simd_length(v) > 1e-9 else { return (raw, nil) }
        let r = 0.5.squareRoot()
        var lines: [(direction: SIMD2<Double>, kind: AutoConstraintEngine.Guide.Kind)] = [
            (SIMD2(1, 0), .horizontal), (SIMD2(0, 1), .vertical),
            (SIMD2(r, r), .parallel), (SIMD2(-r, r), .parallel)]
        var originalDirection: SIMD2<Double>?
        if let original, simd_length(original - pivot) > 1e-9 {
            let d = simd_normalize(original - pivot)
            originalDirection = d
            // The original line wins ties with an axis it coincides with.
            lines.insert((d, .parallel), at: 0)
        }
        var best: (point: SIMD2<Double>, direction: SIMD2<Double>, kind: AutoConstraintEngine.Guide.Kind)?
        var bestDistance = window
        for line in lines {
            let along = simd_dot(v, line.direction)
            let off = abs(v.x * line.direction.y - v.y * line.direction.x)
            if off < bestDistance {
                bestDistance = off
                best = (pivot + line.direction * along, line.direction, line.kind)
            }
        }
        guard var best else { return (raw, nil) }
        if let original, let originalDirection, best.direction == originalDirection,
           simd_length(raw - original) < window {
            best.point = original
        }
        return (best.point, .init(kind: best.kind, a: pivot - best.direction * reach,
                                  b: pivot + best.direction * reach))
    }

    /// Where a dragged spline point settles, and the violet guides that show
    /// why. Each axis on its own catches the nearest reference coordinate
    /// within `referenceWindow` (the spline's other points), else a grid
    /// line within `gridWindow`:
    /// near one line the point slides along it, near two it sits on the
    /// corner. A guide is a ray, not a full line: from a reference point
    /// through the dragged one and on, or along a grid line from the dragged
    /// point the way it is heading (`heading`, ±1 per axis).
    nonisolated static func splineDragSnap(
        _ raw: SIMD2<Double>, references: [SIMD2<Double>], gridStep: Double?,
        gridWindow: Double, referenceWindow: Double, heading: SIMD2<Double>, reach: Double
    ) -> (point: SIMD2<Double>, guides: [AutoConstraintEngine.Guide]) {
        var point = raw
        var caught: [(axis: Int, reference: SIMD2<Double>?)] = []
        for axis in 0..<2 {
            var best: (value: Double, reference: SIMD2<Double>?, distance: Double)?
            for reference in references {
                let d = abs(raw[axis] - reference[axis])
                if d < referenceWindow, d < (best?.distance ?? .infinity) {
                    best = (reference[axis], reference, d)
                }
            }
            if best == nil, let step = gridStep {
                let line = GridScale.snap(raw[axis], step: step)
                if abs(raw[axis] - line) < gridWindow { best = (line, nil, 0) }
            }
            if let best {
                point[axis] = best.value
                caught.append((axis, best.reference))
            }
        }
        let guides = caught.map { axis, reference -> AutoConstraintEngine.Guide in
            // x caught: the vertical line (it runs along y), and vice versa.
            let along = 1 - axis
            var unit = SIMD2<Double>(0, 0)
            let kind: AutoConstraintEngine.Guide.Kind = axis == 0 ? .vertical : .horizontal
            if let reference {
                let away = point[along] - reference[along]
                unit[along] = abs(away) > 1e-12 ? (away > 0 ? 1 : -1) : heading[along]
                return .init(kind: kind, a: reference, b: point + unit * reach)
            }
            unit[along] = heading[along]
            return .init(kind: kind, a: point, b: point + unit * reach)
        }
        return (point, guides)
    }

    /// Key points a guide-snapped point lines up with: line and arc ends,
    /// centres, rectangle corners and spline design points (the baked ends
    /// when a spline has no stored design). Entities in `excluding` are
    /// skipped (the one being dragged).
    nonisolated static func sketchReferencePoints(in sketch: Sketch,
                                                  excluding: Set<UUID> = []) -> [SIMD2<Double>] {
        var points: [SIMD2<Double>] = []
        for entity in sketch.entities where !excluding.contains(entity.id) {
            switch entity {
            case let .line(_, a, b):
                points += [a, b]
            case let .rect(_, lo, hi):
                points += [lo, SIMD2(hi.x, lo.y), hi, SIMD2(lo.x, hi.y)]
            case let .circle(_, center, _), let .ellipse(_, center, _, _, _),
                 let .polygon(_, center, _, _, _):
                points.append(center)
            case let .arc(_, center, radius, start, end):
                points += [center,
                           SketchEntity.arcPoint(center: center, radius: radius, angle: start),
                           SketchEntity.arcPoint(center: center, radius: radius, angle: end)]
            case let .spline(id, baked, _):
                if let design = sketch.splineDesigns[id] {
                    points += design.points
                } else {
                    points += [baked.first, baked.last].compactMap { $0 }
                }
            }
        }
        return points
    }

    /// Drawing tools whose moving point uses the violet axis guides
    /// (`splineDragSnap`): every drawing tool but Line (its own H/V
    /// inference guides) and Spline (handled by its own stroke).
    nonisolated static func usesAxisGuideSnap(_ tool: SketchTool?) -> Bool {
        tool == .rect || tool == .circle || tool == .ellipse || tool == .polygon || tool == .arc
    }

    /// The one snap for a moving sketch point outside Line and Spline:
    /// existing geometry's points first (SnapEngine, grid off), otherwise
    /// each axis catches a reference point (`snapToSketchGuidelines`) or a
    /// grid line (`snapToGrid`) through `splineDragSnap`, with its violet
    /// guides. Sets the snap chip; the caller owns `activeGuides`.
    func axisGuideSnappedPoint(
        raw: SIMD2<Double>, in sketch: Sketch?, faceLoops: [[SIMD2<Double>]] = [],
        distant: DistantSnapGeometry = .empty, excluding: Set<UUID> = [],
        extraReferences: [SIMD2<Double>] = [], heading: SIMD2<Double>
    ) -> (point: SIMD2<Double>, guides: [AutoConstraintEngine.Guide]) {
        var options = sketchSnapOptions
        options.grid = false
        let snap = SnapEngine.snap(raw, in: sketch, faceLoops: faceLoops, distant: distant,
                                   options: options, tolerance: sketchSnapTolerance)
        if snap.snappedToPoint {
            activeSnap = (snap.kind, snap.point)
            return (snap.point, [])
        }
        activeSnap = nil
        let references = AppSettings.shared.snapToSketchGuidelines
            ? (sketch.map { Self.sketchReferencePoints(in: $0, excluding: excluding) } ?? []) + extraReferences
            : []
        let caught = Self.splineDragSnap(
            raw, references: references,
            gridStep: AppSettings.shared.snapToGrid ? gridSpacingMM : nil,
            gridWindow: gridCaptureWindow, referenceWindow: sketchSnapTolerance,
            heading: heading, reach: 4000 * worldPerPoint)
        return (caught.point, caught.guides)
    }

    func trackStrokeGuideHeading(_ raw: SIMD2<Double>) {
        if let last = strokeGuideLastRaw {
            let move = raw - last
            if abs(move.x) > 1e-9 { strokeGuideHeading.x = move.x > 0 ? 1 : -1 }
            if abs(move.y) > 1e-9 { strokeGuideHeading.y = move.y > 0 ? 1 : -1 }
        }
        strokeGuideLastRaw = raw
    }

    /// A drawing stroke's moving point for the axis-guide tools.
    func strokeGuideSnappedPoint(raw: SIMD2<Double>, start: SIMD2<Double>?)
        -> (point: SIMD2<Double>, guides: [AutoConstraintEngine.Guide]) {
        trackStrokeGuideHeading(raw)
        return axisGuideSnappedPoint(
            raw: raw, in: activeSketch, faceLoops: activeFaceSnapLoops(),
            distant: activeDistantSnap(), extraReferences: start.map { [$0] } ?? [],
            heading: strokeGuideHeading)
    }

    /// Secondary guide lines (spline control polygons and design points, the
    /// dotted axis behind a fillet / pull handle): a muted grey that reads
    /// without competing with the geometry itself.
    nonisolated static func secondaryLineColor(darkCanvas: Bool) -> SIMD4<Float> {
        darkCanvas ? SIMD4(0.60, 0.62, 0.68, 0.75) : SIMD4(0.42, 0.43, 0.47, 0.75)
    }

    /// Control polygons and design-point dots: the secondary line grey,
    /// apart from the curve's own colour.
    nonisolated static func splineConstructionColor(darkCanvas: Bool) -> SIMD4<Float> {
        secondaryLineColor(darkCanvas: darkCanvas)
    }

    /// The committed curve a stroke is extending: faint and grey-ish.
    nonisolated static func splineGhostColor(darkCanvas: Bool) -> SIMD4<Float> {
        darkCanvas ? SIMD4(0.62, 0.64, 0.70, 0.3) : SIMD4(0.45, 0.47, 0.52, 0.3)
    }

    /// A filled disc on `plane`, as triangles.
    static func discTriangles(center: SIMD2<Double>, radius: Double,
                                      on plane: SketchPlane) -> [SIMD3<Float>] {
        let steps = 20
        func world(_ p: SIMD2<Double>) -> SIMD3<Float> {
            let w = plane.toWorld(p)
            return SIMD3<Float>(Float(w.x), Float(w.y), Float(w.z))
        }
        let c = world(center)
        let rim = (0...steps).map { i -> SIMD3<Float> in
            let a = Double(i) / Double(steps) * 2 * .pi
            return world(center + radius * SIMD2(cos(a), sin(a)))
        }
        return (0..<steps).flatMap { [c, rim[$0], rim[$0 + 1]] }
    }

    /// One spline's design overlay: the bake the next edit commits (when
    /// the solver moved an end), the dashed control polygon, the design
    /// points, and for every picked fit point its tangent handle (purple
    /// while the curve sets it, green once set), with picked points and
    /// knobs on soft orange halos.
    func splineDesignOverlay(entity: SketchEntity, design: SplineDesign, in sketch: Sketch,
                                     curveColor: SIMD4<Float>) -> (lines: [SketchLineBatch], fills: [SketchFillBatch]) {
        var batches: [SketchLineBatch] = []
        var fills: [SketchFillBatch] = []
        let plane = sketch.plane
        let knobRadius = 4 * worldPerPoint
        let constructionColor = Self.splineConstructionColor(darkCanvas: darkCanvas)
        if let baked = sketch.splineDesignWithBake(for: entity.id), baked.stale {
            let curve = SketchEntity.spline(id: UUID(), points: baked.baked, closed: design.closed)
            batches.append(SketchLineBatch(segments: SketchTessellator.segments(for: [curve], on: plane),
                                           color: curveColor))
        }
        if design.type == .control {
            var polygon = zip(design.points, design.points.dropFirst()).map { a, b in
                SketchEntity.line(id: UUID(), a: a, b: b)
            }
            if design.closed, let first = design.points.first, let last = design.points.last {
                polygon.append(.line(id: UUID(), a: last, b: first))
            }
            batches.append(SketchLineBatch(
                segments: SketchTessellator.dashedSegments(for: polygon, on: plane,
                                                          worldUnitsPerPoint: worldPerPoint),
                color: constructionColor))
        }
        let picked = Set(selectedSplinePoints.filter { $0.entityID == entity.id }.map(\.index))
        let dots = design.points.enumerated().filter { !picked.contains($0.offset) }.map {
            SketchEntity.circle(id: UUID(), center: $0.element, radius: knobRadius)
        }
        if !dots.isEmpty {
            batches.append(SketchLineBatch(segments: SketchTessellator.segments(for: dots, on: plane),
                                           color: constructionColor))
        }
        var halos: [SIMD3<Float>] = []
        var pickedDiscs: [SIMD3<Float>] = []
        for index in picked.sorted() where design.points.indices.contains(index) {
            let p = design.points[index]
            halos += Self.discTriangles(center: p, radius: 9 * worldPerPoint, on: plane)
            pickedDiscs += Self.discTriangles(center: p, radius: 3.5 * worldPerPoint, on: plane)
            guard design.type == .fit else { continue }
            let knobs = SplineConstruction.tangentKnobs(of: design, at: index)
            let ends = [knobs.incoming, knobs.outgoing].compactMap { $0 }
            guard !ends.isEmpty else { continue }
            let userSet = design.tangents[index].map { $0.drawn != true } ?? false
            let color = userSet ? Self.splineHandleSetColor : Self.splineHandleAutoColor
            let arms = ends.map { SketchEntity.line(id: UUID(), a: p, b: $0) }
            batches.append(SketchLineBatch(segments: SketchTessellator.segments(for: arms, on: plane),
                                           color: color))
            var knobDiscs: [SIMD3<Float>] = []
            for knob in ends {
                halos += Self.discTriangles(center: knob, radius: 8 * worldPerPoint, on: plane)
                knobDiscs += Self.discTriangles(center: knob, radius: 2.5 * worldPerPoint, on: plane)
            }
            fills.append(SketchFillBatch(triangles: knobDiscs, color: color))
        }
        if !halos.isEmpty {
            fills.insert(SketchFillBatch(triangles: halos, color: Self.splineHaloColor), at: 0)
        }
        if !pickedDiscs.isEmpty {
            fills.append(SketchFillBatch(triangles: pickedDiscs, color: Self.splinePickColor))
        }
        return (batches, fills)
    }

    /// The badge's ^ button: switch the picked fit point between smooth
    /// (collinear arms) and sharp (each arm turns on its own); one undo step.
    func toggleSelectedSplinePointSharp() {
        guard let context = pickedSplinePointContext,
              let edited = SplineConstruction.togglingSharp(context.design, at: context.index) else { return }
        let sketchID = context.sketch.id
        let command = UpdateSketchEntityCommand(
            sketchID: sketchID, before: context.entity,
            after: .spline(id: context.entity.id, points: SplineConstruction.bake(edited), closed: edited.closed),
            splineDesignChange: .init(before: context.sketch.splineDesigns[context.entity.id], after: edited),
            title: edited.tangents[context.index]?.isSharp == true ? L("Sharp Spline Point") : L("Smooth Spline Point"))
        session.perform(command)
        session.rebuildForSketchChange(sketchID)
    }
}
