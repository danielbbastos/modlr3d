//
//  EditorViewModel+PathPattern.swift
//  modlr3d
//
//  Pattern – Along Path on bodies: one or more sources copied along a single
//  connected chain of sketch curves and/or solid edges (open or closed), with
//  a straight initial-tangent arrow in Spacing mode, on-canvas badges for
//  Distance Type, Distance and Quantity, Uniform or Follow Path orientation,
//  Reverse Direction, and optional boolean Result. The values and rules live
//  in `PathPatternState`; this file opens the tool, previews it, routes taps
//  and drags to it, and writes the result (a new step, or the reopened step
//  edited in place).
//

import Foundation
import simd
import Euclid

/// An arrow drag along Pattern – Along Path's initial tangent.
struct PathPatternDrag: Equatable {
    var startSpacing: Double
    var anchor: Float?
    var origin: SIMD3<Double>
    var axis: SIMD3<Double>
}

/// A path pattern badge value being typed: spacing distance or quantity.
enum PathPatternField: Equatable {
    case spacing
    case quantity
}

extension EditorViewModel {

    // MARK: State

    var pathPattern: PathPatternState? {
        get { patternState?.path }
        set { patternState?.path = newValue }
    }

    var isPathPatternOpen: Bool {
        if case .patterning = mode, patternState?.path != nil { return true }
        return false
    }

    /// A source as the tool copies it: a reopened step's as before it,
    /// else the document's.
    func pathPatternBody(_ id: BodyID) -> Body? {
        patternState?.pathBefore[id] ?? session.document.body(with: id)
    }

    /// A source's name as the document has it now.
    func pathPatternBodyName(_ id: BodyID) -> String {
        session.document.body(with: id)?.name ?? pathPatternBody(id)?.name ?? L("Body")
    }

    /// Combined world bounds centre of the sources (arrow origin and Follow
    /// Path pivot).
    var pathPatternSourcesCentre: SIMD3<Double>? {
        guard let state = pathPattern else { return nil }
        let bodies = state.sources.compactMap(pathPatternBody)
        guard !bodies.isEmpty else { return nil }
        return PatternBuild.worldCenter(of: bodies)
    }

    // MARK: Open

    /// Pattern – Along Path on the selected bodies: Spacing 0 mm, 1×, Uniform,
    /// ready to pick curves or edges. The camera stays put.
    func beginPathPattern() {
        let bodies = session.document.bodies.filter { selection.contains($0.id) }
        guard !bodies.isEmpty else { return }
        cancelTool()
        let centre = PatternBuild.worldCenter(of: bodies)
        var state = PatternState()
        state.kind = .alongPath
        state.bodyID = bodies[0].id
        let path = PathPatternState.opening(sources: bodies.map(\.id), center: centre)
        state.path = path
        state.pathOpened = path
        patternState = state
        mode = .patterning
    }

    /// An along-path step reopened from History: filled from what it recorded.
    func beginPathPatternStepEdit(_ id: FeatureID, refs: [BodyRef], spec: PatternSpec,
                                  result: BooleanIntent? = nil, before: EvalState) -> Bool {
        var bodies: [BodyID: Body] = [:]
        for ref in refs + (result?.resolvedTargets ?? []) {
            guard let body = before.bodies[ref.bodyID] else { return false }
            bodies[ref.bodyID] = body
        }
        guard let first = refs.first, let source = bodies[first.bodyID] else { return false }
        let sourceBodies = refs.compactMap { bodies[$0.bodyID] }
        let centre = PatternBuild.worldCenter(of: sourceBodies)
        closeForStepEdit()
        var state = PatternState()
        state.kind = .alongPath
        state.bodyID = first.bodyID
        let path = PathPatternState.from(spec: spec, sources: refs.map(\.bodyID), result: result, center: centre)
        state.path = path
        state.pathOpened = path
        state.pathBefore = bodies
        bodyStepEdit = BodyStepEdit(
            edit: bodyHistoryStepEdit(id, before: before,
                                      operands: (refs + (result?.resolvedTargets ?? [])).map(\.bodyID)),
            body: first,
            source: source,
            kind: .pattern(PatternStepState(axis: .x, constructionAxisID: nil, degrees: 0)))
        patternState = state
        mode = .patterning
        showToolOptions = true
        return true
    }

    // MARK: Preview

    /// Picked path highlight, copies, and landed boolean result.
    func appendPathPatternGhosts(to scene: inout ViewportScene) {
        guard let state = pathPattern else { return }

        // Highlight every picked curve/edge in orange (or red-orange when
        // the chain has gaps or branches).
        let pathColor: SIMD4<Float> = state.pathInvalid
            ? SIMD4(1.0, 0.30, 0.22, 1.0)
            : SIMD4(1.0, 0.58, 0.0, 1.0)
        var highlightSegments: [SIMD3<Float>] = []
        for piece in state.pathPieces {
            let pts = piece.displayPolyline
            guard pts.count >= 2 else { continue }
            for i in 1..<pts.count {
                highlightSegments.append(SIMD3<Float>(pts[i - 1]))
                highlightSegments.append(SIMD3<Float>(pts[i]))
            }
        }
        if !highlightSegments.isEmpty {
            scene.sketchLines.append(SketchLineBatch(segments: highlightSegments, color: pathColor, onTop: true))
        }

        let landed = currentLinearResult
        for (index, body) in (landed?.bodies ?? []).enumerated() {
            let source = session.document.body(with: body.id) ?? pathPatternBody(body.id)
            scene.bodies.append(BodyDrawable(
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
        guard state.hasValidPath else { return }
        switch state.op {
        case .newBody:
            scene.bodies += pathPatternCopyDrawables(state)
        case .union:
            if landed?.bodies == nil { scene.bodies += pathPatternCopyDrawables(state) }
        case .subtract, .intersect:
            scene.bodies += pathPatternCopyDrawables(state, tint: Self.booleanSecondaryTint)
            guard state.op == .intersect, landed?.bodies != nil else { break }
            for body in state.sources.filter(state.targets.contains).compactMap(pathPatternBody) {
                scene.bodies.append(linearPatternDrawable(body, at: body.transform, tint: Self.booleanPrimaryTint))
            }
        }
    }

    private func pathPatternCopyDrawables(_ state: PathPatternState,
                                          tint: SIMD4<Float>? = nil) -> [BodyDrawable] {
        guard state.hasValidPath, state.count > 1,
              state.distanceType == .total || state.spacing > 1e-9 else { return [] }
        let sourceBodies = state.sources.compactMap(pathPatternBody)
        let refPoint = PatternBuild.worldCenter(of: sourceBodies)
        let transforms = PatternKit.transforms(for: state.spec, referencePoint: refPoint).dropFirst()
        return sourceBodies.flatMap { body in
            transforms.map {
                linearPatternDrawable(body, at: Self.composedPatternTransform($0, base: body.transform), tint: tint)
            }
        }
    }

    /// The targets, once the result that stands in for them has landed.
    var pathPatternHiddenBodyIDs: Set<BodyID> {
        guard isPathPatternOpen, let state = pathPattern, state.hasResult,
              let landed = currentLinearResult, landed.bodies != nil else { return [] }
        return Set(state.targets).subtracting(landed.kept)
    }

    // MARK: Taps

    /// Routes taps according to `state.pickMode`:
    /// - `.path`: toggles sketch curves or body edges; empty space applies when ready.
    /// - `.bodies` / `.targets`: toggles source or target bodies; empty space applies when ready.
    func handlePathPatternTap(ray: Ray) {
        guard var state = pathPattern else { return }
        patternState?.pathEditing = nil
        if state.pickMode == .path {
            if let piece = pathPatternCurveHit(ray: ray) {
                state.togglePathPiece(piece)
                pathPattern = state
                return
            }
            let pickScene = state.hasResult ? pathPatternPickScene(state) : scene
            if HitTester.previewIsNearest(ray: ray, in: pickScene) { return }
            if HitTester.pickBody(ray: ray, in: pickScene) != nil { return }
            if canApplyPathPattern { commitPattern() }
            return
        }
        let pickScene = state.hasResult ? pathPatternPickScene(state) : scene
        if HitTester.previewIsNearest(ray: ray, in: pickScene) { return }
        guard let hit = HitTester.pickBody(ray: ray, in: pickScene) else {
            if canApplyPathPattern { commitPattern() }
            return
        }
        let id = hit.bodyID
        if !state.sources.contains(id), !state.targets.contains(id) || !state.hasResult {
            if let refusal = linearPatternEditRefusal(id) {
                errorMessage = refusal
                return
            }
            if let step = bodyStepEdit, let before = step.edit.before.bodies[id] {
                patternState?.pathBefore[id] = before
            }
        }
        state.tapBody(id)
        let bodies = state.sources.compactMap(pathPatternBody)
        if !bodies.isEmpty {
            state.sourcesCenter = PatternBuild.worldCenter(of: bodies)
        }
        pathPattern = state
    }

    /// Picks the nearest visible sketch curve or body edge and converts it
    /// into an exact `PathPatternPiece`.
    private func pathPatternCurveHit(ray: Ray) -> PathPatternPiece? {
        guard let hit = constructionLineHit(
            .curve, ray: ray, tolerance: constructionPickTolerance,
            includeWorldAxes: false, hidden: .visibleFirst
        ) else { return nil }
        switch hit.source {
        case let .sketchEntity(sketchID, entityID, side):
            guard let sketch = session.document.sketches.first(where: { $0.id == sketchID }),
                  let entity = sketch.entities.first(where: { $0.id == entityID }) else { return nil }
            let exact: ExactSplineCurve? = if case .spline = entity { sketch.exactSplineCurve(for: entityID) } else { nil }
            guard let segments = PathPatternChain.segments(of: entity, exact: exact, side: side, in: sketch.plane) else {
                return nil
            }
            let planeNormalLen = simd_length(sketch.plane.normal)
            let planeNormal = planeNormalLen > 1e-12 ? sketch.plane.normal / planeNormalLen : nil
            return PathPatternPiece(
                source: .sketchEntity(sketchID, entity: entityID, side: side),
                label: PathPatternChain.label(for: entity),
                segments: segments,
                displayPolyline: PathPatternChain.displayPolyline(of: segments),
                planeNormal: planeNormal)
        case let .bodyEdge(bodyID, points, _):
            guard let segments = PathPatternChain.segments(fromBodyEdge: points) else { return nil }
            return PathPatternPiece(
                source: .bodyEdge(bodyID, points: points),
                label: L("Edge"),
                segments: segments,
                displayPolyline: PathPatternChain.displayPolyline(of: segments))
        default:
            return nil
        }
    }

    private func pathPatternPickScene(_ state: PathPatternState) -> ViewportScene {
        let picked = state.sources + state.targets.filter { !state.sources.contains($0) }
        let own = Set(picked).union(linearGhostIDs.values)
        var picks = ViewportScene()
        picks.bodies = scene.bodies.filter { !own.contains($0.id) && $0.isPickable && !$0.isTranslucent }
        for body in picked.compactMap(pathPatternBody) {
            picks.bodies.append(BodyDrawable(id: body.id, renderMesh: body.render, edges: nil,
                                             meshRevision: body.meshRevision,
                                             modelMatrix: body.transform.matrixFloat, baseColor: .zero))
        }
        picks.bodies += pathPatternCopyDrawables(state)
        return picks
    }

    /// The Result choice. Leaving New Body fills the targets with shown bodies
    /// the originals touch.
    func setPathPatternResult(_ op: BooleanIntent.Op) {
        guard var state = pathPattern, op != state.op else { return }
        var touching: [BodyID] = []
        if state.op == .newBody, state.targets.isEmpty,
           let box = Self.combinedBounds(state.sources.compactMap(pathPatternBody)) {
            let bounds = Euclid.Bounds(min: Vector(box.min.x, box.min.y, box.min.z),
                                       max: Vector(box.max.x, box.max.y, box.max.z))
            touching = sceneBodies.filter { body in
                !body.isHidden && (isolatedBodyIDs?.contains(body.id) ?? true)
                    && !state.sources.contains(body.id) && linearPatternEditRefusal(body.id) == nil
                    && Self.worldBounds(of: body).intersects(bounds)
            }.map(\.id)
            if let step = bodyStepEdit {
                for id in touching { patternState?.pathBefore[id] = step.edit.before.bodies[id] }
            }
        }
        state.setOp(op, touching: touching)
        pathPattern = state
    }

    func setPathPatternPickMode(_ mode: PathPatternState.PickMode) {
        pathPattern?.pickMode = mode
    }

    func removePathPatternTarget(_ id: BodyID) {
        pathPattern?.targets.removeAll { $0 == id }
    }

    func removePathPatternPiece(at index: Int) {
        pathPattern?.removePathPiece(at: index)
    }

    func clearPathPatternPath() {
        pathPattern?.clearPath()
    }

    func prunePathPattern(live: Set<BodyID>) {
        guard var state = pathPattern else { return }
        let before = patternState?.pathBefore ?? [:]
        state.keepSources { live.contains($0) || before[$0] != nil }
        if state.sources.isEmpty {
            cancelPattern()
        } else {
            let bodies = state.sources.compactMap(pathPatternBody)
            if !bodies.isEmpty {
                state.sourcesCenter = PatternBuild.worldCenter(of: bodies)
            }
            if state != pathPattern {
                pathPattern = state
            } else {
                syncLinearPatternResult()
            }
        }
    }

    // MARK: Arrow & Drag

    /// The Spacing drag arrow in world space.
    struct PathPatternArrow: Equatable {
        var origin: SIMD3<Double>
        var centre: SIMD3<Double>
        var direction: SIMD3<Double>
        var planeNormal: SIMD3<Double>?
        var isUsed: Bool
    }

    private static func pathPatternArrowLayout(unit: Double) -> (rest: Double, margin: Double) {
        (Double(GizmoScreenLayout.armLocal) * unit, Double(GizmoSlab.arrowLength) * unit * 0.75)
    }

    /// The Spacing drag arrow when a valid path is active in Spacing mode:
    /// anchored at the first point of the path, lying on the path's plane and
    /// pointing along the tangent at that first point.
    func pathPatternArrow(unit: Double) -> PathPatternArrow? {
        guard let state = pathPattern, state.hasValidPath,
              state.distanceType == .spacing,
              let origin = state.pathStartPoint,
              let dir = state.initialTangent, unit > 0 else { return nil }
        let (rest, margin) = Self.pathPatternArrowLayout(unit: unit)
        let offset = state.arrowOffset(rest: rest, margin: margin)
        return PathPatternArrow(
            origin: origin,
            centre: origin + dir * offset,
            direction: dir,
            planeNormal: state.pathPlaneNormal,
            isUsed: state.count > 1 && state.spacing > 1e-9)
    }

    /// Anchor point and direction for on-canvas badges in Total mode (no drag arrow).
    func pathPatternTotalBadgeAnchor(unit: Double) -> (origin: SIMD3<Double>, point: SIMD3<Double>, direction: SIMD3<Double>)? {
        guard let state = pathPattern, state.hasValidPath,
              state.distanceType == .total,
              let origin = state.pathStartPoint,
              let dir = state.initialTangent, unit > 0 else { return nil }
        let offset = Double(GizmoScreenLayout.armLocal) * unit * 0.45
        return (origin, origin + dir * offset, dir)
    }

    func beginPathPatternDrag(ray: Ray, unit: Double) -> Bool {
        guard var state = pathPattern, state.hasValidPath,
              state.distanceType == .spacing,
              let origin = state.pathStartPoint,
              let axis = state.initialTangent, unit > 0 else { return false }
        patternState?.pathEditing = nil
        let layout = Self.pathPatternArrowLayout(unit: unit)
        state.beginDrag(resting: max(0, gridSnappedLength(layout.rest - layout.margin)))
        patternState?.pathDrag = PathPatternDrag(
            startSpacing: state.spacing,
            anchor: Self.pullDragAnchor(origin: origin, direction: axis, ray: ray),
            origin: origin,
            axis: axis)
        pathPattern = state
        return true
    }

    func updatePathPatternDrag(ray: Ray, screenAlong: Double) {
        guard let drag = patternState?.pathDrag,
              let raw = Self.pullDragValue(start: drag.startSpacing, anchor: drag.anchor, origin: drag.origin,
                                           direction: drag.axis, ray: ray, screenDeltaWorld: screenAlong)
        else { return }
        let value = max(0, gridSnappedLength(raw))
        guard value != pathPattern?.spacing else { return }
        pathPattern?.setSpacing(value)
    }

    func endPathPatternDrag() {
        patternState?.pathDrag = nil
    }

    var isDraggingPathPattern: Bool { patternState?.pathDrag != nil }

    // MARK: Values (badges and options)

    func setPathPatternSpacing(_ mm: Double) { pathPattern?.setSpacing(mm) }
    func setPathPatternCount(_ n: Int) { pathPattern?.setCount(n) }
    func setPathPatternDistanceType(_ type: PatternDirection.DistanceType) {
        pathPattern?.setDistanceType(type)
    }
    func setPathPatternRotateInstances(_ followPath: Bool) {
        pathPattern?.setRotateInstances(followPath)
    }
    func setPathPatternReverseDirection(_ reversed: Bool) {
        pathPattern?.setReverseDirection(reversed)
    }

    func stepPathPatternSpacing(up: Bool) {
        guard let spacing = pathPattern?.spacing else { return }
        let step = max(dragStepMM, 1e-6)
        pathPattern?.setSpacing(max(0, GridScale.snap(spacing + (up ? step : -step), step: step)))
    }

    func stepPathPatternCount(up: Bool) {
        guard let count = pathPattern?.count else { return }
        pathPattern?.setCount(count + (up ? 1 : -1))
    }

    func beginPathPatternFieldEdit(_ field: PathPatternField) {
        patternState?.pathEditing = field
    }

    func commitPathPatternField(_ text: String) {
        guard let field = patternState?.pathEditing else { return }
        patternState?.pathEditing = nil
        guard let typed = ExpressionEvaluator.evaluate(text), typed.isFinite else {
            errorMessage = L("Couldn't read \"\(text)\" as a number.")
            return
        }
        switch field {
        case .spacing:
            setPathPatternSpacing(AppSettings.shared.unit.mm(fromDisplay: typed))
        case .quantity:
            setPathPatternCount(PatternKit.quantity(typed))
        }
    }

    // MARK: Status

    var canApplyPathPattern: Bool {
        guard let state = pathPattern, state.canApply else { return false }
        guard state.hasResult else { return true }
        if let result = currentLinearResult { return result.bodies != nil }
        return linearResultToken != nil
    }

    var pathPatternResultStatus: BodyToolText.Status? {
        guard let state = pathPattern, state.hasResult, state.canApply else { return nil }
        guard let landed = currentLinearResult else {
            return state.op == .union && linearResultToken != nil
                ? BodyToolText.Status(text: L("Computing…"), isFailure: false) : nil
        }
        if let failure = landed.failure { return BodyToolText.Status(text: failure, isFailure: true) }
        return PathPatternText.status(.ready(bodies: (landed.bodies?.count ?? 0) + landed.kept.count))
    }

    var pathPatternStatus: BodyToolText.Status? {
        guard let state = pathPattern else { return nil }
        if let status = pathPatternResultStatus { return status }
        return state.op == .union && state.canApply ? nil : PathPatternText.status(state.status)
    }

    // MARK: Commit

    func commitPathPattern() {
        guard let state = pathPattern, state.canApply else { return }
        if state.hasResult {
            guard let landed = currentLinearResult else {
                if linearResultToken != nil { isComputingLinearPattern = true }
                return
            }
            guard let bodies = landed.bodies else { return }
            if bodyStepEdit == nil {
                commitBodyPatternResult(sources: state.sources, targets: state.targets, spec: state.spec,
                                        result: state.result, landed: landed, bodies: bodies)
                return
            }
        }
        if bodyStepEdit != nil {
            commitPathPatternStepEdit(state)
            return
        }
        let sourceBodies = state.sources.compactMap { session.document.body(with: $0) }
        let refPoint = PatternBuild.worldCenter(of: sourceBodies)
        let transforms = PatternKit.transforms(for: state.spec, referencePoint: refPoint).dropFirst()
        let (owned, _) = LinearPatternState.partition(state.sources) { featureNode(owning: $0) != nil }
        var document = session.document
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
                copy.brep = body.brep
                document.bodies.append(copy)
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

    private func commitPathPatternStepEdit(_ applied: PathPatternState) {
        guard let step = bodyStepEdit,
              case let .pattern(body, _, extras, recordedResult)? =
                session.document.features.node(step.edit.featureID)?.kind
        else {
            cancelPattern()
            return
        }
        let id = step.edit.featureID
        let opened = patternState?.pathOpened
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
            $0.sources == state.sources && $0.resolvedPath == state.resolvedPath
                && $0.distanceType == state.distanceType && $0.spacing == state.spacing
                && $0.count == state.count && $0.rotateInstances == state.rotateInstances
                && $0.reverseDirection == state.reverseDirection
                && $0.op == state.op && (state.op == .newBody || $0.targets == state.targets)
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
