//
//  EditorViewModel+LoftHistory.swift
//  modlr3d
//
//  A loft step edited from History: its settings from the row, or the whole
//  step in the Loft tool (a tap on the row), applied on Done as one edit. A
//  loft recorded before it had settings (`design == nil`) stays exactly as
//  it was until the first such edit, which turns it into a designed loft.
//

import Foundation
import simd

extension EditorViewModel {

    // MARK: Settings

    /// A loft's design, or the one an old loft gets on its first edit.
    static func loftDesign(sections: [ProfileRef], design: LoftDesign?) -> LoftDesign {
        design ?? LoftDesign(sections: sections.map { .profile($0) })
    }

    static func loftOptions(_ design: LoftDesign) -> [FeatureOption] {
        let titles = LoftContinuity.allCases.map(\.title)
        return [
            FeatureOption(key: .loftPeriodic, label: L("Periodic Loft"), value: .toggle(design.periodic)),
            FeatureOption(key: .loftStartContinuity, label: L("Start Continuity"),
                          value: .choice(selected: design.start.continuity.title, choices: titles)),
            FeatureOption(key: .loftEndContinuity, label: L("End Continuity"),
                          value: .choice(selected: design.end.continuity.title, choices: titles)),
        ]
    }

    /// A magnitude does nothing at G0, so it is shown only past it.
    static func loftScalars(_ design: LoftDesign) -> [FeatureScalar] {
        var out: [FeatureScalar] = []
        if design.start.continuity != .positional {
            out.append(FeatureScalar(key: .loftStartMagnitude, label: L("Start Magnitude"), unit: "×",
                                     value: design.start.magnitude.value))
        }
        if design.end.continuity != .positional {
            out.append(FeatureScalar(key: .loftEndMagnitude, label: L("End Magnitude"), unit: "×",
                                     value: design.end.magnitude.value))
        }
        return out
    }

    /// Change a loft's settings as one undoable edit; nothing happens when
    /// they end up the same.
    func editLoftDesign(_ id: FeatureID, _ change: (inout LoftDesign) -> Void) {
        guard case let .loft(sections, boolean, recorded)? = session.document.features.node(id)?.kind else { return }
        let before = Self.loftDesign(sections: sections, design: recorded)
        var after = before
        change(&after)
        guard after != before else { return }
        if after.periodic, after.sections.count < 3 {
            errorMessage = LoftLayout.Problem.periodicNeedsThree.message
            return
        }
        prepareForHistoryChange()
        session.editFeature(id, to: .designedLoft(after, boolean: boolean)) { [weak self] in
            self?.session.save()
        }
    }

    func setLoftMagnitude(_ id: FeatureID, _ side: LoftEndSide, _ value: Double) {
        guard value.isFinite else { return }
        let clamped = Expr(value: min(max(value, LoftDesign.minMagnitude), LoftDesign.maxMagnitude))
        editLoftDesign(id) {
            if side == .start { $0.start.magnitude = clamped } else { $0.end.magnitude = clamped }
        }
    }

    func setLoftContinuity(_ id: FeatureID, _ side: LoftEndSide, title: String) {
        guard let picked = LoftContinuity.allCases.first(where: { $0.title == title }) else { return }
        editLoftDesign(id) {
            if side == .start { $0.start.continuity = picked } else { $0.end.continuity = picked }
        }
    }

    // MARK: Edit in the tool

    static var loftCycleNotice: String {
        L("A loft can't use a face of its own result or of anything made after it.")
    }

    /// A History row's tap: the row stays selected, and a step that
    /// `reopensInTool` opens in its tool with its options window; anything
    /// else (and a skipped or rolled-back step) selects its bodies. A tool
    /// still open on another step closes first with nothing changed; one open
    /// on this step stays as it is. The one place a kind is routed to its tool.
    func selectHistoryRow(_ id: FeatureID) {
        // First, whatever the kind: the sketch is left as its own exit does,
        // and what opens below reads it finished.
        if case .sketching = mode { finishSketch() }
        let graph = session.document.features
        guard let node = graph.node(id) else { return }
        historySelection = id
        historyToolRefused = nil
        // Open already: what was changed in its tool and not applied stays.
        if openStepID == id {
            historyOpenedBodyTool = activeBodyTool
            if toolHasOptions { showToolOptions = true }
            return
        }
        // A change still being rebuilt is not in the step yet: opened now, the
        // tool would show the old values and Done would write them back.
        if session.isRebuildPending {
            closeToolsAndSelectFeature(id)
            openHistoryRowOnceRebuilt(id)
            return
        }
        let rolledBack = graph.index(of: id).map { $0 >= (graph.rollbackIndex ?? .max) } ?? true
        guard !node.suppressed, !rolledBack, Self.reopensInTool(node.kind) else {
            closeToolsAndSelectFeature(id)
            return
        }
        // Each begin… closes whatever pick or tool is open first
        // (`cancelTransientPicks` + `cancelTool`), so no edit state of the
        // previous step survives into this one.
        let opened: Bool
        switch node.kind {
        case .loft: opened = beginLoftEdit(id)
        case .extrude: opened = beginExtrudeEdit(id)
        case .revolve: opened = beginRevolveEdit(id)
        case .sweep: opened = beginSweepEdit(id)
        case .fillet, .chamfer: opened = beginBlendEdit(id)
        case .shell: opened = beginShellEdit(id)
        case .deleteFace: opened = beginDeleteFaceEdit(id)
        case .boolean: opened = beginBooleanEdit(id)
        case .transform: opened = beginMoveStepEdit(id)
        case .mirror: opened = beginMirrorStepEdit(id)
        case .pattern: opened = beginPatternStepEdit(id)
        case .offsetFace, .blendRadius: opened = beginOffsetFaceEdit(id)
        case .translate: opened = beginTranslateStepEdit(id)
        case .rotateAroundAxis: opened = beginRotateAroundAxisStepEdit(id)
        default: opened = false
        }
        guard opened else {
            historyToolRefused = id
            closeToolsAndSelectFeature(id)
            return
        }
        historyOpenedBodyTool = activeBodyTool
        if toolHasOptions { showToolOptions = true }
    }

    /// Finish a row's tap when nothing is being rebuilt any more, unless the
    /// person went on to something else meanwhile.
    private func openHistoryRowOnceRebuilt(_ id: FeatureID) {
        let mode = self.mode, selection = self.selection
        Task { [weak self, session] in
            await session.rebuildsSettled()
            guard let self, !self.isClosing, self.historySelection == id, self.toolContext == nil,
                  self.mode == mode, self.selection == selection else { return }
            self.selectHistoryRow(id)
        }
    }

    /// Whether the options window stays open as the armed body tool
    /// changes: yes while a step is edited in a profile tool, and once for
    /// the body tool a History row just opened. A switch by hand, Apply or
    /// Cancel closes it.
    func bodyToolChangeKeepsOptions() -> Bool {
        defer { historyOpenedBodyTool = nil }
        if toolOutline?.editsStep == true { return true }
        return historyOpenedBodyTool != nil && historyOpenedBodyTool == activeBodyTool
    }

    /// The tap's fallback: whatever another row opened closes unchanged,
    /// then the step's bodies are selected.
    private func closeToolsAndSelectFeature(_ id: FeatureID) {
        cancelTransientPicks()
        cancelTool()
        selectFeature(id)
    }

    /// Open the Loft tool on a loft step: its sections, settings, handles and
    /// preview, with the options window open. Done applies it as one edit.
    /// A suppressed or rolled-back step, or one whose input can't be
    /// replayed, is only selected.
    @discardableResult
    func beginLoftEdit(_ id: FeatureID) -> Bool {
        guard let node = session.document.features.node(id),
              case let .loft(sections, boolean, recorded) = node.kind else { return false }
        if toolContext?.stepEdit?.featureID == id { return true }
        // First, so the history replayed below has the sketch as finished.
        if case .sketching = mode { finishSketch() }
        let graph = session.document.features
        let rolledBack = graph.index(of: id).map { $0 >= (graph.rollbackIndex ?? .max) } ?? true
        guard !node.suppressed, !rolledBack, let before = session.stateBefore(id) else {
            selectFeature(id)
            return false
        }
        var design = Self.loftDesign(sections: sections, design: recorded)
        var picked: [LoftToolSection] = []
        var lost = 0
        for ref in design.sections {
            guard case let .section(input) = FeatureGraph.resolveLoftSection(ref, in: before) else {
                lost += 1
                continue
            }
            switch ref {
            case let .profile(profile):
                picked.append(LoftToolSection(ref: ref, input: input, sketchID: profile.sketchID))
            case let .face(face):
                let triangles = before.bodies[face.body.bodyID].flatMap { body in
                    before.naming.resolve(face, in: body, table: before.faceTables[body.id])?.planar?.triangles
                } ?? []
                picked.append(LoftToolSection(ref: ref, input: input, bodyID: face.body.bodyID,
                                              faceTriangles: Set(triangles)))
            }
        }
        if lost > 0 {
            design.sections = picked.map(\.ref)
            if picked.count < 3 { design.periodic = false }
        }
        cancelTransientPicks()
        cancelTool()
        selection = []
        let first = picked.first?.input
        var context = ToolContext(
            profile: first?.profile ?? Profile(loop: [], kind: .polygonal, sourceEntityIDs: []),
            holes: first?.holes ?? [], plane: first?.plane ?? .offsetGround(z: 0), sketchID: nil,
            kind: .loft(design: design))
        context.loftSections = picked
        context.booleanOverride = Self.booleanOverride(boolean.op)
        context.resultSettled = true
        let affected = Self.stepAffectedBodies(id, in: graph)
        context.stepEdit = HistoryStepEdit(
            featureID: id, before: before, boolean: boolean, affected: affected,
            absorbed: Self.stepAbsorbedBodies(id, affected: affected, in: session.document),
            sketchIDs: Set(Self.loftDesign(sections: sections, design: recorded).sections.compactMap {
                $0.profileRef?.sketchID
            }))
        refreshLoftPreview(&context)
        toolContext = context
        mode = .pickingLoftProfiles
        showToolOptions = true
        if lost > 0 { showNotice(L("Some sections no longer exist. Tap profiles or faces to replace them.")) }
        return true
    }

    /// The recorded step now open in its tool.
    var openStepID: FeatureID? {
        if let id = toolContext?.stepEdit?.featureID { return id }
        if let id = bodyStepEdit?.edit.featureID { return id }
        switch activeBodyTool {
        case .fillet, .chamfer: return blendEditingFeature
        case .shell: return shellEditingFeature
        case .deleteFace: return deleteFaceEditingFeature
        default: return armedBooleanTool == nil ? nil : booleanEditingFeature
        }
    }

    static func booleanOverride(_ op: BooleanIntent.Op) -> BooleanOverride {
        switch op {
        case .newBody: return .newBody
        case .union: return .union
        case .subtract: return .subtract
        case .intersect: return .intersect
        }
    }

    /// What step `id` made or changed (its boolean's targets included, and
    /// `seeds`: a transform's operand, which keeps its id), and every body
    /// later steps built on those.
    nonisolated static func stepAffectedBodies(_ id: FeatureID, in graph: FeatureGraph,
                                               seeds: Set<BodyID> = []) -> Set<BodyID> {
        guard let index = graph.index(of: id) else { return [] }
        let node = graph.nodes[index]
        // A pattern's Union can turn out to change any body it reads, listed
        // in its outputs or not.
        func changed(by node: FeatureNode) -> Set<BodyID> {
            Set(node.outputBodyIDs).union(PatternBuild.unionInputs(node.kind) ?? [])
        }
        var affected = changed(by: node).union(seeds)
        if let boolean = node.kind.toolBoolean {
            affected.formUnion(boolean.resolvedTargets.map(\.bodyID))
        }
        for later in graph.nodes[(index + 1)...] where !later.suppressed {
            if !affected.isDisjoint(with: later.consumedBodyIDs) { affected.formUnion(changed(by: later)) }
        }
        return affected
    }

    /// The bodies gone from `document` that step `id` read, or a later step
    /// working on one it affects merged, with those merged into them before. Not
    /// what a later step only cut with or deleted beside it.
    nonisolated static func stepAbsorbedBodies(_ id: FeatureID, affected: Set<BodyID>,
                                               in document: DesignDocument) -> Set<BodyID> {
        let live = Set(document.bodies.map(\.id)), graph = document.features
        guard let index = graph.index(of: id) else { return [] }
        var absorbed = affected.union(graph.nodes[index].consumedBodyIDs).subtracting(live)
        // Last first: a body found gone leads to what was merged into it.
        let active = graph.nodes.prefix(graph.rollbackIndex ?? graph.nodes.count)
        for later in active.dropFirst(index + 1).reversed() where !later.suppressed {
            var merged = later.consumedBodyIDs, results = later.outputBodyIDs
            switch later.kind {
            case .deleteBody: continue
            case let .boolean(kind, target, _, design):
                // Kept originals were not merged away by this step.
                if design?.keepTargets == true { continue }
                let targets = ([target] + (design?.extraTargets ?? [])).map(\.bodyID)
                results += targets
                if kind != .union { merged = targets }
            case let .pattern(_, _, _, result?) where result.op != .newBody:
                let targets = result.resolvedTargets.map(\.bodyID)
                results += targets
                if result.op != .union { merged = targets }
            default: break
            }
            guard !affected.isDisjoint(with: later.consumedBodyIDs) || !absorbed.isDisjoint(with: results)
            else { continue }
            absorbed.formUnion(Set(merged).subtracting(live))
        }
        return absorbed
    }

    /// The bodies the scene draws: while a step is edited in its tool, the
    /// ones it affects as they were before it (or not at all), so its own
    /// result never covers the preview, with those used up since then.
    var sceneBodies: [Body] {
        guard let edit = activeStepEdit else { return session.document.bodies }
        let live = session.document.bodies
        let shownAgain = edit.before.order.filter { id in
            edit.absorbed.contains(id) && !live.contains { $0.id == id }
        }
        var bodies = live.compactMap { body in
            guard edit.affected.contains(body.id), var shown = edit.before.bodies[body.id] else {
                return edit.affected.contains(body.id) ? nil : body
            }
            // Its look, not its face paint: that is laid on the mesh as it is now.
            shown.material = body.material
            shown.isHidden = body.isHidden
            return shown
        } + shownAgain.compactMap { edit.before.bodies[$0] }
        // An open Move step draws its body where the pending delta puts it.
        if let step = bodyStepEdit, let move = moveStep,
           let index = bodies.firstIndex(where: { $0.id == step.source.id }) {
            bodies[index].transform = move.placement
        }
        return bodies
    }

    /// Sketches drawn even when hidden: those of the step being edited.
    var stepEditSketchIDs: Set<SketchID> {
        guard let context = toolContext, let edit = context.stepEdit else { return [] }
        return edit.sketchIDs.union(context.loftSections.compactMap(\.sketchID))
            .union(context.pickedProfiles.compactMap(\.sketchID))
            .union([context.sketchID].compactMap { $0 })
    }

    /// A tap while editing: the nearest profile (hidden sketches too) or flat
    /// face of the history before the loft joins the sections, or leaves
    /// them when it is one already. Nothing else happens on empty space.
    func pickLoftEditSection(_ context: inout ToolContext, edit: HistoryStepEdit, ray: Ray) {
        let profile = profileHit(ray: ray, includeHidden: true)
        let face = loftEditFaceHit(edit, sections: context.loftSections, ray: ray, overProfile: profile != nil)
        if let face, profile.map({ face.distance < $0.distance - 1e-4 }) ?? true {
            toggleLoftEditFace(&context, edit: edit, hit: face)
            return
        }
        guard let hit = profile else {
            if HitTester.pickBody(ray: ray, in: scene) != nil { showNotice(Self.loftCycleNotice) }
            return
        }
        let ref = profileRef(profile: hit.profile, holes: hit.holes, sketchID: hit.sketchID)
        if let index = context.loftSections.firstIndex(where: {
            $0.ref.profileRef.map { Self.sameProfile($0, ref) } ?? false
        }) {
            context.loftSections.remove(at: index)
        } else {
            context.loftSections.append(LoftToolSection(
                ref: .profile(ref), input: LoftSectionInput(profile: hit.profile, holes: hit.holes, plane: hit.plane),
                sketchID: hit.sketchID))
        }
    }

    /// The face under a tap. Only what was there before the loft can be a
    /// section, so the loft and anything made after it never cover one. A
    /// body used up by a later step is not always on screen itself
    /// (`stepAbsorbedBodies`): its face counts
    /// where it still shows, where it is a section now, or where the tap
    /// finds nothing else.
    private func loftEditFaceHit(_ edit: HistoryStepEdit, sections: [LoftToolSection], ray: Ray,
                                 overProfile: Bool) -> PickHit? {
        // The preview is not a section: look past it.
        let shown = ViewportScene(bodies: scene.bodies.filter { $0.id != toolPreviewID })
        let visible = Set(shown.bodies.filter { !$0.isTranslucent }.map(\.id))
        let onScreen = HitTester.pickBody(ray: ray, in: Self.pickScene(
            edit.before.bodies.values.filter { visible.contains($0.id) }))
        let usedUp = HitTester.pickBody(ray: ray, in: Self.pickScene(
            edit.before.bodies.values.filter { session.document.body(with: $0.id) == nil }))
        guard let usedUp, onScreen.map({ usedUp.distance < $0.distance }) ?? true else { return onScreen }
        let shows = HitTester.pickBody(ray: ray, in: shown).map { abs($0.distance - usedUp.distance) < 1e-3 } ?? false
        let isSection = sections.contains {
            $0.bodyID == usedUp.bodyID && $0.faceTriangles.contains(usedUp.triangleIndex)
        }
        return shows || isSection || (onScreen == nil && !overProfile) ? usedUp : onScreen
    }

    /// Bodies as they were before the loft, to pick on: the ones on screen
    /// may already carry it.
    private static func pickScene(_ bodies: [Body]) -> ViewportScene {
        ViewportScene(bodies: bodies.map { body in
            BodyDrawable(
                id: body.id, renderMesh: body.render, edges: body.edges,
                meshRevision: body.meshRevision, modelMatrix: body.transform.matrixFloat,
                baseColor: SIMD4(0.72, 0.74, 0.78, 1), selectionState: SelectionStateNone.rawValue)
        })
    }

    private func toggleLoftEditFace(_ context: inout ToolContext, edit: HistoryStepEdit, hit: PickHit) {
        let bodyID = hit.bodyID
        guard let source = edit.before.bodies[bodyID] else { return }
        if let index = context.loftSections.firstIndex(where: {
            $0.bodyID == bodyID && $0.faceTriangles.contains(hit.triangleIndex)
        }) {
            context.loftSections.remove(at: index)
            return
        }
        guard let planar = FaceTopology.planarFace(in: source.render, seedTriangle: hit.triangleIndex) else {
            showNotice(L("Only flat faces can be loft sections."))
            return
        }
        guard let producer = session.producer(of: bodyID, before: edit.featureID),
              var ref = planarFaceRef(on: source, seedTriangle: hit.triangleIndex,
                                      bodyRef: BodyRef(producer: producer.id, bodyID: bodyID)),
              let input = FeatureGraph.loftSection(of: source, face: planar) else {
            showNotice(L("This face can't be a loft section."))
            return
        }
        // Named from the body before the loft, not the one on screen.
        ref.elementName = edit.before.faceTables[bodyID]?.entries
            .first { $0.triangles.contains(hit.triangleIndex) }?.elementName
        context.loftSections.append(LoftToolSection(ref: .face(ref), input: input, bodyID: bodyID,
                                                    faceTriangles: Set(planar.triangles)))
    }

    /// Done while editing: the tool's design as one undoable edit of the
    /// step. Refused, with the reason, when it makes no loft; the tool then
    /// stays open. No change just closes it.
    func commitLoftEdit() {
        guard let context = toolContext, let edit = context.stepEdit, var after = context.loftDesign,
              case let .loft(sections, _, recorded)? = session.document.features.node(edit.featureID)?.kind
        else {
            cancelTool()
            return
        }
        if let reason = loftInvalidReason {
            errorMessage = reason
            return
        }
        if let problem = Self.loftProblem(after, sections: context.loftSections.map(\.input)) {
            errorMessage = problem
            return
        }
        let before = Self.loftDesign(sections: sections, design: recorded)
        // A magnitude left as it was keeps its expression (a variable).
        if after.start.magnitude.value == before.start.magnitude.value { after.start.magnitude = before.start.magnitude }
        if after.end.magnitude.value == before.end.magnitude.value { after.end.magnitude = before.end.magnitude }
        cancelTool()
        guard after != before else { return }
        prepareForHistoryChange()
        session.editFeature(edit.featureID, to: .designedLoft(after, boolean: edit.boolean)) { [weak self] in
            self?.session.save()
        }
    }

    /// Why these sections make no loft, or nil when they do.
    nonisolated static func loftProblem(_ design: LoftDesign, sections: [LoftSectionInput]) -> String? {
        switch ApproximateLoft.plan(design: design, sections: sections) {
        case let .failure(problem): return problem.message
        case let .success(layout):
            return layout.selfIntersects() ? LoftLayout.Problem.crossesItself.message : nil
        }
    }
}
