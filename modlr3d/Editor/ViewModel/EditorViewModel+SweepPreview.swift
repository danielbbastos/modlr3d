//
//  EditorViewModel+SweepPreview.swift
//  modlr3d
//
//  Sweep's live preview, its settings and its twist handle. As Revolve's:
//  the `ApproximateSweep` mesh shows at once on every change, and the exact
//  solid (`SweepSolidKit`, validated) is built off the main actor and takes
//  the mesh's place when it lands and still matches what is asked.
//
//  | Moment                       | Shown              | Kernel                  |
//  |------------------------------|--------------------|-------------------------|
//  | Path piece added or removed  | mesh               | exact, swapped in       |
//  | Twist drag tick              | coarser mesh       | none                    |
//  | Pause (`approxPauseDelay`)   | mesh stays         | exact, only validates   |
//  | Release, stepper, typed      | mesh, then exact   | exact                   |
//  | Can't be built               | last good solid    | none when known         |
//  | Done                         | exact              | reuse, or wait off-main |
//
//  The tool stays in `.pickingSweepPath` throughout, so the path can be
//  changed at any time.
//

import Euclid
import Foundation
import os
import simd

extension EditorViewModel {

    // MARK: Types

    /// One sweep the tool can ask for. The profile and its plane never change
    /// within a tool instance.
    nonisolated struct SweepSessionInput: Equatable, Sendable {
        let instance: UUID
        let design: SweepDesign
    }

    /// Plain values for one exact build; shares no live shape.
    nonisolated struct SweepPreviewInputs: @unchecked Sendable {
        let input: SweepSessionInput
        let generation: UInt64
        let plan: ApproximateSweep.Plan
        let holes: [Profile]
    }

    /// Everything the preview keeps between changes, dropped as one.
    struct SweepPreviewState {
        var plan: (instance: UUID, plan: ApproximateSweep.Plan)?
        /// The cheap mesh on screen. Never committed.
        var mesh: (mesh: RenderMesh, edges: FeatureEdgeSet, design: SweepDesign, isDraft: Bool,
                   revision: UInt64)?
        /// The far end of the last layout that worked, for the handle.
        var end: (point: SIMD3<Double>, radial: SIMD3<Double>, axis: SIMD3<Double>, radius: Double)?
        /// The latest validated solid, for its input.
        var exact: (input: SweepSessionInput, body: Body)?
        /// The latest input the kernel refused, with its reason.
        var refused: (input: SweepSessionInput, message: String)?
        /// The last design that could be built: where a drag let go of at one
        /// that can't goes back to.
        var lastGood: SweepDesign?
    }

    #if DEBUG
    /// Test hook: exact sweep builds (all, on the main thread), mesh builds,
    /// jobs in flight, and an artificial build delay.
    nonisolated enum SweepPreviewDebug {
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

    var currentSweepInput: SweepSessionInput? {
        guard let context = toolContext, let design = context.sweepDesign else { return nil }
        return SweepSessionInput(instance: context.instance, design: design)
    }

    /// Whether a Done is waiting: for the exact build, then for the search for
    /// the bodies it meets.
    var isComputingSweepCommit: Bool { sweepPreviewSession.isComputingCommit || isComputingFaceCommit }

    var isDraggingSweepTwist: Bool { sweepTwistDrag != nil }

    private func sweepPlan(for context: ToolContext) -> ApproximateSweep.Plan? {
        if let cached = sweepPreview.plan, cached.instance == context.instance { return cached.plan }
        guard let plan = ApproximateSweep.plan(
            profile: context.profile, holes: context.holes, plane: context.plane) else { return nil }
        sweepPreview.plan = (context.instance, plan)
        return plan
    }

    private func setSweepInvalidReason(_ reason: String?) {
        if sweepInvalidReason != reason { sweepInvalidReason = reason }
    }

    // MARK: Path

    /// The exact pieces of the entities picked as the path, in pick order;
    /// ones that are gone or can't be a path are left out.
    func sweepPieces(_ ids: [UUID]) -> [(id: UUID, segments: [SweepPathSegment])] {
        ids.compactMap { id in
            for sketch in session.document.sketches {
                guard let entity = sketch.entities.first(where: { $0.id == id }) else { continue }
                let exact: ExactSplineCurve? = if case .spline = entity { sketch.exactSplineCurve(for: id) } else { nil }
                return SweepPathBuilder.segments(of: entity, exact: exact, in: sketch.plane).map { (id, $0) }
            }
            return nil
        }
    }

    /// What a path piece is called in the options.
    func sweepPathName(_ id: UUID) -> String {
        for sketch in session.document.sketches {
            switch sketch.entities.first(where: { $0.id == id }) {
            case .arc: return L("Arc")
            case .spline: return L("Spline")
            case .some: return L("Line")
            case nil: continue
            }
        }
        return L("Line")
    }

    /// Add a path entity, or take it off when it is on already. Taking one
    /// out of the middle leaves the part joined to the first pick, and says so.
    func toggleSweepPathEntity(_ id: UUID) {
        guard !isComputingSweepCommit, var context = toolContext, var design = context.sweepDesign else { return }
        let adding = !context.sweepPathEntityIDs.contains(id)
        let ids = adding ? context.sweepPathEntityIDs + [id] : context.sweepPathEntityIDs.filter { $0 != id }
        let pieces = sweepPieces(ids)
        let chain = SweepPathBuilder.chain(pieces.map(\.segments))
        if adding, chain.used.count < pieces.count {
            errorMessage = Self.sweepPieceApart
            return
        }
        let dropped = pieces.count - chain.used.count
        if dropped > 0 {
            showNotice(LCount(dropped, one: "\(dropped) more segment came off, as the path has to stay connected.",
                              other: "\(dropped) more segments came off, as the path has to stay connected."))
        }
        let used = Set(chain.used.map { pieces[$0].id })
        context.sweepPathEntityIDs = ids.filter(used.contains)
        design.path = chain.path
        setSweepDesign(design, in: &context)
        toolContext = context
    }

    private static var sweepPieceApart: String { L("That segment doesn't connect to either end of the path.") }

    /// Start the path from entities picked before the tool, whatever their
    /// order; closed ones are no path, and one that joins none is left out.
    func addSweepPath(_ ids: [UUID]) {
        guard var context = toolContext, var design = context.sweepDesign else { return }
        let pieces = sweepPieces(ids)
        guard !pieces.isEmpty else { return }
        let chain = SweepPathBuilder.chain(pieces.map(\.segments))
        if chain.used.count < pieces.count { showNotice(Self.sweepPieceApart) }
        context.sweepPathEntityIDs = chain.used.map { pieces[$0].id }
        design.path = chain.path
        setSweepDesign(design, in: &context)
        toolContext = context
    }

    func clearSweepPath() {
        guard !isComputingSweepCommit, var context = toolContext, var design = context.sweepDesign else { return }
        context.sweepPathEntityIDs = []
        design.path = []
        setSweepDesign(design, in: &context)
        toolContext = context
    }

    /// The options' Profile "Change": the next tap picks the profile. Again
    /// (or a tap on nothing): back to the path.
    func toggleSweepProfilePick() {
        // A step edited from History keeps its profile.
        guard toolContext?.stepEdit == nil else { return }
        guard !isComputingSweepCommit, toolContext?.sweepDesign != nil else { return }
        sweepPicksProfile.toggle()
    }

    /// Sweep another profile along the same path, with the same settings.
    func pickSweepProfile(ray: Ray) {
        sweepPicksProfile = false
        guard toolContext?.stepEdit == nil else { return }
        guard let before = toolContext, let design = before.sweepDesign,
              let hit = profileHit(ray: ray) else { return }
        startExtrude(with: hit)
        beginSweepPathPick()
        guard var context = toolContext, context.sweepDesign != nil else { return }
        context.sweepPathEntityIDs = before.sweepPathEntityIDs
        context.booleanOverride = before.booleanOverride
        context.resultSettled = before.resultSettled
        setSweepDesign(design, in: &context)
        toolContext = context
    }

    private func setSweepDesign(_ design: SweepDesign, in context: inout ToolContext) {
        context.kind = .sweep(spine: SweepPathBuilder.polyline(design.path), design: design)
        refreshSweepPreview(&context)
    }

    // MARK: Settings

    /// Change a setting; the preview follows. Fixed while a Done waits.
    func updateSweepDesign(_ change: (inout SweepDesign) -> Void) {
        guard !isComputingSweepCommit, var context = toolContext, let before = context.sweepDesign else { return }
        var design = before
        change(&design)
        guard design != before, design.twist.value.isFinite, design.scale.value.isFinite else { return }
        setSweepDesign(design, in: &context)
        toolContext = context
    }

    func setSweepTwist(_ degrees: Double) {
        updateSweepDesign {
            $0.twist = Expr(value: min(max(degrees, -SweepDesign.maxTwist), SweepDesign.maxTwist))
        }
    }

    /// Five degrees at a time, landing on multiples of five.
    func stepSweepTwist(up: Bool) {
        guard let twist = toolContext?.sweepDesign?.twist.value else { return }
        setSweepTwist(Self.steppedRevolveElevation(twist, up: up, step: GridScale.rotationStepDegrees))
    }

    func setSweepScale(_ scale: Double) {
        updateSweepDesign { $0.scale = Expr(value: scale) }
    }

    /// A tenth at a time, landing on tenths, never down to nothing.
    func stepSweepScale(up: Bool) {
        guard let scale = toolContext?.sweepDesign?.scale.value else { return }
        let next = Self.steppedRevolveElevation(scale, up: up, step: 0.1)
        setSweepScale(min(max((next * 10).rounded() / 10, 0.1), SweepDesign.maxScale))
    }

    // MARK: Handle

    /// The twist ring at the path's far end; nil until there is a sweep.
    var sweepHandleState: RevolveHandleState? {
        guard !visualizeActive, mode == .pickingSweepPath,
              let design = toolContext?.sweepDesign, !design.path.isEmpty,
              let end = sweepPreview.end else { return nil }
        return RevolveHandleState(
            center: end.point, axis: end.axis, radial: end.radial, radius: end.radius,
            angle: design.twist.value, isValid: sweepInvalidReason == nil,
            axisStart: end.point, axisEnd: end.point)
    }

    var sweepTwistLabel: String? {
        guard sweepHandleState != nil, let twist = toolContext?.sweepDesign?.twist.value else { return nil }
        return Self.revolveAngleText(twist)
    }

    // MARK: Scene

    /// The mesh while it is up, else the exact body, else the last good one;
    /// solid unless the result cuts (as Revolve).
    var sweepPreviewDrawable: BodyDrawable? {
        guard let context = toolContext, let current = currentSweepInput,
              !current.design.path.isEmpty else { return nil }
        let shown: (mesh: RenderMesh, edges: FeatureEdgeSet, revision: UInt64)
        if let mesh = sweepPreview.mesh {
            // Bit 51: the approximate sweep (50 its exact one; 52…62 are taken).
            shown = (mesh.mesh, mesh.edges, (1 << 51) | mesh.revision)
        } else if let preview = context.preview {
            shown = (preview.render, preview.edges, preview.meshRevision)
        } else if let exact = sweepPreview.exact, exact.input.instance == current.instance {
            shown = (exact.body.render, exact.body.edges, exact.body.meshRevision)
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

    // MARK: Preview

    /// Recompute the preview for `context`: every path, setting or Result
    /// change comes through here.
    func refreshSweepPreview(_ context: inout ToolContext) {
        guard let design = context.sweepDesign else { return }
        cancelSweepPauseTimer()
        guard !design.path.isEmpty else {
            // Nothing picked: nothing to show, and nothing wrong either.
            sweepPreview.mesh = nil
            sweepPreview.exact = nil
            sweepPreview.end = nil
            sweepPreview.lastGood = nil
            context.preview = nil
            context.isPendingValid = true
            setSweepInvalidReason(nil)
            return
        }
        let input = SweepSessionInput(instance: context.instance, design: design)
        guard let plan = sweepPlan(for: context) else {
            context.preview = nil
            context.isPendingValid = false
            setSweepInvalidReason(SweepSolidKit.Failure.invalid.message)
            return
        }
        let layout: SweepLayout
        switch ApproximateSweep.layout(plan, design: design, draft: isDraggingSweepTwist) {
        case let .success(made): layout = made
        case let .failure(problem):
            context.preview = nil
            context.isPendingValid = false
            setSweepInvalidReason(problem.message)
            return
        }
        placeSweepHandle(layout, plan: plan)
        if let refused = sweepPreview.refused, refused.input == input {
            context.preview = nil
            context.isPendingValid = false
            setSweepInvalidReason(refused.message)
            return
        }
        setSweepInvalidReason(nil)
        context.isPendingValid = true

        let analytic = OCCTKernel.useOCCTAsSourceOfTruth
        if analytic, !isDraggingSweepTwist, let exact = sweepPreview.exact, exact.input == input {
            sweepPreview.lastGood = design
            context.preview = exact.body
            sweepPreview.mesh = nil
            return
        }
        buildSweepMesh(plan, layout: layout)
        guard analytic else {
            // Without the kernel the mesh is the result.
            sweepPreview.lastGood = design
            context.preview = sweepPreview.mesh.map {
                Body(id: toolPreviewID, name: "Tool Preview", transform: .identity,
                     render: $0.mesh, edges: $0.edges, revision: (1 << 51) | $0.revision)
            }
            return
        }
        context.preview = nil
        if isDraggingSweepTwist {
            armSweepPauseTimer(expected: input)
        } else if sweepPreviewSession.latestRequestInput != input || sweepPreviewJobs.isIdle {
            submitSweepPreview(plan, holes: context.holes, input: input)
        }
    }

    private func buildSweepMesh(_ plan: ApproximateSweep.Plan, layout: SweepLayout) {
        if let mesh = sweepPreview.mesh, mesh.design == layout.design, !mesh.isDraft || isDraggingSweepTwist { return }
        let built = ApproximateSweep.build(plan, layout: layout)
        #if DEBUG
        SweepPreviewDebug.meshBuilds += 1
        #endif
        sweepMeshRevision &+= 1
        sweepPreview.mesh = (built.mesh, built.edges, layout.design, isDraggingSweepTwist, sweepMeshRevision)
    }

    private func placeSweepHandle(_ layout: SweepLayout, plan: ApproximateSweep.Plan) {
        let end = layout.untwistedEnd
        // Clear of the section's farthest corner, whatever the end scale.
        let radius = plan.reach * simd_length(end.u) * 1.3
        sweepPreview.end = (end.place(plan.profile.centroid), simd_normalize(end.u), layout.twistAxis, radius)
    }

    // MARK: Pause

    private func cancelSweepPauseTimer() { sweepPauseGeneration &+= 1 }

    private func armSweepPauseTimer(expected: SweepSessionInput) {
        sweepPauseGeneration &+= 1
        let generation = sweepPauseGeneration
        let delay = Self.approxPauseDelay
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, self.sweepPauseGeneration == generation, self.isDraggingSweepTwist,
                  self.currentSweepInput == expected, self.sweepInvalidReason == nil,
                  self.sweepPreview.exact?.input != expected,
                  let context = self.toolContext, let plan = self.sweepPlan(for: context) else { return }
            if self.sweepPreviewSession.latestRequestInput == expected, !self.sweepPreviewJobs.isIdle { return }
            self.submitSweepPreview(plan, holes: context.holes, input: expected)
        }
    }

    // MARK: Exact jobs

    private func submitSweepPreview(_ plan: ApproximateSweep.Plan, holes: [Profile], input: SweepSessionInput) {
        sweepPreviewSession.noteSubmitted(input)
        if let job = sweepPreviewJobs.submit(SweepPreviewInputs(
            input: input, generation: sweepGeneration, plan: plan, holes: holes)) {
            startSweepPreviewJob(job)
        }
    }

    private func startSweepPreviewJob(_ job: PreviewJobQueue<SweepPreviewInputs>.Job) {
        let request = job.request
        let ticket = PreviewKernelGate.ticket()
        #if DEBUG
        SweepPreviewDebug.began()
        #endif
        Task { [weak self] in
            let built = await Task.detached(priority: .userInitiated) {
                Self.buildSweep(request, ticket: ticket)
            }.value
            #if DEBUG
            SweepPreviewDebug.ended()
            #endif
            self?.finishSweepPreviewJob(job, built: built)
        }
    }

    /// The exact sweep, built and validated from plain values. A revoked
    /// ticket builds nothing (nil, not final).
    nonisolated static func buildSweep(
        _ request: SweepPreviewInputs, ticket: PreviewKernelGate.Ticket?
    ) -> (body: Body?, failure: String?, isFinal: Bool) {
        if let ticket, !PreviewKernelGate.isCurrent(ticket) { return (nil, nil, false) }
        #if DEBUG
        SweepPreviewDebug.record()
        if SweepPreviewDebug.buildDelay > 0 { Thread.sleep(forTimeInterval: SweepPreviewDebug.buildDelay) }
        #endif
        let plan = request.plan, design = request.input.design
        let result: Result<BRepHandle, SweepSolidKit.Failure> = OCCTKernel.withCancelToken(ticket?.cancelToken) {
            SweepSolidKit.build(profile: plan.profile, holes: request.holes, plane: plan.plane, design: design)
                .flatMap { built in
                    OCCTKernel.ensureValid(built.solid).mapError {
                        SweepSolidKit.Failure(message: $0.message, isFinal: $0.isFinal)
                    }
                }
        }
        if let ticket, !PreviewKernelGate.isCurrent(ticket) { return (nil, nil, false) }
        switch result {
        case let .failure(failure):
            return (nil, failure.message, failure.isFinal)
        case let .success(solid):
            // As the committed body will show it: the exact solid under the
            // same light mesh.
            guard let mesh = SweepSolidKit.displayMesh(solid: solid, plan: plan, design: design) else {
                return (nil, SweepSolidKit.Failure.invalid.message, true)
            }
            var body = Body(id: BodyID(), name: "Tool Preview", transform: .identity,
                            primitive: nil, euclidMesh: mesh.euclid, render: mesh.render, revision: 0)
            body.brep = solid
            return (body, nil, false)
        }
    }

    private func finishSweepPreviewJob(_ job: PreviewJobQueue<SweepPreviewInputs>.Job,
                                       built: (body: Body?, failure: String?, isFinal: Bool)) {
        let (show, next) = sweepPreviewJobs.finish(job.id)
        if let next { startSweepPreviewJob(next) }
        defer {
            if sweepPreviewJobs.isIdle, let tapped = sweepPreviewSession.consumePendingCommit(),
               currentSweepInput == tapped {
                commitSweepWhenReady()
            }
        }
        let request = job.request
        guard request.generation == sweepGeneration, let current = currentSweepInput,
              request.input.instance == current.instance, show || request.input == current else { return }
        if let body = built.body {
            sweepExactRevision &+= 1
            sweepPreview.exact = (request.input, Body(reidentified: body, id: toolPreviewID,
                                                      revision: (1 << 50) | sweepExactRevision))
            sweepPreview.lastGood = request.input.design
        } else if built.isFinal {
            sweepPreview.refused = (request.input, built.failure ?? SweepSolidKit.Failure.invalid.message)
        } else {
            return // superseded or cancelled
        }
        guard request.input == current, var context = toolContext else { return }
        if built.body != nil {
            // Mid-drag the mesh stays (the pause only validates).
            guard !isDraggingSweepTwist else { return }
        } else {
            // Refused: drop its mesh so the last good solid shows.
            sweepPreview.mesh = nil
        }
        refreshSweepPreview(&context)
        toolContext = context
    }

    // MARK: Drag

    func beginSweepTwistDrag(ray: Ray) -> Bool {
        guard let handle = sweepHandleState, !isComputingSweepCommit else { return false }
        sweepTwistDrag = RevolveRingDrag(
            center: handle.center, axis: handle.axis, radial: handle.radial, radius: handle.radius,
            startValue: handle.angle,
            grabOrigin: SIMD3<Double>(ray.origin), grabDirection: SIMD3<Double>(ray.direction),
            snapToGrid: AppSettings.shared.snapToGrid, limit: SweepDesign.maxTwist)
        return true
    }

    /// `screenAlong`: world distance moved along the ring's projected
    /// tangent since the grab (the edge-on fallback).
    func updateSweepTwistDrag(ray: Ray, screenAlong: Double) {
        guard var drag = sweepTwistDrag else { return }
        let value = drag.update(rayOrigin: SIMD3<Double>(ray.origin),
                                rayDirection: SIMD3<Double>(ray.direction), screenAlong: screenAlong)
        sweepTwistDrag = drag
        setSweepTwist(value)
    }

    /// Let go: at a twist that can't be built, back to the last good one;
    /// then the exact build.
    func endSweepTwistDrag() {
        guard sweepTwistDrag != nil else { return }
        sweepTwistDrag = nil
        guard var context = toolContext, var design = context.sweepDesign else { return }
        if sweepInvalidReason != nil, let good = sweepPreview.lastGood { design.twist = good.twist }
        setSweepDesign(design, in: &context)
        toolContext = context
    }

    // MARK: Typed twist

    func beginSweepTwistEdit() {
        guard !isComputingSweepCommit else { return }
        editingSweepTwist = true
    }

    func commitSweepTwistEdit(_ text: String) {
        defer { editingSweepTwist = false }
        guard let typed = ExpressionEvaluator.evaluate(text), toolContext?.sweepDesign != nil else {
            errorMessage = L("Couldn't read \"\(text)\" as an angle.")
            return
        }
        setSweepTwist(typed)
        commitTool()
    }

    // MARK: Commit

    /// Done: commit the exact result, waiting for it off the main actor when
    /// it is still being built. Can't be built: say why and stay in the tool.
    func commitSweepWhenReady() {
        if toolContext?.stepEdit != nil { return commitStepEdit() }
        guard !isComputingSweepCommit, !isDraggingSweepTwist, var context = toolContext,
              let input = currentSweepInput else { return }
        guard !input.design.path.isEmpty else {
            showNotice(SweepLayout.Problem.noPath.message)
            return
        }
        refreshSweepPreview(&context)
        toolContext = context
        if let reason = sweepInvalidReason {
            errorMessage = reason
            return
        }
        guard !sweepCommitWaits(context), let preview = context.preview else { return }
        // The bodies it meets are looked for with the solid already built.
        commitFindingTouched(preview: preview, sample: nil, title: L("Sweep"), context: context) {
            (preview.brep, preview.euclidMesh())
        }
    }

    /// Whether a Done on `context` has to wait for its exact result: still
    /// building, it is waited for without blocking and
    /// `commitSweepWhenReady` runs again. False for any other tool.
    func sweepCommitWaits(_ context: ToolContext) -> Bool {
        guard context.sweepDesign != nil, let input = currentSweepInput else { return false }
        if context.preview != nil,
           !OCCTKernel.useOCCTAsSourceOfTruth || sweepPreview.exact?.input == input { return false }
        if sweepPreviewJobs.isIdle, let plan = sweepPlan(for: context) {
            submitSweepPreview(plan, holes: context.holes, input: input)
        }
        editingSweepTwist = false
        sweepPreviewSession.deferCommitUntilIdle(input)
        return true
    }

    /// Cancel on the "Computing…" panel: forget the waiting Done, keep the tool.
    func cancelSweepCommit() {
        sweepPreviewSession.abandonCommit()
        abandonFaceCommit()
    }

    // MARK: Reset

    /// Drop every trace of a sweep: jobs, timers, mesh, handle.
    func resetSweepState() {
        cancelSweepPauseTimer()
        sweepTwistDrag = nil
        editingSweepTwist = false
        sweepPicksProfile = false
        sweepGeneration &+= 1
        if !sweepPreviewJobs.isIdle { PreviewKernelGate.revoke() }
        sweepPreviewJobs.discardAll()
        sweepPreviewSession.clearLatestRequest()
        sweepPreviewSession.abandonCommit()
        sweepPreview = SweepPreviewState()
        setSweepInvalidReason(nil)
    }
}
