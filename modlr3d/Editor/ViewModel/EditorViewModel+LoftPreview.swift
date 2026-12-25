//
//  EditorViewModel+LoftPreview.swift
//  modlr3d
//
//  The Loft tool: its sections, settings, end handles and live preview. As
//  Sweep's: the `ApproximateLoft` mesh shows at once on every change, and the
//  exact solid (`LoftSolidKit`, checked not to cross itself) is built off the
//  main actor and takes the mesh's place when it lands and still matches.
//
//  | Moment                       | Shown              | Kernel                  |
//  |------------------------------|--------------------|-------------------------|
//  | Section added or removed     | mesh               | exact, swapped in       |
//  | Magnitude drag tick          | coarser mesh       | none                    |
//  | Pause (`approxPauseDelay`)   | mesh stays         | exact, only validates   |
//  | Release, stepper, typed      | mesh, then exact   | exact                   |
//  | Can't be built               | nothing, red       | none when known         |
//  | Kernel can't make the solid  | mesh, amber        | none                    |
//  | Done                         | exact              | reuse, or wait off-main |
//
//  The tool stays in `.pickingLoftProfiles` throughout, so sections can be
//  added or taken off at any time. A drag tick re-lays the loft from the
//  matched sections kept in `LoftPreviewState.matched`.
//

import Euclid
import Foundation
import os
import simd

/// Which end of a loft.
nonisolated enum LoftEndSide: String, Hashable, Sendable, CaseIterable {
    case start, end
}

/// The Loft tool's choices without its magnitudes (a drag changes those).
struct LoftChoices: Equatable {
    var periodic: Bool
    var start: LoftContinuity
    var end: LoftContinuity

    init(_ design: LoftDesign) {
        periodic = design.periodic
        start = design.start.continuity
        end = design.end.continuity
    }
}

/// One picked section: its saved ref, the section as the layout reads it,
/// and what the tap that picked it hit.
struct LoftToolSection {
    var ref: LoftSectionRef
    var input: LoftSectionInput
    /// A profile's sketch.
    var sketchID: SketchID?
    /// A face's body and its triangles in that body's render mesh.
    var bodyID: BodyID?
    var faceTriangles: Set<Int> = []

    var isFace: Bool { bodyID != nil }
}

/// One end's badge and, off G0, its magnitude arrow (world space).
struct LoftEndHandle: Equatable {
    var side: LoftEndSide
    var continuity: LoftContinuity
    var magnitude: Double
    /// On the rim of the section's outer loop: where the badge sits.
    var rim: SIMD3<Double>
    /// The section's centre, for placing the badge outside the rim.
    var centre: SIMD3<Double>
    /// The wall's direction at the rim, away from the section; nil at G0.
    var direction: SIMD3<Double>?
    /// World length of magnitude 1: a third of the neighbouring span.
    var unit: Double
    var isValid: Bool

    /// The arrow's centre: magnitude thirds of the span along the wall.
    var tip: SIMD3<Double>? { direction.map { rim + $0 * unit * magnitude } }
}

/// A magnitude arrow's drag: along the line it was grabbed on.
struct LoftMagnitudeDrag {
    var side: LoftEndSide
    var origin: SIMD3<Double>
    var direction: SIMD3<Double>
    var unit: Double
    var startDistance: Double
    var anchor: Float?
}

extension EditorViewModel {

    // MARK: Types

    nonisolated struct LoftSessionInput: Equatable, Sendable {
        let instance: UUID
        let design: LoftDesign
    }

    /// Plain values for one exact build; shares no live shape.
    nonisolated struct LoftPreviewInputs: @unchecked Sendable {
        let input: LoftSessionInput
        let generation: UInt64
        let sections: [LoftSectionInput]
    }

    /// What the seam matching depends on.
    struct LoftMatchKey: Equatable {
        var instance: UUID
        var sections: [LoftSectionRef]
        var periodic: Bool
    }

    /// Everything the preview keeps between changes, dropped as one.
    struct LoftPreviewState {
        /// The matched sections, reused while only the ends change.
        var matched: (key: LoftMatchKey, result: Result<LoftLayout.Matched, LoftLayout.Problem>)?
        /// The cheap mesh on screen. Never committed.
        var mesh: (mesh: RenderMesh, edges: FeatureEdgeSet, design: LoftDesign, isDraft: Bool,
                   revision: UInt64)?
        /// The last layout that worked, for the handles.
        var layout: (design: LoftDesign, layout: LoftLayout)?
        /// The latest solid that landed, for its input; `warning` when the
        /// kernel could not make it exact and it is the mesh.
        var exact: (input: LoftSessionInput, body: Body, warning: String?)?
        /// The latest input refused, with its reason.
        var refused: (input: LoftSessionInput, message: String)?
        /// The last design that could be built: where a drag let go of at one
        /// that can't goes back to.
        var lastGood: LoftDesign?
    }

    #if DEBUG
    /// Test hook: exact loft builds (all, on the main thread), mesh builds,
    /// jobs in flight, and an artificial build delay.
    nonisolated enum LoftPreviewDebug {
        private static let state = OSAllocatedUnfairLock(initialState: (all: 0, main: 0))
        private static let inFlight = OSAllocatedUnfairLock(initialState: 0)
        static var counts: (all: Int, main: Int) { state.withLock { $0 } }
        static var jobsInFlight: Int { inFlight.withLock { $0 } }
        nonisolated(unsafe) static var meshBuilds = 0
        nonisolated(unsafe) static var buildDelay: Double = 0
        static func record() {
            let onMain = Thread.isMainThread
            state.withLock { $0.all += 1; if onMain { $0.main += 1 } }
        }
        static func began() { inFlight.withLock { $0 += 1 } }
        static func ended() { inFlight.withLock { $0 -= 1 } }
        static func reset() {
            state.withLock { $0 = (0, 0) }
            meshBuilds = 0
            buildDelay = 0
        }
    }
    #endif

    // MARK: State

    var currentLoftInput: LoftSessionInput? {
        guard let context = toolContext, let design = context.loftDesign else { return nil }
        return LoftSessionInput(instance: context.instance, design: design)
    }

    /// Whether a Done is waiting: for the exact build, then for the search for
    /// the bodies it meets.
    var isComputingLoftCommit: Bool { loftPreviewSession.isComputingCommit || isComputingFaceCommit }

    var isDraggingLoftMagnitude: Bool { loftMagnitudeDrag != nil }

    private func setLoftInvalidReason(_ reason: String?) {
        if loftInvalidReason != reason { loftInvalidReason = reason }
    }

    private func setLoftWarning(_ warning: String?) {
        if loftWarning != warning { loftWarning = warning }
    }

    // MARK: Start and back out

    /// A planar face is selected: Loft can start from it. Not from a step
    /// open from History, which stays the step.
    var canStartLoftFromFace: Bool {
        guard let context = toolContext, context.stepEdit == nil,
              context.loftDesign == nil, context.sketchID == nil,
              context.sourceBody != nil, !context.faceTriangles.isEmpty, !context.curvedRegion else { return false }
        switch mode {
        case .faceSelected, .extruding: return true
        default: return false
        }
    }

    /// Faces on several bodies are picked, and nothing else: Loft can take
    /// them all as its sections.
    var canStartLoftFromPickedFaces: Bool {
        mode.holdsMixedPick && selection.isEmpty && mixedPick.edges.isEmpty && pickedFaces.count >= 2
    }

    /// Loft from the armed profile, or from the selected flat face: it is
    /// section 1, and taps append more in order. Profiles or faces picked one
    /// after another are all its sections, in that order.
    func beginLoftProfilePick() {
        // A step being edited already has its tool.
        guard toolContext?.stepEdit == nil else { return }
        if canStartLoftFromPickedFaces {
            beginLoftFromPickedFaces()
            return
        }
        if canStartLoftFromFace {
            beginLoftFromFace()
            return
        }
        guard case .extruding = mode, var context = toolContext,
              let sketchID = context.sketchID
        else { return }
        // A Done still looking for touched bodies belongs to the tool as it was.
        abandonFaceCommit()
        resetExtrudeEntryClaim()
        let first = LoftToolSection(
            ref: .profile(profileRef(profile: context.profile, holes: context.holes, sketchID: sketchID)),
            input: LoftSectionInput(profile: context.profile, holes: context.holes, plane: context.plane),
            sketchID: sketchID)
        let sections = context.pickedProfiles.count >= 2 ? context.pickedProfiles : [first]
        context.loftSections = sections
        context.preview = nil
        setLoftDesign(LoftDesign(sections: sections.map(\.ref)), in: &context)
        toolContext = context
        mode = .pickingLoftProfiles
    }

    private func beginLoftFromFace() {
        guard let before = toolContext, let bodyID = before.sourceBody,
              let body = session.document.body(with: bodyID),
              let seed = before.faceTriangles.first,
              let section = faceLoftSection(body: body, seedTriangle: seed) else {
            showNotice(L("This face can't be a loft section."))
            return
        }
        abandonFaceCommit()
        resetExtrudeEntryClaim()
        let returnMode = mode
        var context = ToolContext(profile: section.input.profile, holes: section.input.holes,
                                  plane: section.input.plane, sketchID: nil,
                                  kind: .loft(design: LoftDesign(sections: [section.ref])))
        context.loftSections = [section]
        refreshLoftPreview(&context)
        toolContext = context
        loftReturn = (before, returnMode)
        mode = .pickingLoftProfiles
    }

    private func beginLoftFromPickedFaces() {
        let pick = livePick
        var sections: [LoftToolSection] = []
        for face in pick.faces {
            guard let body = session.document.body(with: face.bodyID), let seed = face.triangles.first,
                  FaceTopology.planarFace(in: body.render, seedTriangle: seed) != nil else {
                showNotice(L("Only flat faces can be loft sections."))
                return
            }
            guard let section = faceLoftSection(body: body, seedTriangle: seed) else {
                showNotice(L("This face can't be a loft section."))
                return
            }
            sections.append(section)
        }
        guard let first = sections.first else { return }
        var context = ToolContext(profile: first.input.profile, holes: first.input.holes,
                                  plane: first.input.plane, sketchID: nil,
                                  kind: .loft(design: LoftDesign(sections: sections.map(\.ref))))
        context.loftSections = sections
        refreshLoftPreview(&context)
        toolContext = context
        loftReturnPick = pick
        mode = .pickingLoftProfiles
    }

    /// Cancel: a loft started from a sketch goes back to its plain extrude
    /// (profiles of several sketches stay picked, at 0), one started from a
    /// face to that face, selected, and one started from several faces to
    /// those. Editing a loft step closes with nothing changed.
    func cancelLoftProfilePick() {
        guard case .pickingLoftProfiles = mode else { return }
        resetExtrudeEntryClaim()
        if toolContext?.stepEdit != nil {
            cancelTool()
            return
        }
        if let pick = loftReturnPick {
            loftReturnPick = nil
            settleMixedPick(bodies: [], pick: pick, anchor: nil)
            return
        }
        if let back = loftReturn {
            loftReturn = nil
            toolContext = back.context
            mode = back.mode
            return
        }
        guard var context = toolContext else {
            mode = .idle
            return
        }
        context.kind = .extrude(distance: context.spansSketches ? 0 : 2)
        context.loftSections = []
        rebuildToolPreview(&context)
        toolContext = context
        mode = .extruding
    }

    /// A profile under a tap as a section.
    func loftToolSection(
        _ hit: (profile: Profile, holes: [Profile], plane: SketchPlane, sketchID: SketchID, distance: Float)
    ) -> LoftToolSection {
        LoftToolSection(
            ref: .profile(profileRef(profile: hit.profile, holes: hit.holes, sketchID: hit.sketchID)),
            input: LoftSectionInput(profile: hit.profile, holes: hit.holes, plane: hit.plane),
            sketchID: hit.sketchID)
    }

    // MARK: Sections

    /// Tap while lofting: the nearest profile or flat face under the finger
    /// joins the sections, or leaves them when it is one already; empty
    /// space is Done once there are two.
    func pickLoftSection(ray: Ray) {
        // A Done is under way: the sections are fixed meanwhile.
        guard !isComputingLoftCommit else { return }
        guard var context = toolContext, context.loftDesign != nil else {
            cancelTool()
            return
        }
        if let edit = context.stepEdit {
            let before = context.loftSections.map(\.ref)
            pickLoftEditSection(&context, edit: edit, ray: ray)
            guard context.loftSections.map(\.ref) != before else { return }
            syncLoftSections(&context)
            toolContext = context
            return
        }
        let profile = profileHit(ray: ray)
        // The preview is not a section: look past it.
        let bodies = ViewportScene(bodies: scene.bodies.filter { $0.id != toolPreviewID })
        let face = HitTester.pickBody(ray: ray, in: bodies)
        if let face, profile.map({ face.distance < $0.distance - 1e-4 }) ?? true {
            guard let body = session.document.body(with: face.bodyID) else { return }
            if let index = context.loftSections.firstIndex(where: {
                $0.bodyID == face.bodyID && $0.faceTriangles.contains(face.triangleIndex)
            }) {
                removeLoftSection(at: index)
                return
            }
            guard FaceTopology.planarFace(in: body.render, seedTriangle: face.triangleIndex) != nil else {
                showNotice(L("Only flat faces can be loft sections."))
                return
            }
            guard let section = faceLoftSection(body: body, seedTriangle: face.triangleIndex) else {
                showNotice(L("This face can't be a loft section."))
                return
            }
            context.loftSections.append(section)
            syncLoftSections(&context)
            toolContext = context
            return
        }
        guard let hit = profile else {
            if context.loftSections.count >= 2 { commitTool() }
            return
        }
        if let index = context.loftSections.firstIndex(where: {
            $0.sketchID == hit.sketchID && $0.input.profile.sourceEntityIDs == hit.profile.sourceEntityIDs
                && $0.input.profile.contains(hit.profile.interiorPoint)
        }) {
            removeLoftSection(at: index)
            return
        }
        context.loftSections.append(loftToolSection(hit))
        syncLoftSections(&context)
        toolContext = context
    }

    /// A flat face of `body` as a section, with its saved ref; nil when the
    /// face is not flat or its body has no history to name it by.
    func faceLoftSection(body: Body, seedTriangle seed: Int) -> LoftToolSection? {
        guard let planar = FaceTopology.planarFace(in: body.render, seedTriangle: seed),
              let owner = featureNode(owning: body.id),
              let ref = planarFaceRef(on: body, seedTriangle: seed,
                                      bodyRef: BodyRef(producer: owner.id, bodyID: body.id)),
              let input = FeatureGraph.loftSection(of: body, face: planar) else { return nil }
        return LoftToolSection(ref: .face(ref), input: input, bodyID: body.id,
                               faceTriangles: Set(planar.triangles))
    }

    func removeLoftSection(at index: Int) {
        guard !isComputingLoftCommit, var context = toolContext, context.loftDesign != nil,
              context.loftSections.indices.contains(index) else { return }
        context.loftSections.remove(at: index)
        syncLoftSections(&context)
        toolContext = context
    }

    func clearLoftSections() {
        guard !isComputingLoftCommit, var context = toolContext, context.loftDesign != nil else { return }
        context.loftSections = []
        syncLoftSections(&context)
        toolContext = context
    }

    /// The design's refs follow the sections; a closed loft needs three.
    private func syncLoftSections(_ context: inout ToolContext) {
        guard var design = context.loftDesign else { return }
        design.sections = context.loftSections.map(\.ref)
        if context.loftSections.count < 3 { design.periodic = false }
        setLoftDesign(design, in: &context)
    }

    private func setLoftDesign(_ design: LoftDesign, in context: inout ToolContext) {
        context.kind = .loft(design: design)
        refreshLoftPreview(&context)
    }

    // MARK: Settings

    /// Change a setting; the preview follows. Fixed while a Done waits.
    func updateLoftDesign(_ change: (inout LoftDesign) -> Void) {
        guard !isComputingLoftCommit, var context = toolContext, let before = context.loftDesign else { return }
        var design = before
        change(&design)
        if context.loftSections.count < 3 { design.periodic = false }
        guard design != before else { return }
        setLoftDesign(design, in: &context)
        toolContext = context
    }

    func setLoftPeriodic(_ periodic: Bool) {
        updateLoftDesign { $0.periodic = periodic }
    }

    func setLoftContinuity(_ side: LoftEndSide, _ continuity: LoftContinuity) {
        updateLoftDesign {
            switch side {
            case .start: $0.start.continuity = continuity
            case .end: $0.end.continuity = continuity
            }
        }
    }

    func loftMagnitude(_ side: LoftEndSide) -> Double {
        guard let design = toolContext?.loftDesign else { return 1 }
        return side == .start ? design.start.magnitude.value : design.end.magnitude.value
    }

    func setLoftMagnitude(_ side: LoftEndSide, _ value: Double) {
        guard value.isFinite else { return }
        let m = min(max(value, LoftDesign.minMagnitude), LoftDesign.maxMagnitude)
        updateLoftDesign {
            switch side {
            case .start: $0.start.magnitude = Expr(value: m)
            case .end: $0.end.magnitude = Expr(value: m)
            }
        }
    }

    /// A tenth at a time, landing on tenths.
    func stepLoftMagnitude(_ side: LoftEndSide, up: Bool) {
        let next = Self.steppedRevolveElevation(loftMagnitude(side), up: up, step: 0.1)
        setLoftMagnitude(side, (next * 10).rounded() / 10)
    }

    static func loftMagnitudeText(_ m: Double) -> String {
        let tenths = (m * 10).rounded() / 10
        return abs(tenths - m) < 1e-9 ? String(format: "%.1f", m) : String(format: "%.2f", m)
    }

    /// What to do next. The arrows are only there off G0.
    var loftHint: String {
        guard let choices = toolOutline?.loftChoices, (toolOutline?.loftProfileCount ?? 0) >= 2 else {
            return L("Tap profiles or flat faces to add loft sections")
        }
        return choices.start == .positional && choices.end == .positional
            ? L("Tap more sections, or tap G0 to shape an end")
            : L("Tap more sections, or drag the arrows to shape the ends")
    }

    // MARK: Handles

    /// The two ends' badges and arrows; empty until there is a loft.
    var loftEndHandles: [LoftEndHandle] {
        guard !visualizeActive, mode == .pickingLoftProfiles else { return [] }
        return LoftEndSide.allCases.compactMap(loftEndHandle)
    }

    func loftEndHandle(_ side: LoftEndSide) -> LoftEndHandle? {
        guard let design = toolContext?.loftDesign, design.sections.count >= 2,
              let kept = loftPreview.layout, kept.design.sections == design.sections,
              kept.design.periodic == design.periodic else { return nil }
        let layout = kept.layout
        let n = layout.planes.count
        guard n >= 2, let outer = layout.families.first, !outer.columns.isEmpty else { return nil }
        let s = side == .start ? 0 : n - 1
        let v = layout.sectionV[s]
        let rim = layout.point(family: 0, column: 0, u: 0, v: v)
        var centre = SIMD3<Double>.zero
        for c in outer.columns.indices {
            centre += layout.point(family: 0, column: c, u: 0, v: v)
            centre += layout.point(family: 0, column: c, u: 0.5, v: v)
        }
        centre /= Double(2 * outer.columns.count)
        let end = side == .start ? design.start : design.end
        let span = side == .start ? layout.sectionV[1] - layout.sectionV[0] : layout.sectionV[s] - layout.sectionV[s - 1]
        var direction: SIMD3<Double>?
        if end.continuity != .positional {
            let t = layout.vTangent(family: 0, column: 0, u: 0, v: v)
            if simd_length(t) > 1e-12 { direction = simd_normalize(t) * (side == .start ? 1 : -1) }
        }
        return LoftEndHandle(side: side, continuity: end.continuity, magnitude: end.magnitude.value,
                             rim: rim, centre: centre, direction: direction, unit: max(span / 3, 1e-6),
                             isValid: loftInvalidReason == nil)
    }

    // MARK: Scene

    /// The mesh while it is up, else the solid; nothing while the loft can't
    /// be built. Solid unless the result cuts (as Sweep).
    var loftPreviewDrawable: BodyDrawable? {
        guard let context = toolContext, let current = currentLoftInput,
              context.loftSections.count >= 2, loftInvalidReason == nil else { return nil }
        let shown: (mesh: RenderMesh, edges: FeatureEdgeSet, revision: UInt64)
        if let mesh = loftPreview.mesh, mesh.design == current.design {
            // Bit 48: the approximate loft (49 its exact one).
            shown = (mesh.mesh, mesh.edges, (1 << 48) | mesh.revision)
        } else if let preview = context.preview {
            shown = (preview.render, preview.edges, preview.meshRevision)
        } else {
            return nil
        }
        let opaque: Bool
        switch context.booleanOverride {
        case .auto, .newBody, .union: opaque = true
        case .subtract, .intersect: opaque = false
        }
        return BodyDrawable(
            id: toolPreviewID, renderMesh: shown.mesh, edges: shown.edges, meshRevision: shown.revision,
            modelMatrix: Transform3D.identity.matrixFloat, baseColor: SIMD4(0.72, 0.74, 0.78, 1),
            selectionState: opaque ? SelectionStateNone.rawValue : SelectionStatePreview.rawValue,
            isTranslucent: !opaque)
    }

    /// Every picked section in the selection colour, its outline drawn over
    /// the preview so the middle ones show through it.
    func appendLoftSectionHighlights(to scene: inout ViewportScene) {
        guard let context = toolContext, context.loftDesign != nil else { return }
        Self.appendLoftHighlights(context.loftSections, to: &scene)
    }

    static func appendLoftHighlights(_ sections: [LoftToolSection], to scene: inout ViewportScene) {
        let fill = SIMD4<Float>(0.16, 0.55, 1.0, 0.45)
        var outline: [SIMD3<Float>] = []
        for section in sections {
            let input = section.input
            let triangles = SketchTessellator.fillTriangles(for: input.profile, holes: input.holes, on: input.plane)
            if !triangles.isEmpty { scene.profileFills.append(SketchFillBatch(triangles: triangles, color: fill)) }
            for loop in [input.profile] + input.holes {
                let points = loop.loop.map { p -> SIMD3<Float> in
                    let w = input.plane.toWorld(p)
                    return SIMD3<Float>(Float(w.x), Float(w.y), Float(w.z))
                }
                guard points.count >= 2 else { continue }
                for i in points.indices { outline += [points[i], points[(i + 1) % points.count]] }
            }
        }
        if !outline.isEmpty {
            scene.sketchLines.append(SketchLineBatch(segments: outline, color: SIMD4(0.16, 0.55, 1.0, 1),
                                                     onTop: true))
        }
    }

    // MARK: Preview

    /// The layout for `design`, the seam matching reused while only the
    /// ends change.
    private func loftLayout(for context: ToolContext, design: LoftDesign) -> Result<LoftLayout, LoftLayout.Problem> {
        let key = LoftMatchKey(instance: context.instance, sections: design.sections, periodic: design.periodic)
        let matched: Result<LoftLayout.Matched, LoftLayout.Problem>
        if let cached = loftPreview.matched, cached.key == key {
            matched = cached.result
        } else {
            matched = LoftLayout.match(sections: context.loftSections.map(\.input), periodic: design.periodic)
            loftPreview.matched = (key, matched)
        }
        return matched.flatMap { LoftLayout.make(design: design, matched: $0) }
    }

    /// Recompute the preview for `context`: every section, setting or Result
    /// change comes through here.
    func refreshLoftPreview(_ context: inout ToolContext) {
        guard let design = context.loftDesign else { return }
        cancelLoftPauseTimer()
        guard context.loftSections.count >= 2 else {
            // One section: nothing to show, and nothing wrong either.
            loftPreview.mesh = nil
            loftPreview.layout = nil
            loftPreview.lastGood = nil
            context.preview = nil
            context.isPendingValid = true
            setLoftInvalidReason(nil)
            setLoftWarning(nil)
            return
        }
        let input = LoftSessionInput(instance: context.instance, design: design)
        let layout: LoftLayout
        switch loftLayout(for: context, design: design) {
        case let .success(made): layout = made
        case let .failure(problem):
            loftPreview.mesh = nil
            context.preview = nil
            context.isPendingValid = false
            setLoftInvalidReason(problem.message)
            return
        }
        loftPreview.layout = (design, layout)
        if let refused = loftPreview.refused, refused.input == input {
            loftPreview.mesh = nil
            context.preview = nil
            context.isPendingValid = false
            setLoftInvalidReason(refused.message)
            return
        }
        setLoftInvalidReason(nil)
        context.isPendingValid = true

        let analytic = OCCTKernel.useOCCTAsSourceOfTruth
        if analytic, !isDraggingLoftMagnitude, let exact = loftPreview.exact, exact.input == input {
            loftPreview.lastGood = design
            context.preview = exact.body
            loftPreview.mesh = nil
            setLoftWarning(exact.warning)
            return
        }
        buildLoftMesh(layout)
        guard analytic else {
            // Without the kernel the mesh is the result.
            loftPreview.lastGood = design
            setLoftWarning(nil)
            context.preview = loftPreview.mesh.map {
                Body(id: toolPreviewID, name: "Tool Preview", transform: .identity,
                     render: $0.mesh, edges: $0.edges, revision: (1 << 48) | $0.revision)
            }
            return
        }
        // A warning holds until the next result for these sections lands.
        if loftPreview.exact?.input.design.sections != design.sections { setLoftWarning(nil) }
        context.preview = nil
        if isDraggingLoftMagnitude {
            armLoftPauseTimer(expected: input)
        } else if loftPreviewSession.latestRequestInput != input || loftPreviewJobs.isIdle {
            submitLoftPreview(context.loftSections.map(\.input), input: input)
        }
    }

    private func buildLoftMesh(_ layout: LoftLayout) {
        if let mesh = loftPreview.mesh, mesh.design == layout.design, !mesh.isDraft || isDraggingLoftMagnitude {
            return
        }
        let built = ApproximateLoft.build(layout, draft: isDraggingLoftMagnitude)
        #if DEBUG
        LoftPreviewDebug.meshBuilds += 1
        #endif
        loftMeshRevision &+= 1
        loftPreview.mesh = (built.mesh, built.edges, layout.design, isDraggingLoftMagnitude, loftMeshRevision)
    }

    // MARK: Pause

    private func cancelLoftPauseTimer() { loftPauseGeneration &+= 1 }

    private func armLoftPauseTimer(expected: LoftSessionInput) {
        loftPauseGeneration &+= 1
        let generation = loftPauseGeneration
        let delay = Self.approxPauseDelay
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, self.loftPauseGeneration == generation, self.isDraggingLoftMagnitude,
                  self.currentLoftInput == expected, self.loftInvalidReason == nil,
                  self.loftPreview.exact?.input != expected,
                  let context = self.toolContext else { return }
            if self.loftPreviewSession.latestRequestInput == expected, !self.loftPreviewJobs.isIdle { return }
            self.submitLoftPreview(context.loftSections.map(\.input), input: expected)
        }
    }

    // MARK: Exact jobs

    private func submitLoftPreview(_ sections: [LoftSectionInput], input: LoftSessionInput) {
        loftPreviewSession.noteSubmitted(input)
        if let job = loftPreviewJobs.submit(LoftPreviewInputs(
            input: input, generation: loftGeneration, sections: sections)) {
            startLoftPreviewJob(job)
        }
    }

    private func startLoftPreviewJob(_ job: PreviewJobQueue<LoftPreviewInputs>.Job) {
        let request = job.request
        let ticket = PreviewKernelGate.ticket()
        #if DEBUG
        LoftPreviewDebug.began()
        #endif
        Task { [weak self] in
            let built = await Task.detached(priority: .userInitiated) {
                Self.buildLoft(request, ticket: ticket)
            }.value
            #if DEBUG
            LoftPreviewDebug.ended()
            #endif
            self?.finishLoftPreviewJob(job, built: built)
        }
    }

    /// What one exact build gave: the body (exact, or the mesh with a
    /// `warning`), or why there is none. A revoked ticket builds nothing.
    nonisolated struct LoftBuilt: @unchecked Sendable {
        var body: Body?
        var warning: String?
        var failure: String?
        var isFinal: Bool
    }

    /// The exact loft, checked, from plain values.
    nonisolated static func buildLoft(_ request: LoftPreviewInputs,
                                      ticket: PreviewKernelGate.Ticket?) -> LoftBuilt {
        if let ticket, !PreviewKernelGate.isCurrent(ticket) { return LoftBuilt(isFinal: false) }
        #if DEBUG
        LoftPreviewDebug.record()
        if LoftPreviewDebug.buildDelay > 0 { Thread.sleep(forTimeInterval: LoftPreviewDebug.buildDelay) }
        #endif
        let outcome = OCCTKernel.withCancelToken(ticket?.cancelToken) {
            LoftSolidKit.build(design: request.input.design, sections: request.sections) {
                ticket.map { !PreviewKernelGate.isCurrent($0) } ?? false
            }
        }
        if let ticket, !PreviewKernelGate.isCurrent(ticket) { return LoftBuilt(isFinal: false) }
        func body(_ layout: LoftLayout) -> Body {
            Body(id: BodyID(), name: "Tool Preview", transform: .identity, primitive: nil,
                 euclidMesh: ApproximateLoft.euclidMesh(layout), revision: 0)
        }
        switch outcome {
        case let .exact(solid, _, layout):
            // As the committed body will show it: the exact solid under the
            // layout's own mesh.
            var made = body(layout)
            made.brep = solid
            return LoftBuilt(body: made, isFinal: false)
        case let .meshFallback(layout, warning):
            return LoftBuilt(body: body(layout), warning: warning, isFinal: false)
        case let .refused(message):
            return LoftBuilt(failure: message, isFinal: true)
        case .cancelled:
            return LoftBuilt(isFinal: false)
        }
    }

    private func finishLoftPreviewJob(_ job: PreviewJobQueue<LoftPreviewInputs>.Job, built: LoftBuilt) {
        let (show, next) = loftPreviewJobs.finish(job.id)
        if let next { startLoftPreviewJob(next) }
        defer {
            if loftPreviewJobs.isIdle, let tapped = loftPreviewSession.consumePendingCommit(),
               currentLoftInput == tapped {
                commitLoftWhenReady()
            }
        }
        let request = job.request
        guard request.generation == loftGeneration, let current = currentLoftInput,
              request.input.instance == current.instance, show || request.input == current else { return }
        if let body = built.body {
            loftExactRevision &+= 1
            loftPreview.exact = (request.input, Body(reidentified: body, id: toolPreviewID,
                                                     revision: (1 << 49) | loftExactRevision), built.warning)
            loftPreview.lastGood = request.input.design
        } else if built.isFinal {
            loftPreview.refused = (request.input, built.failure ?? LoftLayout.Problem.badShape.message)
        } else {
            return // superseded or cancelled
        }
        guard request.input == current, var context = toolContext else { return }
        // Mid-drag the mesh stays (the pause only validates).
        if built.body != nil, isDraggingLoftMagnitude { return }
        refreshLoftPreview(&context)
        toolContext = context
    }

    // MARK: Drag

    func beginLoftMagnitudeDrag(_ side: LoftEndSide, ray: Ray) -> Bool {
        guard !isComputingLoftCommit, let handle = loftEndHandle(side), let direction = handle.direction
        else { return false }
        editingLoftMagnitude = nil
        loftMagnitudeDrag = LoftMagnitudeDrag(
            side: side, origin: handle.rim, direction: direction, unit: handle.unit,
            startDistance: handle.unit * handle.magnitude,
            anchor: Self.pullDragAnchor(origin: handle.rim, direction: direction, ray: ray))
        return true
    }

    /// `screenAlong`: world distance moved along the arrow's projected
    /// direction since the grab (the end-on fallback).
    func updateLoftMagnitudeDrag(ray: Ray, screenAlong: Double) {
        guard let drag = loftMagnitudeDrag,
              let raw = Self.pullDragValue(start: drag.startDistance, anchor: drag.anchor, origin: drag.origin,
                                           direction: drag.direction, ray: ray, screenDeltaWorld: screenAlong)
        else { return }
        var m = raw / drag.unit
        if AppSettings.shared.snapToGrid { m = (m * 10).rounded() / 10 }
        setLoftMagnitude(drag.side, m)
    }

    /// Let go: at a magnitude that can't be built, back to the last good
    /// one; then the exact build.
    func endLoftMagnitudeDrag() {
        guard let drag = loftMagnitudeDrag else { return }
        loftMagnitudeDrag = nil
        guard var context = toolContext, var design = context.loftDesign else { return }
        if loftInvalidReason != nil, let good = loftPreview.lastGood {
            switch drag.side {
            case .start: design.start.magnitude = good.start.magnitude
            case .end: design.end.magnitude = good.end.magnitude
            }
        }
        // The draft mesh gives way to the full one.
        loftPreview.mesh = nil
        setLoftDesign(design, in: &context)
        toolContext = context
    }

    // MARK: Typed magnitude

    func beginLoftMagnitudeEdit(_ side: LoftEndSide) {
        guard !isComputingLoftCommit else { return }
        editingLoftMagnitude = side
    }

    func commitLoftMagnitudeEdit(_ side: LoftEndSide, _ text: String) {
        defer { editingLoftMagnitude = nil }
        guard let typed = ExpressionEvaluator.evaluate(text), toolContext?.loftDesign != nil else {
            errorMessage = L("Couldn't read \"\(text)\" as a magnitude.")
            return
        }
        setLoftMagnitude(side, typed)
        commitTool()
    }

    // MARK: Commit

    /// Done: commit the exact result, waiting for it off the main actor when
    /// it is still being built. Can't be built: say why and stay in the tool.
    func commitLoftWhenReady() {
        guard !isComputingLoftCommit, !isDraggingLoftMagnitude, var context = toolContext,
              let input = currentLoftInput else { return }
        if context.stepEdit != nil {
            commitLoftEdit()
            return
        }
        guard context.loftSections.count >= 2 else {
            showNotice(LoftLayout.Problem.tooFewSections.message)
            return
        }
        refreshLoftPreview(&context)
        toolContext = context
        if let reason = loftInvalidReason {
            errorMessage = reason
            return
        }
        if let preview = context.preview,
           !OCCTKernel.useOCCTAsSourceOfTruth || loftPreview.exact?.input == input {
            // A loft off a body's face meets that body there: on Auto it joins it.
            let faceBody = context.loftSections.first(where: \.isFace)?.bodyID
            commitFindingTouched(preview: preview, sample: nil, title: L("Loft"), context: context,
                                 touching: faceBody) {
                (preview.brep, preview.euclidMesh())
            }
            return
        }
        if loftPreviewJobs.isIdle {
            submitLoftPreview(context.loftSections.map(\.input), input: input)
        }
        editingLoftMagnitude = nil
        loftPreviewSession.deferCommitUntilIdle(input)
    }

    /// Cancel on the "Computing…" panel: forget the waiting Done, keep the tool.
    func cancelLoftCommit() {
        loftPreviewSession.abandonCommit()
        abandonFaceCommit()
    }

    /// Why a commit made as meshes left one: the loft itself, or combining it.
    static func loftMeshWarning(_ context: ToolContext) -> String {
        context.preview?.brep == nil ? LoftSolidKit.meshFallbackWarning : LoftSolidKit.meshResultWarning
    }

    /// After a loft's Done: a result that is a mesh is never silent. A cut
    /// through several bodies is one step per body, recorded in a row.
    func noteLoftCommitResult() {
        guard OCCTKernel.useOCCTAsSourceOfTruth, let context = toolContext,
              let design = context.loftDesign else { return }
        func isThisLoft(_ node: FeatureNode) -> Bool {
            if case let .loft(_, _, recorded?) = node.kind { return recorded == design }
            return false
        }
        let steps = session.document.features.nodes.reversed()
            .drop { !isThisLoft($0) }.prefix(while: isThisLoft)
        guard !steps.isEmpty else {
            showNotice(Self.loftMeshWarning(context))
            return
        }
        for node in steps {
            guard case let .loft(_, boolean, _) = node.kind,
                  let id = FeatureGraph.loftResultBodyID(node, boolean: boolean),
                  let body = session.document.body(with: id), body.brep == nil else { continue }
            showNotice(session.lastEvalWarnings[node.id] ?? LoftSolidKit.meshResultWarning)
            return
        }
    }

    // MARK: Reset

    /// Drop every trace of a loft: jobs, timers, mesh, handles.
    func resetLoftState() {
        cancelLoftPauseTimer()
        loftMagnitudeDrag = nil
        editingLoftMagnitude = nil
        loftReturn = nil
        loftReturnPick = nil
        loftGeneration &+= 1
        if !loftPreviewJobs.isIdle { PreviewKernelGate.revoke() }
        loftPreviewJobs.discardAll()
        loftPreviewSession.clearLatestRequest()
        loftPreviewSession.abandonCommit()
        loftPreview = LoftPreviewState()
        setLoftInvalidReason(nil)
        setLoftWarning(nil)
    }
}
