//
//  EditorViewModel+SketchDefinition.swift
//  modlr3d
//
//  Extracted from EditorViewModel.swift: Definition state, arc math, auto-constraint emit, text/project/symbols/constraints/plane.
//

import Foundation
import SwiftData
import Observation
import os
import simd
import Euclid
import ImageIO

extension EditorViewModel {
    /// The active sketch's definition report — per-entity fully-defined
    /// flags and the structural DOF — WITHOUT solving on the main thread.
    /// The solve is a Jacobian null-space analysis, cubic in the variable
    /// count (1.5 s for 150 constrained lines in Debug); it used to run
    /// inside the `scene` getter on EVERY viewport update while sketching,
    /// and again in the status chip on every editor body. Both read this
    /// memo now, keyed on the sketch VALUE (so a body edit never invalidates
    /// it). A miss schedules one background solve for the newest sketch —
    /// latest wins, so drag ticks coalesce — and returns the previous report
    /// for the same sketch, so colours hold steady until the fresh result
    /// bumps `sketchDefinitionEpoch`.
    func sketchDefinitionReport(for sketch: Sketch) -> SketchSolverBridge.DefinitionReport? {
        _ = sketchDefinitionEpoch // observation dependency: re-read when a solve lands
        if let memo = definitionMemo, memo.sketch == sketch { return memo.report }
        scheduleDefinitionSolve(for: sketch)
        return definitionMemo?.sketch.id == sketch.id ? definitionMemo?.report : nil
    }

    func scheduleDefinitionSolve(for sketch: Sketch) {
        if let inFlight = definitionInFlight {
            if inFlight != sketch { definitionPending = sketch }
            return
        }
        definitionInFlight = sketch
        let solver = definitionSolver
        Task.detached(priority: .userInitiated) { [weak self] in
            let report = solver(sketch)
            guard let self else { return }
            await MainActor.run { self.definitionSolveDidFinish(sketch, report) }
        }
    }

    func definitionSolveDidFinish(
        _ sketch: Sketch, _ report: SketchSolverBridge.DefinitionReport
    ) {
        definitionInFlight = nil
        definitionMemo = (sketch, report)
        sketchDefinitionEpoch += 1
        if let next = definitionPending {
            definitionPending = nil
            if next != sketch { scheduleDefinitionSolve(for: next) }
        }
    }

    /// Wait for the in-flight and pending definition solves (tests).
    func settleSketchDefinition() async {
        while definitionInFlight != nil || definitionPending != nil {
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    func startSketch(tool: SketchTool?) {
        syncLineArcMode(for: tool)
        cancelSymmetryAxisPick()
        clearRectanglePlacement()
        clearSplinePlacement()
        selectedSplinePoints = []
        if case .sketching(let id, _) = mode {
            clearChain()
            resetLineArcStrokeState()
            // Native accepts a pending numeric value when clicking another
            // tool. Explicit cancellation remains a separate action.
            finishDimensionEditOnClickAway()
            let wasOffset = mode.sketchTool == .offset
            mode = .sketching(id, tool: tool) // just switch tools
            if tool == .offset {
                if !wasOffset { armSketchOffsetFromSelection() }
            } else if wasOffset {
                resetSketchOffsetState()
            }
            return
        }
        cancelTransientPicks()
        selectedImageID = nil
        // Sketch-on-plane: a construction plane selected in Items IS the
        // sketch plane.
        if let plane = selectedPlane {
            selectedPlaneID = nil
            cancelTool()
            selection.removeAll()
            beginSketch(on: plane.plane, tool: tool)
            return
        }
        // Sketch-on-face: a selected planar face IS the sketch plane
        // (spec §2.3); read it before cancelTool clears the context.
        if case .faceSelected = mode, let plane = toolContext?.plane {
            cancelTool()
            selection.removeAll()
            // The selection's plane keeps the face's own basis (face moves are
            // stored in it); the sketch gets the upright layout.
            beginSketch(on: .readable(origin: plane.origin, normal: plane.normal), tool: tool)
            return
        }
        if case .extruding = mode, let sketchID = toolContext?.sketchID {
            openItemSketch(sketchID, arming: tool ?? .line, moveCamera: true)
            return
        }
        cancelTool()
        selection.removeAll()
        // Looking straight at a plane just defined by a view: sketch on it.
        // Otherwise the article's flow: choose from the three rectangles.
        if let plane = planeView?.plane, let defined = workPlane, defined.isCoincident(with: plane) {
            beginSketch(on: defined, tool: tool)
            return
        }
        // No plane chosen: sketch straight away on the work plane or the
        // grid's plane (as a double-tap on empty space does) rather than
        // stranding the user on plane tiles.
        beginSketch(on: workPlane ?? gridPosition.plane, tool: tool)
    }

    /// Tap the active tool off (palette toggle, same pattern as CreateTool):
    /// stay in the sketch with no drawing tool armed, so empty-space drags
    /// orbit the camera instead of drawing.
    func deselectSketchTool() {
        cancelSymmetryAxisPick()
        guard case .sketching(let id, _) = mode else { return }
        clearRectanglePlacement()
        clearSplinePlacement()
        editingDimension = nil
        clearChain()
        resetLineArcStrokeState()
        // Offset picks belong to the tool, not the sketch: dropping the tool
        // drops them, so re-arming starts clean rather than resuming a pick
        // the user has visually lost track of.
        resetSketchOffsetState()
        mode = .sketching(id, tool: nil)
    }

    func cancelPlanePicking() {
        if case .pickingSketchPlane = mode {
            mode = .idle
        }
    }

    /// An origin rectangle (only while they are shown), a construction plane,
    /// a planar face, or the grid as it is drawn.
    func sketchTarget(under ray: Ray, originTiles: Bool) -> SketchTarget {
        let tiles = (originTiles ? worldPlaneTiles : []) + constructionPlaneTiles
        let tileHit = PlanePicking.pick(ray: ray, tiles: tiles)
        let bodyHit = HitTester.pickBody(ray: ray, in: scene)

        // While the picker shows them, the tiles are drawn over the model
        // (overlay pass), so a tap on one is that tile even inside a body.
        if let tileHit, originTiles || bodyHit == nil || tileHit.distance <= bodyHit!.distance + 1e-3 {
            return .plane(tileHit.tile.plane)
        }
        if let bodyHit {
            // A body, not the grid: never sketch on the grid behind it.
            guard let plane = worldFacePlane(bodyID: bodyHit.bodyID, triangleIndex: bodyHit.triangleIndex)
            else { return .refused }
            return .plane(plane)
        }
        let grid = workPlane ?? gridPosition.plane
        let point = SIMD3<Float>(grid.origin)
        guard ray.intersect(planePoint: point, planeNormal: SIMD3<Float>(grid.normal)) != nil
        else { return .nothing }
        return .plane(grid)
    }

    /// Tap (or finger double-tap) routing while the plane tiles are up.
    func handlePlanePick(ray: Ray, tool: SketchTool?) {
        switch sketchTarget(under: ray, originTiles: true) {
        case .plane(let plane): beginSketch(on: plane, tool: tool)
        case .refused: break // keep the picker armed, as Section View does
        case .nothing: mode = .idle
        }
    }

    /// The visible sketch under `ray`, nearest first: a closed region it
    /// bounds, or one of its lines/curves within the finger tolerance. A body
    /// in front of it wins (nil), so a double-tap on a face still sketches
    /// on the face.
    func sketchUnder(ray: Ray) -> SketchID? {
        var best: (id: SketchID, t: Float)?
        if let region = profileHit(ray: ray) { best = (region.sketchID, region.distance) }
        for sketch in session.document.sketches where !sketch.isHidden && !sketch.entities.isEmpty {
            let plane = sketch.plane
            let origin = SIMD3<Float>(Float(plane.origin.x), Float(plane.origin.y), Float(plane.origin.z))
            let normal = SIMD3<Float>(Float(plane.normal.x), Float(plane.normal.y), Float(plane.normal.z))
            guard let t = ray.intersect(planePoint: origin, planeNormal: normal),
                  best == nil || t < best!.t else { continue }
            let world = ray.point(at: t)
            let local = plane.toLocal(SIMD3(Double(world.x), Double(world.y), Double(world.z)))
            if SketchHitTester.nearestEntity(to: local, in: sketch.entities,
                                             tolerance: entityPickTolerance) != nil {
                best = (sketch.id, t)
            }
        }
        guard let best else { return nil }
        if let body = HitTester.pickBody(ray: ray, in: scene), body.distance < best.t - 1e-3 {
            return nil
        }
        return best.id
    }

    /// Double-tap on an existing sketch opens it for editing instead of
    /// starting a new sketch on the same plane. False = not handled.
    func reopenSketchFromDoubleTap(ray: Ray) -> Bool {
        guard !selectionAdditive else { return false }
        switch mode {
        case .idle, .selected, .faceSelected, .editingPrimitive, .extruding: break
        default: return false
        }
        guard let id = sketchUnder(ray: ray) else { return false }
        // The first tap of the pair may have armed Extrude on the region.
        if case .extruding = mode { cancelTool() }
        openItemSketch(id, arming: .line)
        return true
    }

    /// "Using a finger, double-tap on the grid, a planar surface or
    /// construction plane" starts sketching there, with no tool armed. Only
    /// where no other tool is waiting for input. False = not handled.
    func startSketchFromFingerDoubleTap(ray: Ray) -> Bool {
        guard doubleTapFromFinger, !selectionAdditive else { return false }
        switch mode {
        case .idle, .selected, .faceSelected, .editingPrimitive: break
        default: return false
        }
        switch sketchTarget(under: ray, originTiles: false) {
        case .plane(let plane):
            sketch(on: plane, tool: nil)
            return true
        case .nothing:
            // Empty space that misses the grid (looking up at the horizon):
            // The tool still snaps to the grid's plane and sketches there.
            sketch(on: workPlane ?? gridPosition.plane, tool: nil)
            return true
        case .refused:
            // A curved wall: nothing to sketch on. When the finger doesn't
            // select either, the double-tap does nothing at all.
            return !AppSettings.shared.fingerTapsSelect
        }
    }

    /// An Apple Pencil drag in body mode starts a sketch on the plane under
    /// the pen (a planar face, a construction plane, else the grid's plane —
    /// a curved wall falls back to the grid too) with Line/Arc armed, leaves
    /// the camera where it is, and begins the stroke at once so the same drag
    /// draws. Finger drags are never claimed (they orbit / select). False =
    /// not handled.
    func beginSketchFromPencilDrag(ray: Ray, isPencil: Bool) -> Bool {
        guard isPencil else { return false }
        switch mode {
        case .idle, .selected, .faceSelected, .editingPrimitive: break
        default: return false
        }
        let plane: SketchPlane
        switch sketchTarget(under: ray, originTiles: false) {
        case .plane(let p): plane = p
        case .nothing, .refused: plane = workPlane ?? gridPosition.plane
        }
        // Edge-on (or behind the pen): nothing to draw on, keep orbiting.
        guard ray.intersect(planePoint: SIMD3<Float>(plane.origin),
                            planeNormal: SIMD3<Float>(plane.normal)) != nil else { return false }
        cancelTransientPicks()
        cancelTool()
        selectedImageID = nil
        selectedPlaneID = nil
        selection.removeAll()
        syncLineArcMode(for: .line)
        lineArcMode = .automatic
        beginSketch(on: plane, tool: .line, moveCamera: false)
        _ = beginSketchStroke(ray: ray)
        return true
    }

    /// Start a sketch on a plane pointed at directly, whatever was selected.
    func sketch(on plane: SketchPlane, tool: SketchTool?) {
        cancelTransientPicks()
        cancelTool()
        selectedImageID = nil
        selectedPlaneID = nil
        selection.removeAll()
        beginSketch(on: plane, tool: tool)
    }

    /// A body's tapped planar face as a world-space sketch plane. A CURVED
    /// face (a cylinder wall, a blend) is not a sketch plane — `planarFace`
    /// would hand back the single facet under the finger, and a sketch on
    /// that sliver is never what was meant — so the
    /// pick is declined and the caller decides what a refused tap does.
    func worldFacePlane(bodyID: BodyID, triangleIndex: Int) -> SketchPlane? {
        guard let body = session.document.body(with: bodyID),
              let face = FaceTopology.planarFace(in: body.render, seedTriangle: triangleIndex)
        else { return nil }
        if let smooth = FaceTopology.smoothRegion(in: body.render, seedTriangle: triangleIndex),
           smooth.isCurved, face.triangles.count < smooth.triangles.count {
            return nil
        }
        let transform = body.transform
        return SketchPlane.readable(
            origin: transform.applying(to: face.origin),
            normal: transform.rotation.act(simd_cross(face.basisX, face.basisY))
        )
    }

    /// A plane-based entry opens the visible sketch already on that plane;
    /// only an empty plane gets a new sketch.
    /// `reuseExisting: false` (Sketch menu ▸ New Sketch on Same Plane) always starts a
    /// separate sketch, even beside a visible one on the same plane.
    func beginSketch(on plane: SketchPlane, tool requested: SketchTool?,
                             moveCamera: Bool = true, reuseExisting: Bool = true) {
        // A visible sketch already on this plane opens instead of a new empty
        // one beside it: its shapes stay editable, with their
        // points and constraints.
        if reuseExisting,
           let existing = Self.visibleSketch(onPlane: plane, in: session.document.sketches) {
            openItemSketch(existing.id, arming: requested ?? .line, moveCamera: moveCamera)
            return
        }
        // Entering a sketch arms the Line/Arc tool when none was chosen
        // (Sketch itself was pressed), so the first drag draws.
        let tool = requested ?? .line
        syncLineArcMode(for: tool)
        sketchConstructionMode = false
        let sketch = Sketch(name: session.document.uniqueSketchName(), plane: plane)
        session.preview { $0.sketches.append(sketch) }
        provisionalSketch = (sketch.id, session.undoStack.undoCommands.count)
        sketchEntryKeepsCamera = !moveCamera
        mode = .sketching(sketch.id, tool: tool)
        sketchEntryKeepsCamera = false
        // Direct reference verification (2026-09-07): choosing a sketch plane
        // enters its normal drawing view. Do not require a second Look at
        // Sketch action before the user can place geometry predictably.
        // Subsequent user orbiting remains available inside sketch mode.
        // A Pencil drag that starts the sketch keeps the camera still: the
        // stroke it begins must stay under the pen.
        if moveCamera, let control = cameraControl {
            control.moveCameraHeadOn(to: sketch.plane)
            lookAtSketchAvailable = false
        }
    }

    /// The newest visible sketch lying in `plane` (either facing), if any.
    nonisolated static func visibleSketch(onPlane plane: SketchPlane, in sketches: [Sketch]) -> Sketch? {
        let normal = simd_normalize(plane.normal)
        return sketches.last { sketch in
            guard !sketch.isHidden else { return false }
            let other = simd_normalize(sketch.plane.normal)
            return abs(simd_dot(normal, other)) > 1 - 1e-9
                && abs(simd_dot(sketch.plane.origin - plane.origin, normal)) < 1e-6
        }
    }

    /// The user-facing Exit Sketch (rail button, Escape). With entities picked
    /// it chooses the follow-up tool: whole closed shapes arm Extrude, whose
    /// submenu switches to Revolve, Sweep or Loft on the same shape; a straight
    /// line plus other edges opens Rotate Around Axis with that line as the
    /// axis; anything else (open edges, shapes a feature already uses) stays
    /// selected for the Move/Rotate gizmo. Internal exits call `finishSketch()`.
    func exitSketch() {
        guard case .sketching = mode, let sketch = activeSketch else {
            finishSketch()
            return
        }
        let live = Set(sketch.entities.map(\.id))
        let picked = selectedSketchEntityIDs.intersection(live)
        let order = selectedSketchEntityOrder
        finishSketch()
        guard !picked.isEmpty, case .idle = mode else { return }
        let isWhole = Self.selectionIsWholeClosedShapes(picked, in: sketch)
        if isWhole, startExtrude(shapes: closedShapes(picked, in: sketch), of: sketch) { return }
        selectedSketchEntityIDs = picked
        // Transform ▸ Rotate when one line can be the axis for the rest;
        // otherwise Transform ▸ Move. Either way the Transform column opens
        // with that tool selected.
        if !isWhole {
            let state = Self.sketchRotateState(for: [(sketch, picked)], order: order)
            if state.hasAxis {
                rotateAxisState = state
                mode = .rotatingAroundAxis
                openPaletteGroupRequest = "Transform"
                return
            }
        }
        modelSketchMoveToolArmed = true
        openPaletteGroupRequest = "Transform"
    }

    /// Every picked entity belongs to a fully picked closed contour: its
    /// connected component is picked entirely and is exactly the boundary of
    /// the closed regions it forms.
    nonisolated static func selectionIsWholeClosedShapes(_ picked: Set<UUID>, in sketch: Sketch) -> Bool {
        guard !picked.isEmpty else { return false }
        let profiles = ProfileDetector.detectProfiles(in: sketch)
        var checked = Set<UUID>()
        for id in picked where !checked.contains(id) {
            let component = ProfileDetector.connectedEntityIDs(from: id, in: sketch.entities)
            checked.formUnion(component)
            guard component.isSubset(of: picked) else { return false }
            var covered = Set<UUID>()
            for profile in profiles where profile.sourceEntityIDs.isSubset(of: component) {
                covered.formUnion(profile.sourceEntityIDs)
            }
            guard covered == component else { return false }
        }
        return true
    }

    /// The line that can serve as a rotation axis for the rest of the picks
    /// (non-empty remainder, not all collinear with it). A line sharing an
    /// endpoint with the remainder (a hinge) wins; ties go by pick order.
    nonisolated static func rotationAxisChoice(
        order: [UUID], in sketch: Sketch
    ) -> (axis: UUID, remainder: Set<UUID>)? {
        let byID = Dictionary(uniqueKeysWithValues: sketch.entities.map { ($0.id, $0) })
        func endpoints(_ e: SketchEntity) -> [SIMD2<Double>] {
            switch e {
            case let .line(_, a, b): return [a, b]
            case let .arc(_, c, r, s, t):
                return [SketchEntity.arcPoint(center: c, radius: r, angle: s),
                        SketchEntity.arcPoint(center: c, radius: r, angle: t)]
            case let .spline(_, pts, closed):
                guard !closed, let f = pts.first, let l = pts.last else { return [] }
                return [f, l]
            default: return []
            }
        }
        var valid: [(id: UUID, remainder: Set<UUID>, hinge: Bool)] = []
        for id in order {
            guard case let .line(_, a, b)? = byID[id], simd_length(b - a) > 1e-9 else { continue }
            let rest = Set(order).subtracting([id])
            guard !rest.isEmpty else { continue }
            let dir = simd_normalize(b - a)
            func offLine(_ p: SIMD2<Double>) -> Bool {
                let d = p - a
                return abs(d.x * dir.y - d.y * dir.x) > 1e-6
            }
            let restEntities = rest.compactMap { byID[$0] }
            let nonCollinear = restEntities.contains { e in
                if case .line(_, let p, let q) = e { return offLine(p) || offLine(q) }
                return true
            }
            guard nonCollinear else { continue }
            let hinge = restEntities.contains { e in
                endpoints(e).contains { simd_distance($0, a) < 1e-6 || simd_distance($0, b) < 1e-6 }
            }
            valid.append((id, rest, hinge))
        }
        guard let choice = valid.first(where: \.hinge) ?? valid.first else { return nil }
        return (choice.id, choice.remainder)
    }

    func finishSketch() {
        let itemSelectionToRetain: Set<UUID> = {
            guard let sketch = activeSketch, itemSelectedSketchID == sketch.id,
                  selectedSketchPoints.isEmpty,
                  selectedSketchEntityIDs == Set(sketch.entities.map(\.id)) else { return [] }
            return selectedSketchEntityIDs
        }()
        itemSelectedSketchID = nil
        sketchConstructionMode = false
        cancelSymmetryAxisPick()
        isPickingSketchHostPlane = false
        clearRectanglePlacement()
        clearSplinePlacement()
        selectedSplinePoints = []
        editingDimension = nil
        clearChain()
        resetLineArcStrokeState()
        textPlacement = nil
        pendingSymbolID = nil
        pendingEntity = nil
        sketchStrokeStart = nil
        activeGuides = []
        pendingInferredConstraints = []
        session.cancelLiveSketchRebuild()
        sketchEntityDrag = nil
        sketchGizmoDrag = nil
        sketchRadialDrag = nil
        sketchSolveConflict = false
        sketchConflictAttribution = .init()
        selectedSketchEntityIDs.removeAll()
        selectedSketchPoints.removeAll()
        selectedConstraintID = nil
        selectedDimensionID = nil
        if case .sketching(let sketchID, _) = mode {
            mode = .idle
            removeSketchIfEmpty(sketchID)
            // Phase D (belt-and-suspenders): rebuild dependent features on the
            // way out of the sketch, so any edit not caught at its own commit
            // boundary still propagates. No-op when nothing references it.
            session.rebuildForSketchChange(sketchID) { [weak self] in
                self?.session.save()
            }
        } else {
            session.save()
        }
        if !itemSelectionToRetain.isEmpty {
            selectedSketchEntityIDs = itemSelectionToRetain
        }
    }

    /// Sketch rows materialize transiently at entry (`beginSketch` uses
    /// `session.preview`, not a command — the entity commands that follow are
    /// what make the sketch durable). A sketch entered and left without
    /// content would therefore linger as an invisible Items row that no undo
    /// can ever remove (2026-08-25 review, S3): drop it the same transient
    /// way on exit. Only a sketch CREATED at this entry is eligible, and only
    /// when no command has been pushed or undone since — any undo/redo entry
    /// might reference the sketch, and deleting the row out from under it
    /// would break the history.
    func removeSketchIfEmpty(_ id: SketchID) {
        defer { provisionalSketch = nil }
        guard let provisional = provisionalSketch,
              provisional.id == id,
              session.undoStack.undoCommands.count == provisional.undoDepth,
              !session.undoStack.canRedo,
              let sketch = session.document.sketches.first(where: { $0.id == id }),
              sketch.entities.isEmpty,
              sketch.constraints.isEmpty,
              sketch.dimensions.isEmpty
        else { return }
        session.preview { doc in
            doc.sketches.removeAll { $0.id == id }
        }
    }

    /// Ray → unsnapped plane-local point, while sketching.
    func rawSketchPoint(from ray: Ray) -> SIMD2<Double>? {
        guard let sketch = activeSketch else { return nil }
        return rawPoint(from: ray, on: sketch.plane)
    }

    /// Ray → unsnapped point in `plane`'s local coordinates.
    func rawPoint(from ray: Ray, on plane: SketchPlane) -> SIMD2<Double>? {
        let planePoint = SIMD3<Float>(Float(plane.origin.x), Float(plane.origin.y), Float(plane.origin.z))
        let normal = plane.normal
        let planeNormal = SIMD3<Float>(Float(normal.x), Float(normal.y), Float(normal.z))
        guard let t = ray.intersect(planePoint: planePoint, planeNormal: planeNormal) else {
            return nil
        }
        let world = ray.point(at: t)
        return plane.toLocal(SIMD3(Double(world.x), Double(world.y), Double(world.z)))
    }

    /// Ray → snapped plane-local point, while sketching.
    func sketchPoint(from ray: Ray) -> SIMD2<Double>? {
        guard let raw = rawSketchPoint(from: ray) else { return nil }
        let result = SnapEngine.snap(raw, in: activeSketch, faceLoops: activeFaceSnapLoops(), distant: activeDistantSnap(), options: sketchSnapOptions, tolerance: sketchSnapTolerance)
        activeSnap = (result.kind, result.point)
        return result.point
    }

    /// Boundary loops of any solid face lying IN the active sketch plane, in
    /// sketch 2D coordinates. Sketching on a bare face has no sketch geometry to
    /// snap to, so without these a rectangle lands wherever the finger was —
    /// straddling an edge, off centre. Cached per (plane, document revision)
    /// because this runs on every drag frame.
    func activeFaceSnapLoops() -> [[SIMD2<Double>]] {
        guard case .sketching = mode, let plane = activeSketch?.plane else { return [] }
        var meshRevision: UInt64 = 0
        for body in session.document.bodies { meshRevision &+= body.meshRevision }
        let key = FaceSnapCacheKey(plane: plane, revision: session.document.bodies.count,
                                   meshRevision: meshRevision)
        if let cached = faceSnapCache, cached.key == key { return cached.loops }
        let loops = faceLoops(in: plane)
        faceSnapCache = (key, loops)
        return loops
    }

    /// Distant Edges: every visible body's edges projected onto the active
    /// sketch plane, memoized like the face loops.
    func activeDistantSnap() -> DistantSnapGeometry {
        guard AppSettings.shared.snapToDistantEdges,
              case .sketching = mode, let plane = activeSketch?.plane else { return .empty }
        var meshRevision: UInt64 = 0
        for body in session.document.bodies where !body.isHidden {
            meshRevision &+= body.meshRevision &* 31 &+ UInt64(body.isHidden ? 1 : 0)
        }
        let key = FaceSnapCacheKey(plane: plane, revision: session.document.bodies.count,
                                   meshRevision: meshRevision)
        if let cached = distantSnapCache, cached.key == key { return cached.geometry }
        var segments: [SIMD3<Double>] = []
        for body in session.document.bodies where !body.isHidden {
            let edges = body.edges
            let matrix = body.transform.matrix
            for p in edges.segments {
                let w = matrix * SIMD4<Double>(Double(p.x), Double(p.y), Double(p.z), 1)
                segments.append(SIMD3(w.x, w.y, w.z))
            }
        }
        let geometry = DistantSnapGeometry.build(segments: segments, plane: plane)
        distantSnapCache = (key, geometry)
        return geometry
    }

    /// Every planar solid face coincident with `plane`, as 2D loops in it.
    func faceLoops(in plane: SketchPlane) -> [[SIMD2<Double>]] {
        var loops: [[SIMD2<Double>]] = []
        let n = simd_normalize(plane.normal)
        for body in session.document.bodies {
            let transform = body.transform
            let scale = transform.scale
            for face in FaceTopology.enumerateFaces(in: body.render).planar {
                let originWorld = transform.applying(to: face.origin)
                let faceNormal = SIMD3<Double>(Double(face.normal.x), Double(face.normal.y),
                                               Double(face.normal.z))
                let normalWorld = simd_normalize(transform.rotation.act(faceNormal))
                // Same plane? (either facing — a face's normal may point away.)
                guard abs(abs(simd_dot(normalWorld, n)) - 1) < 1e-3,
                      abs(simd_dot(originWorld - plane.origin, n)) < 1e-3
                else { continue }
                let xWorld = transform.rotation.act(face.basisX)
                let yWorld = transform.rotation.act(face.basisY)
                func toPlane(_ p: SIMD2<Double>) -> SIMD2<Double> {
                    plane.toLocal(originWorld + xWorld * (p.x * scale) + yWorld * (p.y * scale))
                }
                loops.append(face.outline.map(toPlane))
                for hole in face.holes { loops.append(hole.map(toPlane)) }
            }
        }
        return loops
    }

    func beginSketchStroke(ray: Ray, isPencil: Bool = false) -> Bool {
        guard !isPickingSymmetryAxis else { return false }
        guard case .sketching(let sketchID, var tool) = mode,
              let raw = rawSketchPoint(from: ray)
        else { return false }
        editingDimension = nil
        session.cancelLiveSketchRebuild()
        sketchEntityDrag = nil
        if tool == .offset {
            // Offset Edge draws nothing: only its distance arrow drags.
            return beginSketchOffsetHandleDrag(raw: raw)
        }
        if tool == .trim || tool == .text || tool == .project {
            return false // These tools work by taps; unclaimed drags orbit.
        }
        if pendingSymbolID != nil {
            return false // Insert Symbol places by taps; drags orbit.
        }

        // Native's freshly selected circle center remains a move control
        // while Circle is armed. An unselected center still starts a new circle.
        if tool == .circle, let sketch = activeSketch,
           selectedSketchPoints.contains(where: { point in
               guard point.role == .center,
                     case let .circle(_, center, _)? = sketchEntity(point.entityID, in: sketch)
               else { return false }
               return simd_distance(raw, center) <= controlPointTolerance
           }), beginSketchEntityDrag(at: raw, in: sketch) { return true }

        // Diagonal / Center Rectangle armed: a stroke that starts on the edge,
        // corner or centre the user picked edits it (resize / move); any
        // other stroke draws a new rectangle.
        if Self.isShapeDrawingTool(tool), sketchSelectionPicked, !sketchTapPlacementPending,
           let sketch = activeSketch, strokeStartsOnPickedRectanglePart(raw, in: sketch) {
            if let pick = selectedAxisRectangleEdge, selectedSketchEntityIDs == [pick.id],
               let geometry = rectangleHandleGeometry {
                rectangleEdgeStroke = (raw, geometry.normal)
                sketchStrokeStart = nil
                pendingEntity = nil
                return true
            }
            // Several entities picked (a double-tapped contour): a drag on
            // any of them moves them all, as with no tool armed — not just
            // the edge under the pen, which would tear the shape apart.
            if selectedRectangleCorner == nil, beginSketchSelectionMove(at: raw) { return true }
            let corner = selectedRectangleCorner
            if beginSketchEntityDrag(at: raw, in: sketch) {
                // Keep the corner showing as selected while it is dragged.
                if let corner {
                    selectedSketchEntityIDs.removeAll()
                    selectedAxisRectangleEdge = nil
                    selectedRectangleCorner = corner
                }
                return true
            }
        }

        // A spline's design points and tangent knobs edit it, selected or
        // not (select tool, or Spline armed).
        if tool == nil || tool == .spline, let sketch = activeSketch,
           beginSplineDesignDrag(at: raw, in: sketch) { return true }

        // An armed drawing tool owns the stroke, even on existing geometry.
        // Toggle it off to drag points, entities, or the selection gizmo.
        if tool == nil {
            if beginSketchSelectionMove(at: raw) { return true }
            if let sketch = activeSketch, beginSketchEntityDrag(at: raw, in: sketch) { return true }
        }

        // No drawing tool armed: a Pencil drag off any geometry arms Line/Arc
        // and draws with this same drag; a finger drag orbits the camera so
        // the sketch can be viewed from an angle.
        if tool == nil, isPencil {
            syncLineArcMode(for: .line)
            lineArcMode = .automatic
            mode = .sketching(sketchID, tool: .line)
            tool = .line
        }
        guard tool != nil else { return false }
        // A new drawing stroke drops the picked spline points.
        selectedSplinePoints = []
        var point = SnapEngine.snap(raw, in: activeSketch, faceLoops: activeFaceSnapLoops(), distant: activeDistantSnap(), options: sketchSnapOptions, tolerance: sketchSnapTolerance).point
        if tool == .line, let anchor = chainAnchor {
            if simd_length(raw - anchor) <= (AppSettings.shared.snapToSketchGuidepoints
                ? sketchSnapTolerance : 1e-9) {
                point = anchor // continue the chain exactly at the last endpoint
            } else {
                clearChain()
            }
        }
        let strokeStartRaw = raw
        if tool != .offset {
            selectedSketchEntityIDs.removeAll()
            selectedSketchPoints.removeAll()
            selectedConstraintID = nil
            selectedDimensionID = nil
            selectedRectangleCorner = nil
            sketchSelectionPicked = false
        }
        if tool == .spline { point = beginSplineStroke(at: point, raw: raw) }
        sketchStrokeStart = point
        sketchStrokeCurrent = point
        pendingEntity = nil
        if tool == .line || tool == .arc {
            strokeRawSamples = [strokeStartRaw]
            automaticStrokeDrawsArc = false
            lastShakeToggleSampleCount = 0
            strokeTangentAnchor = activeSketch.flatMap {
                LineArcConstruction.tangentAnchor(at: point, in: $0.entities, tolerance: sketchSnapTolerance)
            }
        } else {
            resetLineArcStrokeState()
        }
        return true
    }

    /// Drop inferred horizontal/vertical constraints whose stroke was not
    /// actually aimed within the screen-distance band (or angular fallback).
    /// Pure, so it is testable without a
    /// gesture. Non-H/V inferences (point snaps, parallel, tangent…) pass
    /// through untouched — they are about what the stroke MET, not its angle.
    nonisolated static func aimedConstraints(
        _ constraints: [AutoConstraintEngine.Inferred],
        from rawStart: SIMD2<Double>?,
        to rawEnd: SIMD2<Double>?,
        toleranceDeg: Double,
        axisDistanceTolerance: Double? = nil
    ) -> [AutoConstraintEngine.Inferred] {
        guard let rawStart, let rawEnd else { return constraints }
        let d = rawEnd - rawStart
        guard simd_length(d) > 1e-9 else { return constraints }
        // Explicit types: older Swift compilers picked a SwiftUI `Angle`
        // overload here and refused the comparison below.
        let tol: Double = toleranceDeg * .pi / 180
        let devHorizontal: Double = atan2(abs(d.y), abs(d.x))
        let devVertical: Double = atan2(abs(d.x), abs(d.y))
        return constraints.filter { inferred in
            switch inferred.kind {
            case .horizontal:
                (axisDistanceTolerance.map { AutoConstraintEngine.withinAxisDistance(d.y, tolerance: $0) } ?? false)
                    || (devHorizontal <= tol)
            case .vertical:
                (axisDistanceTolerance.map { AutoConstraintEngine.withinAxisDistance(d.x, tolerance: $0) } ?? false)
                    || (devVertical <= tol)
            default: true
            }
        }
    }

    func updateSketchStroke(ray: Ray) {
        guard case .sketching(_, let tool) = mode else { return }
        if sketchOffsetDrag != nil {
            if let raw = rawSketchPoint(from: ray) { updateSketchOffsetHandleDrag(raw: raw) }
            return
        }
        if sketchGizmoDrag != nil {
            guard let raw = rawSketchPoint(from: ray) else { return }
            updateSketchGizmoDrag(raw: raw)
            return
        }
        if sketchEntityDrag != nil {
            guard let raw = rawSketchPoint(from: ray) else { return }
            updateSketchEntityDrag(raw: raw)
            return
        }
        if let edge = rectangleEdgeStroke {
            guard let raw = rawSketchPoint(from: ray) else { return }
            updateRectangleEdgeDrag(delta: simd_dot(raw - edge.grab, edge.normal))
            return
        }
        guard let tool, let start = sketchStrokeStart else { return }
        // Axis-guide tools snap the raw point themselves (one SnapEngine pass).
        var axisGuided: (point: SIMD2<Double>, guides: [AutoConstraintEngine.Guide])?
        if Self.usesAxisGuideSnap(tool), let rawPoint = rawSketchPoint(from: ray) {
            axisGuided = strokeGuideSnappedPoint(raw: rawPoint, start: start)
        }
        guard var current = axisGuided?.point ?? sketchPoint(from: ray) else { return }
        if tool == .spline {
            sketchStrokeCurrent = current
            updateSplineStroke(pen: current, raw: rawSketchPoint(from: ray))
            return
        }
        if (tool == .line || tool == .arc), let rawPoint = rawSketchPoint(from: ray) {
            if strokeRawSamples.last.map({ simd_length(rawPoint - $0) > 1e-4 }) ?? true {
                strokeRawSamples.append(rawPoint)
            }
        }
        if tool == .line, lineArcMode == .automatic {
            updateAutomaticLineArcDetection()
        }
        let inferenceTool: SketchTool = (tool == .line && lineArcMode == .automatic && automaticStrokeDrawsArc)
            ? .arc : tool
        // Live auto-constraint inference (plan §B): snap the moving endpoint,
        // collect the guides to render, and stash the constraints to emit if
        // the stroke commits. `existing` = committed entities (the in-progress
        // entity is `pendingEntity`, not yet in the sketch).
        if (autoConstrainSettings.enabled || (inferenceTool == .line && AppSettings.shared.snapToSketchGuidelines)), !(tool == .rect && rectangleType != .diagonal), let sketch = activeSketch {
            let result = inferSketchInput(
                tool: inferenceTool, anchor: start, current: current,
                existing: sketch.entities, settings: effectiveAutoConstrainSettings
            )
            current = result.snappedPoint
            activeGuides = result.guides
            // Judge aim against `start` (the actual snapped anchor/chain point
            // the guideline emanates from) rather than `sketchStrokeStartRaw`:
            // starting slightly off a vertex/grid point must not disqualify a
            // line dragged straight along the vertical/horizontal guide.
            pendingInferredConstraints = Self.aimedConstraints(
                result.constraints,
                from: start,
                to: rawSketchPoint(from: ray),
                toleranceDeg: autoConstrainSettings.angleToleranceDeg,
                axisDistanceTolerance: AppSettings.shared.snapToSketchGuidelines && inferenceTool == .line
                    ? 4 * worldPerPoint : nil)
        } else {
            activeGuides = []
            pendingInferredConstraints = []
        }
        sketchStrokeCurrent = current
        if tool == .rect, rectangleType == .threePoint {
            updateRectanglePreview(from: start, to: current)
            pendingEntity = nil
        } else if inferenceTool == .arc {
            let entity = resolveLineArcStrokeEntity(tool: tool, start: start, end: current)
            if let entity, case .arc = entity, let sketch = activeSketch {
                activeGuides = []
                pendingInferredConstraints = inferredArcTangencies(for: entity, in: sketch)
            }
            pendingEntity = entity
        } else {
            pendingEntity = makeEntity(tool: tool, from: start, to: current)
        }
        // Axis guides show only when no point snap (inference) moved the
        // point off them.
        if let axisGuided, current == axisGuided.point {
            activeGuides += axisGuided.guides
        }
    }

    func updateAutomaticLineArcDetection() {
        let minLeg = Self.lineArcThresholds(worldPerPoint: worldPerPoint).minLeg
        let sinceToggle = Array(strokeRawSamples.dropFirst(lastShakeToggleSampleCount))
        if sinceToggle.count >= 4,
           LineArcConstruction.detectShakeToggle(
               samples: Array(sinceToggle.suffix(12)), minLegLength: minLeg) {
            automaticStrokeDrawsArc.toggle()
            lastShakeToggleSampleCount = strokeRawSamples.count
        } else if lastShakeToggleSampleCount == 0,
                  !automaticStrokeDrawsArc,
                  strokeLooksCurved() {
            automaticStrokeDrawsArc = true
        }
    }

    /// Automatic mode: the stroke has bowed enough to read as an arc.
    func strokeLooksCurved() -> Bool {
        LineArcConstruction.detectCurvedStroke(
            samples: strokeRawSamples,
            minChord: Self.lineArcThresholds(worldPerPoint: worldPerPoint).minChord,
            minBowDistance: Self.lineArcThresholds(worldPerPoint: worldPerPoint).minBow,
            minLegLength: Self.lineArcThresholds(worldPerPoint: worldPerPoint).minLeg) != nil
    }

    func resolveLineArcStrokeEntity(
        tool: SketchTool, start: SIMD2<Double>, end: SIMD2<Double>
    ) -> SketchEntity? {
        // The arc leaves the stroke start along ONE fixed tangent (the
        // anchor's, or the pen's initial heading) and ends under the pen, so
        // radius and sweep change continuously as the pen moves.
        let tangent: SIMD2<Double>
        if let anchor = strokeTangentAnchor {
            tangent = anchor.tangent
        } else if let frozen = strokeFrozenTangent {
            tangent = frozen
        } else if let initial = LineArcConstruction.initialStrokeTangent(
            samples: strokeRawSamples,
            minDistance: Self.lineArcThresholds(worldPerPoint: worldPerPoint).minTangent) {
            strokeFrozenTangent = initial
            tangent = initial
        } else {
            return nil
        }
        return LineArcConstruction.tangentArc(id: UUID(), from: start, tangent: tangent, to: end)
    }

    /// A stroke-drawn arc is left selected with its endpoints showing.
    func selectDrawnArc(_ entity: SketchEntity) {
        guard case .arc = entity else { return }
        selectedSketchEntityIDs = [entity.id]
        selectedSketchPoints = [.init(entityID: entity.id, role: .endpointA),
                                .init(entityID: entity.id, role: .endpointB)]
    }

    func inferredArcTangencies(
        for entity: SketchEntity, in sketch: Sketch
    ) -> [AutoConstraintEngine.Inferred] {
        guard case .arc = entity else { return [] }
        return AutoConstraintEngine.inferArcTangencies(
            arc: entity, existing: sketch.entities, settings: effectiveAutoConstrainSettings)
    }

    func committedArcEndpoint(id: UUID, near fallback: SIMD2<Double>) -> SIMD2<Double> {
        guard let committed = activeSketch?.entities.first(where: { $0.id == id }),
              case let .arc(_, center, radius, sAngle, eAngle) = committed
        else { return fallback }
        let aPt = SketchEntity.arcPoint(center: center, radius: radius, angle: sAngle)
        let bPt = SketchEntity.arcPoint(center: center, radius: radius, angle: eAngle)
        return simd_length(aPt - fallback) <= simd_length(bPt - fallback) ? aPt : bPt
    }

    func endSketchStroke(ray: Ray) {
        defer {
            pendingEntity = nil
            sketchStrokeStart = nil
            sketchStrokeCurrent = nil
            activeSnap = nil
            activeGuides = []
            pendingInferredConstraints = []
            resetLineArcStrokeState()
            // A stroke not consumed by `endSplineStroke` (failed guard, no
            // ray at lift) leaves no dots behind.
            splineStroke = nil
            splinePreviewPoints = []
        }
        if sketchOffsetDrag != nil {
            if let raw = rawSketchPoint(from: ray) { updateSketchOffsetHandleDrag(raw: raw) }
            endSketchOffsetHandleDrag()
            return
        }
        if let drag = sketchGizmoDrag {
            sketchGizmoDrag = nil // commands already pushed/amended live
            if drag.pushed {
                session.rebuildForSketchChange(drag.sketchID) { [weak self] in
                    self?.session.save()
                }
            }
            return
        }
        if rectangleEdgeStroke != nil {
            rectangleEdgeStroke = nil
            endRectangleEdgeDrag()
            return
        }
        if let drag = sketchEntityDrag {
            // Drop-to-weld (plan §B): releasing a control point onto a nearby
            // point adds an explicit coincident (its own undo step, guarded).
            maybeAddDragCoincident(drag)
            sketchEntityDrag = nil // move command already pushed/amended live
            // Phase D: an entity move reshapes any profile a feature reads —
            // commit the final rebuild cleanly (restoring any live preview
            // bodies synchronously so undo holds the exact before -> after diff).
            session.finishLiveSketchRebuild(sketchID: drag.sketchID)
            return
        }
        guard case .sketching(let sketchID, .some(let tool)) = mode,
              let start = sketchStrokeStart,
              let sketch = activeSketch
        else { return }
        // Same snap as the last preview frame, so release commits what showed.
        var end: SIMD2<Double>
        if Self.usesAxisGuideSnap(tool), let raw = rawSketchPoint(from: ray) {
            end = strokeGuideSnappedPoint(raw: raw, start: start).point
        } else {
            end = sketchPoint(from: ray) ?? start
        }
        if tool == .spline {
            // The live segment end is snapped like `updateSketchStroke`'s (no
            // auto-constraint inference), and release commits that same point.
            endSplineStroke(at: end, raw: rawSketchPoint(from: ray), sketchID: sketchID, in: sketch)
            return
        }
        let inferenceTool: SketchTool = (tool == .line && lineArcMode == .automatic && automaticStrokeDrawsArc)
            ? .arc : tool
        // Re-run inference at the release point so the committed geometry and
        // the emitted constraints stay consistent with the on-screen preview.
        if (autoConstrainSettings.enabled || (inferenceTool == .line && AppSettings.shared.snapToSketchGuidelines)), !(tool == .rect && rectangleType != .diagonal) {
            let result = inferSketchInput(
                tool: inferenceTool, anchor: start, current: end,
                existing: sketch.entities, settings: effectiveAutoConstrainSettings
            )
            end = result.snappedPoint
            // Same aim gate as `updateSketchStroke`, measured from `start`.
            pendingInferredConstraints = Self.aimedConstraints(
                result.constraints,
                from: start,
                to: rawSketchPoint(from: ray),
                toleranceDeg: autoConstrainSettings.angleToleranceDeg,
                axisDistanceTolerance: AppSettings.shared.snapToSketchGuidelines && inferenceTool == .line
                    ? 4 * worldPerPoint : nil)
        }
        if tool == .rect, rectangleType == .threePoint {
            placeThreePointRectangle(from: start, to: end, sketchID: sketchID)
            return
        }
        if tool == .line, lineArcMode == .automatic, automaticStrokeDrawsArc {
            guard let entity = resolveLineArcStrokeEntity(tool: .line, start: start, end: end) else { return }
            pendingInferredConstraints = inferredArcTangencies(for: entity, in: sketch)
            commitDrawnEntity(entity, sketchID: sketchID, in: sketch)
            selectDrawnArc(entity)
            let committedEnd = committedArcEndpoint(id: entity.id, near: end)
            let first = chainStart ?? start
            if simd_length(committedEnd - first) <= 1e-9 {
                clearChain()
            } else {
                chainStart = first
                chainAnchor = committedEnd
            }
            return
        }
        if tool == .arc {
            // Committed directly when the stroke ends.
            // Arc mode only ever draws arcs: a dead-straight drag adds nothing.
            guard let entity = resolveLineArcStrokeEntity(tool: .arc, start: start, end: end),
                  case .arc = entity else { return }
            pendingInferredConstraints = inferredArcTangencies(for: entity, in: sketch)
            commitDrawnEntity(entity, sketchID: sketchID, in: sketch)
            selectDrawnArc(entity)
            return
        }
        guard let entity = makeEntity(tool: tool, from: start, to: end) else { return }
        commitDrawnEntity(entity, sketchID: sketchID, in: sketch, rectangleEnd: end)
        if tool == .rect { clearRectanglePlacement() }
        // Paired native rechecks: rectangles retain both size badges and
        // circles retain their diameter and polygons their radius on release.
        // Open numeric input only after an explicit dimension tap.
        if tool == .circle || tool == .rect || tool == .polygon {
            selectedSketchEntityIDs = [entity.id]
            selectedSketchPoints = tool == .circle || (tool == .rect && rectangleType == .center)
                ? [.init(entityID: entity.id, role: .center)] : []
        }
        if tool == .line {
            let first = chainStart ?? start
            if simd_length(end - first) <= 1e-9 {
                clearChain() // stroke closed onto the chain start
            } else {
                chainStart = first
                chainAnchor = end
            }
        }
    }

    /// Commit a freshly drawn entity, folding any inferred auto-constraints
    /// into the SAME "Draw" undo step (plan §B); each survivor is checked so
    /// it never over-constrains, then the accepted set is solved so geometry
    /// settles. Used by drag-draw (`endSketchStroke`).
    func commitDrawnEntity(
        _ entity: SketchEntity, sketchID: SketchID, in sketch: Sketch,
        rectangleEnd: SIMD2<Double>? = nil, splineDesign: SplineDesign? = nil
    ) {
        // A freshly drawn shape is not a pick: it stays blue, no handles.
        sketchSelectionPicked = false
        var sizingAnchor: RectangleSizingAnchor?
        if case let .rect(_, lo, _) = entity,
           let first = sketchStrokeStart {
            sizingAnchor = rectangleType == .center
                ? rectangleEnd.map { .centered(from: first, to: $0) } ?? .center
                : .diagonal(first: first, min: lo)
        }
        var radiusDirection: SIMD2<Double>?
        if AppSettings.shared.circularAnnotations == .alwaysRadius,
           case let .circle(_, center, _) = entity, let end = rectangleEnd,
           simd_length(end - center) > 1e-9 {
            radiusDirection = simd_normalize(end - center)
        }
        let addEntity = AddSketchEntityCommand(sketchID: sketchID, entity: entity,
                                             rectangleSizingAnchor: sizingAnchor,
                                             circleRadiusDirection: radiusDirection,
                                             splineDesign: splineDesign)
        let constraintCommands = inferredConstraintCommands(
            for: entity, sketchID: sketchID, in: sketch
        )
        if constraintCommands.isEmpty {
            session.perform(asDrawnGeometry(addEntity, sketchID: sketchID))
        } else {
            session.perform(asDrawnGeometry(CompositeCommand(
                title: L("Draw"), commands: [addEntity] + constraintCommands
            ), sketchID: sketchID))
        }
        // Keep the completed segment's measured length visible without
        // opening the keypad or ending line chaining.
        if case .line = entity {
            freshLineSizingID = entity.id
            selectedSketchEntityIDs = [entity.id]
            selectedSketchPoints.removeAll()
        }
    }

    /// Re-read the chain's anchor and start from the sketch AFTER the commit
    /// solved the inferred constraints. An inferred equal-length (3 % of an
    /// existing line — a 98 next to a 96 qualifies) is a real constraint the
    /// solver then satisfies by MOVING the new segment's end, but the chain
    /// kept the pre-solve point: the next tap started from where the finger
    /// had been rather than where the segment now ends, and the closing tap
    /// compared against a start the solver had since shifted. Found drawing
    /// an L-profile by touch (2026-09-04): six
    /// taps left an open loop with a 2 mm step at one corner and no region to
    /// extrude. Anchoring on the committed geometry keeps a tap-chain
    /// continuous through whatever the solver decides.
    func refreshChainAnchors(lastEntityID: UUID) {
        guard let entities = activeSketch?.entities else { return }
        for entity in entities {
            guard case let .line(id, a, b) = entity else { continue }
            if id == lastEntityID { chainAnchor = b }
            if id == chainStartEntityID { chainStart = a }
        }
    }

    static func defaultSagitta(a: SIMD2<Double>, b: SIMD2<Double>) -> Double {
        // Paired native endpoint placement: start at 45 degrees on the
        // chord's right side. Reversing the endpoints reverses the bulge.
        // s = (chord / 2) * tan(sweep / 4).
        -simd_length(b - a) * 0.5 * tan(.pi / 16)
    }

    /// Circular arc from endpoints + sagitta (perpendicular height of the arc
    /// midpoint over the chord midpoint; positive bulges left of a→b).
    static func arcEntity(
        id: UUID, a: SIMD2<Double>, b: SIMD2<Double>, sagitta: Double
    ) -> SketchEntity? {
        SketchHitTester.arcFromChord(id: id, a: a, b: b, sagitta: sagitta)
    }

    func makeEntity(
        tool: SketchTool, from a: SIMD2<Double>, to b: SIMD2<Double>
    ) -> SketchEntity? {
        let minimum: Double = 1e-3
        switch tool {
        case .line:
            guard simd_length(b - a) > minimum else { return nil }
            return .line(id: UUID(), a: a, b: b)
        case .spline:
            // Splines are drawn segment by segment (`beginSplineStroke`).
            return nil
        case .rect:
            return RectangleConstruction.axisAligned(from: a, to: b, centered: rectangleType == .center)
        case .circle:
            let radius = simd_length(b - a)
            guard radius > minimum else { return nil }
            return .circle(id: UUID(), center: a, radius: radius)
        case .arc:
            return Self.arcEntity(
                id: UUID(), a: a, b: b, sagitta: Self.defaultSagitta(a: a, b: b)
            )
        case .ellipse:
            let radiusX = abs(b.x - a.x)
            let radiusY = abs(b.y - a.y)
            guard radiusX > minimum, radiusY > minimum else { return nil }
            return .ellipse(id: UUID(), center: a, radiusX: radiusX, radiusY: radiusY, rotation: 0)
        case .polygon:
            let delta = b - a
            let radius = simd_length(delta)
            guard radius > minimum else { return nil }
            return .polygon(
                id: UUID(), center: a, radius: radius,
                sides: max(3, polygonSides), rotation: atan2(delta.y, delta.x)
            )
        case .trim, .text, .project, .offset:
            return nil // These tools never rubber-band draw.
        }
    }

    /// Build the commands for the auto-inferred constraints of a freshly
    /// committed entity. Each candidate is accepted only if it does not
    /// over-constrain the sketch (residual guard, matching `applyConstraint`),
    /// then the accepted system is solved so under-defined geometry settles
    /// onto the inferred relationships. Returns `[]` when nothing survives.
    func inferredConstraintCommands(
        for entity: SketchEntity, sketchID: SketchID, in sketch: Sketch
    ) -> [DocumentCommand] {
        var candidates = pendingInferredConstraints
        // The circle's anchor is a real solver center, unlike its dragged rim.
        // Preserve an acquired existing circle center as part of the Draw step.
        // Require actual positional coincidence; never attract a nearby center.
        if effectiveAutoConstrainSettings.enabled, effectiveAutoConstrainSettings.pointSnap,
           case let .circle(_, center, _) = entity,
           let target = sketch.entities.first(where: {
               guard case let .circle(_, existingCenter, _) = $0 else { return false }
               return simd_distance(center, existingCenter) <= 1e-6
           }) {
            candidates.append(.init(kind: .coincident, selfRole: .center,
                targetEntityID: target.id, targetRole: .center))
        }
        guard !candidates.isEmpty else { return [] }
        // Proposed sketch = committed sketch + the new entity; candidates are
        // added one at a time so each is validated against the accumulated set.
        var proposed = sketch
        proposed.entities.append(entity)
        var accepted: [SketchConstraint] = []
        for inferred in candidates {
            let refs = inferredRefs(inferred, newEntityID: entity.id)
            guard !refs.isEmpty else { continue }
            let constraint = SketchConstraint(kind: inferred.kind, refs: refs)
            var trial = proposed
            trial.constraints.append(constraint)
            if SketchSolverBridge.residualNorm(trial) > Self.overConstraintTolerance {
                continue // would conflict — skip defensively
            }
            proposed = trial
            accepted.append(constraint)
        }
        guard !accepted.isEmpty else { return [] }
        var commands: [DocumentCommand] = accepted.map {
            AddSketchConstraintCommand(sketchID: sketchID, constraint: $0)
        }
        // Solve the accepted system so geometry settles; emit an update for
        // each moved entity (the new entity included — it is appended last).
        let (solved, _) = SketchSolverBridge.solve(proposed, movingEntity: nil, dragTarget: nil)
        for (before, after) in zip(proposed.entities, solved) where before != after {
            commands.append(UpdateSketchEntityCommand(
                sketchID: sketchID, before: before, after: after
            ))
        }
        return commands
    }

    /// Resolve an inferred relationship to concrete constraint refs: `selfRole`
    /// addresses the NEW entity; a non-nil target addresses an existing entity.
    /// A nil target is a pure axis constraint (horizontal / vertical).
    func inferredRefs(
        _ inferred: AutoConstraintEngine.Inferred, newEntityID: UUID
    ) -> [ConstraintRef] {
        let selfRef = ConstraintRef(entityID: newEntityID, role: inferred.selfRole)
        if let targetID = inferred.targetEntityID {
            return [selfRef, ConstraintRef(entityID: targetID, role: inferred.targetRole ?? .whole)]
        }
        return [selfRef]
    }

    /// On releasing a control-point drag, weld it to a nearby point with an
    /// explicit coincident constraint (plan §B) — its own undo step, guarded
    /// against over-constraint, and skipped when already coincident.
    func maybeAddDragCoincident(_ drag: SketchEntityDrag) {
        guard effectiveAutoConstrainSettings.enabled, effectiveAutoConstrainSettings.pointSnap,
              let control = drag.control,
              let role = Self.pointRole(for: control),
              case .sketching(let sketchID, _) = mode,
              let sketch = activeSketch,
              let dragged = sketch.entities.first(where: { $0.id == drag.before.id }),
              let point = SketchHitTester.modelPoints(of: dragged)
                  .first(where: { $0.role == role })?.point
        else { return }
        // Nearest point on any OTHER entity, within snap tolerance.
        let others = sketch.entities.filter { $0.id != dragged.id }
        guard let hit = SketchHitTester.nearestPoint(
            to: point, in: others, tolerance: SnapEngine.pointTolerance
        ) else { return }
        let a = SketchPointSelection(entityID: dragged.id, role: role)
        let b = SketchPointSelection(entityID: hit.entityID, role: hit.role)
        // Skip if these two points are already welded by a coincident.
        if sketch.constraints.contains(where: { Self.isCoincidentBetween($0, a, b) }) { return }
        // Skip if they were already a shared joint BEFORE the drag — welded by
        // proximity (e.g. an existing rectangle corner) rather than an explicit
        // constraint. Drop-to-weld only links points the drag brought together
        // from genuinely separate locations, never a point to its own
        // already-coincident neighbour.
        if let bd = Self.baselinePoint(drag.baseline, a),
           let bh = Self.baselinePoint(drag.baseline, b) {
            let d = bd - bh
            if d.x * d.x + d.y * d.y < 1e-12 { return }
        }
        let constraint = SketchConstraint(kind: .coincident, refs: [
            ConstraintRef(entityID: a.entityID, role: a.role),
            ConstraintRef(entityID: b.entityID, role: b.role),
        ])
        var proposed = sketch
        proposed.constraints.append(constraint)
        if SketchSolverBridge.residualNorm(proposed) > Self.overConstraintTolerance { return }
        session.perform(AddSketchConstraintCommand(sketchID: sketchID, constraint: constraint))
        session.save()
    }

    /// The solver `PointRole` a draggable control point maps to, or nil for
    /// handles the solver treats as derived (rim / radius / arc endpoints /
    /// off-diagonal rect corners) that carry no coincident-addressable point.
    static func pointRole(for control: SketchHitTester.ControlKind) -> PointRole? {
        switch control {
        case .lineStart: return .endpointA
        case .lineEnd: return .endpointB
        case .center: return .center
        case .rectCorner(0): return .endpointA
        case .rectCorner(2): return .endpointB
        default: return nil
        }
    }

    /// The plane-local coordinate of `sel` in a pre-drag baseline snapshot.
    static func baselinePoint(
        _ baseline: [SketchEntity], _ sel: SketchPointSelection
    ) -> SIMD2<Double>? {
        guard let e = baseline.first(where: { $0.id == sel.entityID }) else { return nil }
        return SketchHitTester.modelPoints(of: e).first { $0.role == sel.role }?.point
    }

    /// True when `c` is a coincident constraint welding exactly points `a`↔`b`.
    static func isCoincidentBetween(
        _ c: SketchConstraint, _ a: SketchPointSelection, _ b: SketchPointSelection
    ) -> Bool {
        guard c.kind == .coincident, c.refs.count == 2 else { return false }
        let refA = SketchPointSelection(entityID: c.refs[0].entityID, role: c.refs[0].role)
        let refB = SketchPointSelection(entityID: c.refs[1].entityID, role: c.refs[1].role)
        return (refA == a && refB == b) || (refA == b && refB == a)
    }

    /// Commit from the text dialog: glyph outlines as one undo step. The
    /// resulting closed loops are ordinary sketch entities, so their profiles
    /// fill and extrude like any other.
    func commitText(content: String, height: Double, fontName: String?) {
        guard case .sketching(let sketchID, _) = mode else {
            textPlacement = nil
            return
        }
        let origin = textPlacement ?? .zero
        textPlacement = nil
        let entities = TextSketch.glyphEntities(
            text: content, fontName: fontName, height: height, at: origin
        )
        guard !entities.isEmpty else {
            errorMessage = L("No outlines for that text — try different content or a larger height.")
            return
        }
        session.perform(asDrawnGeometry(CompositeCommand(
            title: L("Text"),
            commands: [AddSketchEntitiesCommand(
                sketchID: sketchID, entities: entities, title: L("Text")
            )]
        ), sketchID: sketchID))
    }

    /// Project-tool tap: flatten the tapped body's feature edges onto the
    /// active sketch plane as regular line entities (one undo step, so they
    /// participate in profiles for the CNC flat-layout workflow).
    func projectTappedBody(ray: Ray) {
        guard case .sketching(let sketchID, _) = mode,
              let sketch = activeSketch,
              let hit = HitTester.pickBody(ray: ray, in: scene),
              let body = session.document.body(with: hit.bodyID)
        else { return }
        let entities = ProjectionKit.project(body: body, onto: sketch.plane)
        guard !entities.isEmpty else {
            errorMessage = L("Nothing to project — the body has no edges to flatten onto this plane.")
            return
        }
        session.perform(asDrawnGeometry(CompositeCommand(
            title: L("Project"),
            commands: [AddSketchEntitiesCommand(
                sketchID: sketchID, entities: entities, title: L("Project")
            )]
        ), sketchID: sketchID))
    }

    /// Capture the selected sketch entities as a named reusable symbol
    /// (SymbolKit normalizes them about their centroid; one undo step).
    func makeSymbol(named name: String) {
        guard let sketch = activeSketch else { return }
        let entities = sketch.entities.filter { selectedSketchEntityIDs.contains($0.id) }
        guard !entities.isEmpty else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let symbol = SymbolKit.capture(
            name: trimmed.isEmpty ? session.document.uniqueSymbolName() : trimmed,
            entities: entities
        )
        session.perform(AddSymbolCommand(symbol: symbol))
    }

    /// Arm tap-to-place for the symbol (sketching only).
    func beginInsertSymbol(_ id: SymbolID) {
        guard mode.isSketching else { return }
        clearChain()
        pendingEntity = nil
        selectedSketchEntityIDs.removeAll()
        pendingSymbolID = id
    }

    func cancelInsertSymbol() {
        pendingSymbolID = nil
    }

    /// Armed tap: stamp one instance at the tapped (snapped) plane point —
    /// fresh IDs, one undoable command per placement.
    func placePendingSymbol(ray: Ray) {
        guard case .sketching(let sketchID, _) = mode,
              let symbol = pendingSymbol,
              let point = sketchPoint(from: ray)
        else { return }
        session.perform(AddSketchEntitiesCommand(
            sketchID: sketchID,
            entities: SymbolKit.instantiate(symbol, at: point),
            title: L("Insert Symbol")
        ))
    }

    /// Items panel rename (no-ops on empty/unchanged names, like items).
    func renameSymbol(_ id: SymbolID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let command = RenameSymbolCommand(id: id, to: trimmed, document: session.document),
              command.before != trimmed
        else { return }
        session.perform(command)
    }

    /// Items panel delete (undoable; disarms a pending placement of it).
    func deleteSymbol(_ id: SymbolID) {
        if pendingSymbolID == id { pendingSymbolID = nil }
        guard let command = RemoveSymbolCommand(id: id, document: session.document) else { return }
        session.perform(command)
    }

    /// Planes a sketch can be re-hosted onto: the ground plane plus every
    /// construction plane in the document, minus the one it already sits on.
    func availableSketchPlanes(for sketchID: SketchID) -> [SketchPlane] {
        let current = session.document.sketches.first { $0.id == sketchID }?.plane
        let candidates = [SketchPlane.ground] + session.document.planes.map(\.plane)
        return candidates.filter { plane in
            guard let current else { return true }
            // Same origin AND same normal ⇒ effectively the same plane.
            return simd_length(plane.origin - current.origin) > 1e-6
                || abs(simd_dot(plane.normal, current.normal)) < 0.999999
        }
    }

    /// Re-host `sketchID` on `plane` (spec §2.4). Entity coordinates are
    /// plane-local, so the drawing keeps its shape and moves to the new plane;
    /// dependent features rebuild so an extrude follows it. One undo step.
    func changeSketchPlane(of sketchID: SketchID, to plane: SketchPlane) {
        guard let sketch = session.document.sketches.first(where: { $0.id == sketchID }),
              sketch.plane != plane
        else { return }
        session.performWithSketchRebuild(ChangeSketchPlaneCommand(
            sketchID: sketchID, before: sketch.plane, after: plane), sketchID: sketchID
        ) { [weak self] in
            self?.session.save()
        }
    }
}
