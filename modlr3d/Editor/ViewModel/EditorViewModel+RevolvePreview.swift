//
//  EditorViewModel+RevolvePreview.swift
//  modlr3d
//
//  Revolve's live preview and its two handles: the ring (angle) and the
//  arrow on the axis (elevation, which turns the revolve into a coil). The
//  `ApproximateRevolve` mesh is the real shape with facets, so it is shown
//  at once on every change; the exact solid (`OCCTKernel.revolveSolid`, or
//  `coilSolid` when elevated; validated and tessellated) is built off the
//  main actor and replaces the mesh when it lands and still matches the
//  (angle, elevation) asked.
//
//  | Moment                       | Shown              | Kernel                    |
//  |------------------------------|--------------------|---------------------------|
//  | Axis picked                  | mesh at 360 / 0    | exact, swapped in         |
//  | Drag tick (either handle)    | mesh               | none                      |
//  | Pause (`approxPauseDelay`)   | mesh stays         | exact, only validates     |
//  | Release, stepper, typed      | mesh, then exact   | exact                     |
//  | Invalid value                | last good solid    | none when already refused |
//  | Release at an invalid value  | last good pair     | as for that pair          |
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
        /// mm along the axis over the whole turn; 0 is flat.
        var elevation: Double = 0

        /// The same profile and axis, at any angle and elevation.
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
        guard let context = toolContext,
              case .revolve(let axis, let angle, let elevation) = context.kind else { return nil }
        return RevolveSessionInput(instance: context.instance, axis: axis, angle: angle, elevation: elevation)
    }

    /// The cached plan for `context`'s profile and axis, made on a miss.
    func revolvePlan(for context: ToolContext) -> ApproximateRevolve.Plan? {
        guard case .revolve(let axis, _, _) = context.kind else { return nil }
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
        guard let context = toolContext, case .revolve(let axis, _, _) = context.kind,
              let cached = revolvePlanCache,
              cached.key == RevolvePlanKey(instance: context.instance, axis: axis) else { return nil }
        return cached.plan
    }

    func revolveRefusal(for input: RevolveSessionInput) -> String? {
        guard let refused = revolveRefused, refused.input == input else { return nil }
        return refused.message.isEmpty
            ? L("The revolved body wouldn't be valid.") : refused.message
    }

    /// Why the input can't be built for the armed revolve, or nil.
    func revolveReason(_ verdict: RevolveValidity.Verdict, input: RevolveSessionInput) -> String? {
        verdict == .valid ? revolveRefusal(for: input) : RevolveValidity.message(verdict)
    }

    func setRevolveInvalidReason(_ reason: String?) {
        if revolveInvalidReason != reason { revolveInvalidReason = reason }
    }

    /// The (angle, elevation) the shown solid was built at (the mesh, or
    /// the last exact one): where a release at an invalid value goes back to.
    var revolveShownValue: (angle: Double, elevation: Double)? {
        if let mesh = approximateRevolvePreview { return (mesh.angle, mesh.elevation) }
        guard let current = currentRevolveInput, let exact = revolveExact,
              exact.input.sameRevolve(as: current) else { return nil }
        return (exact.input.angle, exact.input.elevation)
    }

    // MARK: Handle

    /// The handles for the armed revolve (nil while picking an axis).
    var revolveHandleState: RevolveHandleState? {
        guard !visualizeActive, case .extruding = mode,
              let context = toolContext, case .revolve(_, let angle, let elevation) = context.kind,
              let plan = cachedRevolvePlan else { return nil }
        let center = plan.origin + plan.axis * plan.centroid.y
        let height = max(plan.maxHeight - plan.minHeight, 1e-6)
        let pad = 0.25 * max(height, plan.centroid.x)
        // The axis line reaches past the lifted end too, where the arrow sits.
        return RevolveHandleState(
            center: center, axis: plan.axis, radial: plan.radial,
            radius: plan.centroid.x, angle: angle, elevation: elevation,
            activeHandle: revolveActiveHandle,
            isValid: revolveInvalidReason == nil,
            axisStart: plan.origin + plan.axis * (plan.minHeight + min(elevation, 0) - pad),
            axisEnd: plan.origin + plan.axis * (plan.maxHeight + max(elevation, 0) + pad))
    }

    /// The value pill's text, e.g. "360°".
    var revolveAngleLabel: String? {
        guard revolveHandleState != nil, let angle = toolContext?.angle else { return nil }
        return Self.revolveAngleText(angle)
    }

    /// The elevation pill's text, in display units.
    var revolveElevationLabel: String? {
        guard revolveHandleState != nil, let elevation = toolContext?.elevation else { return nil }
        return AppSettings.shared.unit.compactLengthString(fromMM: elevation)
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
        guard case .revolve(let axis, let angle, let elevation) = context.kind else { return }
        guard let plan = revolvePlan(for: context) else {
            // The profile crosses or lies on the axis.
            clearRevolveMesh()
            context.preview = nil
            context.isPendingValid = false
            setRevolveInvalidReason(L("The profile crosses the axis line. Pick a line beside the profile."))
            return
        }
        let input = RevolveSessionInput(instance: context.instance, axis: axis, angle: angle,
                                        elevation: elevation)
        let verdict = RevolveValidity.check(plan, angleDegrees: angle, elevation: elevation)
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
            buildRevolveMesh(plan, angle: angle, elevation: elevation)
            context.preview = analytic ? nil : revolveMeshBody()
            if analytic { armRevolvePauseTimer(expected: input) }
            return
        }
        cancelRevolvePauseTimer()
        guard analytic else {
            // Without the kernel the mesh is the result.
            buildRevolveMesh(plan, angle: angle, elevation: elevation)
            context.preview = revolveMeshBody()
            return
        }
        if let exact = revolveExact, exact.input == input {
            context.preview = exact.body
            clearRevolveMesh()
            return
        }
        buildRevolveMesh(plan, angle: angle, elevation: elevation)
        context.preview = nil
        if revolvePreviewSession.latestRequestInput != input || revolvePreviewJobs.isIdle {
            submitRevolvePreview(context, input: input)
        }
    }

    /// The mesh for (`angle`, `elevation`) from the cached plan.
    func buildRevolveMesh(_ plan: ApproximateRevolve.Plan, angle: Double, elevation: Double) {
        if let mesh = approximateRevolvePreview, mesh.angle == angle, mesh.elevation == elevation { return }
        guard let built = ApproximateRevolve.build(plan, angleDegrees: angle, elevation: elevation)
        else { return }
        #if DEBUG
        RevolvePreviewDebug.meshBuilds += 1
        #endif
        approxRevolveRevision &+= 1
        approximateRevolvePreview = (built.mesh, built.edges, angle, elevation, approxRevolveRevision)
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
        let angleRadians: Double = request.input.angle * .pi / 180
        let elevation = request.input.elevation
        let result: Result<BRepHandle, OCCTOpError>? = OCCTKernel.withCancelToken(ticket?.cancelToken) {
            // Elevated: the coil (as `evalRevolve` builds it), else a plain revolve.
            let built = elevation != 0
                ? OCCTKernel.coilSolid(
                    outer: request.profile, holes: request.holes, plane: plane,
                    axisOrigin: origin, axisDirection: direction,
                    angleRadians: angleRadians, elevation: elevation)
                : OCCTKernel.revolveSolid(
                    outer: request.profile, holes: request.holes, plane: plane,
                    axisOrigin: origin, axisDirection: direction,
                    angleRadians: angleRadians)
            guard let solid = built else { return nil }
            return OCCTKernel.ensureValid(solid)
        }
        if let ticket, !PreviewKernelGate.isCurrent(ticket) { return (nil, nil, false) }
        switch result {
        case nil:
            return (nil, L("The revolved body wouldn't be valid."), true)
        case let .failure(error)?:
            return (nil, error.message, error.isFinal)
        case let .success(handle)?:
            if elevation != 0, let plan = ApproximateRevolve.plan(
                profile: request.profile, holes: request.holes, plane: plane, axis: axis) {
                // As `emitFullSolid` shows the committed coil: the exact solid
                // under the light mesh. The kernel's own tessellation takes
                // 36k triangles a turn on a round section and gives up at its
                // deadline from about ten turns.
                var body = Body(
                    id: BodyID(), name: "Tool Preview", transform: .identity, primitive: nil,
                    euclidMesh: ApproximateRevolve.euclidMesh(
                        plan, angleDegrees: request.input.angle, elevation: elevation),
                    revision: 0)
                body.brep = handle
                return (body, nil, false)
            }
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
            // Refused: drop a mesh at this value so the last good solid shows.
            if let mesh = approximateRevolvePreview, mesh.angle == request.input.angle,
               mesh.elevation == request.input.elevation { clearRevolveMesh() }
            refreshRevolvePreview(&context)
        }
        toolContext = context
    }

    // MARK: Inputs

    /// The (angle, elevation) a revolve can take: flat, the angle is clamped
    /// to a full turn either way; elevated, to `RevolveValidity.maxDegrees`
    /// (a coil may make many turns). Every setter and drag goes through this.
    nonisolated static func normalisedRevolve(angle: Double, elevation: Double)
        -> (angle: Double, elevation: Double) {
        let limit = elevation == 0 ? 360 : RevolveValidity.maxDegrees
        return (min(max(angle, -limit), limit), elevation)
    }

    /// Set both values at once (normalised); the preview follows.
    func applyRevolveValue(angle: Double, elevation: Double) {
        guard !isComputingRevolveCommit, var context = toolContext,
              case .revolve(let axis, let current, let currentElevation) = context.kind,
              angle.isFinite, elevation.isFinite else { return }
        let next = Self.normalisedRevolve(angle: angle, elevation: elevation)
        guard abs(next.angle - current) > 1e-9 || abs(next.elevation - currentElevation) > 1e-9
        else { return }
        context.kind = .revolve(axis: axis, angle: next.angle, elevation: next.elevation)
        refreshRevolvePreview(&context)
        toolContext = context
    }

    /// The angle, clamped for the current elevation (degrees, signed).
    /// Fixed while a Done waits: a new angle would drop that Done.
    func applyRevolveAngle(_ angle: Double) {
        guard !isComputingRevolveCommit, let elevation = toolContext?.elevation else { return }
        // At 0 the pitch can't be read back; the Turns row may want it next.
        let held = angle == 0 ? revolvePitch : nil
        revolveAngleBeforeFlat = nil
        applyRevolveValue(angle: angle, elevation: elevation)
        revolveHeldPitch = held
    }

    /// The elevation (mm along the axis, signed; 0 flat). Back to 0 clamps
    /// the angle to a full turn; leaving 0 again gives the turns back, unless
    /// the angle was set meanwhile. Fixed while a Done waits.
    func applyRevolveElevation(_ elevation: Double) {
        guard !isComputingRevolveCommit, elevation.isFinite,
              let angle = toolContext?.angle, let current = toolContext?.elevation else { return }
        revolveHeldPitch = nil
        if elevation == 0 {
            if current != 0, abs(angle) > 360 {
                revolveAngleBeforeFlat = angle
                revolveFlatTurnsTyped = false
            }
            applyRevolveValue(angle: angle, elevation: 0)
        } else {
            applyRevolveValue(angle: revolveAngleBeforeFlat ?? angle, elevation: elevation)
            revolveAngleBeforeFlat = nil
        }
    }

    /// The largest |angle| at `elevation`.
    nonisolated static func revolveAngleLimit(elevation: Double) -> Double {
        elevation == 0 ? 360 : RevolveValidity.maxDegrees
    }

    /// One options step: 5 degrees (or `step`), landing on its multiples,
    /// skipping 0, within ±`limit`.
    nonisolated static func steppedRevolveAngle(
        _ angle: Double, up: Bool, limit: Double = 360, step: Double = GridScale.rotationStepDegrees
    ) -> Double {
        var next = up ? (floor(angle / step + 1e-9) + 1) * step
                      : (ceil(angle / step - 1e-9) - 1) * step
        if abs(next) < 1e-9 { next += up ? step : -step }
        return min(max(next, -limit), limit)
    }

    func stepRevolveAngle(up: Bool) {
        guard let angle = toolContext?.angle, let elevation = toolContext?.elevation else { return }
        revolveActiveHandle = .angle
        applyRevolveAngle(Self.steppedRevolveAngle(
            angle, up: up, limit: Self.revolveAngleLimit(elevation: elevation)))
    }

    /// One elevation step: the drag step, landing on its multiples; 0 is
    /// allowed (flat).
    nonisolated static func steppedRevolveElevation(_ elevation: Double, up: Bool, step: Double) -> Double {
        guard step > 0 else { return elevation }
        let next = up ? (floor(elevation / step + 1e-9) + 1) * step
                      : (ceil(elevation / step - 1e-9) - 1) * step
        return abs(next) < 1e-9 ? 0 : next
    }

    func stepRevolveElevation(up: Bool) {
        guard let elevation = toolContext?.elevation else { return }
        revolveActiveHandle = .elevation
        applyRevolveElevation(Self.steppedRevolveElevation(elevation, up: up, step: dragStepMM))
    }

    // MARK: Pitch and turns

    /// How the options enter a revolve: angle and elevation, or pitch and
    /// turns (`RevolvePitch`). Only angle and elevation are ever stored.
    enum RevolveEntry: Hashable, Sendable { case angle, turns }

    /// Signed turns; nil with no revolve armed. Flat, the turns waiting for
    /// a pitch: the row shows what the next pitch will use, and typing over
    /// it replaces it.
    var revolveTurns: Double? {
        toolContext?.angle.map { RevolvePitch.turns(angle: revolveAngleBeforeFlat ?? $0) }
    }

    /// Signed mm per turn; nil with no revolve armed. At 0 turns, the held
    /// pitch, or the elevation as the rise of one turn.
    var revolvePitch: Double? {
        guard let angle = toolContext?.angle, let elevation = toolContext?.elevation else { return nil }
        return revolveHeldPitch ?? RevolvePitch.pitch(angle: angle, elevation: elevation) ?? elevation
    }

    /// New turns at the same pitch: angle and elevation change together, so
    /// the preview refreshes once. Flat, only one turn can show; more are
    /// remembered for the next pitch, so either row can be typed first.
    /// Fixed while a Done waits.
    func setRevolveTurns(_ turns: Double) {
        guard !isComputingRevolveCommit, turns.isFinite, let pitch = revolvePitch else { return }
        revolveActiveHandle = .angle
        let next = RevolvePitch.revolve(turns: turns, pitch: pitch)
        let most = RevolveValidity.maxDegrees
        revolveAngleBeforeFlat = pitch == 0 && abs(turns) > 1 ? min(max(turns * 360, -most), most) : nil
        revolveFlatTurnsTyped = true
        applyRevolveValue(angle: next.angle, elevation: next.elevation)
        // Typing "0.5" passes through 0 turns, which holds no pitch.
        revolveHeldPitch = next.angle == 0 ? pitch : nil
    }

    /// A new pitch at the same turns. Pitch 0 goes flat (one turn at most)
    /// and the turns come back with the next pitch, so the elevation is
    /// worked out from those turns, not the clamped angle. Fixed while a
    /// Done waits.
    func setRevolvePitch(_ pitch: Double) {
        guard !isComputingRevolveCommit, pitch.isFinite,
              let angle = toolContext?.angle, toolContext?.elevation != nil else { return }
        revolveActiveHandle = .elevation
        let turnsAngle = revolveAngleBeforeFlat ?? angle
        guard turnsAngle != 0 else {
            // No turns to raise: keep it for the next turns value.
            revolveHeldPitch = pitch
            return
        }
        revolveHeldPitch = nil
        // Turns already waiting stay as they were, typed or not.
        if revolveAngleBeforeFlat == nil { revolveFlatTurnsTyped = false }
        revolveAngleBeforeFlat = pitch == 0 && abs(turnsAngle) > 360 ? turnsAngle : nil
        let next = RevolvePitch.revolve(turns: RevolvePitch.turns(angle: turnsAngle), pitch: pitch)
        applyRevolveValue(angle: next.angle, elevation: next.elevation)
    }

    /// One turn either way, landing on whole turns, skipping 0. Turns that
    /// wait for a pitch step on from where they are.
    func stepRevolveTurns(up: Bool) {
        guard let turns = revolveTurns, let pitch = revolvePitch else { return }
        let limit = revolveAngleBeforeFlat == nil ? RevolvePitch.maxTurns(pitch: pitch)
                                                  : RevolveValidity.maxDegrees / 360
        setRevolveTurns(Self.steppedRevolveAngle(turns, up: up, limit: limit, step: 1))
    }

    /// One drag step of pitch, landing on its multiples; 0 is allowed.
    func stepRevolvePitch(up: Bool) {
        guard let pitch = revolvePitch else { return }
        setRevolvePitch(Self.steppedRevolveElevation(pitch, up: up, step: dragStepMM))
    }

    // MARK: Drag

    /// Begin dragging the ring's arrow. `rayOrigin`/`rayDirection` are the
    /// grab's ray. False when no revolve is armed.
    func beginRevolveDrag(ray: Ray) -> Bool {
        guard case .extruding = mode, let handle = revolveHandleState,
              !revolvePreviewSession.isComputingCommit else { return false }
        revolveLiftDrag = nil
        revolveAngleBeforeFlat = nil
        revolveHeldPitch = nil
        revolveActiveHandle = .angle
        revolveRingDrag = RevolveRingDrag(
            center: handle.center, axis: handle.axis, radial: handle.radial,
            radius: handle.radius, startValue: handle.angle,
            grabOrigin: SIMD3<Double>(ray.origin), grabDirection: SIMD3<Double>(ray.direction),
            snapToGrid: AppSettings.shared.snapToGrid,
            limit: Self.revolveAngleLimit(elevation: handle.elevation))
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
        settleRevolveRelease()
    }

    /// Begin dragging the elevation arrow. False when no revolve is armed.
    func beginRevolveLiftDrag(ray: Ray) -> Bool {
        guard case .extruding = mode, let handle = revolveHandleState,
              !revolvePreviewSession.isComputingCommit else { return false }
        revolveRingDrag = nil
        revolveAngleBeforeFlat = nil
        revolveHeldPitch = nil
        revolveActiveHandle = .elevation
        revolveLiftDrag = RevolveLiftDrag(
            origin: handle.center, axis: handle.axis,
            startElevation: handle.elevation, startAngle: handle.angle,
            grabOrigin: SIMD3<Double>(ray.origin), grabDirection: SIMD3<Double>(ray.direction))
        return true
    }

    /// `screenAlong`: world distance moved along the axis' projected
    /// direction since the grab (the end-on fallback).
    func updateRevolveLiftDrag(ray: Ray, screenAlong: Double) {
        guard let drag = revolveLiftDrag,
              let raw = drag.elevation(rayOrigin: SIMD3<Double>(ray.origin),
                                       rayDirection: SIMD3<Double>(ray.direction),
                                       screenAlong: screenAlong) else { return }
        let elevation = gridSnappedLength(raw)
        // The grabbed angle, clamped only while the elevation reads 0.
        applyRevolveValue(angle: drag.angle(atElevation: elevation), elevation: elevation)
    }

    func endRevolveLiftDrag() {
        guard revolveLiftDrag != nil else { return }
        revolveLiftDrag = nil
        settleRevolveRelease()
    }

    /// A handle let go: at an invalid value, back to the last good
    /// (angle, elevation); then the exact build for what stays.
    private func settleRevolveRelease() {
        cancelRevolvePauseTimer()
        guard var context = toolContext, case .revolve(let axis, let angle, let elevation) = context.kind
        else { return }
        if revolveInvalidReason != nil, let good = revolveShownValue,
           abs(good.angle - angle) > 1e-9 || abs(good.elevation - elevation) > 1e-9 {
            context.kind = .revolve(axis: axis, angle: good.angle, elevation: good.elevation)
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
        editingRevolveAngle = false
        editingRevolveElevation = false
        endRevolveDrag()
        endRevolveLiftDrag()
        beginRevolveAxisPick()
    }

    // MARK: Commit

    /// Done: commit the exact result for this input, waiting for it off the
    /// main actor when it is still being built. Refused or invalid: say why
    /// and stay in the tool.
    func commitRevolveWhenReady() {
        if toolContext?.stepEdit != nil { return commitStepEdit() }
        guard !revolvePreviewSession.isComputingCommit, !isDraggingRevolve,
              var context = toolContext, case .revolve(_, let angle, let elevation) = context.kind
        else { return }
        refreshRevolvePreview(&context)
        toolContext = context
        if let reason = revolveInvalidReason {
            errorMessage = reason
            return
        }
        if !revolveCommitWaits(context) { commitRevolve(context, angle: angle, elevation: elevation) }
    }

    /// Whether a Done on `context` has to wait for its exact result: still
    /// building (or never asked), it is waited for without blocking and
    /// `commitRevolveWhenReady` runs again. False for any other tool.
    func revolveCommitWaits(_ context: ToolContext) -> Bool {
        guard case .revolve = context.kind, let input = currentRevolveInput else { return false }
        if !OCCTKernel.useOCCTAsSourceOfTruth || revolveExact?.input == input,
           context.preview != nil { return false }
        if revolvePreviewSession.latestRequestInput != input || revolvePreviewJobs.isIdle {
            submitRevolvePreview(context, input: input)
        }
        editingRevolveAngle = false
        editingRevolveElevation = false
        revolvePreviewSession.deferCommitUntilIdle(input)
        return true
    }

    /// Commit the exact `preview`: a new body, or a boolean with the bodies it
    /// really meets. Finding those can take seconds against a coil's mesh, so
    /// it runs off the main actor (under the "Computing…" panel); with no
    /// body near there is nothing to find and it commits at once.
    func commitRevolve(_ context: ToolContext, angle: Double, elevation: Double) {
        // Signed: a negative angle turns the other way.
        guard abs(angle) > 1e-6, let preview = context.preview,
              let plan = revolvePlan(for: context) else {
            cancelTool()
            return
        }
        guard !isRunningToolCommit else { return }
        let override = context.booleanOverride
        // A little wider than the display mesh, which cuts corners on curves:
        // by at most the sagitta of its coarsest ring step.
        let slack = 0.05 + plan.maxRadius * (1 - cos(.pi / Double(ApproximateRevolve.minRingsPerTurn)))
        let bounds = Self.worldBounds(of: preview), pad = Vector(slack, slack, slack)
        let gate = Euclid.Bounds(min: bounds.min - pad, max: bounds.max + pad)
        let candidates = override == .newBody ? [] : booleanCandidates(for: context).filter {
            context.sourceBody == $0.id || gate.intersects(Self.worldBounds(of: $0))
        }
        if override == .newBody || (override == .auto && candidates.isEmpty) {
            addStandaloneToolBody(preview: preview, title: L("Revolve"), context: context)
            return
        }
        guard let input = currentRevolveInput else { return }
        let search = TouchSearch(candidates: candidates, sourceID: context.sourceBody,
                                 override: override, sample: nil)
        let token = revolvePreviewSession.beginDetachedCommit()
        let dispatchedChangeCount = session.changeCount
        let tool = preview.brep
        launchTouchSearch(search, token: token, buildTool: {
            // The light mesh, not the exact solid's display triangles.
            (tool, ApproximateRevolve.euclidMesh(plan, angleDegrees: angle, elevation: elevation))
        }) { [weak self] mergeTool, touched in
            guard let self, self.revolvePreviewSession.finishDetachedCommit(token) else { return }
            guard let current = self.toolContext, self.currentRevolveInput == input,
                  current.booleanOverride == override,
                  self.session.changeCount == dispatchedChangeCount else { return }
            self.commitToolResult(preview: preview, mergeTool: mergeTool,
                                  title: L("Revolve"), context: current, touched: touched)
        }
    }

    /// Cancel on the "Computing…" panel: forget the waiting Done, keep the
    /// tool and its preview.
    func cancelRevolveCommit() {
        revolvePreviewSession.abandonCommit()
        cancelToolReplay()
    }

    /// Whether a Done is waiting for the exact build, the touch search, or
    /// its result (the replay, or the mesh boolean after it).
    var isComputingRevolveCommit: Bool {
        revolvePreviewSession.isComputingCommit || (isRunningToolCommit && toolContext?.angle != nil)
    }

    /// The value pill's typed entry: the same arithmetic as Extrude's pill,
    /// then Done. One pill edits at a time.
    func beginRevolveAngleEdit() {
        guard !isComputingRevolveCommit else { return }
        editingRevolveElevation = false
        editingRevolveAngle = true
    }

    func cancelRevolveAngleEdit() { editingRevolveAngle = false }

    func commitRevolveAngleEdit(_ text: String) {
        defer { editingRevolveAngle = false }
        guard let typed = ExpressionEvaluator.evaluate(text), toolContext?.angle != nil else {
            errorMessage = L("Couldn't read \"\(text)\" as an angle.")
            return
        }
        revolveActiveHandle = .angle
        applyRevolveAngle(typed)
        commitTool()
    }

    /// The elevation pill's typed entry, in display units, then Done.
    func beginRevolveElevationEdit() {
        guard !isComputingRevolveCommit else { return }
        editingRevolveAngle = false
        editingRevolveElevation = true
    }

    func cancelRevolveElevationEdit() { editingRevolveElevation = false }

    func commitRevolveElevationEdit(_ text: String) {
        defer { editingRevolveElevation = false }
        guard let typed = ExpressionEvaluator.evaluate(text), toolContext?.elevation != nil else {
            errorMessage = L("Couldn't read \"\(text)\" as a length.")
            return
        }
        revolveActiveHandle = .elevation
        // The pill shows and edits the display unit; the tool works in mm.
        applyRevolveElevation(AppSettings.shared.unit.mm(fromDisplay: typed))
        commitTool()
    }

    // MARK: Reset

    /// Drop every trace of a revolve: jobs, timers, cache, mesh, handle.
    func resetRevolveState() {
        cancelRevolvePauseTimer()
        revolveRingDrag = nil
        revolveLiftDrag = nil
        revolveAngleBeforeFlat = nil
        revolveHeldPitch = nil
        // `revolveEntry` stays: this also runs when the axis is picked again.
        revolveActiveHandle = .angle
        editingRevolveAngle = false
        editingRevolveElevation = false
        revolveGeneration &+= 1
        if !revolvePreviewJobs.isIdle { PreviewKernelGate.revoke() }
        revolvePreviewJobs.discardAll()
        revolvePreviewSession.clearLatestRequest()
        cancelRevolveCommit()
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
