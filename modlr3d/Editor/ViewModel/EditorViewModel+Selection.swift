//
//  EditorViewModel+Selection.swift
//  modlr3d
//
//  Extracted from EditorViewModel.swift: Multi-select, area select, press-and-hold, select through, primitives, booleans, operand re-pick.
//

import Foundation
import SwiftData
import Observation
import os
import simd
import Euclid
import ImageIO

extension EditorViewModel {
    /// Additive tap/Shift-click: toggle a body's membership in the
    /// selection; the mode follows the resulting selection.
    func toggleSelection(of id: BodyID) {
        cancelTool()
        if selection.contains(id) {
            selection.remove(id)
        } else {
            selection.insert(id)
        }
        updateModeForSelection(anchor: id)
    }

    /// Point `mode` at the current `selection` after a multi-select change:
    /// none → idle, a single primitive → its dimension editor, anything
    /// else → selected (the gizmo shows at the shared centroid).
    func updateModeForSelection(anchor: BodyID? = nil) {
        guard !selection.isEmpty else {
            mode = .idle
            return
        }
        let id = anchor.flatMap { selection.contains($0) ? $0 : nil } ?? selectionOrder.last ?? selection.first!
        if selection.count == 1, session.document.body(with: id)?.primitive != nil {
            mode = .editingPrimitive(id)
        } else {
            mode = .selected(id)
        }
    }

    /// Route a finished marquee drag through AreaSelect and apply the
    /// result: bodies land in `selection`, sketch entities in
    /// `selectedSketchEntityIDs`. Screen coordinates and the world→screen
    /// projection come from the viewport; drag direction picks window
    /// (left→right) vs crossing (right→left) semantics.
    func performAreaSelect(
        dragStart: SIMD2<Double>,
        dragEnd: SIMD2<Double>,
        filter: AreaSelect.Filter = .bodiesAndSketchEntities,
        clearsOnMiss: Bool = false,
        project: (SIMD3<Float>) -> SIMD2<Double>?
    ) {
        // Only from the passive modes — active tools keep their taps/drags.
        switch mode {
        case .idle, .selected, .editingPrimitive, .faceSelected:
            break
        default:
            return
        }
        var candidates: [AreaSelectCandidate] = []
        for body in session.document.bodies {
            let matrix = body.transform.matrixFloat
            let points = body.render.positions.map { position -> SIMD3<Float> in
                let world = matrix * SIMD4(position, 1)
                return SIMD3(world.x, world.y, world.z)
            }
            candidates.append(AreaSelectCandidate(
                item: .body(body.id), points: points, isHidden: body.isHidden
            ))
        }
        if filter != .bodiesOnly {
            for sketch in session.document.sketches {
                for entity in sketch.entities {
                    candidates.append(AreaSelectCandidate(
                        item: .sketchEntity(entity.id),
                        points: SketchTessellator.segments(for: [entity], on: sketch.plane),
                        isHidden: sketch.isHidden
                    ))
                }
            }
        }
        let items = AreaSelect.select(
            candidates: candidates,
            dragStart: dragStart,
            dragEnd: dragEnd,
            filter: filter,
            project: project
        )
        var bodies: Set<BodyID> = []
        var entities: Set<UUID> = []
        for item in items {
            switch item {
            case .body(let id):
                bodies.insert(id)
            case .sketchEntity(let id):
                entities.insert(id)
            }
        }
        switchingSelection {
            cancelTool()
            // `clearsOnMiss`: a box over empty space clears even while extending,
            // as a tap on empty space does (unless Shift asks to extend).
            if selectionAdditive, !(clearsOnMiss && items.isEmpty) {
                selection.formUnion(bodies)
                selectedSketchEntityIDs.formUnion(entities)
            } else {
                selection = bodies
                selectedSketchEntityIDs = entities
            }
        }
        updateModeForSelection()
    }

    /// Select-mode tap fallback: toggle the sketch entity under the ray
    /// (nearest across every visible sketch). Returns false on a miss.
    func toggleSketchEntityUnderRay(_ ray: Ray) -> Bool {
        guard let hit = SketchHitTester.nearestEntity(
            along: ray, in: session.document.sketches, tolerance: modelSketchPickTolerance,
            maximumDepth: imageHit(ray: ray)?.distance ?? .infinity
        ) else { return false }
        if selectedSketchEntityIDs.contains(hit.entity.id) {
            selectedSketchEntityIDs.remove(hit.entity.id)
        } else {
            selectedSketchEntityIDs.insert(hit.entity.id)
        }
        return true
    }

    func armHoldSelect(at point: SIMD2<Double>) {
        guard canHoldSelect else { return }
        holdSelectArmedPoint = point
    }

    /// The held touch moved: the ring gives way to a marquee from `start`.
    func beginHoldMarquee(at start: SIMD2<Double>) {
        holdSelectArmedPoint = nil
        guard canHoldSelect else { return }
        marqueeState = MarqueeState(start: start, current: start)
    }

    func disarmHoldSelect() {
        holdSelectArmedPoint = nil
    }

    /// The system cancelled the touch: no ring, no half-drawn marquee.
    func cancelHoldSelect() {
        holdSelectArmedPoint = nil
        marqueeState = nil
    }

    func updateMarquee(to point: SIMD2<Double>) {
        marqueeState?.current = point
    }

    /// Finish the marquee: run AreaSelect over the current drawables with
    /// the full filter. `project` is the renderer camera's world→screen map.
    /// A marquee extends the selection by the same rule a tap does
    /// (`SelectionExtension.extends(shift:)`); `shiftHeld` is the hold
    /// recognizer's Shift state. Like a tap, a box over empty space clears the
    /// selection unless Shift is held.
    func endMarquee(shiftHeld: Bool = false, project: (SIMD3<Float>) -> SIMD2<Double>?) {
        guard let marquee = marqueeState else { return }
        marqueeState = nil
        let savedAdditive = selectionAdditive
        if AppSettings.shared.selectionExtension.extends(shift: shiftHeld) { selectionAdditive = true }
        defer { selectionAdditive = savedAdditive }
        performAreaSelect(
            dragStart: marquee.start,
            dragEnd: marquee.current,
            filter: .bodiesAndSketchEntities,
            clearsOnMiss: !shiftHeld,
            project: project
        )
    }

    /// Long-press: list every body under the screen point through depth
    /// (`pickAllBodies`) so occluded bodies stay selectable. No-op while an
    /// active tool owns viewport input.
    func presentSelectThrough(ray: Ray) {
        guard canHoldSelect else { return }
        var candidates: [SelectThroughCandidate] = []
        var seenFaces: Set<String> = []
        for hit in HitTester.pickAllSurfaces(ray: ray, in: scene) {
            guard let body = session.document.body(with: hit.bodyID) else { continue }
            // A curved wall is one smooth face (each wall hit lists as
            // "Face - Extrusion N"), not a
            // collection of flat facets: key it by its whole smooth region.
            let representative: Int
            if let smooth = FaceTopology.smoothRegion(in: body.render, seedTriangle: hit.triangleIndex),
               smooth.isCurved, let seed = smooth.triangles.min() {
                representative = seed
            } else if let face = FaceTopology.planarFace(in: body.render, seedTriangle: hit.triangleIndex),
                      let seed = face.triangles.min() {
                representative = seed
            } else { continue }
            let id = "face-\(body.id.raw)-\(representative)"
            guard seenFaces.insert(id).inserted else { continue }
            candidates.append(SelectThroughCandidate(id: id, name: L("Face — \(body.name)"),
                                                      target: .face(hit)))
        }
        candidates += HitTester.pickAllBodies(ray: ray, in: scene).compactMap { hit in
            session.document.body(with: hit.bodyID).map {
                SelectThroughCandidate(id: "body-\($0.id.raw)", name: $0.name, target: .body($0.id))
            }
        }
        // Visible sketch fills remain selectable behind body surfaces.
        for sketch in session.document.sketches where !sketch.isHidden {
            let plane = sketch.plane
            let origin = SIMD3<Float>(plane.origin)
            let normal = SIMD3<Float>(plane.normal)
            guard let distance = ray.intersect(planePoint: origin, planeNormal: normal) else { continue }
            let local = plane.toLocal(SIMD3<Double>(ray.point(at: distance)))
            guard !ProfileDetector.profiles(at: local, in: sketch).isEmpty else { continue }
            candidates.append(SelectThroughCandidate(id: "profile-\(sketch.id.raw)",
                name: L("Profile — \(sketch.name)"), target: .profile(sketch.id, local)))
        }
        guard !candidates.isEmpty else { return }
        selectThroughCandidates = candidates
    }

    func chooseSelectThrough(_ candidate: SelectThroughCandidate) {
        switch candidate.target {
        case .body(let id): chooseSelectThrough(id)
        case .profile(let id, let point):
            selectThroughCandidates = nil
            guard let sketch = session.document.sketches.first(where: { $0.id == id && !$0.isHidden }),
                  let profile = ProfileDetector.profiles(at: point, in: sketch).first else { return }
            let holes = ProfileDetector.holes(of: profile, among: ProfileDetector.detectProfiles(in: sketch))
            cancelTool()
            selectedImageID = nil
            startExtrude(with: (profile, holes, sketch.plane, sketch.id, 0))
        case .face(let hit):
            selectThroughCandidates = nil
            guard let body = session.document.body(with: hit.bodyID) else { return }
            cancelTool()
            selection = [body.id]
            selectedImageID = nil
            // A curved choice lands where a direct tap on that wall lands: a
            // plain cylinder's wall arms the radial push/pull, any other
            // curved smooth region selects as a face.
            if let cyl = FaceTopology.cylindricalFace(in: body.render, seedTriangle: hit.triangleIndex),
               cyl.matchesWholeBody {
                beginCylinderRadial(body: body, cylinder: cyl, hit: hit)
                return
            }
            let planar = FaceTopology.planarFace(in: body.render, seedTriangle: hit.triangleIndex)
            if let smooth = FaceTopology.smoothRegion(in: body.render, seedTriangle: hit.triangleIndex),
               smooth.isCurved, planar.map({ $0.triangles.count < smooth.triangles.count }) ?? true {
                toolContext = curvedFaceContext(body: body, triangles: smooth.triangles,
                                                seedTriangle: hit.triangleIndex)
            } else if let planar {
                toolContext = faceContext(body: body, face: planar)
            } else {
                mode = .selected(body.id)
                return
            }
            faceMoveActive = false
            faceScaleActive = false
            faceRotateActive = false
            mode = .faceSelected(body.id)
        }
    }

    /// Popup choice: select that body (additively while in select mode).
    func chooseSelectThrough(_ id: BodyID) {
        selectThroughCandidates = nil
        guard session.document.body(with: id) != nil else { return }
        cancelTool()
        if selectionAdditive {
            selection.insert(id)
        } else {
            selection = [id]
        }
        updateModeForSelection(anchor: id)
    }

    func commitPrimitiveSpec(_ newSpec: PrimitiveSpec, for id: BodyID) {
        guard let body = session.document.body(with: id),
              let currentSpec = body.primitive,
              currentSpec != newSpec
        else { return }
        let resize = ResizePrimitiveCommand(bodyID: id, beforeSpec: currentSpec, afterSpec: newSpec)

        // Phase D (Task C2): keep the owning primitive feature node in sync, or
        // create one so the box/cylinder/sphere becomes an editable history step.
        // `placement` is identity — the body's own transform carries its world
        // placement across rebuilds (rebuildFrom preserves it), so the replayed
        // (identity-transform, origin-local) primitive lands in the same spot.
        if let node = featureNode(owning: id), case .primitive = node.kind {
            let after = FeatureKind.primitive(spec: newSpec, placement: .identity)
            let edit = EditFeatureCommand(featureID: node.id, before: node.kind, after: after)
            session.perform(CompositeCommand(title: resize.title, commands: [resize, edit]))
        } else {
            let node = FeatureNode(
                name: newSpec.displayName,
                kind: .primitive(spec: newSpec, placement: .identity),
                outputBodyIDs: [id]
            )
            session.perform(CompositeCommand(
                title: resize.title, commands: [resize, AppendFeatureCommand(node: node)]))
        }
    }

    func finishEditing() {
        mode = .idle
        selection.removeAll()
    }

    /// Re-enter a body pick for an existing mirror / pattern / transform node:
    /// the next tapped body becomes its operand. False for any other kind.
    @discardableResult
    func beginFeatureBodyEdit(_ id: FeatureID) -> Bool {
        guard let node = session.document.features.node(id) else { return false }
        let current: BodyRef
        switch node.kind {
        case let .mirror(body, _, _): current = body
        case let .pattern(body, _, _, _): current = body
        case let .transform(body, _): current = body
        case let .scale(body, _, _): current = body
        default: return false
        }
        cancelTransientPicks()
        cancelTool()
        selection = session.document.body(with: current.bodyID) != nil ? [current.bodyID] : []
        mode = .pickingFeatureBody(id)
        return true
    }

    func cancelFeatureBodyPick() {
        if case .pickingFeatureBody = mode { mode = .idle }
    }

    /// The `FaceRef` a node's face operand holds, for the kinds that have one.
    static func faceOperand(of kind: FeatureKind) -> FaceRef? {
        switch kind {
        case let .pushPull(face, _, _): return face
        case let .moveFace(face, _): return face
        case let .scaleFace(face, _): return face
        case let .rotateFace(face, _, _): return face
        default: return nil
        }
    }

    /// Re-enter a face pick for an existing push/pull / move / scale /
    /// rotate-face node. False for other kinds, a radial push/pull (its face
    /// is cylindrical — the pick here is planar), or an input that cannot be
    /// replayed.
    @discardableResult
    func beginFeatureFaceEdit(_ id: FeatureID) -> Bool {
        guard let node = session.document.features.node(id),
              let face = Self.faceOperand(of: node.kind) else { return false }
        if case .pushPull(_, _, .cylinderRadial) = node.kind {
            errorMessage = L("A radial push/pull follows a cylindrical face — re-pick is planar-only for now.")
            return false
        }
        guard let source = session.inputBody(for: id, bodyID: face.body.bodyID) else {
            reportFailure(L("Couldn't rebuild the shape this \(Localization.midSentence(node.name)) started from."))
            return false
        }
        cancelTransientPicks()
        cancelTool()
        featureFaceEditSource = source
        selection = session.document.body(with: face.body.bodyID) != nil ? [face.body.bodyID] : []
        mode = .pickingFeatureFace(id)
        return true
    }

    func cancelFeatureFacePick() {
        featureFaceEditSource = nil
        if case .pickingFeatureFace = mode { mode = .idle }
    }

    // MARK: - Selection rail context

    /// Total number of sketch entities selected in model mode.
    var modelSketchEntityCount: Int {
        selectedModelSketchEntities.reduce(0) { $0 + $1.ids.count }
    }

    /// Pure selection snapshot driving the contextual left tool rail.
    var selectionToolContext: SelectionToolContext {
        if mode.isSketching || toolOutline != nil { return SelectionToolContext() }
        // A tool started from this menu: the menu stays as it was, with that
        // tool lit, even when the tool takes the selection over for its picks.
        if let hold = selectionRailHold, let armed = armedSelectionTool {
            var context = hold.context
            context.activeTool = armed
            return context
        }
        if modifyBodyToolArmed { return SelectionToolContext() }
        switch mode {
        case .idle, .selected, .editingPrimitive, .translating, .rotatingAroundAxis,
             .patterning, .aligning, .pickingSplitCutter:
            break
        case .pickingMirrorPlane, .pickingMirrorSource:
            // With nothing to mirror yet there is no selection to list tools for.
            guard let armedMirrorTool, !selection.isEmpty || !armedMirrorTool.planeTargets.isEmpty else {
                return SelectionToolContext()
            }
        default:
            return SelectionToolContext()
        }

        let activeTool: SelectionToolKind? = {
            if scaleEntryActive { return .scale }
            if let armed = armedSelectionTool { return armed }
            if case .patterning = mode { return nil }
            return gizmoOrigin != nil ? .moveRotate : nil
        }()

        let sketchSelections: [(sketch: Sketch, ids: Set<UUID>)] = {
            if !selectedModelSketchEntities.isEmpty { return selectedModelSketchEntities }
            if case .rotatingAroundAxis = mode, let baselines = rotateAxisState?.sketchBaselines,
               !baselines.isEmpty {
                return baselines
            }
            return []
        }()
        let sketchEntityCount = sketchSelections.reduce(0) { $0 + $1.ids.count }
        let closedShapeGroups = sketchSelections
            .map { closedShapes($0.ids, in: $0.sketch) }
            .filter { !$0.isEmpty }
        let closedShapeSketchCount = closedShapeGroups.count
        let closedShapeCount = closedShapeGroups.reduce(0) { $0 + $1.count }

        var hasSingleSketchLine = false
        var hasSingleSketchCurve = false
        if sketchSelections.count == 1,
           let (sketch, ids) = sketchSelections.first,
           ids.count == 1,
           let id = ids.first,
           let entity = sketch.entities.first(where: { $0.id == id }) {
            switch entity {
            case .line:
                hasSingleSketchLine = true
                hasSingleSketchCurve = true
            case .arc, .circle, .ellipse, .spline:
                hasSingleSketchCurve = true
            case .rect, .polygon:
                break
            }
        }

        let pick = livePick
        let hasActivePlane = selectedPlane != nil || translatePlaneID != nil || rotateAxisState?.planeBaseline != nil
            || armedMirrorTool?.planeTargets.isEmpty == false
        return SelectionToolContext(
            bodyCount: selection.count,
            totalBodyCount: session.document.bodies.count,
            visibleBodyCount: visibleBodyCount,
            planeCount: hasActivePlane ? 1 : 0,
            sketchEntityCount: sketchEntityCount,
            closedShapeSketchCount: closedShapeSketchCount,
            closedShapeCount: closedShapeCount,
            hasSingleSketchLine: hasSingleSketchLine,
            hasSingleSketchCurve: hasSingleSketchCurve,
            pickedEdgeCount: pick.edgeCount,
            pickedFaceCount: pick.faceCount,
            canLoftPickedFaces: canStartLoftFromPickedFaces,
            canShellPickedFaces: mode.holdsMixedPick && selection.isEmpty
                && pick.edges.isEmpty && !pick.faces.isEmpty
                && Set(pick.faces.map(\.bodyID)).count == 1,
            canMirror: canMirrorFromModelView || armedMirrorTool != nil,
            canPatternLinear: canBeginPattern(.linear),
            canPatternCircular: canBeginPattern(.circular),
            canPatternAlongPath: canBeginPattern(.alongPath),
            activeTool: activeTool
        )
    }

    /// True when the contextual selection tool rail has tools to show.
    var showsSelectionToolRail: Bool {
        !SelectionToolRules.tools(for: selectionToolContext).isEmpty
    }

    /// Cancels any active transform tool on the selection rail without
    /// dropping the current selection, so another tool can start on it.
    func cancelActiveTransformToolWithoutDeselecting() {
        let held = selectionRailHold
        switch armedSelectionTool {
        case .mirror, .fillet, .chamfer, .shell, .replaceFace, .deleteFace, .imprintEdge,
             .union, .subtract, .intersect,
             .axisPerpToFace, .axisTwoPlanes, .axisAlongEdge,
             .planeOffset, .planeParallelToFace, .planeMidplane,
             .planePerpToEdge, .planeThroughEdgeAtAngle, .planeOnCurve:
            cancelBodyTool()
        default: break
        }
        if scaleEntryActive { cancelScaleEntry() }
        if case .patterning = mode { cancelPattern() }
        if case .translating = mode { cancelTranslate() }
        if case .rotatingAroundAxis = mode { cancelRotateAxis() }
        if case .aligning = mode { cancelAlign() }
        if case .pickingSplitCutter = mode { cancelSplitCutterPick() }
        modelSketchMoveToolArmed = false
        if let held {
            restoreSelection(held)
        } else if !selection.isEmpty, mode == .idle {
            updateModeForSelection()
        }
    }

    // MARK: - Tools started from the selection rail

    /// The rail tool whose mode is on. Scale has no mode of its own, and
    /// Move/Rotate is what shows with none armed.
    var armedSelectionTool: SelectionToolKind? {
        switch mode {
        case .translating: return .move
        case .rotatingAroundAxis: return .rotate
        case .aligning: return .align
        case .pickingSplitCutter: return .split
        case .pickingMirrorPlane, .pickingMirrorSource: return armedMirrorTool != nil ? .mirror : nil
        case .patterning:
            switch openPatternKind {
            case .linear: return .patternLinear
            case .circular: return .patternCircular
            case .alongPath: return .patternAlongPath
            case nil: return nil
            }
        case .pickingBlendEdges(let kind): return kind == .fillet ? .fillet : .chamfer
        case .pickingShellFaces: return .shell
        case .pickingReplaceFace: return .replaceFace
        case .pickingDeleteFaces: return .deleteFace
        case .pickingImprintSketch: return .imprintEdge
        case .pickingBooleanTool(let kind):
            switch kind {
            case .union: return .union
            case .subtract: return .subtract
            case .intersect: return .intersect
            }
        case .pickingAxisReferences:
            switch axisConstruction {
            case .perpendicularToFaceAtPoint: return .axisPerpToFace
            case .twoPlanes: return .axisTwoPlanes
            case .alongEdge: return .axisAlongEdge
            case .automatic, .twoPoints, .cylinder: return nil
            }
        case .pickingPlaneReferences:
            switch planeConstruction {
            case .offset: return .planeOffset
            case .parallelToFaceAtPoint: return .planeParallelToFace
            case .midplane: return .planeMidplane
            case .perpendicularToEdgeAtPoint: return .planePerpToEdge
            case .throughEdgeAtAngle: return .planeThroughEdgeAtAngle
            case .onCurveAtPoint: return .planeOnCurve
            case .threePoints: return nil
            }
        default: return nil
        }
    }

    /// A tap on a rail tool that is not lit: leave the armed one, put its
    /// selection back, and start this one with the menu held open on it.
    func startSelectionTool(_ kind: SelectionToolKind, begin: () -> Void) {
        let hold = selectionRailHold ?? SelectionRailHold(
            context: selectionToolContext, subtitle: selectionRailSubtitle,
            bodies: selectionOrder, pick: livePick,
            sketchEntityIDs: selectedSketchEntityIDs, planeID: heldPlaneID)
        // One boolean to another keeps the picks (`armBoolean` reads them).
        let booleans: Set<SelectionToolKind> = [.union, .subtract, .intersect]
        if !(booleans.contains(kind) && mode.booleanToolKind != nil) {
            cancelActiveTransformToolWithoutDeselecting()
        }
        begin()
        selectionRailHold = armedSelectionTool != nil ? hold : nil
    }

    /// A tap on the lit rail tool: put it away and keep the selection.
    /// Extrude, Revolve, Sweep and Loft are lit while waiting for a shape.
    func putAwaySelectionTool(_ kind: SelectionToolKind) {
        switch kind {
        case .extrude, .revolve, .sweep, .loft: cancelCreate()
        default: cancelActiveTransformToolWithoutDeselecting()
        }
    }

    /// The selected construction plane, also while a transform tool has it.
    private var heldPlaneID: ConstructionPlaneID? {
        selectedPlane?.id ?? translatePlaneID ?? rotateAxisState?.planeBaseline?.id
            ?? armedMirrorTool?.planeTargets.first
    }

    /// Select again what a rail tool was started on. Bodies picked into the
    /// tool since then stay selected.
    private func restoreSelection(_ held: SelectionRailHold) {
        let alive = held.bodies.filter { session.document.body(with: $0) != nil }
        mixedPickWriting = true
        defer { mixedPickWriting = false }
        if selection.isEmpty {
            selection = Set(alive)
            selectionOrder = alive
        }
        updateModeForSelection()
        selectedSketchEntityIDs = held.sketchEntityIDs
        if let planeID = held.planeID, session.document.planes.contains(where: { $0.id == planeID }) {
            selectedPlaneID = planeID
        }
        if selection == Set(alive) {
            mixedPick = held.pick
            pruneMixedPick()
        }
    }
}

/// What was selected, and the menu it had, when a rail tool was started.
struct SelectionRailHold {
    var context: SelectionToolContext
    /// The line under Cancel selection.
    var subtitle: String?
    var bodies: [BodyID]
    var pick: MixedPick
    var sketchEntityIDs: Set<UUID>
    var planeID: ConstructionPlaneID?
}
