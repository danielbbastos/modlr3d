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
                                    before: EvalState) -> Bool {
        var bodies: [BodyID: Body] = [:]
        for ref in refs {
            guard let body = before.bodies[ref.bodyID] else { return false }
            bodies[ref.bodyID] = body
        }
        guard let first = refs.first, let source = bodies[first.bodyID] else { return false }
        closeForStepEdit()
        var state = PatternState()
        state.kind = .linear
        state.bodyID = first.bodyID
        var linear = LinearPatternState.from(spec: spec, sources: refs.map(\.bodyID))
        for i in linear.directions.indices {
            linear.directions[i].constructionAxisID = constructionAxis(along: linear.directions[i].axis)
        }
        state.linear = linear
        state.linearOpened = linear
        state.linearBefore = bodies
        bodyStepEdit = BodyStepEdit(
            edit: bodyHistoryStepEdit(id, before: before, operands: refs.map(\.bodyID)), body: first,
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
        let transforms = PatternKit.transforms(for: state.spec).dropFirst()
        guard !transforms.isEmpty else { return }
        for body in state.sources.compactMap(linearPatternBody) {
            for transform in transforms {
                var drawable = BodyDrawable(
                    id: body.id, renderMesh: body.render, edges: body.edges,
                    meshRevision: body.meshRevision,
                    modelMatrix: Self.composedPatternTransform(transform, base: body.transform).matrixFloat,
                    baseColor: SIMD4(0.72, 0.74, 0.78, 1),
                    selectionState: SelectionStatePreview.rawValue)
                drawable.isPickable = false
                scene.bodies.append(drawable)
            }
        }
    }

    // MARK: Taps

    /// A body adds itself to the sources or leaves them; a preview copy does
    /// nothing; empty space applies when Apply is allowed.
    func handleLinearPatternTap(ray: Ray) {
        guard var state = linearPattern else { return }
        patternState?.linearEditing = nil
        let scene = scene
        if HitTester.previewIsNearest(ray: ray, in: scene) { return }
        guard let hit = HitTester.pickBody(ray: ray, in: scene) else {
            if state.canApply { commitPattern() }
            return
        }
        let id = hit.bodyID
        if !state.sources.contains(id) {
            if let refusal = linearPatternEditRefusal(id) {
                errorMessage = refusal
                return
            }
            if let step = bodyStepEdit, let before = step.edit.before.bodies[id] {
                patternState?.linearBefore[id] = before
            }
        }
        state.toggleSource(id)
        linearPattern = state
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

    /// Apply on a reopened linear step: written into the same step, copies
    /// that survive keeping their ids. Nothing changed, nothing written.
    private func commitLinearPatternStepEdit(_ state: LinearPatternState) {
        guard let step = bodyStepEdit,
              case let .pattern(body, _, extras)? = session.document.features.node(step.edit.featureID)?.kind
        else {
            cancelPattern()
            return
        }
        let id = step.edit.featureID
        let opened = patternState?.linearOpened
        let recorded = [body] + (extras ?? [])
        let refs = state.sources.compactMap { source -> BodyRef? in
            if let ref = recorded.first(where: { $0.bodyID == source }) { return ref }
            return booleanProducer(of: source, before: id).map { BodyRef(producer: $0, bodyID: source) }
        }
        cancelPattern()
        let unchanged = opened.map { $0.sources == state.sources && $0.directions == state.directions } ?? false
        guard !unchanged, !refs.isEmpty else { return }
        prepareForHistoryChange()
        session.editPatternFeature(id, spec: state.spec, sources: refs) { [weak self] in
            self?.session.save()
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
