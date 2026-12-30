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

    /// True when `bodyID` is an active Linear Pattern source that should bleed
    /// softly through overlapping copies.
    nonisolated static func linearPatternShowsThrough(
        _ bodyID: BodyID, isOpen: Bool, sources: [BodyID]?
    ) -> Bool {
        isOpen && (sources?.contains(bodyID) ?? false)
    }

    /// A mouse click acts at once, without waiting to see whether a second
    /// one follows. Not in a sketch, nor in Pattern – Linear / Circular / Along Path:
    /// there the first click of a double-click would apply the pattern or change its bodies.
    var prefersImmediatePointerClick: Bool {
        !mode.isSketching && !isLinearPatternOpen && !isCircularPatternOpen && !isPathPatternOpen && !isRotateAroundAxisOpen
    }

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

    /// The copies, and the result once it lands. The originals keep the look
    /// they have (the main pass draws them, lit), so they always read as what
    /// is being copied; only one picked as a target shows as the result.
    func appendLinearPatternGhosts(to scene: inout ViewportScene) {
        guard let state = linearPattern else { return }
        let landed = currentLinearResult
        for (index, body) in (landed?.bodies ?? []).enumerated() {
            let source = session.document.body(with: body.id) ?? linearPatternBody(body.id)
            scene.bodies.append(BodyDrawable(
                // A Union's result shows beside the original whose id it takes.
                id: state.op == .union ? linearGhostID(for: body.id) : body.id,
                renderMesh: body.render, edges: body.edges,
                meshRevision: (1 << 52) | ((landed?.revision ?? 0) << 8) | UInt64(index & 0xFF),
                modelMatrix: body.transform.matrixFloat, baseColor: SIMD4(0.72, 0.74, 0.78, 1),
                selectionState: state.op != .union && state.sources.contains(body.id)
                    ? SelectionStateSelected.rawValue : SelectionStateNone.rawValue,
                material: source?.material.map {
                    BodyMaterial(spec: $0, meshHasTexcoords: body.render.texcoords != nil)
                }))
        }
        switch state.op {
        case .newBody:
            scene.bodies += linearPatternCopyDrawables(state)
        case .union:
            if landed?.bodies == nil { scene.bodies += linearPatternCopyDrawables(state) }
        case .subtract, .intersect:
            scene.bodies += linearPatternCopyDrawables(state, tint: Self.booleanSecondaryTint)
            // What an intersected original loses stays faintly in sight.
            guard state.op == .intersect, landed?.bodies != nil else { break }
            for body in state.sources.filter(state.targets.contains).compactMap(linearPatternBody) {
                scene.bodies.append(linearPatternDrawable(body, at: body.transform, tint: Self.booleanPrimaryTint))
            }
        }
    }

    /// Every copy as the source's own mesh at a new matrix: cheap at any size.
    /// Solid and plain, as the new body will be, or a ghost in `tint`.
    private func linearPatternCopyDrawables(_ state: LinearPatternState, tint: SIMD4<Float>? = nil) -> [BodyDrawable] {
        let transforms = PatternKit.transforms(for: state.spec).dropFirst()
        return state.sources.compactMap(linearPatternBody).flatMap { body in
            transforms.map {
                linearPatternDrawable(body, at: Self.composedPatternTransform($0, base: body.transform), tint: tint)
            }
        }
    }

    /// Not pickable, so a tap on it never reads as its source, and under an id
    /// of its own, so where the two overlap the original is what shows.
    func linearPatternDrawable(_ body: Body, at placement: Transform3D, tint: SIMD4<Float>?) -> BodyDrawable {
        var drawable = BodyDrawable(
            id: linearGhostID(for: body.id), renderMesh: body.render, edges: body.edges,
            meshRevision: body.meshRevision, modelMatrix: placement.matrixFloat,
            baseColor: SIMD4(0.72, 0.74, 0.78, 1),
            selectionState: SelectionStateNone.rawValue,
            isTranslucent: tint != nil, isGhost: tint != nil)
        drawable.ghostTint = tint
        drawable.showsHiddenEdges = tint != nil
        drawable.isPickable = false
        return drawable
    }

    func linearGhostID(for body: BodyID) -> BodyID {
        if let id = linearGhostIDs[body] { return id }
        let id = BodyID()
        linearGhostIDs[body] = id
        return id
    }

    /// The targets, once the result that stands in for them has landed (the
    /// main pass leaves them out).
    var linearPatternHiddenBodyIDs: Set<BodyID> {
        guard isLinearPatternOpen, let state = linearPattern, state.hasResult,
              let landed = currentLinearResult, landed.bodies != nil else { return [] }
        return Set(state.targets).subtracting(landed.kept)
    }

    // MARK: Taps

    /// A body goes where `LinearPatternState.tap` says; a preview copy does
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
        let picked = state.sources + state.targets.filter { !state.sources.contains($0) }
        let own = Set(picked).union(linearGhostIDs.values)
        var picks = ViewportScene()
        picks.bodies = scene.bodies.filter { !own.contains($0.id) && $0.isPickable && !$0.isTranslucent }
        for body in picked.compactMap(linearPatternBody) {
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
                commitLinearPatternResult(state, landed: landed, bodies: bodies)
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
    /// result, a Union's copies that stand apart from them added, and a
    /// "Pattern" step when every body came from a feature.
    func commitBodyPatternResult(
        sources: [BodyID], targets: [BodyID], spec: PatternSpec,
        result: ((BodyID) -> BodyRef?) -> BooleanIntent?,
        landed: LinearPatternLanded, bodies: [Body]
    ) {
        var document = session.document // local: unique names + revisions
        let used = targets + sources.filter { !targets.contains($0) }
        let inputs = used.compactMap { document.body(with: $0) }
        guard inputs.count == used.count else { return }
        let results = Dictionary(uniqueKeysWithValues: bodies.map { ($0.id, $0) })
        let changed = inputs.filter { !landed.kept.contains($0.id) }
        let title = L("Pattern")
        var commands: [DocumentCommand] = [CombineBodiesCommand(
            title: title, targetsBefore: changed.filter { results[$0.id] != nil },
            toolsBefore: changed.filter { results[$0.id] == nil }, results: results,
            keepTargets: false, keepTools: false, orderBefore: document.bodies.map(\.id))]
        for body in bodies where !used.contains(body.id) {
            var added = body
            added.name = document.uniqueBodyName(base: body.name)
            added.meshRevision = document.nextRevision()
            document.bodies.append(added) // keeps the next name unique
            commands.append(AddBodyCommand(body: added, title: title))
        }
        let ref: (BodyID) -> BodyRef? = { id in
            self.featureNode(owning: id).map { BodyRef(producer: $0.id, bodyID: id) }
        }
        let sourceRefs = sources.compactMap(ref)
        let resolvedResult = result(ref)
        // Closed first: the tool follows the document, and this changes it.
        patternState = nil
        mode = .idle
        if let first = sourceRefs.first, sourceRefs.count == sources.count,
           let resolvedResult, resolvedResult.resolvedTargets.count == targets.count {
            let extras = Array(sourceRefs.dropFirst())
            let node = FeatureNode(
                name: title,
                kind: .pattern(body: first, spec: spec, extraBodies: extras.isEmpty ? nil : extras,
                               result: resolvedResult),
                outputBodyIDs: PatternBuild.outputIDs(sources: sources, result: resolvedResult, copies: landed.copyIDs,
                                                      left: Set(results.keys)))
            commands.append(AppendFeatureCommand(node: node))
        }
        session.perform(CompositeCommand(title: title, commands: commands))
        let produced = bodies.map(\.id).filter { session.document.body(with: $0) != nil }
        selection = Set(produced)
        mode = produced.first.map { .selected($0) } ?? .idle
        if landed.meshLost { showNotice(BooleanToolText.meshWarning) }
        session.scheduleSave()
    }

    private func commitLinearPatternResult(_ state: LinearPatternState, landed: LinearPatternLanded, bodies: [Body]) {
        commitBodyPatternResult(sources: state.sources, targets: state.targets, spec: state.spec,
                                result: state.result, landed: landed, bodies: bodies)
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
    /// The tool's own bodies a Union doesn't reach: they stay as they are.
    var kept: Set<BodyID> = []
    /// The ids the build gave a Union's copies.
    var copyIDs: [BodyID] = []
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

    /// What the pill says of a result: why it was refused, or how many bodies
    /// it leaves. How many a Union does is not known before it is built.
    var linearPatternResultStatus: BodyToolText.Status? {
        guard let state = linearPattern, state.hasResult, state.canApply else { return nil }
        guard let landed = currentLinearResult else {
            return state.op == .union && linearResultToken != nil
                ? BodyToolText.Status(text: L("Computing…"), isFailure: false) : nil
        }
        if let failure = landed.failure { return BodyToolText.Status(text: failure, isFailure: true) }
        return LinearPatternText.status(.ready(bodies: (landed.bodies?.count ?? 0) + landed.kept.count))
    }

    /// The pill's status. Nothing for a Union no build is counting, as while an
    /// arrow is dragged.
    var linearPatternStatus: BodyToolText.Status? {
        guard let state = linearPattern else { return nil }
        if let status = linearPatternResultStatus { return status }
        return state.op == .union && state.canApply ? nil : LinearPatternText.status(state.status)
    }

    /// The Computing card's Cancel: stop waiting, keep the tool.
    func cancelLinearPatternComputation() {
        isComputingLinearPattern = false
    }

    /// What a result build would read now, or nil when none is wanted (no
    /// result, values incomplete, a handle being dragged). Works for Pattern –
    /// Linear, Pattern – Circular, and Pattern – Along Path.
    private func linearPatternResultKey() -> LinearPatternResultKey? {
        if isLinearPatternOpen, let state = linearPattern, state.hasResult, state.canApply,
           patternState?.linearDrag == nil {
            let bodies = (state.sources + state.targets).compactMap(linearPatternBody)
            guard bodies.count == state.sources.count + state.targets.count else { return nil }
            return LinearPatternResultKey(op: state.op, sources: state.sources, targets: state.targets,
                                          spec: state.spec, inputs: bodies.map(BooleanToolInput.init))
        }
        if isCircularPatternOpen, let state = circularPattern, state.hasResult, state.canApply,
           patternState?.circularRingDrag == nil, patternState?.circularCenterDrag != true {
            let bodies = (state.sources + state.targets).compactMap(circularPatternBody)
            guard bodies.count == state.sources.count + state.targets.count else { return nil }
            return LinearPatternResultKey(op: state.op, sources: state.sources, targets: state.targets,
                                          spec: state.spec, inputs: bodies.map(BooleanToolInput.init))
        }
        if isPathPatternOpen, let state = pathPattern, state.hasResult, state.canApply,
           patternState?.pathDrag == nil {
            let bodies = (state.sources + state.targets).compactMap(pathPatternBody)
            guard bodies.count == state.sources.count + state.targets.count else { return nil }
            return LinearPatternResultKey(op: state.op, sources: state.sources, targets: state.targets,
                                          spec: state.spec, inputs: bodies.map(BooleanToolInput.init))
        }
        return nil
    }

    /// Start, or stop, the result build so it matches the tool. Called on
    /// every change of the tool's state and of the document; a change that
    /// leaves what the build reads alone does nothing.
    func syncLinearPatternResult() {
        if patternState == nil { linearGhostIDs = [:] }
        let key = linearPatternResultKey()
        guard key != linearResultKey else { return }
        linearResultToken?.isCancelled = true
        linearResultToken = nil
        linearResultRequestID &+= 1
        linearResultKey = key
        linearResult = nil
        // An Apply that was waiting was for other values.
        isComputingLinearPattern = false
        guard let key, let kind = key.op.kernelKind else { return }
        let sources: [Body]
        let targets: [Body]
        let instanceCount: Int
        if let state = linearPattern {
            sources = state.sources.compactMap(linearPatternBody)
            targets = state.targets.compactMap(linearPatternBody)
            instanceCount = state.instanceCount
        } else if let state = circularPattern {
            sources = state.sources.compactMap(circularPatternBody)
            targets = state.targets.compactMap(circularPatternBody)
            instanceCount = state.instanceCount
        } else if let state = pathPattern {
            sources = state.sources.compactMap(pathPatternBody)
            targets = state.targets.compactMap(pathPatternBody)
            instanceCount = state.instanceCount
        } else {
            return
        }
        let copyIDs = kind == .union
            ? (0..<(sources.count * max(0, instanceCount - 1))).map { _ in BodyID() } : []
        let request = PatternBuild.Request(kind: kind, sources: sources, targets: targets, spec: key.spec,
                                           copyIDs: copyIDs)
        let hadBRep = (sources + targets).contains { $0.brep != nil }
        let requestID = linearResultRequestID
        let token = CancelToken()
        linearResultToken = token
        Task { [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) {
                Self.runLinearPatternResult(request, token: token)
            }.value
            self?.finishLinearPatternResult(outcome, key: key, copyIDs: copyIDs, requestID: requestID,
                                            hadBRep: hadBRep, token: token)
        }
    }

    /// The build itself, on deep copies taken under the kernel gate, one per
    /// distinct solid (the copies share them).
    nonisolated static func runLinearPatternResult(_ request: PatternBuild.Request,
                                                   token: CancelToken) -> PatternBuild.Outcome {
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

    private func finishLinearPatternResult(_ outcome: PatternBuild.Outcome, key: LinearPatternResultKey,
                                           copyIDs: [BodyID], requestID: Int, hadBRep: Bool, token: CancelToken) {
        if linearResultToken === token { linearResultToken = nil }
        guard !token.isCancelled, requestID == linearResultRequestID, linearResultKey == key else { return }
        let result: BooleanToolResult.Outcome
        var untouched: Set<BodyID> = []
        switch outcome {
        case .cancelled:
            return
        case .empty:
            result = .failed(BooleanToolText.nothingLeft(key.op.kernelKind ?? .union))
        case let .failed(message):
            result = .failed(message)
        case let .bodies(bodies, kept, usedMesh):
            result = .bodies(bodies, meshLost: usedMesh && hadBRep)
            untouched = kept
        }
        linearResultRevision &+= 1
        linearResult = LinearPatternLanded(key: key, outcome: result, kept: untouched, copyIDs: copyIDs,
                                           revision: linearResultRevision)
        if isComputingLinearPattern {
            isComputingLinearPattern = false
            if currentLinearResult?.bodies != nil { commitPattern() }
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
