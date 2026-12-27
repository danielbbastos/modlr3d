//
//  EditorViewModel+StepEdit.swift
//  modlr3d
//
//  An Extrude, Revolve or Sweep step reopened in its own tool from History,
//  as a loft step is (`beginLoftEdit`): the step's result is taken away, the
//  bodies it touched show as they were before it, and Done writes the tool's
//  values into that step as one undoable edit. It never adds a step.
//

import Foundation
import simd

/// The step a profile tool is editing, and what it resolves against: the
/// history just before the step.
struct HistoryStepEdit {
    var featureID: FeatureID
    /// Holds only bodies made before the step: any other is its own result
    /// or came after it.
    var before: EvalState
    /// Kept as recorded: the tool does not change it.
    var boolean: BooleanIntent
    /// Bodies the step made or changed, and every body built on them: drawn
    /// as they were before the step, or not at all, while it is edited.
    var affected: Set<BodyID>
    /// Bodies the step, or a later one with a body it affects, merged. Gone
    /// from the document, they too are drawn as before the step.
    var absorbed: Set<BodyID>
    /// The sketches it reads, shown even when hidden.
    var sketchIDs: Set<SketchID>
}

nonisolated extension FeatureKind {
    /// The boolean a profile tool's or pattern's step records; nil for other kinds.
    var toolBoolean: BooleanIntent? {
        switch self {
        case let .extrude(_, _, _, _, boolean, _): return boolean
        case let .draftExtrude(_, _, _, _, _, boolean): return boolean
        case let .revolve(_, _, _, _, boolean, _): return boolean
        case let .sweep(_, _, _, boolean, _, _): return boolean
        case let .loft(_, boolean, _): return boolean
        case let .pattern(_, _, _, result): return result
        default: return nil
        }
    }
}

nonisolated extension Expr {
    /// This number after a tool wrote `value`: left as it was, it keeps its
    /// formula (a variable); changed, it is a plain number.
    func setting(_ value: Double) -> Expr {
        abs(value - self.value) < 1e-9 ? self : Expr(value: value)
    }
}

extension EditorViewModel {

    // MARK: Open

    /// The history before step `id`, when it can be opened: live, not
    /// rolled back, and replayable.
    func stepEditBefore(_ id: FeatureID) -> EvalState? {
        // First, so the history replayed below has the sketch as finished.
        if case .sketching = mode { finishSketch() }
        let graph = session.document.features
        guard let node = graph.node(id) else { return nil }
        let rolledBack = graph.index(of: id).map { $0 >= (graph.rollbackIndex ?? .max) } ?? true
        guard !node.suppressed, !rolledBack else { return nil }
        return session.stateBefore(id)
    }

    private func stepEdit(_ id: FeatureID, before: EvalState, boolean: BooleanIntent,
                          sketchIDs: Set<SketchID>) -> HistoryStepEdit {
        let affected = Self.stepAffectedBodies(id, in: session.document.features)
        return HistoryStepEdit(featureID: id, before: before, boolean: boolean, affected: affected,
                               absorbed: Self.stepAbsorbedBodies(id, affected: affected, in: session.document),
                               sketchIDs: sketchIDs)
    }

    /// Whatever is open closes first, so nothing of it carries over.
    func closeForStepEdit() {
        cancelTransientPicks()
        cancelTool()
        selection = []
    }

    /// Open the Extrude tool on an extrude step: its profiles, distance and
    /// sides, with the arrow, preview and options window up.
    @discardableResult
    func beginExtrudeEdit(_ id: FeatureID) -> Bool {
        guard case let .extrude(main, planeRef, distance, symmetric, boolean, extras)? =
                session.document.features.node(id)?.kind else { return false }
        if toolContext?.stepEdit?.featureID == id { return true }
        guard let before = stepEditBefore(id), let plane = before.resolvePlane(planeRef) else { return false }
        var picked: [LoftToolSection] = []
        for ref in [main] + extras {
            guard let resolved = before.resolveProfile(ref) else { return false }
            // The recorded ref, so an untouched pick is written back as it was.
            picked.append(LoftToolSection(
                ref: .profile(ref),
                input: LoftSectionInput(profile: resolved.outer, holes: resolved.holes, plane: plane),
                sketchID: ref.sketchID))
        }
        closeForStepEdit()
        let first = picked[0].input
        var context = ToolContext(profile: first.profile, holes: first.holes, plane: plane,
                                  sketchID: main.sketchID, kind: .extrude(distance: distance.value))
        context.pickedProfiles = picked
        context.extraProfiles = picked.dropFirst().map { ($0.input.profile, $0.input.holes) }
        context.symmetric = symmetric
        context.booleanOverride = Self.booleanOverride(boolean.op)
        context.resultSettled = true
        context.stepEdit = stepEdit(id, before: before, boolean: boolean,
                                    sketchIDs: Set(([main] + extras).map(\.sketchID)))
        rebuildToolPreview(&context)
        toolContext = context
        mode = .extruding
        showToolOptions = true
        return true
    }

    /// Open the Revolve tool on a revolve step: its axis, angle and
    /// elevation, with the ring, preview and options window up.
    @discardableResult
    func beginRevolveEdit(_ id: FeatureID) -> Bool {
        guard case let .revolve(profileRef, planeRef, axisRef, angle, boolean, elevation)? =
                session.document.features.node(id)?.kind else { return false }
        if toolContext?.stepEdit?.featureID == id { return true }
        guard let before = stepEditBefore(id), let plane = before.resolvePlane(planeRef),
              let profile = before.resolveProfile(profileRef), let axis = before.resolveAxis(axisRef),
              ApproximateRevolve.plan(profile: profile.outer, holes: profile.holes,
                                      plane: plane, axis: axis) != nil else { return false }
        closeForStepEdit()
        resetRevolveState()
        var context = ToolContext(profile: profile.outer, holes: profile.holes, plane: plane,
                                  sketchID: profileRef.sketchID,
                                  kind: .revolve(axis: axis, angle: angle.value,
                                                 elevation: elevation?.value ?? 0))
        context.booleanOverride = Self.booleanOverride(boolean.op)
        context.resultSettled = true
        var sketchIDs: Set<SketchID> = [profileRef.sketchID]
        if case let .sketchLine(sid, _) = axisRef.source { sketchIDs.insert(sid) }
        context.stepEdit = stepEdit(id, before: before, boolean: boolean, sketchIDs: sketchIDs)
        rebuildToolPreview(&context)
        if case .sketchLine = axisRef.source { revolveAxisLabel = L("Sketch line") } else { revolveAxisLabel = nil }
        toolContext = context
        mode = .extruding
        showToolOptions = true
        return true
    }

    /// Open the Sweep tool on a sweep step: its path and settings, with the
    /// twist ring, preview and options window up. A helix, or a sweep with
    /// no recorded design, has no tool to open in.
    @discardableResult
    func beginSweepEdit(_ id: FeatureID) -> Bool {
        guard case let .sweep(profileRef, planeRef, _, boolean, helix, design?)? =
                session.document.features.node(id)?.kind, helix == nil else { return false }
        if toolContext?.stepEdit?.featureID == id { return true }
        guard let before = stepEditBefore(id), let plane = before.resolvePlane(planeRef),
              let profile = before.resolveProfile(profileRef) else { return false }
        closeForStepEdit()
        resetSweepState()
        var context = ToolContext(profile: profile.outer, holes: profile.holes, plane: plane,
                                  sketchID: profileRef.sketchID,
                                  kind: .sweep(spine: SweepPathBuilder.polyline(design.path), design: design))
        let path = sweepPathEntities(of: design)
        context.sweepPathEntityIDs = path.map(\.id)
        context.booleanOverride = Self.booleanOverride(boolean.op)
        context.resultSettled = true
        context.stepEdit = stepEdit(id, before: before, boolean: boolean,
                                    sketchIDs: Set(path.map(\.sketchID)).union([profileRef.sketchID]))
        refreshSweepPreview(&context)
        toolContext = context
        mode = .pickingSweepPath
        showToolOptions = true
        return true
    }

    /// The sketch entities a recorded path was picked from, in path order:
    /// those whose pieces all lie on it. A piece no entity matches any more
    /// stays in the path until the path is changed. Where the same line is
    /// drawn twice only one is found, a visible sketch's first: both would
    /// run the path out and back.
    private func sweepPathEntities(of design: SweepDesign) -> [(id: UUID, sketchID: SketchID)] {
        func same(_ a: SweepPathSegment, _ b: SweepPathSegment) -> Bool {
            guard a.shape == b.shape, a.points.count == b.points.count else { return false }
            let close = { (p: [SIMD3<Double>], q: [SIMD3<Double>]) in
                zip(p, q).allSatisfy { simd_distance($0, $1) < 1e-6 }
            }
            // Chained either way round.
            return close(a.points, b.points) || close(a.points, b.points.reversed())
        }
        var found: [(index: Int, id: UUID, sketchID: SketchID)] = []
        var claimed = Set<Int>()
        let sketches = session.document.sketches
        for sketch in sketches.filter({ !$0.isHidden }) + sketches.filter(\.isHidden) {
            for entity in sketch.entities {
                let exact: ExactSplineCurve? = if case .spline = entity {
                    sketch.exactSplineCurve(for: entity.id)
                } else { nil }
                guard let pieces = SweepPathBuilder.segments(of: entity, exact: exact, in: sketch.plane),
                      !pieces.isEmpty else { continue }
                let indices = pieces.compactMap { piece in design.path.firstIndex { same($0, piece) } }
                guard indices.count == pieces.count, let index = indices.min(),
                      claimed.isDisjoint(with: indices) else { continue }
                claimed.formUnion(indices)
                found.append((index, entity.id, sketch.id))
            }
        }
        return found.sorted { $0.index < $1.index }.map { ($0.id, $0.sketchID) }
    }

    // MARK: Taps

    /// A tap while editing an extrude: a profile of its sketch (hidden or
    /// not) joins the picks or leaves them; the last one stays. Anything
    /// else does nothing.
    func toggleStepEditProfile(ray: Ray) {
        guard !isComputingFaceCommit, var context = toolContext, context.stepEdit != nil,
              case .extrude = context.kind, let sketchID = context.sketchID,
              // Only its sketch: another one here, drawn or not, is not in the way.
              let hit = profileHit(ray: ray, includeHidden: true, in: sketchID),
              !hit.profile.sourceEntityIDs.isEmpty else { return }
        let ids = hit.profile.sourceEntityIDs
        if let index = context.pickedProfiles.firstIndex(where: {
            $0.input.profile.sourceEntityIDs == ids && $0.input.profile.contains(hit.profile.interiorPoint)
        }) {
            guard context.pickedProfiles.count > 1 else { return }
            context.pickedProfiles.remove(at: index)
        } else {
            context.pickedProfiles.append(loftToolSection(hit))
        }
        let first = context.pickedProfiles[0]
        context.profile = first.input.profile
        context.holes = first.input.holes
        context.extraProfiles = context.pickedProfiles.dropFirst().map { ($0.input.profile, $0.input.holes) }
        rebuildToolPreview(&context)
        toolContext = context
    }

    // MARK: Commit

    /// Done while editing a step: the tool's values written into that step
    /// as one undoable edit. Refused, with the reason, when the tool could
    /// not build it; the tool then stays open. No change just closes it.
    /// No touch search: the replay decides what the step meets.
    func commitStepEdit() {
        guard var context = toolContext, let edit = context.stepEdit,
              let recorded = session.document.features.node(edit.featureID)?.kind else {
            cancelTool()
            return
        }
        let after: FeatureKind
        switch (context.kind, recorded) {
        case (.loft, .loft):
            commitLoftWhenReady()
            return
        case let (.extrude(distance), .extrude(_, planeRef, oldDistance, _, _, _)):
            guard abs(distance) > 1e-4 else {
                errorMessage = L("An extrude needs a distance other than 0.")
                return
            }
            let refs = context.pickedProfiles.compactMap(\.ref.profileRef)
            guard let main = refs.first else {
                errorMessage = L("Tap a profile")
                return
            }
            after = .extrude(profile: main, plane: planeRef, distance: oldDistance.setting(distance),
                             symmetric: context.symmetric, boolean: edit.boolean,
                             extraProfiles: Array(refs.dropFirst()))
        case let (.revolve(axis, angle, elevation),
                  .revolve(profileRef, planeRef, axisRef, oldAngle, _, oldElevation)):
            guard !isComputingRevolveCommit, !isDraggingRevolve else { return }
            refreshRevolvePreview(&context)
            toolContext = context
            if let reason = revolveInvalidReason {
                errorMessage = reason
                return
            }
            guard abs(angle) > 1e-6 else {
                errorMessage = RevolveValidity.message(.zeroAngle)
                return
            }
            // The recorded axis (a sketch line follows its sketch) unless
            // another one was picked.
            let sameAxis = edit.before.resolveAxis(axisRef) == axis
            let lift: Expr?
            if let oldElevation {
                lift = oldElevation.setting(elevation)
            } else {
                lift = elevation == 0 ? nil : Expr(value: elevation)
            }
            after = .revolve(profile: profileRef, plane: planeRef,
                             axis: sameAxis ? axisRef : AxisRef(source: .explicit(axis)),
                             angle: oldAngle.setting(angle), boolean: edit.boolean, elevation: lift)
        case let (.sweep(_, design), .sweep(profileRef, planeRef, _, _, _, oldDesign)):
            guard !isComputingSweepCommit, !isDraggingSweepTwist else { return }
            guard !design.path.isEmpty else {
                showNotice(SweepLayout.Problem.noPath.message)
                return
            }
            refreshSweepPreview(&context)
            toolContext = context
            if let reason = sweepInvalidReason {
                errorMessage = reason
                return
            }
            var written = design
            if let oldDesign {
                written.twist = oldDesign.twist.setting(design.twist.value)
                written.scale = oldDesign.scale.setting(design.scale.value)
            }
            // The spine a fresh Sweep records for this design.
            after = .sweep(profile: profileRef, plane: planeRef,
                           spine: SweepPathBuilder.polyline(written.path).map { PointWrapper($0) },
                           boolean: edit.boolean, helix: nil, design: written)
        default:
            // The tool no longer matches the step: nothing to write.
            cancelTool()
            return
        }
        let changed = !Self.sameKind(after, recorded)
        // Only the kernel knows whether some values build: a Done before its
        // answer waits for it, and comes back here.
        if changed, revolveCommitWaits(context) || sweepCommitWaits(context) { return }
        cancelTool()
        guard changed else { return }
        prepareForHistoryChange()
        session.editFeature(edit.featureID, to: after) { [weak self] in
            self?.session.save()
        }
    }

    /// Whether two kinds would build the same: their encodings match.
    nonisolated static func sameKind(_ a: FeatureKind, _ b: FeatureKind) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let x = try? encoder.encode(a), let y = try? encoder.encode(b) else { return false }
        return x == y
    }
}
