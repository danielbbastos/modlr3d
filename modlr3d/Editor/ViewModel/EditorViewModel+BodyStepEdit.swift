//
//  EditorViewModel+BodyStepEdit.swift
//  modlr3d
//
//  A Move / Rotate / Scale, Mirror or Pattern step reopened from History in
//  its tool, as profile steps are (`EditorViewModel+StepEdit`): the bodies it
//  affects show as they were before it, the tool edits pending values only,
//  and Apply writes them into that step as one undoable edit. It never adds
//  a step, and Cancel or an unchanged Apply leaves the history as it was.
//

import Foundation
import simd
import Euclid

/// A Move / Rotate / Scale step's pending delta as the gizmo and the options
/// window edit it. Pure values: no document, no view model.
nonisolated struct MoveStepPlacement: Equatable, Sendable {
    /// A line in world space.
    struct Line: Equatable, Sendable {
        var point: SIMD3<Double>
        var direction: SIMD3<Double>
    }

    /// The body's placement just before the step.
    var base: Transform3D
    /// The centre of the body's world bounds just before the step: what the
    /// X, Y and Z fields measure the move of.
    var centre: SIMD3<Double>
    /// The step's delta, as recorded until changed.
    var delta: Transform3D
    /// The line the step turns about. Remembered once known, so a typed angle
    /// (0, then 45) keeps pivoting about the same line.
    var axis: Line?

    init(base: Transform3D, centre: SIMD3<Double>, delta: Transform3D) {
        self.base = base
        self.centre = centre
        self.delta = delta
        axis = Self.rotationLine(of: delta)
    }

    /// Where the body sits with the pending delta.
    var placement: Transform3D { delta.composed(onto: base) }

    /// How far the bounds centre moves.
    var displacement: SIMD3<Double> { delta.applying(to: centre) - centre }

    /// The step moves the bounds centre by `value`; nothing else changes.
    mutating func setDisplacement(_ value: SIMD3<Double>) {
        let shift = value - displacement
        translate(by: shift)
    }

    mutating func translate(by shift: SIMD3<Double>) {
        delta.translation += shift
        axis?.point += shift
    }

    /// Turn the result by `rotation` about `pivot` (a ring drag). A typed
    /// angle then turns about `pivot` too: a delta that also moves or scales
    /// has its own line somewhere else, which would carry the body away.
    mutating func rotate(_ rotation: simd_quatd, about pivot: SIMD3<Double>) {
        delta = Self.turn(rotation, about: pivot).composed(onto: delta)
        if let direction = Self.rotationLine(of: delta)?.direction ?? axis?.direction {
            axis = Line(point: pivot, direction: direction)
        }
    }

    /// The signed turn about the remembered line, in degrees; nil before
    /// the step has turned at all.
    var angleDegrees: Double? {
        guard let axis else { return nil }
        return Self.signedAngle(delta.rotation, about: axis.direction) * 180 / .pi
    }

    /// Turn about the remembered line to exactly `degrees`.
    mutating func setAngle(degrees: Double) {
        guard let axis, degrees.isFinite, let current = angleDegrees else { return }
        let change = (degrees - current) * .pi / 180
        guard abs(change) > 1e-12 else { return }
        let q = simd_quatd(angle: change, axis: simd_normalize(axis.direction))
        delta = Self.turn(q, about: axis.point).composed(onto: delta)
    }

    var factor: Double { delta.scale }

    /// Scale to `value`, the bounds centre staying where the step puts it.
    mutating func setFactor(_ value: Double) {
        guard value.isFinite, value > 1e-9, delta.scale > 1e-12 else { return }
        let fixed = delta.applying(to: centre)
        let k = value / delta.scale
        var scaling = Transform3D.identity
        scaling.scale = k
        scaling.translation = fixed - fixed * k
        delta = scaling.composed(onto: delta)
        if let line = axis { axis?.point = fixed + (line.point - fixed) * k }
    }

    /// Whether two deltas place a body the same, float noise aside.
    static func same(_ a: Transform3D, _ b: Transform3D) -> Bool {
        simd_distance(a.translation, b.translation) < 1e-6
            && abs(a.scale - b.scale) < 1e-9
            && abs(abs(simd_dot(simd_normalize(a.rotation).vector, simd_normalize(b.rotation).vector)) - 1) < 1e-12
    }

    /// A turn by `rotation` about the line through `pivot`.
    static func turn(_ rotation: simd_quatd, about pivot: SIMD3<Double>) -> Transform3D {
        var turn = Transform3D.identity
        turn.rotation = rotation
        turn.translation = pivot - rotation.act(pivot)
        return turn
    }

    /// The line a delta turns about: its rotation axis, through the point
    /// nearest the origin that the rotation alone keeps in place. Nil when
    /// the delta does not turn.
    static func rotationLine(of delta: Transform3D) -> Line? {
        let q = simd_normalize(delta.rotation)
        let s = simd_length(q.imag)
        guard s > 1e-9 else { return nil }
        var u = q.imag / s
        var angle = 2 * atan2(s, q.real)
        if angle > .pi {
            angle = 2 * .pi - angle
            u = -u
        }
        let t = delta.translation
        let across = t - simd_dot(t, u) * u
        let point = 0.5 * (across + simd_cross(u, across) / tan(angle / 2))
        return Line(point: point, direction: u)
    }

    /// `rotation`'s turn about `direction`, in (-π, π].
    static func signedAngle(_ rotation: simd_quatd, about direction: SIMD3<Double>) -> Double {
        let q = simd_normalize(rotation)
        var angle = 2 * atan2(simd_dot(q.imag, simd_normalize(direction)), q.real)
        if angle > .pi { angle -= 2 * .pi }
        if angle <= -.pi { angle += 2 * .pi }
        return angle
    }
}

/// A Mirror step's pending plane and the cheap preview of its result.
struct MirrorStepState {
    /// As recorded: an untouched plane is written back as it was, so a
    /// sketch or construction plane is still followed.
    var recorded: PlaneRef
    var recordedPlane: SketchPlane
    var plane: SketchPlane
    var keepOriginal: Bool
    /// The source reflected across `plane`, in world space.
    var preview: RenderMesh
    var previewEdges: FeatureEdgeSet
    var previewRevision: UInt64
}

/// What a Pattern step opened with, so values left alone are written back
/// exactly as recorded.
struct PatternStepState {
    var axis: EditorViewModel.PatternState.Axis
    var constructionAxisID: ConstructionAxisID?
    var degrees: Double
}

/// The Move, Mirror or Pattern step open in its tool.
struct BodyStepEdit {
    enum Kind {
        case move(MoveStepPlacement)
        case mirror(MirrorStepState)
        case pattern(PatternStepState)
        case translate
        case rotateAroundAxis
    }

    /// Its boolean is a placeholder: these steps record none.
    var edit: HistoryStepEdit
    /// The step's operand, as recorded.
    var body: BodyRef
    /// That body just before the step.
    var source: Body
    var kind: Kind
    /// The pending move as a gizmo drag began.
    var dragBase: MoveStepPlacement?

    /// The mode the step is edited in; leaving it drops the edit.
    var mode: EditorMode {
        switch kind {
        case .move: .editingMoveStep(edit.featureID)
        case .mirror: .editingMirrorStep(edit.featureID)
        case .pattern: .patterning
        case .translate: .translating
        case .rotateAroundAxis: .rotatingAroundAxis
        }
    }
}

extension EditorViewModel {

    // MARK: State

    /// The step a tool is editing, whichever tool it is.
    var activeStepEdit: HistoryStepEdit? { toolContext?.stepEdit ?? bodyStepEdit?.edit }

    /// The pending move of an open Move step.
    var moveStep: MoveStepPlacement? {
        get {
            if case let .move(placement)? = bodyStepEdit?.kind { return placement }
            return nil
        }
        set {
            guard let newValue, case .move? = bodyStepEdit?.kind else { return }
            bodyStepEdit?.kind = .move(newValue)
        }
    }

    var mirrorStep: MirrorStepState? {
        if case let .mirror(state)? = bodyStepEdit?.kind { return state }
        return nil
    }

    var isEditingMoveStep: Bool {
        if case .editingMoveStep = mode, moveStep != nil { return true }
        return false
    }

    /// `mode` changed while a step was open: away from its mode, the edit
    /// goes with nothing changed.
    func bodyStepEditModeChanged() {
        guard let step = bodyStepEdit, mode != step.mode else { return }
        dropBodyStepEdit()
    }

    /// Forget the open step (and what only it used), touching no mode.
    private func dropBodyStepEdit() {
        guard let step = bodyStepEdit else { return }
        bodyStepEdit = nil
        switch step.kind {
        case .pattern:
            // A later fresh Pattern must not inherit it.
            patternState = nil
        case .move:
            resetGizmoPivot()
            moveRotationPivot = nil
            moveGizmoBasis = nil
            moveDragDelta = nil
            axisEntryPart = nil
            angleEntryPart = nil
            rotationOrbit = nil
            gizmoHighlight = nil
        case .mirror:
            break
        case .translate:
            translateTool = nil
            translateRevealedFace = nil
            translatePreviewIDs.removeAll()
            translateBodyDotsCache.removeAll()
        case .rotateAroundAxis:
            clearRotateAroundAxisState()
        }
    }

    /// Close the open step unchanged (Cancel, another tool, a history change).
    func cancelBodyStepEdit() {
        guard let step = bodyStepEdit else { return }
        let stepMode = step.mode
        dropBodyStepEdit()
        if mode == stepMode { mode = .idle }
    }

    /// The step's edit state: the history before it, and what it affects
    /// counted from its operand too (a transform keeps the operand's id, so
    /// its own output id is never used).
    private func bodyHistoryStepEdit(_ id: FeatureID, before: EvalState, operand: BodyID) -> HistoryStepEdit {
        bodyHistoryStepEdit(id, before: before, operands: [operand])
    }

    func bodyHistoryStepEdit(_ id: FeatureID, before: EvalState, operands: [BodyID]) -> HistoryStepEdit {
        let affected = Self.stepAffectedBodies(id, in: session.document.features, seeds: Set(operands))
        return HistoryStepEdit(
            featureID: id, before: before,
            // Placeholder: a transform, mirror or pattern records no boolean.
            boolean: BooleanIntent(op: .newBody, resolvedTargets: []),
            affected: affected,
            absorbed: Self.stepAbsorbedBodies(id, affected: affected, in: session.document),
            sketchIDs: [])
    }

    // MARK: Open

    /// Open the Move gizmo on a transform step, its pending delta as
    /// recorded, with the options window up.
    @discardableResult
    func beginMoveStepEdit(_ id: FeatureID) -> Bool {
        guard case let .transform(ref, delta)? = session.document.features.node(id)?.kind else { return false }
        if bodyStepEdit?.edit.featureID == id { return true }
        guard let before = stepEditBefore(id), let source = before.bodies[ref.bodyID] else { return false }
        closeForStepEdit()
        // Nothing is copied while a step is edited.
        copyOnDrag = false
        resetGizmoPivot()
        let bounds = Self.worldBounds(of: source)
        let centre = SIMD3((bounds.min.x + bounds.max.x) / 2, (bounds.min.y + bounds.max.y) / 2,
                           (bounds.min.z + bounds.max.z) / 2)
        bodyStepEdit = BodyStepEdit(
            edit: bodyHistoryStepEdit(id, before: before, operand: ref.bodyID), body: ref, source: source,
            kind: .move(MoveStepPlacement(base: source.transform, centre: centre, delta: delta)))
        mode = .editingMoveStep(id)
        showToolOptions = true
        return true
    }

    /// Open a mirror step: plane tiles up, its plane highlighted and its
    /// result previewed.
    @discardableResult
    func beginMirrorStepEdit(_ id: FeatureID) -> Bool {
        guard case let .mirror(ref, planeRef, keepOriginal)? = session.document.features.node(id)?.kind
        else { return false }
        if bodyStepEdit?.edit.featureID == id { return true }
        guard let before = stepEditBefore(id), let source = before.bodies[ref.bodyID],
              let plane = before.resolvePlane(planeRef) else { return false }
        closeForStepEdit()
        let preview = Self.mirroredPreview(of: source, across: plane)
        mirrorStepPreviewRevision &+= 1
        bodyStepEdit = BodyStepEdit(
            edit: bodyHistoryStepEdit(id, before: before, operand: ref.bodyID), body: ref, source: source,
            kind: .mirror(MirrorStepState(
                recorded: planeRef, recordedPlane: plane, plane: plane, keepOriginal: keepOriginal,
                preview: preview.mesh, previewEdges: preview.edges,
                previewRevision: (UInt64(1) << 61) | mirrorStepPreviewRevision)))
        mode = .editingMirrorStep(id)
        showToolOptions = true
        return true
    }

    /// Open the pattern bar on a pattern step, filled in from what it
    /// recorded.
    @discardableResult
    func beginPatternStepEdit(_ id: FeatureID) -> Bool {
        guard case let .pattern(ref, spec, extras, result)? = session.document.features.node(id)?.kind else { return false }
        if bodyStepEdit?.edit.featureID == id { return true }
        guard let before = stepEditBefore(id) else { return false }
        // A linear step opens in Pattern – Linear's three arrows.
        if spec.kind == .linear {
            return beginLinearPatternStepEdit(id, refs: [ref] + (extras ?? []), spec: spec,
                                              result: PatternBuild.normalised(result), before: before)
        }
        // An along-path step opens in Pattern – Along Path.
        if spec.kind == .alongPath {
            return beginPathPatternStepEdit(id, refs: [ref] + (extras ?? []), spec: spec,
                                            result: PatternBuild.normalised(result), before: before)
        }
        // A circular step opens in Pattern – Circular's 3-ring pivot tool.
        return beginCircularPatternStepEdit(id, refs: [ref] + (extras ?? []), spec: spec,
                                            result: PatternBuild.normalised(result), before: before)
    }

    /// Open the Translate tool on a translate step: its bodies, start/end
    /// points, and copy flag as recorded, with the options window up.
    @discardableResult
    func beginTranslateStepEdit(_ id: FeatureID) -> Bool {
        guard case let .translate(design)? = session.document.features.node(id)?.kind else { return false }
        if bodyStepEdit?.edit.featureID == id { return true }
        guard let before = stepEditBefore(id) else { return false }
        let bodyIDs = design.bodies.map(\.bodyID)
        let sources = bodyIDs.compactMap { before.bodies[$0] }
        guard sources.count == bodyIDs.count,
              let firstRef = design.bodies.first,
              let firstSource = sources.first else { return false }
        closeForStepEdit()
        bodyStepEdit = BodyStepEdit(
            edit: bodyHistoryStepEdit(id, before: before, operands: bodyIDs),
            body: firstRef,
            source: firstSource,
            kind: .translate
        )
        var state = TranslateToolState(
            bodies: bodyIDs,
            start: design.start,
            end: design.end,
            copy: design.copy
        )
        state.active = nil
        translateTool = state
        warmTranslateDots(for: bodyIDs)
        mode = .translating
        showToolOptions = true
        return true
    }

    /// Open the Rotate Around Axis tool on a `.rotateAroundAxis` step: its
    /// items (bodies, faces, edges), axis, angle (supporting variables), and
    /// copy flag as recorded, with the options window up.
    @discardableResult
    func beginRotateAroundAxisStepEdit(_ id: FeatureID) -> Bool {
        guard case let .rotateAroundAxis(design)? = session.document.features.node(id)?.kind else { return false }
        if bodyStepEdit?.edit.featureID == id { return true }
        guard let before = stepEditBefore(id) else { return false }

        var operandIDs: [BodyID] = []
        for id in design.bodies.map(\.bodyID)
            + design.faces.map(\.body.bodyID)
            + design.edges.map(\.body.bodyID) {
            if !operandIDs.contains(id) { operandIDs.append(id) }
        }
        guard !operandIDs.isEmpty,
              operandIDs.allSatisfy({ before.bodies[$0] != nil }) else {
            return false
        }

        var items: [RotateAroundAxisState.Item] = []
        for ref in design.bodies {
            guard let source = before.bodies[ref.bodyID] else { return false }
            let c = Self.worldBounds(of: source).center
            items.append(RotateAroundAxisState.Item(
                target: .body(ref.bodyID),
                anchor: SIMD3<Double>(c.x, c.y, c.z)
            ))
        }

        for faceRef in design.faces {
            guard let source = before.bodies[faceRef.body.bodyID],
                  let resolved = before.naming.resolve(faceRef, in: source, table: before.faceTables[source.id]),
                  let planar = resolved.planar,
                  !planar.triangles.isEmpty else {
                return false
            }
            let faceItem = MixedPick.FaceItem(
                bodyID: source.id,
                meshRevision: source.meshRevision,
                triangles: planar.triangles
            )
            let anchor = rotateAroundAxisFaceCenter(body: source, triangles: planar.triangles)
                ?? source.transform.applying(to: planar.origin)
            items.append(RotateAroundAxisState.Item(target: .face(faceItem), anchor: anchor))
        }

        for edgeRef in design.edges {
            guard let source = before.bodies[edgeRef.body.bodyID] else { return false }
            let available = EdgeTopology.selectableEdges(from: source.render)
            let aabb = source.render.localAABB
            let scale = Double(simd_length(aabb.max - aabb.min))
            var matched: [SelectableEdge]?
            if let name = edgeRef.faceNames,
               OCCTKernel.useOCCTAsSourceOfTruth,
               let brep = source.brep,
               let names = before.kernelNames[source.id], !names.isEmpty {
                let edgeNames = ElementNaming.edgeNames(
                    adjacency: OCCTKernel.edgeFaceAdjacency(brep),
                    names: names
                )
                if let kernelIndex = edgeNames.first(where: { $0.value == name })?.key {
                    let group = available.filter { $0.kernelEdge == kernelIndex }
                    if !group.isEmpty { matched = group }
                }
            }
            if matched == nil,
               let resolvedEdge = EdgeTopology.resolve(edgeRef.signature, in: available, sizeScale: scale) {
                if let k = resolvedEdge.kernelEdge {
                    let group = available.filter { $0.kernelEdge == k }
                    matched = group.isEmpty ? [resolvedEdge] : group
                } else {
                    matched = [resolvedEdge]
                }
            }
            guard let pickedEdges = matched, !pickedEdges.isEmpty else { return false }
            let edgeItem = MixedPick.EdgeItem(
                bodyID: source.id,
                meshRevision: source.meshRevision,
                edges: pickedEdges
            )
            guard let info = rotateAroundAxisEdgeInfo(body: source, edgeItem: edgeItem) else {
                return false
            }
            items.append(RotateAroundAxisState.Item(
                target: .edge(edgeItem),
                anchor: info.anchor,
                hasBeenAxis: false,
                straightPoint: info.straightLine?.point,
                straightDirection: info.straightLine?.direction,
                source: info.source
            ))
        }

        guard let firstBodyID = operandIDs.first,
              let firstSource = before.bodies[firstBodyID] else { return false }
        let firstRef = design.bodies.first
            ?? design.faces.first?.body
            ?? design.edges.first?.body
            ?? BodyRef(producer: before.faceTables[firstBodyID]?.entries.first.map { _ in id } ?? FeatureID(),
                       bodyID: firstBodyID)

        closeForStepEdit()
        bodyStepEdit = BodyStepEdit(
            edit: bodyHistoryStepEdit(id, before: before, operands: operandIDs),
            body: firstRef,
            source: firstSource,
            kind: .rotateAroundAxis
        )

        var state = RotateAroundAxisState()
        state.items = items
        state.axis = rotateAroundAxisAxis(point: design.axisPoint, direction: design.axisDirection)
        state.angleDegrees = design.angle.value
        state.copy = state.canCopy ? design.copy : false
        rotateAroundAxisState = state
        mode = .rotatingAroundAxis
        showToolOptions = true
        return true
    }

    private func rotateAroundAxisAxis(
        point: SIMD3<Double>,
        direction: SIMD3<Double>
    ) -> RotateAroundAxisState.Axis? {
        let len = simd_length(direction)
        guard len > 1e-12 else { return nil }
        let unit = direction / len
        func pointOnLine(_ candidate: SIMD3<Double>) -> Bool {
            let rel = candidate - point
            return simd_length(rel - unit * simd_dot(rel, unit)) < 1e-6
        }
        let worldMatches: [(PatternState.Axis, String)] = [
            (.x, L("X axis")),
            (.y, L("Y axis")),
            (.z, L("Z axis")),
        ]
        for (world, label) in worldMatches {
            if simd_distance(unit, world.direction) < 1e-9, pointOnLine(.zero) {
                return RotateAroundAxisState.Axis(
                    source: .worldAxis(world.direction),
                    point: .zero,
                    direction: world.direction,
                    edge: nil,
                    anchor: .zero,
                    label: label
                )
            }
        }
        for docAxis in session.document.axes where !docAxis.isHidden {
            let docLen = simd_length(docAxis.direction)
            guard docLen > 1e-12 else { continue }
            let docDir = docAxis.direction / docLen
            if simd_distance(unit, docDir) < 1e-9, pointOnLine(docAxis.origin) {
                return RotateAroundAxisState.Axis(
                    source: .constructionAxis(docAxis.id),
                    point: docAxis.origin,
                    direction: docDir,
                    edge: nil,
                    anchor: docAxis.origin,
                    label: docAxis.name
                )
            }
        }
        return RotateAroundAxisState.Axis(
            source: .point(point, snapped: true),
            point: point,
            direction: unit,
            edge: nil,
            anchor: point,
            label: L("Axis")
        )
    }

    enum PatternAxisMatch: Equatable {
        case world(PatternState.Axis)
        case construction(ConstructionAxisID)
        case recorded
    }

    /// The axis picker's choice for a recorded spec: a world axis through
    /// the origin, an existing construction axis on the same line, else the
    /// recorded line itself. A linear pattern has no centre to match.
    func patternAxisChoice(for spec: PatternSpec) -> PatternAxisMatch {
        let linear = spec.kind == .linear
        if let world = PatternState.Axis.allCases.first(where: { $0.direction == spec.axis }),
           linear || spec.center == .zero {
            return .world(world)
        }
        let direction = simd_normalize(spec.axis)
        if let axis = session.document.axes.first(where: { axis in
            guard simd_distance(simd_normalize(axis.direction), direction) < 1e-9 else { return false }
            if linear { return true }
            let offset = spec.center - axis.origin
            return simd_length(offset - simd_dot(offset, direction) * direction) < 1e-6
        }) {
            return .construction(axis.id)
        }
        return .recorded
    }

    // MARK: Move

    /// Where the gizmo sits on an open Move step: the centre of the moved
    /// body's world bounds.
    var moveStepGizmoCentre: SIMD3<Float>? {
        guard isEditingMoveStep, let step = bodyStepEdit, let move = moveStep else { return nil }
        var body = step.source
        body.transform = move.placement
        let b = Self.worldBounds(of: body)
        return SIMD3(Float((b.min.x + b.max.x) / 2), Float((b.min.y + b.max.y) / 2), Float((b.min.z + b.max.z) / 2))
    }

    /// A gizmo drag began on an open Move step: true when it is handled here.
    func beginMoveStepDrag() -> Bool {
        guard isEditingMoveStep, let move = moveStep else { return false }
        axisEntryPart = nil
        scaleEntryActive = false
        moveDragDelta = nil
        bodyStepEdit?.dragBase = move
        moveRotationPivot = gizmoOrigin.map { SIMD3(Double($0.x), Double($0.y), Double($0.z)) }
        moveGizmoBasis = gizmoBasis
        return true
    }

    func updateMoveStepDrag(delta: SIMD3<Float>) -> Bool {
        guard isEditingMoveStep else { return false }
        guard var move = bodyStepEdit?.dragBase else { return true }
        move.translate(by: SIMD3(Double(delta.x), Double(delta.y), Double(delta.z)))
        moveStep = move
        return true
    }

    func rotateMoveStepDrag(axis: SIMD3<Float>, degrees: Double) -> Bool {
        guard isEditingMoveStep else { return false }
        guard var move = bodyStepEdit?.dragBase else { return true }
        // Back at the start: exactly where the drag began.
        if degrees.truncatingRemainder(dividingBy: 360) != 0 {
            let q = simd_quatd(angle: degrees * .pi / 180,
                               axis: SIMD3(Double(axis.x), Double(axis.y), Double(axis.z)))
            let pivot = moveRotationPivot ?? move.delta.applying(to: move.centre)
            move.rotate(q, about: pivot)
        }
        moveStep = move
        return true
    }

    func endMoveStepDrag() -> Bool {
        guard isEditingMoveStep else { return false }
        bodyStepEdit?.dragBase = nil
        moveRotationPivot = nil
        moveGizmoBasis = nil
        return true
    }

    /// A distance typed on an arrow: the pending move only.
    func moveStepAxisMove(_ axis: SIMD3<Double>, distance: Double) -> Bool {
        guard isEditingMoveStep, var move = moveStep else { return false }
        move.translate(by: axis * distance)
        moveStep = move
        return true
    }

    func setMoveStepDisplacement(_ component: Int, _ value: Double) {
        guard var move = moveStep, (0..<3).contains(component), value.isFinite else { return }
        var d = move.displacement
        d[component] = value
        move.setDisplacement(d)
        moveStep = move
    }

    func setMoveStepAngle(_ degrees: Double) {
        guard var move = moveStep else { return }
        move.setAngle(degrees: degrees)
        moveStep = move
    }

    /// The Factor row shows for a step that scales, or has since opening.
    var moveStepShowsFactor: Bool {
        guard let move = moveStep, let id = bodyStepEdit?.edit.featureID else { return false }
        if abs(move.factor - 1) > 1e-9 { return true }
        if case let .transform(_, recorded)? = session.document.features.node(id)?.kind {
            return abs(recorded.scale - 1) > 1e-9
        }
        return false
    }

    func setMoveStepFactor(_ value: Double) {
        guard var move = moveStep else { return }
        move.setFactor(value)
        moveStep = move
    }

    func commitMoveStepEdit() {
        guard let step = bodyStepEdit, let move = moveStep,
              let recorded = session.document.features.node(step.edit.featureID)?.kind,
              case let .transform(ref, old) = recorded else {
            cancelBodyStepEdit()
            return
        }
        let after: FeatureKind = MoveStepPlacement.same(move.delta, old)
            ? recorded : .transform(body: ref, delta: move.delta)
        finishBodyStepEdit(step.edit.featureID, recorded: recorded, after: after)
    }

    // MARK: Mirror

    /// The plane menu's label: the matching option's name, else "Picked
    /// Plane".
    var mirrorStepPlaneLabel: String {
        guard let plane = mirrorStep?.plane else { return "" }
        return mirrorPlaneOptions.first { Self.samePlane($0.plane, plane) }?.label ?? L("Picked Plane")
    }

    func setMirrorStepPlane(_ plane: SketchPlane) {
        guard let step = bodyStepEdit, case var .mirror(state) = step.kind else { return }
        guard !Self.samePlane(plane, state.plane) else { return }
        // Back on the recorded plane: the recorded one, as untouched.
        state.plane = Self.samePlane(plane, state.recordedPlane) ? state.recordedPlane : plane
        let preview = Self.mirroredPreview(of: step.source, across: state.plane)
        mirrorStepPreviewRevision &+= 1
        state.preview = preview.mesh
        state.previewEdges = preview.edges
        state.previewRevision = (UInt64(1) << 61) | mirrorStepPreviewRevision
        bodyStepEdit?.kind = .mirror(state)
    }

    func setMirrorStepKeepsOriginal(_ keep: Bool) {
        guard case var .mirror(state)? = bodyStepEdit?.kind else { return }
        state.keepOriginal = keep
        bodyStepEdit?.kind = .mirror(state)
    }

    /// A tap on an open Mirror step: a plane tile or a flat face of what is
    /// on screen (never the preview) becomes the plane. A miss changes
    /// nothing.
    func handleMirrorStepTap(ray: Ray) {
        guard mirrorStep != nil else { return }
        if let tileHit = PlanePicking.pick(ray: ray, tiles: worldPlaneTiles + constructionPlaneTiles) {
            setMirrorStepPlane(tileHit.tile.plane)
            return
        }
        let shown = ViewportScene(bodies: scene.bodies.filter {
            $0.id != mirrorStepPreviewID && $0.id != bodyStepGhostID
        })
        guard let hit = HitTester.pickBody(ray: ray, in: shown),
              let body = sceneBodies.first(where: { $0.id == hit.bodyID }),
              let plane = Self.worldFacePlane(of: body, triangleIndex: hit.triangleIndex) else { return }
        setMirrorStepPlane(plane)
    }

    func commitMirrorStepEdit() {
        guard let step = bodyStepEdit, let state = mirrorStep,
              let recorded = session.document.features.node(step.edit.featureID)?.kind,
              case let .mirror(ref, _, _) = recorded else {
            cancelBodyStepEdit()
            return
        }
        let plane = Self.samePlane(state.plane, state.recordedPlane)
            ? state.recorded : PlaneRef(source: .explicit(state.plane))
        finishBodyStepEdit(step.edit.featureID, recorded: recorded,
                           after: .mirror(body: ref, plane: plane, keepOriginal: state.keepOriginal))
    }

    /// The same plane, whichever way it faces or wherever its origin sits.
    nonisolated static func samePlane(_ a: SketchPlane, _ b: SketchPlane) -> Bool {
        let na = simd_normalize(a.normal), nb = simd_normalize(b.normal)
        return abs(abs(simd_dot(na, nb)) - 1) < 1e-9 && abs(simd_dot(b.origin - a.origin, na)) < 1e-6
    }

    /// The flat face of `body` under a triangle, as a world plane; nil on a
    /// curved face.
    nonisolated static func worldFacePlane(of body: Body, triangleIndex: Int) -> SketchPlane? {
        guard let face = FaceTopology.planarFace(in: body.render, seedTriangle: triangleIndex) else { return nil }
        if let smooth = FaceTopology.smoothRegion(in: body.render, seedTriangle: triangleIndex),
           smooth.isCurved, face.triangles.count < smooth.triangles.count {
            return nil
        }
        return SketchPlane.readable(origin: body.transform.applying(to: face.origin),
                                    normal: body.transform.rotation.act(simd_cross(face.basisX, face.basisY)))
    }

    /// The body's render mesh and edges reflected across `plane`, in world
    /// space: a mirror preview with no kernel or CSG work.
    nonisolated static func mirroredPreview(of body: Body, across plane: SketchPlane)
        -> (mesh: RenderMesh, edges: FeatureEdgeSet) {
        let n = simd_normalize(plane.normal), o = plane.origin, placement = body.transform
        func point(_ p: SIMD3<Float>) -> SIMD3<Float> {
            let world = placement.applying(to: SIMD3(Double(p.x), Double(p.y), Double(p.z)))
            let mirrored = world - 2 * simd_dot(world - o, n) * n
            return SIMD3(Float(mirrored.x), Float(mirrored.y), Float(mirrored.z))
        }
        func direction(_ v: SIMD3<Float>) -> SIMD3<Float> {
            let world = placement.rotation.act(SIMD3(Double(v.x), Double(v.y), Double(v.z)))
            let mirrored = world - 2 * simd_dot(world, n) * n
            return SIMD3(Float(mirrored.x), Float(mirrored.y), Float(mirrored.z))
        }
        var indices = body.render.indices
        // A reflection turns the triangles inside out: flip their winding.
        var i = 0
        while i + 2 < indices.count {
            indices.swapAt(i + 1, i + 2)
            i += 3
        }
        let mesh = RenderMesh(positions: body.render.positions.map(point),
                              normals: body.render.normals.map(direction), indices: indices)
        return (mesh, FeatureEdgeSet(segments: body.edges.segments.map(point)))
    }

    // MARK: Pattern

    /// `patternMaxCount` of the pattern step open in the tool.
    var openPatternStepMaxCount: Int {
        bodyStepEdit.map { patternMaxCount($0.edit.featureID) } ?? PatternKit.maxPatternResult
    }

    /// Apply on an open pattern step: its values written into the step,
    /// those left alone exactly as recorded.
    func commitPatternStepEdit(_ state: PatternState) {
        guard let step = bodyStepEdit, case let .pattern(opened) = step.kind,
              case let .pattern(_, recorded, _, _)? = session.document.features.node(step.edit.featureID)?.kind else {
            cancelPattern()
            return
        }
        var spec = recorded
        spec.kind = state.kind == .linear ? .linear : .circular
        spec.count = min(state.count, openPatternStepMaxCount)
        spec.spacing = state.spacing
        // Degrees and back would not always give the recorded radians.
        if state.totalAngle != opened.degrees { spec.totalAngle = state.totalAngle * .pi / 180 }
        spec.rotateInstances = state.rotateInstances
        let axisUntouched = state.recordedAxis != nil
            || (state.axis == opened.axis && state.constructionAxisID == opened.constructionAxisID)
        // A linear step's centre means nothing until it turns circular, and
        // then it must be the one the preview turned about.
        if !axisUntouched || spec.kind != recorded.kind {
            let line = patternAxisLine(state)
            spec.axis = line.direction
            spec.center = line.center
        }
        let id = step.edit.featureID
        cancelPattern()
        guard spec != recorded else { return }
        prepareForHistoryChange()
        session.editPatternFeature(id, spec: spec) { [weak self] in
            self?.session.save()
        }
    }

    // MARK: Translate

    /// Apply on an open Translate step: write the updated design and
    /// reconciled output body IDs as one undoable edit.
    func commitTranslateStepEdit() {
        guard let step = bodyStepEdit, case .translate = step.kind,
              let state = translateTool, state.canApply,
              let start = state.start, let end = state.end,
              let node = session.document.features.node(step.edit.featureID),
              case let .translate(recordedDesign) = node.kind else { return }
        let refs: [BodyRef] = state.bodies.compactMap { id in
            if let existing = recordedDesign.bodies.first(where: { $0.bodyID == id }) {
                return existing
            }
            return booleanProducer(of: id, before: step.edit.featureID).map {
                BodyRef(producer: $0, bodyID: id)
            }
        }
        guard refs.count == state.bodies.count else { return }
        let after = FeatureKind.translate(
            design: TranslateDesign(bodies: refs, start: start, end: end, copy: state.copy)
        )
        let outputs = TranslateToolState.reconciledOutputBodyIDs(
            recordedBodies: recordedDesign.bodies.map(\.bodyID),
            recordedOutputs: node.outputBodyIDs,
            recordedCopy: recordedDesign.copy,
            newBodies: state.bodies,
            newCopy: state.copy
        )
        cancelBodyStepEdit()
        guard !Self.sameKind(after, node.kind) else { return }
        prepareForHistoryChange()
        session.editFeature(step.edit.featureID, to: after, outputs: outputs) { [weak self] in
            self?.session.save()
        }
    }

    /// Apply on an open Rotate Around Axis step: write the updated design
    /// (preserving variable formulas when the angle is unchanged) and
    /// reconciled output body IDs as one undoable edit.
    func commitRotateAroundAxisStepEdit() {
        guard let step = bodyStepEdit, case .rotateAroundAxis = step.kind,
              let state = rotateAroundAxisState, state.canApply,
              let axis = state.axis,
              let node = session.document.features.node(step.edit.featureID),
              case let .rotateAroundAxis(recordedDesign) = node.kind else { return }

        let beforeBodies = step.edit.before.bodies
        let filtered = RotateAroundAxisBuild.filterRedundantItems(state.items, in: beforeBodies)

        func bodyRef(for id: BodyID) -> BodyRef? {
            if let existing = recordedDesign.bodies.first(where: { $0.bodyID == id }) { return existing }
            if let existing = recordedDesign.faces.first(where: { $0.body.bodyID == id }) { return existing.body }
            if let existing = recordedDesign.edges.first(where: { $0.body.bodyID == id }) { return existing.body }
            return booleanProducer(of: id, before: step.edit.featureID).map {
                BodyRef(producer: $0, bodyID: id)
            }
        }

        let bodyRefs = filtered.bodies.compactMap(bodyRef(for:))
        guard bodyRefs.count == filtered.bodies.count else {
            rotateAroundAxisState?.failureMessage = L("Only parametric bodies can be edited in this step.")
            return
        }

        var faceRefs: [FaceRef] = []
        for (bodyID, faceItems) in filtered.facesByBody.sorted(by: { $0.key.raw.uuidString < $1.key.raw.uuidString }) {
            guard let source = beforeBodies[bodyID], let bRef = bodyRef(for: bodyID) else {
                rotateAroundAxisState?.failureMessage = L("Only parametric bodies can be edited in this step.")
                return
            }
            let table = step.edit.before.faceTables[bodyID]
            let existingOnBody: [(ref: FaceRef, triangles: Set<Int>)] = recordedDesign.faces
                .filter { $0.body.bodyID == bodyID }
                .compactMap { face in
                    guard let hit = step.edit.before.naming.resolve(face, in: source, table: table),
                          let triangles = hit.planar?.triangles else { return nil }
                    return (face, Set(triangles))
                }
            for item in faceItems {
                let picked = Set(item.triangles)
                if let kept = existingOnBody.first(where: { !$0.triangles.isDisjoint(with: picked) }) {
                    faceRefs.append(kept.ref)
                    continue
                }
                guard let seed = item.triangles.first,
                      let ref = rotateAroundAxisFaceRef(
                          on: source, seedTriangle: seed, bodyRef: bRef, faceTable: table) else {
                    rotateAroundAxisState?.failureMessage = L("Could not record the selected face.")
                    return
                }
                faceRefs.append(ref)
            }
        }

        var edgeRefs: [EdgeRef] = []
        for (bodyID, edgeItems) in filtered.edgesByBody.sorted(by: { $0.key.raw.uuidString < $1.key.raw.uuidString }) {
            guard let source = beforeBodies[bodyID], let bRef = bodyRef(for: bodyID) else {
                rotateAroundAxisState?.failureMessage = L("Only parametric bodies can be edited in this step.")
                return
            }
            let available = EdgeTopology.selectableEdges(from: source.render)
            let aabb = source.render.localAABB
            let scale = Double(simd_length(aabb.max - aabb.min))
            let existingOnBody: [(ref: EdgeRef, edge: SelectableEdge)] = recordedDesign.edges
                .filter { $0.body.bodyID == bodyID }
                .compactMap { edgeRef in
                    guard let resolved = EdgeTopology.resolve(
                        edgeRef.signature, in: available, sizeScale: scale
                    ) else { return nil }
                    return (edgeRef, resolved)
                }
            var remainingItems: [MixedPick.EdgeItem] = []
            for item in edgeItems {
                if let kept = existingOnBody.first(where: { MixedPick.overlaps([$0.edge], item.edges) }) {
                    edgeRefs.append(kept.ref)
                } else {
                    remainingItems.append(item)
                }
            }
            if !remainingItems.isEmpty {
                edgeRefs.append(contentsOf: rotateAroundAxisEdgeRefs(
                    for: remainingItems,
                    on: source,
                    bodyRef: bRef,
                    kernelNames: step.edit.before.kernelNames[bodyID]
                ))
            }
        }

        let finalCopy = faceRefs.isEmpty && edgeRefs.isEmpty && state.copy
        let after = FeatureKind.rotateAroundAxis(
            design: RotateAroundAxisDesign(
                bodies: bodyRefs,
                faces: faceRefs,
                edges: edgeRefs,
                axisPoint: axis.point,
                axisDirection: axis.direction,
                angle: recordedDesign.angle.setting(state.angleDegrees),
                copy: finalCopy
            )
        )
        let outputs = TranslateToolState.reconciledOutputBodyIDs(
            recordedBodies: recordedDesign.bodies.map(\.bodyID),
            recordedOutputs: node.outputBodyIDs,
            recordedCopy: recordedDesign.copy,
            newBodies: filtered.bodies,
            newCopy: finalCopy
        )
        cancelBodyStepEdit()
        guard !Self.sameKind(after, node.kind) || outputs != node.outputBodyIDs else { return }
        prepareForHistoryChange()
        session.editFeature(step.edit.featureID, to: after, outputs: outputs) { [weak self] in
            self?.session.save()
        }
    }

    // MARK: Apply and Cancel

    /// The pill's Apply for an open Move or Mirror step.
    func applyBodyStepEdit() {
        switch bodyStepEdit?.kind {
        case .move: commitMoveStepEdit()
        case .mirror: commitMirrorStepEdit()
        case .pattern: commitPattern()
        case .translate: commitTranslateStepEdit()
        case .rotateAroundAxis: commitRotateAroundAxisStepEdit()
        case nil: break
        }
    }

    /// Close the tool, then write `after` into the step as one undo step;
    /// nothing when it builds the same as recorded.
    private func finishBodyStepEdit(_ id: FeatureID, recorded: FeatureKind, after: FeatureKind) {
        cancelBodyStepEdit()
        guard !Self.sameKind(after, recorded) else { return }
        prepareForHistoryChange()
        session.editFeature(id, to: after) { [weak self] in
            self?.session.save()
        }
    }

    // MARK: Scene

    /// The open step's own drawables: the Move step's starting place as a
    /// ghost, the Mirror step's plane and live result.
    func appendBodyStepDrawables(to scene: inout ViewportScene) {
        guard let step = bodyStepEdit else { return }
        switch step.kind {
        case let .move(move):
            let source = step.source
            guard !MoveStepPlacement.same(move.placement, source.transform) else { return }
            scene.bodies.append(BodyDrawable(
                id: bodyStepGhostID, renderMesh: source.render, edges: source.edges,
                meshRevision: source.meshRevision, modelMatrix: source.transform.matrixFloat,
                baseColor: SIMD4(0.72, 0.74, 0.78, 1), selectionState: SelectionStateNone.rawValue,
                isTranslucent: true, isGhost: true))
        case let .mirror(state):
            if !state.keepOriginal, let index = scene.bodies.firstIndex(where: { $0.id == step.source.id }) {
                scene.bodies[index].isTranslucent = true
                scene.bodies[index].isGhost = true
            }
            scene.bodies.append(BodyDrawable(
                id: mirrorStepPreviewID, renderMesh: state.preview, edges: state.previewEdges,
                meshRevision: state.previewRevision, modelMatrix: matrix_identity_float4x4,
                baseColor: SIMD4(0.72, 0.74, 0.78, 1), selectionState: SelectionStatePreview.rawValue))
            let bounds = Self.worldBounds(of: step.source)
            let extent = max(bounds.max.x - bounds.min.x, bounds.max.y - bounds.min.y, bounds.max.z - bounds.min.z)
            var plane = state.plane
            // Centred on the body's shadow on the plane, so it reads as its mirror.
            let centre = SIMD3((bounds.min.x + bounds.max.x) / 2, (bounds.min.y + bounds.max.y) / 2,
                               (bounds.min.z + bounds.max.z) / 2)
            let n = simd_normalize(plane.normal)
            plane.origin = centre - simd_dot(centre - plane.origin, n) * n
            appendPlaneQuad(plane, size: max(extent * 1.5, 10),
                            fill: SIMD4(0.0, 0.52, 1.0, 0.18), border: SIMD4(0.0, 0.52, 1.0, 1),
                            into: &scene)
        case .pattern, .translate, .rotateAroundAxis:
            break
        }
    }
}

// MARK: - Offset Face

extension EditorViewModel {

    /// The body a face tool works on: a reopened step's as it was just
    /// before the step (the document's carries the step's result, or is gone
    /// when a later step used it up), else the document's.
    func faceToolSource(_ context: ToolContext) -> Body? {
        guard let id = context.sourceBody else { return nil }
        if let edit = context.stepEdit { return edit.before.bodies[id] }
        return session.document.body(with: id)
    }

    /// An Offset Face or round-radius step is open in the face tool.
    var isEditingOffsetFaceStep: Bool {
        guard let context = toolContext, context.stepEdit != nil else { return false }
        return !context.offsetTargets.isEmpty
    }

    /// Open the Offset Face tool on an offset-face or round-radius step: its
    /// faces picked on the body as it was before the step, the arrow at its
    /// value, the preview and the options window up. False when a face can no
    /// longer be found or offset, or the body has no B-rep.
    @discardableResult
    func beginOffsetFaceEdit(_ id: FeatureID) -> Bool {
        let recorded = session.document.features.node(id)?.kind
        let ref: BodyRef, faces: [FaceRef], radius: Double?, distance: Double
        switch recorded {
        case let .offsetFace(body, picked, value)?:
            (ref, faces, radius, distance) = (body, picked, nil, value.value)
        case let .blendRadius(body, picked, value)?:
            (ref, faces, radius, distance) = (body, picked, value.value, 0)
        default:
            return false
        }
        if toolContext?.stepEdit?.featureID == id { return true }
        guard !faces.isEmpty, let before = stepEditBefore(id),
              let source = before.bodies[ref.bodyID], source.brep != nil else { return false }
        var targets: [OffsetFaceKit.Target] = []
        for face in faces {
            guard let resolved = before.naming.resolve(face, in: source, table: before.faceTables[source.id]),
                  let seed = resolved.planar?.triangles.first ?? resolved.cylinder?.triangles.first,
                  let target = OffsetFaceKit.target(in: source.render, seedTriangle: seed) else { return false }
            targets.append(target)
        }
        guard var context = offsetFaceContext(body: source, seedTriangle: targets[0].triangles.first ?? 0)
        else { return false }
        // The first keeps what the context read from the kernel (a round's radius).
        context.offsetTargets = [context.offsetTargets[0]] + targets.dropFirst()
        context.faceTriangles = context.offsetTargets.flatMap(\.triangles)
        // No Edit Fillet here: the step stays the step.
        context.blendFeature = nil
        let scale = max(source.transform.scale, 1e-6)
        if let radius {
            guard context.offsetTargets.count == 1, context.offsetTargets[0].blendRadius != nil,
                  let offset = OffsetFaceKit.offset(for: radius, type: .radius, target: context.offsetTargets[0])
            else { return false }
            context.offsetDistanceType = .radius
            context.kind = .extrude(distance: offset * scale)
        } else {
            // An offset of a round moves its surface: Offset, not Radius.
            context.offsetDistanceType = .offset
            context.kind = .extrude(distance: distance * scale)
        }
        closeForStepEdit()
        let affected = Self.stepAffectedBodies(id, in: session.document.features)
        context.stepEdit = HistoryStepEdit(
            featureID: id, before: before,
            // Placeholder: an offset records no boolean.
            boolean: BooleanIntent(op: .newBody, resolvedTargets: []),
            affected: affected,
            absorbed: Self.stepAbsorbedBodies(id, affected: affected, in: session.document),
            sketchIDs: [])
        context.resultSettled = true
        rebuildToolPreview(&context)
        toolContext = context
        mode = .faceSelected(source.id)
        showToolOptions = true
        return true
    }

    /// What the open step becomes with the tool's faces and `distance`
    /// (world): faces left as they were keep their recorded refs, a value
    /// left as it was keeps its expression. Nil when a new face has no
    /// signature to record.
    func offsetFaceStepKind(_ context: ToolContext, distance: Double) -> FeatureKind? {
        guard let edit = context.stepEdit, let source = faceToolSource(context),
              let recorded = session.document.features.node(edit.featureID)?.kind else { return nil }
        let ref: BodyRef, recordedFaces: [FaceRef]
        switch recorded {
        case let .offsetFace(body, faces, _), let .blendRadius(body, faces, _):
            (ref, recordedFaces) = (body, faces)
        default:
            return nil
        }
        let table = edit.before.faceTables[source.id]
        let resolved: [(ref: FaceRef, triangles: Set<Int>)] = recordedFaces.compactMap { face in
            guard let hit = edit.before.naming.resolve(face, in: source, table: table),
                  let triangles = hit.planar?.triangles ?? hit.cylinder?.triangles else { return nil }
            return (face, Set(triangles))
        }
        var refs: [FaceRef] = []
        for target in context.offsetTargets {
            let triangles = Set(target.triangles)
            if let kept = resolved.first(where: { !$0.triangles.isDisjoint(with: triangles) }) {
                refs.append(kept.ref)
                continue
            }
            guard let signature = target.signature else { return nil }
            // Named from the body before the step, not the one on screen.
            let name = target.triangles.first.flatMap { seed in
                table?.entries.first { $0.triangles.contains(seed) }?.elementName
            }
            refs.append(FaceRef(body: ref, creator: ref.producer, role: .derived(index: 0),
                                signature: signature, elementName: name))
        }
        let local = distance / max(source.transform.scale, 1e-6)
        if context.reblendsFace,
           let radius = OffsetFaceKit.blendRadius(for: local, target: context.offsetTargets[0]) {
            var value = Expr(value: radius)
            if case let .blendRadius(_, _, old) = recorded { value = old.setting(radius) }
            return .blendRadius(body: ref, faces: refs, radius: value)
        }
        var value = Expr(value: local)
        if case let .offsetFace(_, _, old) = recorded { value = old.setting(local) }
        return .offsetFace(body: ref, faces: refs, distance: value)
    }

    /// Done on an open offset step, before any kernel run: true when it is
    /// settled here (unchanged closes, a zero says so and stays).
    func offsetFaceStepCommitSettled(_ context: ToolContext, distance: Double) -> Bool {
        guard let edit = context.stepEdit else { return false }
        guard let recorded = session.document.features.node(edit.featureID)?.kind else {
            cancelTool()
            return true
        }
        guard let after = offsetFaceStepKind(context, distance: distance) else {
            reportFailure(L("Only flat and cylindrical faces can be offset on a body with a history: this face could not be recorded, so the offset would be lost at the next rebuild."))
            return true
        }
        if Self.sameKind(after, recorded) {
            cancelTool()
            return true
        }
        guard abs(distance) > 1e-4 else {
            errorMessage = L("An offset needs a distance other than 0.")
            return true
        }
        return false
    }

    /// The kernel built the edited offset: write it into the step as one
    /// undo step.
    func writeOffsetFaceStep(_ context: ToolContext, distance: Double) {
        guard let edit = context.stepEdit, let after = offsetFaceStepKind(context, distance: distance),
              let recorded = session.document.features.node(edit.featureID)?.kind else {
            cancelTool()
            return
        }
        cancelTool()
        guard !Self.sameKind(after, recorded) else { return }
        prepareForHistoryChange()
        session.editFeature(edit.featureID, to: after) { [weak self] in
            self?.session.save()
        }
    }

    /// A tap while an offset step is open: another face of its body joins,
    /// a picked one leaves (the last one stays). Nothing else happens.
    func toggleOffsetFaceStepFace(ray: Ray) {
        guard let context = toolContext, context.stepEdit != nil, let source = faceToolSource(context) else { return }
        let only = ViewportScene(bodies: [BodyDrawable(
            id: source.id, renderMesh: source.render, edges: source.edges, meshRevision: source.meshRevision,
            modelMatrix: source.transform.matrixFloat, baseColor: SIMD4(0.72, 0.74, 0.78, 1),
            selectionState: SelectionStateNone.rawValue)])
        guard let hit = HitTester.pickBody(ray: ray, in: only) else { return }
        _ = toggleOffsetFace(hit: hit)
    }
}
