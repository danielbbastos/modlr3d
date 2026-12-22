//
//  EditorViewModel+RevolvePreview.swift
//  modlr3d
//
//  Revolve's live preview and ring drag. The `ApproximateRevolve` mesh is
//  the real shape with facets, so it is shown at once on every change; the
//  exact solid (`OCCTKernel.revolveSolid`, validated and tessellated) is
//  built off the main actor and replaces the mesh when it lands and still
//  matches what is asked.
//
//  | Moment                       | Shown              | Kernel                    |
//  |------------------------------|--------------------|---------------------------|
//  | Axis picked                  | mesh at 360        | exact, swapped in         |
//  | Drag tick                    | mesh               | none                      |
//  | Pause (`approxPauseDelay`)   | mesh stays         | exact, only validates     |
//  | Release, stepper, typed      | mesh, then exact   | exact                     |
//  | Invalid value                | last good solid    | none when already refused |
//  | Done                         | exact              | reuse, or wait off-main   |
//
//  Unlike Shell there is no per-tick exact build and no fold limit: the
//  mesh can be trusted wherever `RevolveValidity` passes.
//

import Foundation
import simd
import os
import Euclid

extension EditorViewModel {

    // MARK: Types

    /// What a plan was built for: the tool instance (profile, holes and
    /// plane never change within one) and the axis.
    struct RevolvePlanKey: Equatable {
        let instance: UUID
        let axis: RevolveAxis
    }

    /// One revolve the tool can ask for.
    nonisolated struct RevolveSessionInput: Equatable, Sendable {
        let instance: UUID
        let axis: RevolveAxis
        let angle: Double

        /// The same profile and axis, at any angle.
        func sameRevolve(as other: RevolveSessionInput) -> Bool {
            instance == other.instance && axis == other.axis
        }
    }

    /// Plain values for one exact build; shares no live shape.
    nonisolated struct RevolvePreviewInputs: @unchecked Sendable {
        let input: RevolveSessionInput
        let generation: UInt64
        let profile: Profile
        let holes: [Profile]
        let plane: SketchPlane
    }

    #if DEBUG
    /// Test hook: exact revolve builds (all, on the main thread), mesh builds
    /// on the main actor, jobs in flight, and an artificial build delay.
    nonisolated enum RevolvePreviewDebug {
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

    /// The revolve the tool asks for now, if one is armed.
    var currentRevolveInput: RevolveSessionInput? {
        guard let context = toolContext, case .revolve(let axis, let angle) = context.kind else { return nil }
        return RevolveSessionInput(instance: context.instance, axis: axis, angle: angle)
    }

    /// The cached plan for `context`'s profile and axis, made on a miss.
    func revolvePlan(for context: ToolContext) -> ApproximateRevolve.Plan? {
        guard case .revolve(let axis, _) = context.kind else { return nil }
        let key = RevolvePlanKey(instance: context.instance, axis: axis)
        if let cached = revolvePlanCache, cached.key == key { return cached.plan }
        guard let plan = ApproximateRevolve.plan(
            profile: context.profile, holes: context.holes, plane: context.plane, axis: axis)
        else { return nil }
        revolvePlanCache = (key, plan)
        return plan
    }

    /// The cached plan for the armed revolve, without making one.
    var cachedRevolvePlan: ApproximateRevolve.Plan? {
        guard let context = toolContext, case .revolve(let axis, _) = context.kind,
              let cached = revolvePlanCache,
              cached.key == RevolvePlanKey(instance: context.instance, axis: axis) else { return nil }
        return cached.plan
    }

    func revolveRefusal(for input: RevolveSessionInput) -> String? {
        guard let refused = revolveRefused, refused.input == input else { return nil }
        return refused.message.isEmpty
            ? L("The revolved body wouldn't be valid.") : refused.message
    }

    /// Why `angle` can't be built for the armed revolve, or nil.
    func revolveReason(_ verdict: RevolveValidity.Verdict, input: RevolveSessionInput) -> String? {
        switch verdict {
        case .valid: return revolveRefusal(for: input)
        case .zeroAngle: return L("A revolve needs an angle other than 0°.")
        case .selfOverlap, .tooMuchTurnWithoutElevation:
            return L("The revolved body wouldn't be valid.")
        }
    }

    func setRevolveInvalidReason(_ reason: String?) {
        if revolveInvalidReason != reason { revolveInvalidReason = reason }
    }

    /// The angle the shown solid was built at (the mesh, or the last exact
    /// one): where a release at an invalid value goes back to.
    var revolveShownAngle: Double? {
        if let mesh = approximateRevolvePreview { return mesh.angle }
        guard let current = currentRevolveInput, let exact = revolveExact,
              exact.input.sameRevolve(as: current) else { return nil }
        return exact.input.angle
    }

    // MARK: Handle

    /// The ring handle for the armed revolve (nil while picking an axis).
    var revolveHandleState: RevolveHandleState? {
        guard !visualizeActive, case .extruding = mode,
              let context = toolContext, case .revolve(_, let angle) = context.kind,
              let plan = cachedRevolvePlan else { return nil }
        let center = plan.origin + plan.axis * plan.centroid.y
        let height = max(plan.maxHeight - plan.minHeight, 1e-6)
        let pad = 0.25 * max(height, plan.centroid.x)
        return RevolveHandleState(
            center: center, axis: plan.axis, radial: plan.radial,
            radius: plan.centroid.x, angle: angle,
            isValid: revolveInvalidReason == nil,
            axisStart: plan.origin + plan.axis * (plan.minHeight - pad),
            axisEnd: plan.origin + plan.axis * (plan.maxHeight + pad))
    }

    /// The value pill's text, e.g. "360°".
    var revolveAngleLabel: String? {
        guard revolveHandleState != nil, let angle = toolContext?.angle else { return nil }
        return Self.revolveAngleText(angle)
    }

    nonisolated static func revolveAngleText(_ angle: Double) -> String {
        let rounded = (angle * 10).rounded() / 10
        return rounded == rounded.rounded()
            ? String(format: "%.0f°", rounded) : String(format: "%.1f°", rounded)
    }

    // MARK: Scene

    /// What the viewport shows for the armed revolve: the mesh while it is
    /// up, else the exact body for this input, else the last good one.
    /// Auto, New Body and Union show it as a neutral solid with its edges;
    /// Subtract and Intersect keep the translucent tool look.
    var revolvePreviewDrawable: BodyDrawable? {
        // Re-picking the axis: the old solid would cover the lines to tap.
        guard mode != .pickingRevolveAxis,
              let context = toolContext, let current = currentRevolveInput else { return nil }
        let opaque: Bool
        switch context.booleanOverride {
        case .auto, .newBody, .union: opaque = true
        case .subtract, .intersect: opaque = false
        }
        let shown: (mesh: RenderMesh, edges: FeatureEdgeSet, revision: UInt64)
        if let mesh = approximateRevolvePreview {
            // Bit 53: the approximate revolve (distinct from 54…62).
            shown = (mesh.mesh, mesh.edges, (1 << 53) | mesh.revision)
        } else if let preview = context.preview {
            shown = (preview.render, preview.edges, preview.meshRevision)
        } else if let exact = revolveExact, exact.input.sameRevolve(as: current) {
            shown = (exact.body.render, exact.body.edges, exact.body.meshRevision)
        } else {
            return nil
        }
        return BodyDrawable(
            id: toolPreviewID,
            renderMesh: shown.mesh,
            edges: shown.edges,
            meshRevision: shown.revision,
            modelMatrix: Transform3D.identity.matrixFloat,
            baseColor: SIMD4(0.72, 0.74, 0.78, 1),
            selectionState: opaque ? SelectionStateNone.rawValue : SelectionStatePreview.rawValue,
            isTranslucent: !opaque)
    }

    // MARK: Preview

    /// Recompute the revolve preview for `context` (`rebuildToolPreview`'s
    /// revolve case): every angle, axis or Result change comes through here.
    func refreshRevolvePreview(_ context: inout ToolContext) {
        guard case .revolve(let axis, let angle) = context.kind else { return }
        guard let plan = revolvePlan(for: context) else {
            // The profile crosses or lies on the axis.
            clearRevolveMesh()
            context.preview = nil
            context.isPendingValid = false
            setRevolveInvalidReason(L("The profile crosses the axis line. Pick a line beside the profile."))
            return
        }
        let input = RevolveSessionInput(instance: context.instance, axis: axis, angle: angle)
        let verdict = RevolveValidity.check(plan, angleDegrees: angle, elevation: 0)
        let reason = revolveReason(verdict, input: input)
        setRevolveInvalidReason(reason)
        context.isPendingValid = reason == nil
        guard reason == nil else {
            // Hold the last good solid; nothing to build.
            cancelRevolvePauseTimer()
            context.preview = nil
            return
        }
        let analytic = OCCTKernel.useOCCTAsSourceOfTruth
        if isDraggingRevolve {
            // Mesh only; a pause validates the exact once.
            buildRevolveMesh(plan, angle: angle)
            context.preview = analytic ? nil : revolveMeshBody()
            if analytic { armRevolvePauseTimer(expected: input) }
            return
        }
        cancelRevolvePauseTimer()
        guard analytic else {
            // Without the kernel the mesh is the result.
            buildRevolveMesh(plan, angle: angle)
            context.preview = revolveMeshBody()
            return
        }
        if let exact = revolveExact, exact.input == input {
            context.preview = exact.body
            clearRevolveMesh()
            return
        }
        buildRevolveMesh(plan, angle: angle)
        context.preview = nil
        if revolvePreviewSession.latestRequestInput != input || revolvePreviewJobs.isIdle {
            submitRevolvePreview(context, input: input)
        }
    }

    /// The mesh for `angle` from the cached plan.
    func buildRevolveMesh(_ plan: ApproximateRevolve.Plan, angle: Double) {
        if let mesh = approximateRevolvePreview, mesh.angle == angle { return }
        guard let built = ApproximateRevolve.build(plan, angleDegrees: angle) else { return }
        #if DEBUG
        RevolvePreviewDebug.meshBuilds += 1
        #endif
        approxRevolveRevision &+= 1
        approximateRevolvePreview = (built.mesh, built.edges, angle, approxRevolveRevision)
    }

    func clearRevolveMesh() {
        if approximateRevolvePreview != nil { approximateRevolvePreview = nil }
    }

    /// The mesh as a preview body (mesh-only mode, where it is the result).
    func revolveMeshBody() -> Body? {
        guard let mesh = approximateRevolvePreview else { return nil }
        return Body(id: toolPreviewID, name: "Tool Preview", transform: .identity,
                    render: mesh.mesh, edges: mesh.edges, revision: (1 << 53) | mesh.revision)
    }

    // MARK: Pause

    func cancelRevolvePauseTimer() {
        revolvePauseGeneration &+= 1
    }

    func armRevolvePauseTimer(expected: RevolveSessionInput) {
        revolvePauseGeneration &+= 1
        let generation = revolvePauseGeneration
        let delay = Self.approxPauseDelay
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, self.revolvePauseGeneration == generation, self.isDraggingRevolve,
                  self.currentRevolveInput == expected, self.revolveInvalidReason == nil,
                  let context = self.toolContext else { return }
            // Standing still: validate the exact once; the mesh stays.
            if self.revolveExact?.input == expected { return }
            if self.revolvePreviewSession.latestRequestInput == expected,
               !self.revolvePreviewJobs.isIdle { return }
            self.submitRevolvePreview(context, input: expected)
        }
    }

    // MARK: Exact jobs

    func submitRevolvePreview(_ context: ToolContext, input: RevolveSessionInput) {
        let inputs = RevolvePreviewInputs(
            input: input, generation: revolveGeneration, profile: context.profile,
            holes: context.holes, plane: context.plane)
        revolvePreviewSession.noteSubmitted(input)
        if let job = revolvePreviewJobs.submit(inputs) { startRevolvePreviewJob(job) }
    }

    func startRevolvePreviewJob(_ job: PreviewJobQueue<RevolvePreviewInputs>.Job) {
        let request = job.request
        let ticket = PreviewKernelGate.ticket()
        #if DEBUG
        RevolvePreviewDebug.began()
        #endif
        Task { [weak self] in
            let built = await Task.detached(priority: .userInitiated) {
                Self.buildRevolve(request, ticket: ticket)
            }.value
            #if DEBUG
            RevolvePreviewDebug.ended()
            #endif
            self?.finishRevolvePreviewJob(job, built: built)
        }
    }

    /// The exact revolve: built, validated and tessellated, from plain
    /// values. A revoked ticket builds nothing (nil, not final).
    nonisolated static func buildRevolve(
        _ request: RevolvePreviewInputs, ticket: PreviewKernelGate.Ticket?
    ) -> (body: Body?, failure: String?, isFinal: Bool) {
        if let ticket, !PreviewKernelGate.isCurrent(ticket) { return (nil, nil, false) }
        #if DEBUG
        RevolvePreviewDebug.record()
        if RevolvePreviewDebug.buildDelay > 0 { Thread.sleep(forTimeInterval: RevolvePreviewDebug.buildDelay) }
        #endif
        let axis = request.input.axis
        let plane = request.plane
        // `RevolveAxis` is sketch-local; OCCT takes a world axis (as
        // `evalRevolve` lifts it).
        let origin = plane.origin + plane.xAxis * axis.point.x + plane.yAxis * axis.point.y
        let direction = plane.xAxis * axis.direction.x + plane.yAxis * axis.direction.y
        let result: Result<BRepHandle, OCCTOpError>? = OCCTKernel.withCancelToken(ticket?.cancelToken) {
            guard let solid = OCCTKernel.revolveSolid(
                outer: request.profile, holes: request.holes, plane: plane,
                axisOrigin: origin, axisDirection: direction,
                angleRadians: request.input.angle * .pi / 180) else { return nil }
            return OCCTKernel.ensureValid(solid)
        }
        if let ticket, !PreviewKernelGate.isCurrent(ticket) { return (nil, nil, false) }
        switch result {
        case nil:
            return (nil, L("The revolved body wouldn't be valid."), true)
        case let .failure(error)?:
            return (nil, error.message, error.isFinal)
        case let .success(handle)?:
            var body = Body(id: BodyID(), name: "Tool Preview", transform: .identity,
                            primitive: nil, euclidMesh: Euclid.Mesh([]), revision: 0)
            guard body.adoptBRep(handle) else {
                return (nil, L("The revolved body wouldn't be valid."), true)
            }
            return (body, nil, false)
        }
    }

    func finishRevolvePreviewJob(_ job: PreviewJobQueue<RevolvePreviewInputs>.Job,
                                 built: (body: Body?, failure: String?, isFinal: Bool)) {
        let (show, next) = revolvePreviewJobs.finish(job.id)
        if let next { startRevolvePreviewJob(next) }
        defer {
            if revolvePreviewJobs.isIdle, let tapped = revolvePreviewSession.consumePendingCommit(),
               currentRevolveInput == tapped {
                commitRevolveWhenReady()
            }
        }
        let request = job.request
        guard request.generation == revolveGeneration,
              let current = currentRevolveInput, request.input.sameRevolve(as: current) else { return }
        // A newer result already showed, or this one was discarded: only a
        // result for exactly what is asked now still counts.
        guard show || request.input == current else { return }
        if var body = built.body {
            revolvePreviewRevision &+= 1
            body = Body(reidentified: body, id: toolPreviewID,
                        revision: (1 << 52) | revolvePreviewRevision)
            revolveExact = (request.input, body)
            if revolveRefused?.input == request.input { revolveRefused = nil }
        } else if built.isFinal {
            revolveRefused = (request.input, built.failure ?? "")
        } else {
            return // superseded or cancelled
        }
        guard request.input == current, var context = toolContext else { return }
        if built.body != nil {
            // Mid-drag the mesh stays (the pause only validates).
            guard !isDraggingRevolve else { return }
            refreshRevolvePreview(&context)
        } else {
            // Refused: drop a mesh at this angle so the last good solid shows.
            if approximateRevolvePreview?.angle == request.input.angle { clearRevolveMesh() }
            refreshRevolvePreview(&context)
        }
        toolContext = context
    }

    // MARK: Inputs

    /// The angle, clamped to a full turn either way (degrees, signed).
    /// Fixed while a Done waits: a new angle would drop that Done.
    func applyRevolveAngle(_ angle: Double) {
        guard !isComputingRevolveCommit, var context = toolContext, case .revolve(let axis, let current) = context.kind,
              angle.isFinite else { return }
        let clamped = min(max(angle, -360), 360)
        guard abs(clamped - current) > 1e-9 else { return }
        context.kind = .revolve(axis: axis, angle: clamped)
        refreshRevolvePreview(&context)
        toolContext = context
    }

    /// One options step: 5 degrees, landing on multiples of 5, skipping 0.
    nonisolated static func steppedRevolveAngle(_ angle: Double, up: Bool) -> Double {
        let step = GridScale.rotationStepDegrees
        var next = up ? (floor(angle / step + 1e-9) + 1) * step
                      : (ceil(angle / step - 1e-9) - 1) * step
        if abs(next) < 1e-9 { next += up ? step : -step }
        return min(max(next, -360), 360)
    }

    func stepRevolveAngle(up: Bool) {
        guard let angle = toolContext?.angle else { return }
        applyRevolveAngle(Self.steppedRevolveAngle(angle, up: up))
    }

    // MARK: Drag

    /// Begin dragging the ring's arrow. `rayOrigin`/`rayDirection` are the
    /// grab's ray. False when no revolve is armed.
    func beginRevolveDrag(ray: Ray) -> Bool {
        guard case .extruding = mode, let handle = revolveHandleState,
              !revolvePreviewSession.isComputingCommit else { return false }
        revolveRingDrag = RevolveRingDrag(
            center: handle.center, axis: handle.axis, radial: handle.radial,
            radius: handle.radius, startValue: handle.angle,
            grabOrigin: SIMD3<Double>(ray.origin), grabDirection: SIMD3<Double>(ray.direction),
            snapToGrid: AppSettings.shared.snapToGrid)
        return true
    }

    /// `screenAlong`: world distance moved along the ring's projected
    /// tangent at the handle since the grab (the edge-on fallback).
    func updateRevolveDrag(ray: Ray, screenAlong: Double) {
        guard var drag = revolveRingDrag else { return }
        let value = drag.update(rayOrigin: SIMD3<Double>(ray.origin),
                                rayDirection: SIMD3<Double>(ray.direction),
                                screenAlong: screenAlong)
        revolveRingDrag = drag
        applyRevolveAngle(value)
    }

    func endRevolveDrag() {
        guard revolveRingDrag != nil else { return }
        revolveRingDrag = nil
        cancelRevolvePauseTimer()
        guard var context = toolContext, case .revolve(let axis, let angle) = context.kind else { return }
        // Let go at an invalid value: back to the last good one.
        if revolveInvalidReason != nil, let good = revolveShownAngle, abs(good - angle) > 1e-9 {
            context.kind = .revolve(axis: axis, angle: good)
        }
        refreshRevolvePreview(&context)
        toolContext = context
    }

    // MARK: Axis

    /// The options' Axis chip "x": pick the axis again. Cancelling that
    /// pick returns to this revolve as it is.
    func reopenRevolveAxisPick() {
        guard case .extruding = mode, toolContext?.angle != nil,
              !isComputingRevolveCommit else { return }
        showToolOptions = false
        editingRevolveAngle = false
        endRevolveDrag()
        beginRevolveAxisPick()
    }

    // MARK: Commit

    /// Done: commit the exact result for this input, waiting for it off the
    /// main actor when it is still being built. Refused or invalid: say why
    /// and stay in the tool.
    func commitRevolveWhenReady() {
        guard !revolvePreviewSession.isComputingCommit, !isDraggingRevolve,
              var context = toolContext, case .revolve(_, let angle) = context.kind,
              let input = currentRevolveInput else { return }
        refreshRevolvePreview(&context)
        toolContext = context
        if let reason = revolveInvalidReason {
            errorMessage = reason
            return
        }
        if !OCCTKernel.useOCCTAsSourceOfTruth || revolveExact?.input == input,
           context.preview != nil {
            commitRevolve(context, angle: angle)
            return
        }
        // Still building (or never asked): wait for it without blocking.
        if revolvePreviewSession.latestRequestInput != input || revolvePreviewJobs.isIdle {
            submitRevolvePreview(context, input: input)
        }
        editingRevolveAngle = false
        revolvePreviewSession.deferCommitUntilIdle(input)
    }

    /// Cancel on the "Computing…" panel: forget the waiting Done, keep the
    /// tool and its preview.
    func cancelRevolveCommit() { revolvePreviewSession.abandonCommit() }

    /// Whether a Done is waiting for the exact build.
    var isComputingRevolveCommit: Bool { revolvePreviewSession.isComputingCommit }

    /// The value pill's typed entry: the same arithmetic as Extrude's pill,
    /// then Done.
    func beginRevolveAngleEdit() {
        guard !isComputingRevolveCommit else { return }
        editingRevolveAngle = true
    }

    func cancelRevolveAngleEdit() { editingRevolveAngle = false }

    func commitRevolveAngleEdit(_ text: String) {
        defer { editingRevolveAngle = false }
        guard let typed = ExpressionEvaluator.evaluate(text), toolContext?.angle != nil else {
            errorMessage = L("Couldn't read \"\(text)\" as an angle.")
            return
        }
        applyRevolveAngle(typed)
        commitTool()
    }

    // MARK: Reset

    /// Drop every trace of a revolve: jobs, timers, cache, mesh, handle.
    func resetRevolveState() {
        cancelRevolvePauseTimer()
        revolveRingDrag = nil
        editingRevolveAngle = false
        revolveGeneration &+= 1
        if !revolvePreviewJobs.isIdle { PreviewKernelGate.revoke() }
        revolvePreviewJobs.discardAll()
        revolvePreviewSession.clearLatestRequest()
        revolvePreviewSession.abandonCommit()
        revolvePlanCache = nil
        approximateRevolvePreview = nil
        revolveExact = nil
        revolveRefused = nil
        setRevolveInvalidReason(nil)
        revolveAxisLabel = nil
    }
}

extension Body {
    /// The same geometry under another id and revision (a preview body
    /// built off-main takes the tool preview's id on landing).
    init(reidentified body: Body, id: BodyID, revision: UInt64) {
        self.init(id: id, name: body.name, transform: body.transform,
                  render: body.render, edges: body.edges, revision: revision)
        self.brep = body.brep
        self.euclid = body.euclid
        self.primitive = body.primitive
    }
}
