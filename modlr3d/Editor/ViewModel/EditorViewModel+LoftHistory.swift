//
//  EditorViewModel+LoftHistory.swift
//  modlr3d
//
//  A loft step edited from History: its settings (closed loft, end
//  continuity and magnitude) and its sections re-picked. A loft recorded
//  before it had settings (`design == nil`) stays exactly as it was until
//  the first such edit, which turns it into a designed loft.
//

import Foundation
import simd

/// The sections of a loft being re-picked, and what they resolve against:
/// the history just before the loft (it may have joined the body a face
/// section is on).
struct LoftSectionEdit {
    var featureID: FeatureID
    var sections: [LoftToolSection]
    /// Holds only bodies made before the loft: any other is its own
    /// result or came after it.
    var before: EvalState
}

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
        prepareForHistoryChange(keepsLoftSectionPick: id == loftSectionEdit?.featureID)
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

    // MARK: Sections

    static var loftCycleNotice: String {
        L("A loft can't use a face of its own result or of anything made after it.")
    }

    /// Enter the re-pick with the loft's current sections, highlighted.
    func beginLoftSectionEdit(_ id: FeatureID) -> Bool {
        guard let node = session.document.features.node(id),
              case let .loft(sections, _, recorded) = node.kind,
              let before = session.stateBefore(id) else { return false }
        let design = Self.loftDesign(sections: sections, design: recorded)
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
        cancelTransientPicks()
        cancelTool()
        loftSectionEdit = LoftSectionEdit(featureID: id, sections: picked, before: before)
        selection = []
        mode = .pickingFeatureProfile(id)
        if lost > 0 { showNotice(L("Some sections no longer exist. Tap profiles or faces to replace them.")) }
        return true
    }

    /// A tap while re-picking: the nearest profile (hidden sketches too) or
    /// flat face joins the sections, or leaves them when it is one already.
    func handleLoftSectionEditTap(featureID: FeatureID, ray: Ray) {
        guard var edit = loftSectionEdit, edit.featureID == featureID else {
            cancelFeatureProfilePick()
            return
        }
        let profile = profileHit(ray: ray, includeHidden: true)
        let face = loftEditFaceHit(edit, ray: ray, overProfile: profile != nil)
        if let face, profile.map({ face.distance < $0.distance - 1e-4 }) ?? true {
            toggleLoftEditFace(&edit, hit: face)
            loftSectionEdit = edit
            return
        }
        guard let hit = profile else {
            if HitTester.pickBody(ray: ray, in: scene) != nil { showNotice(Self.loftCycleNotice) }
            return
        }
        let ref = profileRef(profile: hit.profile, holes: hit.holes, sketchID: hit.sketchID)
        if let index = edit.sections.firstIndex(where: {
            $0.ref.profileRef.map { Self.sameProfile($0, ref) } ?? false
        }) {
            edit.sections.remove(at: index)
        } else {
            edit.sections.append(LoftToolSection(
                ref: .profile(ref), input: LoftSectionInput(profile: hit.profile, holes: hit.holes, plane: hit.plane),
                sketchID: hit.sketchID))
        }
        loftSectionEdit = edit
    }

    /// The face under a tap. Only what was there before the loft can be a
    /// section, so the loft and anything made after it never cover one. A
    /// body a later step used up is not on screen itself: its face counts
    /// where it still shows, where it is a section now, or where the tap
    /// finds nothing else.
    private func loftEditFaceHit(_ edit: LoftSectionEdit, ray: Ray, overProfile: Bool) -> PickHit? {
        let visible = Set(scene.bodies.filter { !$0.isTranslucent }.map(\.id))
        let onScreen = HitTester.pickBody(ray: ray, in: Self.pickScene(
            edit.before.bodies.values.filter { visible.contains($0.id) }))
        let usedUp = HitTester.pickBody(ray: ray, in: Self.pickScene(
            edit.before.bodies.values.filter { session.document.body(with: $0.id) == nil }))
        guard let usedUp, onScreen.map({ usedUp.distance < $0.distance }) ?? true else { return onScreen }
        let shows = HitTester.pickBody(ray: ray, in: scene).map { abs($0.distance - usedUp.distance) < 1e-3 } ?? false
        let isSection = edit.sections.contains {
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

    private func toggleLoftEditFace(_ edit: inout LoftSectionEdit, hit: PickHit) {
        let bodyID = hit.bodyID
        guard let source = edit.before.bodies[bodyID] else { return }
        if let index = edit.sections.firstIndex(where: {
            $0.bodyID == bodyID && $0.faceTriangles.contains(hit.triangleIndex)
        }) {
            edit.sections.remove(at: index)
            return
        }
        guard let planar = FaceTopology.planarFace(in: source.render, seedTriangle: hit.triangleIndex) else {
            showNotice(L("Only flat faces can be loft sections."))
            return
        }
        let nodes = session.document.features.nodes
        let cut = session.document.features.index(of: edit.featureID) ?? nodes.count
        guard let producer = nodes[..<cut].last(where: { $0.outputBodyIDs.contains(bodyID) }),
              var ref = planarFaceRef(on: source, seedTriangle: hit.triangleIndex,
                                      bodyRef: BodyRef(producer: producer.id, bodyID: bodyID)),
              let input = FeatureGraph.loftSection(of: source, face: planar) else {
            showNotice(L("This face can't be a loft section."))
            return
        }
        // Named from the body before the loft, not the one on screen.
        ref.elementName = edit.before.faceTables[bodyID]?.entries
            .first { $0.triangles.contains(hit.triangleIndex) }?.elementName
        edit.sections.append(LoftToolSection(ref: .face(ref), input: input, bodyID: bodyID,
                                             faceTriangles: Set(planar.triangles)))
    }

    /// Done: the new sections as one undoable edit. Refused, with the
    /// reason, when they make no loft; the pick then stays open.
    func commitLoftSectionEdit() {
        guard let edit = loftSectionEdit, case .pickingFeatureProfile(edit.featureID) = mode,
              case let .loft(sections, boolean, recorded)? = session.document.features.node(edit.featureID)?.kind
        else {
            cancelFeatureProfilePick()
            return
        }
        let before = Self.loftDesign(sections: sections, design: recorded)
        var after = before
        after.sections = edit.sections.map(\.ref)
        if let problem = Self.loftProblem(after, sections: edit.sections.map(\.input)) {
            errorMessage = problem
            return
        }
        cancelFeatureProfilePick()
        guard after.sections != before.sections else { return }
        prepareForHistoryChange()
        session.editFeature(edit.featureID, to: .designedLoft(after, boolean: boolean)) { [weak self] in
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

    /// The sections being re-picked, in the selection colour.
    func appendLoftSectionEditHighlights(to scene: inout ViewportScene) {
        guard let edit = loftSectionEdit, case .pickingFeatureProfile(edit.featureID) = mode else { return }
        Self.appendLoftHighlights(edit.sections, to: &scene)
    }
}
