//
//  EditorViewModel+LinearPattern.swift
//  modlr3d
//
//  Pattern – Linear on bodies: one or more sources copied along up to three
//  directions, each driven by its own arrow and badges. The values and rules
//  are `LinearPatternState`; this file opens the tool, previews it, routes
//  taps and drags to it, and writes the result (a new step, or the reopened
//  step edited in place).
//

import Foundation
import simd
import Euclid

/// An arrow drag on one direction: the distance it started from and where
/// the finger grabbed the axis.
struct LinearPatternDrag: Equatable {
    var index: Int
    var startDistance: Double
    var anchor: Float?
    var origin: SIMD3<Double>
    var axis: SIMD3<Double>
}

/// A badge value being typed: a direction's distance or its quantity.
struct LinearPatternField: Equatable {
    var index: Int
    var isQuantity: Bool
}

extension EditorViewModel {

    // MARK: State

    var linearPattern: LinearPatternState? {
        get { patternState?.linear }
        set { patternState?.linear = newValue }
    }

    var isLinearPatternOpen: Bool {
        if case .patterning = mode, patternState?.linear != nil { return true }
        return false
    }

    /// A mouse click acts at once, without waiting to see whether a second
    /// one follows. Not in a sketch, nor in Pattern – Linear: there the first
    /// click of a double-click would apply the pattern or change its bodies.
    var prefersImmediatePointerClick: Bool { !mode.isSketching && !isLinearPatternOpen }

    /// A source as the tool copies it: a reopened step's as before it,
    /// else the document's.
    func linearPatternBody(_ id: BodyID) -> Body? {
        patternState?.linearBefore[id] ?? session.document.body(with: id)
    }

    /// A source's name as the document has it now, which a step's earlier
    /// bodies may not carry.
    func linearPatternBodyName(_ id: BodyID) -> String {
        session.document.body(with: id)?.name ?? linearPatternBody(id)?.name ?? L("Body")
    }

    /// The centre of the sources' combined world bounds: where the arrows
    /// start.
    var linearPatternCentre: SIMD3<Double>? {
        guard let state = linearPattern,
              let b = Self.combinedBounds(state.sources.compactMap(linearPatternBody)) else { return nil }
        return (b.min + b.max) / 2
    }

    nonisolated static func combinedBounds(_ bodies: [Body]) -> (min: SIMD3<Double>, max: SIMD3<Double>)? {
        var lo = SIMD3<Double>(repeating: .greatestFiniteMagnitude), hi = -lo
        for body in bodies {
            let b = worldBounds(of: body)
            lo = simd_min(lo, SIMD3(b.min.x, b.min.y, b.min.z))
            hi = simd_max(hi, SIMD3(b.max.x, b.max.y, b.max.z))
        }
        return lo.x <= hi.x ? (lo, hi) : nil
    }

    // MARK: Open

    /// Pattern – Linear on the selected bodies: direction 1 along X at 3×,
    /// spaced just clear of their combined width. The camera stays put.
    func beginLinearPattern() {
        let bodies = session.document.bodies.filter { selection.contains($0.id) }
        guard !bodies.isEmpty else { return }
        cancelTool()
        let width = Self.combinedBounds(bodies).map { $0.max.x - $0.min.x } ?? 0
        var state = PatternState()
        state.kind = .linear
        state.bodyID = bodies[0].id
        let linear = LinearPatternState.opening(sources: bodies.map(\.id),
                                                spacing: PatternKit.defaultSpacing(extent: width))
        state.linear = linear
        state.linearOpened = linear
        patternState = state
        mode = .patterning
    }

    /// A linear step reopened from History: the same three arrows, filled
    /// from what it recorded.
    func beginLinearPatternStepEdit(_ id: FeatureID, refs: [BodyRef], spec: PatternSpec,
                                    result: BooleanIntent? = nil, before: EvalState) -> Bool {
        var bodies: [BodyID: Body] = [:]
        for ref in refs + (result?.resolvedTargets ?? []) {
            guard let body = before.bodies[ref.bodyID] else { return false }
            bodies[ref.bodyID] = body
        }
        guard let first = refs.first, let source = bodies[first.bodyID] else { return false }
        closeForStepEdit()
        var state = PatternState()
        state.kind = .linear
        state.bodyID = first.bodyID
        var linear = LinearPatternState.from(spec: spec, sources: refs.map(\.bodyID), result: result)
        for i in linear.directions.indices {
            linear.directions[i].constructionAxisID = constructionAxis(along: linear.directions[i].axis)
        }
        state.linear = linear
        state.linearOpened = linear
        state.linearBefore = bodies
        bodyStepEdit = BodyStepEdit(
            edit: bodyHistoryStepEdit(id, before: before,
                                      operands: (refs + (result?.resolvedTargets ?? [])).map(\.bodyID)),
            body: first,
            source: source,
            kind: .pattern(PatternStepState(axis: .x, constructionAxisID: nil, degrees: 360)))
        patternState = state
        mode = .patterning
        showToolOptions = true
        return true
    }

    /// A construction axis whose line runs along `direction`, if any (a
    /// linear step records only the direction).
    private func constructionAxis(along direction: SIMD3<Double>) -> ConstructionAxisID? {
        guard !LinearPatternState.worldAxes.contains(where: { simd_distance($0, direction) < 1e-9 }),
              simd_length(direction) > 1e-12 else { return nil }
        let unit = simd_normalize(direction)
        return session.document.axes.first {
            simd_distance(simd_normalize($0.direction), unit) < 1e-9
        }?.id
    }

    // MARK: Preview

    /// Every copy as the source's own mesh at a new matrix: cheap at any
    /// size. Drawn solid like a new body, and not pickable, so a tap on one
    /// never reads as its source.
    func appendLinearPatternGhosts(to scene: inout ViewportScene) {
        guard let state = linearPattern else { return }
        guard state.hasResult else {
            scene.bodies += linearPatternCopyDrawables(state)
            return
        }
        let landed = currentLinearResult?.bodies
        if let landed {
            let grey = SIMD4<Float>(0.72, 0.74, 0.78, 1)
            for (index, body) in landed.enumerated() {
                let source = session.document.body(with: body.id) ?? linearPatternBody(body.id)
                scene.bodies.append(BodyDrawable(
                    id: body.id, renderMesh: body.render, edges: body.edges,
                    meshRevision: (1 << 52) | ((currentLinearResult?.revision ?? 0) << 8) | UInt64(index & 0xFF),
                    modelMatrix: body.transform.matrixFloat, baseColor: grey,
                    selectionState: SelectionStateNone.rawValue,
                    material: source?.material.map {
                        BodyMaterial(spec: $0, meshHasTexcoords: body.render.texcoords != nil)
                    }))
            }
        } else if state.op == .union {
            scene.bodies += linearPatternCopyDrawables(state)
            return
        }
        guard state.op != .union else { return }
        // Subtract and Intersect: the originals and copies as tinted ghosts.
        let transforms = PatternKit.transforms(for: state.spec)
        for body in state.sources.compactMap(linearPatternBody) {
            for transform in transforms {
                var drawable = BodyDrawable(
                    id: linearGhostID(for: body.id), renderMesh: body.render, edges: body.edges,
                    meshRevision: body.meshRevision,
                    modelMatrix: Self.composedPatternTransform(transform, base: body.transform).matrixFloat,
                    baseColor: SIMD4(0.72, 0.74, 0.78, 1), isTranslucent: true, isGhost: true)
                drawable.ghostTint = Self.booleanSecondaryTint
                drawable.showsHiddenEdges = true
                drawable.isPickable = false
                scene.bodies.append(drawable)
            }
        }
    }

    /// Every copy as a solid preview, not pickable.
    private func linearPatternCopyDrawables(_ state: LinearPatternState) -> [BodyDrawable] {
        let transforms = PatternKit.transforms(for: state.spec).dropFirst()
        var out: [BodyDrawable] = []
        for body in state.sources.compactMap(linearPatternBody) {
            for transform in transforms {
                var drawable = BodyDrawable(
                    id: body.id, renderMesh: body.render, edges: body.edges,
                    meshRevision: body.meshRevision,
                    modelMatrix: Self.composedPatternTransform(transform, base: body.transform).matrixFloat,
                    baseColor: SIMD4(0.72, 0.74, 0.78, 1),
                    selectionState: SelectionStatePreview.rawValue)
                drawable.isPickable = false
                out.append(drawable)
            }
        }
        return out
    }

    private func linearGhostID(for body: BodyID) -> BodyID {
        if let id = linearGhostIDs[body] { return id }
        let id = BodyID()
        linearGhostIDs[body] = id
        return id
    }

    /// Bodies the tool draws itself while a result is on (the main pass
    /// leaves them out).
    var linearPatternHiddenBodyIDs: Set<BodyID> {
        guard isLinearPatternOpen, let state = linearPattern, state.hasResult else { return [] }
        let landed = currentLinearResult?.bodies != nil
        var hidden = Set<BodyID>()
        if state.op != .union || landed { hidden.formUnion(state.sources) }
        if landed { hidden.formUnion(state.targets) }
        return hidden
    }

    // MARK: Taps

    /// A body adds itself to the sources or leaves them; a preview copy does
    /// nothing; empty space applies when Apply is allowed.
    func handleLinearPatternTap(ray: Ray) {
        guard var state = linearPattern else { return }
        patternState?.linearEditing = nil
        let scene = state.hasResult ? linearPatternPickScene(state) : scene
        if HitTester.previewIsNearest(ray: ray, in: scene) { return }
        guard let hit = HitTester.pickBody(ray: ray, in: scene) else {
            if canApplyLinearPattern { commitPattern() }
            return
        }
        let id = hit.bodyID
        if !state.sources.contains(id), !state.targets.contains(id) || !state.hasResult {
            if let refusal = linearPatternEditRefusal(id) {
                errorMessage = refusal
                return
            }
            if let step = bodyStepEdit, let before = step.edit.before.bodies[id] {
                patternState?.linearBefore[id] = before
            }
        }
        state.tap(id)
        linearPattern = state
    }

    /// What a tap hits while a result is on: the picked bodies as they were,
    /// not the result or its ghosts, the other shown bodies, and the copies
    /// as previews (a tap on one does nothing).
    private func linearPatternPickScene(_ state: LinearPatternState) -> ViewportScene {
        let own = Set(state.sources + state.targets).union(linearGhostIDs.values)
        var picks = ViewportScene()
        picks.bodies = scene.bodies.filter { !own.contains($0.id) && $0.isPickable && !$0.isTranslucent }
        for body in (state.sources + state.targets).compactMap(linearPatternBody) {
            picks.bodies.append(BodyDrawable(id: body.id, renderMesh: body.render, edges: nil,
                                             meshRevision: body.meshRevision,
                                             modelMatrix: body.transform.matrixFloat, baseColor: .zero))
        }
        picks.bodies += linearPatternCopyDrawables(state)
        return picks
    }

    /// The Result choice. Leaving New Body fills the targets with the shown
    /// bodies the originals touch.
    func setLinearPatternResult(_ op: BooleanIntent.Op) {
        guard var state = linearPattern, op != state.op else { return }
        var touching: [BodyID] = []
        if state.op == .newBody, state.targets.isEmpty,
           let box = Self.combinedBounds(state.sources.compactMap(linearPatternBody)) {
            let bounds = Euclid.Bounds(min: Vector(box.min.x, box.min.y, box.min.z),
                                       max: Vector(box.max.x, box.max.y, box.max.z))
            touching = sceneBodies.filter { body in
                !body.isHidden && (isolatedBodyIDs?.contains(body.id) ?? true)
                    && !state.sources.contains(body.id) && linearPatternEditRefusal(body.id) == nil
                    && Self.worldBounds(of: body).intersects(bounds)
            }.map(\.id)
            if let step = bodyStepEdit {
                for id in touching { patternState?.linearBefore[id] = step.edit.before.bodies[id] }
            }
        }
        state.setOp(op, touching: touching)
        linearPattern = state
    }

    /// Which list a tap fills.
    func setLinearPatternPickingTargets(_ targets: Bool) {
        linearPattern?.pickingTargets = targets
    }

    func removeLinearPatternTarget(_ id: BodyID) {
        linearPattern?.targets.removeAll { $0 == id }
    }

    /// Why `id` cannot join the reopened step, or nil. Only a body a
    /// feature made before the step can be replayed into it.
    func linearPatternEditRefusal(_ id: BodyID) -> String? {
        guard let featureID = bodyStepEdit?.edit.featureID else { return nil }
        if booleanProducer(of: id, before: featureID) != nil { return nil }
        if featureNode(owning: id) != nil {
            return L("Pick a body created before this Pattern in the history.")
        }
        return L("Only a body created by a feature can be in this Pattern — this one is an import or copy.")
    }

    /// Undo, redo or a deletion took sources away: drop them, and close the
    /// tool when none is left.
    func pruneLinearPattern(live: Set<BodyID>) {
        guard var state = linearPattern else { return }
        let before = patternState?.linearBefore ?? [:]
        state.keepSources { live.contains($0) || before[$0] != nil }
        if state.sources.isEmpty {
            cancelPattern()
        } else if state != linearPattern {
            linearPattern = state
        } else {
            // A picked body may have changed.
            syncLinearPatternResult()
        }
    }

    // MARK: Arrows

    /// One direction's arrow, in world space.
    struct LinearPatternArrow: Equatable {
        var index: Int
        var origin: SIMD3<Double>
        /// The arrow's middle.
        var centre: SIMD3<Double>
        /// The way it points.
        var direction: SIMD3<Double>
        var isActive: Bool
        var isUsed: Bool
    }

    /// Where the three arrows are, with `unit` world mm per gizmo unit at
    /// the centre (the move gizmo's arm length rests an unused one).
    func linearPatternArrows(unit: Double) -> [LinearPatternArrow] {
        guard let state = linearPattern, let origin = linearPatternCentre, unit > 0 else { return [] }
        let (rest, margin) = Self.linearPatternArrowLayout(unit: unit)
        return state.directions.indices.map { i in
            let offset = state.arrowOffset(i, rest: rest, margin: margin)
            return LinearPatternArrow(
                index: i, origin: origin, centre: origin + state.directions[i].axis * offset,
                direction: state.arrowDirection(i), isActive: state.active == i,
                isUsed: state.directions[i].isUsed)
        }
    }

    /// How far out an unused arrow rests, and how far past its copy a used
    /// one sits.
    private static func linearPatternArrowLayout(unit: Double) -> (rest: Double, margin: Double) {
        (Double(GizmoScreenLayout.armLocal) * unit, Double(GizmoSlab.arrowLength) * unit * 0.75)
    }

    /// Tapping an arrow lights it without changing anything.
    func activateLinearPatternArrow(_ index: Int) {
        guard linearPattern?.directions.indices.contains(index) == true else { return }
        linearPattern?.active = index
    }

    // MARK: Drag

    /// `unit`: world mm per gizmo unit at the centre, as the arrows are drawn.
    func beginLinearPatternDrag(_ index: Int, ray: Ray, unit: Double) -> Bool {
        guard var state = linearPattern, state.directions.indices.contains(index),
              let origin = linearPatternCentre else { return false }
        patternState?.linearEditing = nil
        let layout = Self.linearPatternArrowLayout(unit: unit)
        state.beginDrag(index, resting: gridSnappedLength(layout.rest - layout.margin))
        let axis = state.directions[index].axis
        patternState?.linearDrag = LinearPatternDrag(
            index: index, startDistance: state.directions[index].distance,
            anchor: Self.pullDragAnchor(origin: origin, direction: axis, ray: ray), origin: origin, axis: axis)
        linearPattern = state
        return true
    }

    /// `screenAlong`: world distance moved along the axis's projected
    /// direction since the grab (the head-on fallback).
    func updateLinearPatternDrag(ray: Ray, screenAlong: Double) {
        guard let drag = patternState?.linearDrag,
              let raw = Self.pullDragValue(start: drag.startDistance, anchor: drag.anchor, origin: drag.origin,
                                           direction: drag.axis, ray: ray, screenDeltaWorld: screenAlong)
        else { return }
        let value = gridSnappedLength(raw)
        guard value != linearPattern?.directions[drag.index].distance else { return }
        linearPattern?.setDistance(drag.index, value)
    }

    func endLinearPatternDrag() {
        patternState?.linearDrag = nil
    }

    var linearPatternDragIndex: Int? { patternState?.linearDrag?.index }

    // MARK: Values (badges and options)

    func setLinearPatternDistance(_ index: Int, _ mm: Double) { linearPattern?.setDistance(index, mm) }
    func setLinearPatternCount(_ index: Int, _ n: Int) { linearPattern?.setCount(index, n) }
    func setLinearPatternDistanceType(_ index: Int, _ type: PatternDirection.DistanceType) {
        linearPattern?.setDistanceType(index, type)
    }

    func stepLinearPatternDistance(_ index: Int, up: Bool) {
        guard let d = linearPattern?.directions[safe: index] else { return }
        let step = max(dragStepMM, 1e-6)
        linearPattern?.setDistance(index, GridScale.snap(d.distance + (up ? step : -step), step: step))
    }

    func stepLinearPatternCount(_ index: Int, up: Bool) {
        guard let d = linearPattern?.directions[safe: index] else { return }
        linearPattern?.setCount(index, d.count + (up ? 1 : -1))
    }

    /// A world axis, or a construction axis's line.
    func setLinearPatternAxis(_ index: Int, world: SIMD3<Double>) {
        linearPattern?.setAxis(index, world)
    }

    func setLinearPatternAxis(_ index: Int, construction id: ConstructionAxisID) {
        guard let axis = session.document.axes.first(where: { $0.id == id }) else { return }
        linearPattern?.setAxis(index, axis.direction, constructionAxisID: id)
    }

    func beginLinearPatternFieldEdit(_ index: Int, quantity: Bool) {
        patternState?.linearEditing = LinearPatternField(index: index, isQuantity: quantity)
        linearPattern?.active = index
    }

    /// A badge's typed text: arithmetic allowed, lengths in the display unit.
    func commitLinearPatternField(_ text: String) {
        guard let field = patternState?.linearEditing else { return }
        patternState?.linearEditing = nil
        guard let typed = ExpressionEvaluator.evaluate(text), typed.isFinite else {
            errorMessage = L("Couldn't read \"\(text)\" as a number.")
            return
        }
        if field.isQuantity {
            setLinearPatternCount(field.index, PatternKit.quantity(typed))
        } else {
            setLinearPatternDistance(field.index, AppSettings.shared.unit.mm(fromDisplay: typed))
        }
    }

    // MARK: Commit

    /// One undo step: every copy, and one "Pattern" step for the sources a
    /// history step can replay; the rest are copied as plain geometry.
    func commitLinearPattern() {
        guard let state = linearPattern, state.canApply else { return }
        if state.hasResult {
            guard let landed = currentLinearResult else {
                if linearResultToken != nil { isComputingLinearPattern = true }
                return
            }
            guard let bodies = landed.bodies else { return }
            if bodyStepEdit == nil {
                commitLinearPatternResult(state, bodies: bodies, meshLost: landed.meshLost)
                return
            }
        }
        if bodyStepEdit != nil {
            commitLinearPatternStepEdit(state)
            return
        }
        let transforms = PatternKit.transforms(for: state.spec).dropFirst()
        let (owned, _) = LinearPatternState.partition(state.sources) { featureNode(owning: $0) != nil }
        var document = session.document // local: unique names + revisions
        var commands: [DocumentCommand] = []
        var ids = Set(state.sources)
        var outputs: [BodyID] = []
        for id in state.sources {
            guard let body = document.body(with: id) else { continue }
            for transform in transforms {
                var copy = Body(
                    id: BodyID(), name: document.uniqueBodyName(base: body.name),
                    transform: Self.composedPatternTransform(transform, base: body.transform),
                    primitive: body.primitive, render: body.render, revision: document.nextRevision())
                copy.euclid = body.euclid
                // The same solid at another placement, as `evalPattern` makes it.
                copy.brep = body.brep
                document.bodies.append(copy) // keeps the next name unique
                commands.append(AddBodyCommand(body: copy, title: L("Pattern")))
                ids.insert(copy.id)
                if owned.contains(id) { outputs.append(copy.id) }
            }
        }
        guard !commands.isEmpty else { return }
        let refs = owned.compactMap { id in featureNode(owning: id).map { BodyRef(producer: $0.id, bodyID: id) } }
        if let first = refs.first {
            let extras = Array(refs.dropFirst())
            commands.append(AppendFeatureCommand(node: FeatureNode(
                name: L("Pattern"),
                kind: .pattern(body: first, spec: state.spec, extraBodies: extras.isEmpty ? nil : extras),
                outputBodyIDs: outputs)))
        }
        session.perform(CompositeCommand(title: L("Pattern"), commands: commands))
        patternState = nil
        selection = ids
        mode = .idle
        session.save()
    }

    /// One undo step: the originals and targets combined into the landed
    /// result, and a "Pattern" step when every body came from a feature.
    private func commitLinearPatternResult(_ state: LinearPatternState, bodies: [Body], meshLost: Bool) {
        guard let kind = state.op.kernelKind else { return }
        let document = session.document
        let sources = state.sources.compactMap { document.body(with: $0) }
        let targets = state.targets.compactMap { document.body(with: $0) }
        guard sources.count == state.sources.count, targets.count == state.targets.count else { return }
        let targetsBefore: [Body], toolsBefore: [Body]
        if kind == .union {
            let all = targets + sources
            targetsBefore = Array(all.prefix(1))
            toolsBefore = Array(all.dropFirst())
        } else {
            targetsBefore = targets
            toolsBefore = sources
        }
        var results: [BodyID: Body] = [:]
        for target in targetsBefore {
            if let body = bodies.first(where: { $0.id == target.id }) { results[target.id] = body }
        }
        let title = L("Pattern")
        let combine = CombineBodiesCommand(
            title: title, targetsBefore: targetsBefore, toolsBefore: toolsBefore, results: results,
            keepTargets: false, keepTools: false, orderBefore: document.bodies.map(\.id))
        let ref: (BodyID) -> BodyRef? = { id in
            self.featureNode(owning: id).map { BodyRef(producer: $0.id, bodyID: id) }
        }
        let sourceRefs = state.sources.compactMap(ref)
        let result = state.result(ref: ref)
        // Closed first: the tool follows the document, and this changes it.
        patternState = nil
        mode = .idle
        if let first = sourceRefs.first, sourceRefs.count == state.sources.count,
           let result, result.resolvedTargets.count == state.targets.count {
            let extras = Array(sourceRefs.dropFirst())
            let node = FeatureNode(
                name: title,
                kind: .pattern(body: first, spec: state.spec, extraBodies: extras.isEmpty ? nil : extras,
                               result: result),
                outputBodyIDs: PatternBuild.resultIDs(sources: state.sources, result: result))
            session.perform(CompositeCommand(title: title, commands: [combine, AppendFeatureCommand(node: node)]))
        } else {
            session.perform(combine)
        }
        let produced = targetsBefore.map(\.id).filter { results[$0] != nil && session.document.body(with: $0) != nil }
        selection = Set(produced)
        mode = produced.first.map { .selected($0) } ?? .idle
        if meshLost { showNotice(BooleanToolText.meshWarning) }
        session.scheduleSave()
    }

    /// Apply on a reopened linear step: written into the same step, copies
    /// that survive keeping their ids. Nothing changed, nothing written.
    private func commitLinearPatternStepEdit(_ applied: LinearPatternState) {
        guard let step = bodyStepEdit,
              case let .pattern(body, _, extras, recordedResult)? = session.document.features.node(step.edit.featureID)?.kind
        else {
            cancelPattern()
            return
        }
        let id = step.edit.featureID
        let opened = patternState?.linearOpened
        var state = applied
        if let opened {
            state.sources = PatternBuild.recordedOrder(applied.sources, opened.sources)
            state.targets = PatternBuild.recordedOrder(applied.targets, opened.targets)
        }
        let meshLost = currentLinearResult?.meshLost ?? false
        let recorded = [body] + (extras ?? []) + (recordedResult?.resolvedTargets ?? [])
        let ref = { (source: BodyID) -> BodyRef? in
            if let ref = recorded.first(where: { $0.bodyID == source }) { return ref }
            return self.booleanProducer(of: source, before: id).map { BodyRef(producer: $0, bodyID: source) }
        }
        let refs = state.sources.compactMap(ref)
        let result = state.result(ref: ref)
        cancelPattern()
        let unchanged = opened.map {
            $0.sources == state.sources && $0.directions == state.directions && $0.op == state.op
                && (state.op == .newBody || $0.targets == state.targets)
        } ?? false
        guard !unchanged, !refs.isEmpty else { return }
        if let result, result.resolvedTargets.count != state.targets.count { return }
        if meshLost { showNotice(BooleanToolText.meshWarning) }
        prepareForHistoryChange()
        session.editPatternFeature(id, spec: state.spec, sources: refs, result: .set(result)) { [weak self] in
            self?.session.save()
        }
    }
}

// MARK: - Result build

/// What a result build reads: equal means a landed result still holds.
struct LinearPatternResultKey: Equatable {
    var op: BooleanIntent.Op
    var sources: [BodyID]
    var targets: [BodyID]
    var spec: PatternSpec
    var inputs: [BooleanToolInput]
}

/// A result build that landed, for the request it was made for.
struct LinearPatternLanded {
    var key: LinearPatternResultKey
    var outcome: BooleanToolResult.Outcome
    var revision: UInt64

    var bodies: [Body]? {
        if case let .bodies(bodies, _) = outcome { return bodies }
        return nil
    }

    var failure: String? {
        if case let .failed(message) = outcome { return message }
        return nil
    }

    var meshLost: Bool {
        if case let .bodies(_, lost) = outcome { return lost }
        return false
    }
}

extension EditorViewModel {

    /// The landed result, if it is for what the tool asks now.
    var currentLinearResult: LinearPatternLanded? {
        guard let result = linearResult, let key = linearResultKey, result.key == key else { return nil }
        return result
    }

    /// Apply is allowed: the values are complete and, for a result, it built
    /// or is still building.
    var canApplyLinearPattern: Bool {
        guard let state = linearPattern, state.canApply else { return false }
        guard state.hasResult else { return true }
        if let result = currentLinearResult { return result.bodies != nil }
        return linearResultToken != nil
    }

    /// The pill's failure when the landed result was refused.
    var linearPatternResultStatus: BodyToolText.Status? {
        guard linearPattern?.hasResult == true, let failure = currentLinearResult?.failure else { return nil }
        return BodyToolText.Status(text: failure, isFailure: true)
    }

    /// The Computing card's Cancel: stop waiting, keep the tool.
    func cancelLinearPatternComputation() {
        isComputingLinearPattern = false
    }

    /// What a result build would read now, or nil when none is wanted (no
    /// result, values incomplete, an arrow being dragged).
    private func linearPatternResultKey() -> LinearPatternResultKey? {
        guard isLinearPatternOpen, let state = linearPattern, state.hasResult, state.canApply,
              patternState?.linearDrag == nil else { return nil }
        let bodies = (state.sources + state.targets).compactMap(linearPatternBody)
        guard bodies.count == state.sources.count + state.targets.count else { return nil }
        return LinearPatternResultKey(op: state.op, sources: state.sources, targets: state.targets,
                                      spec: state.spec, inputs: bodies.map(BooleanToolInput.init))
    }

    /// Start, or stop, the result build so it matches the tool. Called on
    /// every change of the tool's state and of the document; a change that
    /// leaves what the build reads alone does nothing.
    func syncLinearPatternResult() {
        let key = linearPatternResultKey()
        guard key != linearResultKey else { return }
        linearResultToken?.isCancelled = true
        linearResultToken = nil
        linearResultRequestID &+= 1
        linearResultKey = key
        linearResult = nil
        // An Apply that was waiting was for other values.
        isComputingLinearPattern = false
        if patternState == nil { linearGhostIDs = [:] }
        guard let key, let state = linearPattern, let kind = state.op.kernelKind else { return }
        let sources = state.sources.compactMap(linearPatternBody)
        let targets = state.targets.compactMap(linearPatternBody)
        let request = PatternBuild.Request(kind: kind, sources: sources, targets: targets, spec: state.spec)
        let hadBRep = (sources + targets).contains { $0.brep != nil }
        let requestID = linearResultRequestID
        let token = CancelToken()
        linearResultToken = token
        Task { [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) {
                Self.runLinearPatternResult(request, token: token)
            }.value
            self?.finishLinearPatternResult(outcome, key: key, requestID: requestID, hadBRep: hadBRep, token: token)
        }
    }

    /// The build itself, on deep copies taken under the kernel gate, one per
    /// distinct solid (the copies share them).
    nonisolated static func runLinearPatternResult(_ request: PatternBuild.Request,
                                                   token: CancelToken) -> BooleanBuild.Outcome {
        guard !token.isCancelled else { return .cancelled }
        let copied: PatternBuild.Request? = PreviewKernelGate.run {
            var copies: [ObjectIdentifier: BRepHandle] = [:]
            func copy(_ body: Body) -> Body? {
                guard let brep = body.brep else { return body }
                let key = ObjectIdentifier(brep)
                if copies[key] == nil { copies[key] = OCCTKernel.deepCopy(brep) }
                guard let handle = copies[key] else { return nil }
                var copy = body
                copy.brep = handle
                return copy
            }
            var copied = request
            copied.sources = request.sources.compactMap(copy)
            copied.targets = request.targets.compactMap(copy)
            guard copied.sources.count == request.sources.count,
                  copied.targets.count == request.targets.count else { return nil }
            return copied
        }
        guard let copied else {
            return .failed(L("The \(LKey(request.kind.rawValue)) could not copy the solids."))
        }
        guard !token.isCancelled else { return .cancelled }
        return OCCTKernel.withCancelToken(token.occtToken) {
            PatternBuild.run(copied, isCancelled: { token.isCancelled })
        }
    }

    private func finishLinearPatternResult(_ outcome: BooleanBuild.Outcome, key: LinearPatternResultKey,
                                           requestID: Int, hadBRep: Bool, token: CancelToken) {
        if linearResultToken === token { linearResultToken = nil }
        guard !token.isCancelled, requestID == linearResultRequestID, linearResultKey == key else { return }
        let result: BooleanToolResult.Outcome
        switch outcome {
        case .cancelled:
            return
        case .empty:
            result = .failed(BooleanToolText.nothingLeft(key.op.kernelKind ?? .union))
        case let .failed(message):
            result = .failed(message)
        case let .bodies(bodies, usedMesh):
            result = .bodies(bodies, meshLost: usedMesh && hadBRep)
        }
        linearResultRevision &+= 1
        linearResult = LinearPatternLanded(key: key, outcome: result, revision: linearResultRevision)
        if isComputingLinearPattern {
            isComputingLinearPattern = false
            if currentLinearResult?.bodies != nil { commitPattern() }
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
