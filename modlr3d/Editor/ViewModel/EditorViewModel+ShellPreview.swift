//
//  EditorViewModel+ShellPreview.swift
//  modlr3d
//
//  Shell's live preview: the exact off-main kernel build, the cheap
//  `ApproximateShell` mesh, and the arrow drag that switches between them
//  with the chamfer/fillet drag's policy (EditorViewModel+ChamferFillet).
//

import Foundation
import simd

extension EditorViewModel {

    // MARK: Inputs and caches

    /// The session input the shell tool currently asks for; nil with no body.
    /// The one comparison every staleness check (deferred, detached and
    /// refused/last-built reuse) goes through, so the corner is never missed.
    /// Faces compare by generation, so a tick never walks their triangles.
    var currentShellSessionInput: ShellSessionInput? {
        guard let bodyID = shellBodyID else { return nil }
        return ShellSessionInput(
            bodyID: bodyID, thickness: shellThickness, corner: shellCorner,
            facesGeneration: shellFacesGeneration)
    }

    nonisolated static func shellSessionInput(_ inputs: ShellPreviewInputs) -> ShellSessionInput {
        ShellSessionInput(bodyID: inputs.source.id, thickness: inputs.thickness,
                          corner: inputs.corner, facesGeneration: inputs.facesGeneration)
    }

    /// Whether the kernel refused exactly what the tool currently asks for.
    var shellCurrentInputRefused: Bool {
        guard let refused = shellPreviewRefused, let current = currentShellSessionInput,
              let source = shellSourceBody else { return false }
        return refused.input.matches(current) && refused.sourceRevision == source.meshRevision
    }

    /// The kernel's refusal of the current input, for the pill; nil otherwise.
    var shellRefusalMessage: String? {
        guard shellCurrentInputRefused, let refused = shellPreviewRefused else { return nil }
        return refused.message.isEmpty
            ? L("The shell produced no geometry — try a thinner wall.") : refused.message
    }

    /// Whether `source` shells in the exact kernel (else the mesh inset).
    func shellIsAnalytic(_ source: Body) -> Bool {
        OCCTKernel.useOCCTAsSourceOfTruth && source.brep != nil
    }

    func shellInputs(source: Body, skipValidation: Bool = false) -> ShellPreviewInputs {
        let analytic = shellIsAnalytic(source)
        var openPoints: [SIMD3<Double>] = []
        if analytic {
            if let cached = shellOpenPointsCache, cached.sourceRevision == source.meshRevision,
               cached.generation == shellFacesGeneration {
                openPoints = cached.points
            } else {
                openPoints = Self.shellOpenPoints(for: shellSelectedFaces, mesh: source.render)
                shellOpenPointsCache = (source.meshRevision, shellFacesGeneration, openPoints)
            }
        }
        return ShellPreviewInputs(
            source: source,
            thickness: shellThickness,
            corner: shellCorner,
            openPoints: openPoints,
            openFaces: analytic ? [] : shellSelectedFaces,
            facesGeneration: shellFacesGeneration,
            skipValidation: skipValidation
        )
    }

    /// The last open face's arrow anchor, or the body's closed anchor when no
    /// face is open (body-local), cached per body, mesh revision and face set.
    func shellArrowAnchor(for body: Body, up: SIMD3<Double>) -> ShellArrowAnchor.Anchor? {
        if let cached = shellArrowAnchorCache, cached.bodyID == body.id,
           cached.meshRevision == body.meshRevision,
           cached.generation == shellFacesGeneration {
            return cached.anchor
        }
        let anchor = shellSelectedFaces.last.flatMap { ShellArrowAnchor.anchor(for: $0, up: up) }
            ?? ShellArrowAnchor.closedAnchor(mesh: body.render, up: up)
        shellArrowAnchorCache = (body.id, body.meshRevision, shellFacesGeneration, anchor)
        return anchor
    }

    /// The body that stands for the shelled one wears its hidden edges while
    /// Shell is armed with a body. With a face open they turn off during a
    /// drag; for a closed shell they stay on so the cavity remains visible.
    var shellHiddenEdgesBodyID: BodyID? {
        guard case .pickingShellFaces = mode,
              !shellDragActive || shellSelectedFaces.isEmpty else { return nil }
        return shellBodyID
    }

    // MARK: Approximate plan

    var currentShellPlanKey: ShellPlanKey? {
        guard shellBodyID != nil, let source = shellSourceBody else { return nil }
        return ShellPlanKey(bodyID: source.id, sourceRevision: source.meshRevision,
                            facesGeneration: shellFacesGeneration, round: shellCorner == .round)
    }

    /// The landed plan for the current key, if any (and trustworthy).
    var usableShellPlan: ApproximateShell.Plan? {
        guard let landed = approxShellPlan, landed.key == currentShellPlanKey else { return nil }
        return landed.plan
    }

    // MARK: Hybrid inward cap

    var currentShellCapKey: ShellCapKey? {
        guard shellBodyID != nil, let source = shellSourceBody else { return nil }
        return ShellCapKey(bodyID: source.id, sourceRevision: source.meshRevision,
                           facesGeneration: shellFacesGeneration, corner: shellCorner)
    }

    var usableShellInwardCap: ShellInwardCap? {
        guard let cap = shellInwardCap, cap.key == currentShellCapKey else { return nil }
        return cap
    }

    func cancelShellInwardCapSearch() {
        shellInwardCapCancelToken?.cancel()
        shellInwardCapCancelToken = nil
        shellInwardCapPending = nil
        shellInwardCap = nil
        shellInwardCapGeneration &+= 1
    }

    /// Run the hybrid inward shell cap off the main actor:
    ///   1. Fast (< 2 ms) open-axis + major-face curvature upper bound
    ///   2. Exact OCCT bisection on a private copy (never blocks live previews)
    func requestShellInwardCap(source: Body) {
        #if DEBUG
        guard Self.shellCapSearchEnabled else { return }
        #endif
        guard shellIsAnalytic(source), let brep = source.brep,
              let key = currentShellCapKey else { return }
        if (shellInwardCap?.key == key && shellInwardCap?.isExact == true)
            || shellInwardCapPending == key { return }
        shellInwardCapCancelToken?.cancel()
        let token = OCCTCancelToken()
        shellInwardCapCancelToken = token
        shellInwardCapPending = key
        shellInwardCapGeneration &+= 1
        let generation = shellInwardCapGeneration
        let inputs = shellInputs(source: source, skipValidation: true)
        let openPoints = inputs.openPoints
        let ticket = PreviewKernelGate.ticket()
        Task { [weak self] in
            let copy = await Task.detached(priority: .utility) { () -> BRepHandle? in
                guard !token.isCancelled else { return nil }
                return PreviewKernelGate.run(ticket) { OCCTKernel.deepCopy(brep) } ?? nil
            }.value
            guard let copy, !token.isCancelled else {
                await MainActor.run { [weak self] in
                    guard let self, self.shellInwardCapGeneration == generation else { return }
                    self.shellInwardCapPending = nil
                }
                return
            }
            let tol = OCCTKernel.matchTolerance(for: copy)
            let est = await Task.detached(priority: .utility) {
                OCCTKernel.withCancelToken(token) {
                    OCCTKernel.estimatedInwardShellCap(copy, openingAt: openPoints, tolerance: tol)
                }
            }.value
            if est > 0, !token.isCancelled {
                await MainActor.run { [weak self] in
                    guard let self, self.shellInwardCapGeneration == generation,
                          self.currentShellCapKey == key else { return }
                    if self.shellInwardCap?.key == key && self.shellInwardCap?.isExact == true {
                        return
                    }
                    self.shellInwardCap = ShellInwardCap(key: key, value: est, isExact: false)
                    if self.isDraggingShellThickness { self.updateShellPreview() }
                }
            }
            let exact = await Task.detached(priority: .utility) {
                OCCTKernel.withCancelToken(token) {
                    OCCTKernel.maxInwardShellThickness(copy, openingAt: openPoints,
                                                       tolerance: tol, corner: key.corner)
                }
            }.value
            await MainActor.run { [weak self] in
                guard let self, self.shellInwardCapGeneration == generation else { return }
                self.shellInwardCapPending = nil
                guard self.currentShellCapKey == key else { return }
                if exact > 0, !token.isCancelled {
                    self.shellInwardCap = ShellInwardCap(key: key, value: exact, isExact: true)
                    if self.isDraggingShellThickness || self.shellThickness > exact + 1e-6 {
                        self.updateShellPreview()
                    }
                }
            }
        }
    }

    /// Prepare the approximation's plan off the main actor for the current
    /// key, unless it is ready or on its way. Latest wins.
    func requestShellPlan(source: Body) {
        guard let key = currentShellPlanKey else { return }
        if approxShellPlan?.key == key || approxShellPlanPending == key { return }
        approxShellPlanPending = key
        approxShellPlanGeneration &+= 1
        let generation = approxShellPlanGeneration
        let mesh = source.render
        let edges = source.edges
        let faces = shellSelectedFaces
        Task { [weak self] in
            let plan = await Task.detached(priority: .userInitiated) {
                ApproximateShell.plan(mesh: mesh, edges: edges, openFaces: faces,
                                      roundOutside: key.round)
            }.value
            guard let self, self.approxShellPlanGeneration == generation else { return }
            self.approxShellPlanPending = nil
            guard case .pickingShellFaces = self.mode, self.currentShellPlanKey == key else { return }
            self.approxShellPlan = (key, plan)
            self.shellPlanLanded()
        }
    }

    /// A plan landed: show the approximation at once when nothing exact
    /// stands for the current input yet (or a slow drag is waiting).
    func shellPlanLanded() {
        guard case .pickingShellFaces = mode, abs(shellThickness) > 1e-6,
              let source = shellSourceBody else { return }
        if !shellIsAnalytic(source), shellThickness < 0 { return }
        if isDraggingShellThickness {
            if shellDragExactTooSlow || !shellDragShownExact {
                _ = buildApproximateShellPreview(
                    source: source, armPauseTimer: shellDragExactTooSlow && shellDragActive)
            }
            return
        }
        guard shellIsAnalytic(source), !shellCurrentInputRefused,
              let current = currentShellSessionInput,
              !(shellLastBuilt?.matches(current) ?? false) || shellPreviewHeld else { return }
        _ = buildApproximateShellPreview(source: source, armPauseTimer: false)
    }

    // MARK: Approximate preview

    func cancelApproxShellPauseTimer() {
        approxShellPauseGeneration &+= 1
    }

    func clearApproximateShellPreview() {
        cancelApproxShellPauseTimer()
        approximateShellPreview = nil
    }

    /// Build the cheap mesh for the current thickness from the ready plan.
    /// False (and nothing changed) without a plan, past its trust limit, or
    /// outward on a mesh-only body (which the kernel refuses).
    func buildApproximateShellPreview(source: Body, armPauseTimer: Bool) -> Bool {
        guard abs(shellThickness) > 1e-6,
              shellIsAnalytic(source) || shellThickness > 0,
              let plan = usableShellPlan else { return false }
        // At or past a thickness this side already saw refused, the held wall
        // (red arrow) stays: the mesh would show a shell that can't be built.
        if let refused = shellPreviewRefused, let current = currentShellSessionInput,
           refused.sourceRevision == source.meshRevision,
           refused.input.sameShell(as: current),
           (refused.input.thickness > 0) == (shellThickness > 0),
           abs(shellThickness) >= abs(refused.input.thickness) - 1e-9 { return false }
        // Body-local, as the kernel takes it (`buildShell`, `evalShell`).
        guard let built = ApproximateShell.build(plan, thickness: Float(shellThickness))
        else { return false }
        approxShellRevision &+= 1
        approximateShellPreview = (mesh: built.mesh, edges: built.edges,
                                   thickness: shellThickness, revision: approxShellRevision)
        approxShellPauseGeneration &+= 1
        guard armPauseTimer else { return true }
        armApproxShellPauseTimer(expectedThickness: shellThickness)
        return true
    }

    func armApproxShellPauseTimer(expectedThickness: Double) {
        approxShellPauseGeneration &+= 1
        let generation = approxShellPauseGeneration
        let delay = Self.approxPauseDelay
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, self.approxShellPauseGeneration == generation,
                  self.shellDragActive else { return }
            self.submitPausedShellPreview(expectedThickness: expectedThickness)
        }
    }

    func submitPausedShellPreview(expectedThickness: Double) {
        guard case .pickingShellFaces = mode,
              abs(shellThickness - expectedThickness) < 1e-6,
              abs(shellThickness) > 1e-6,
              let source = shellSourceBody else { return }
        submitShellPreview(shellInputs(source: source, skipValidation: isDraggingShellThickness))
    }

    // MARK: Exact preview jobs

    func submitShellPreview(_ inputs: ShellPreviewInputs) {
        shellLatestRequestSkippedValidation = inputs.skipValidation
        shellPreviewSession.noteSubmitted(Self.shellSessionInput(inputs))
        if let job = shellPreviewJobs.submit(inputs) { startShellPreviewJob(job) }
    }

    func startShellPreviewJob(_ job: PreviewJobQueue<ShellPreviewInputs>.Job) {
        let request = job.request
        let ticket = PreviewKernelGate.ticket()
        let cache = shellPreviewSourceCopy
        Task { [weak self] in
            // The budget times the build only: not the task hop, nor the
            // per-drag source copy a job may make first.
            let (built, elapsed) = await Task.detached(priority: .userInitiated) {
                () -> ((body: Body?, failure: String?, isFinal: Bool), TimeInterval) in
                let copied = cache.copySeconds
                let started = Date()
                let built = Self.buildShell(request, revision: 0, ticket: ticket, sourceCopy: cache)
                let spent = Date().timeIntervalSince(started) - (cache.copySeconds - copied)
                return (built, max(0, spent))
            }.value
            self?.finishShellPreviewJob(job, built: built, elapsed: elapsed)
        }
    }

    func finishShellPreviewJob(_ job: PreviewJobQueue<ShellPreviewInputs>.Job,
                               built: (body: Body?, failure: String?, isFinal: Bool),
                               elapsed: TimeInterval = 0) {
        let (show, next) = shellPreviewJobs.finish(job.id)
        // A slow exact build turns the rest of this drag to the mesh per
        // tick (exact on pause or release).
        if isDraggingShellThickness, shellDragActive, elapsed > Self.exactShellDragBudget {
            shellDragExactTooSlow = true
        }
        if let next { startShellPreviewJob(next) }
        defer {
            if shellPreviewJobs.isIdle {
                if let tapped = shellPreviewSession.consumePendingCommit(),
                   case .pickingShellFaces = mode,
                   currentShellSessionInput?.matches(tapped) == true {
                    commitShell()
                }
                if shellPreviewSession.isSettlingDrag { finishShellDragSettle() }
            }
        }
        let request = job.request
        // Body, faces AND corner must still be what was asked for: a preview
        // built for the other corner is never shown (the newer request is
        // already queued). Thickness may trail a drag, but never across zero.
        guard show, case .pickingShellFaces = mode,
              shellBodyID == request.source.id,
              shellCorner == request.corner,
              shellFacesGeneration == request.facesGeneration,
              abs(shellThickness) > 1e-6,
              (request.thickness > 0) == (shellThickness > 0) else { return }
        shellPreviewRevision &+= 1
        var body = built.body
        body?.meshRevision = (1 << 61) | shellPreviewRevision
        let sessionInput = Self.shellSessionInput(request)
        if body != nil {
            shellPreviewRefused = nil
        } else {
            shellPreviewRefused = built.isFinal
                ? (sessionInput, request.source.meshRevision, built.failure ?? "")
                : nil
            if built.isFinal, isDraggingShellThickness {
                noteShellDragRefusal(thickness: request.thickness,
                                     message: built.failure ?? "",
                                     sourceRevision: request.source.meshRevision)
            }
        }
        showShellBuilt(body, input: sessionInput, sourceRevision: request.source.meshRevision)
        // A fast drag swaps its stopgap mesh for the first exact result and
        // keeps the latest exact one from then on.
        if isDraggingShellThickness, shellDragActive, !shellDragExactTooSlow, body != nil {
            shellDragShownExact = true
            clearApproximateShellPreview()
            return
        }
        // A slow drag keeps its mesh until it settles (the pen is down; the
        // pause build only validates). Otherwise the exact result of what is
        // asked now replaces the mesh, and a refusal drops it so the held
        // last good preview shows.
        let miss = abs(request.thickness - shellThickness)
        if miss < 1e-9, !isDraggingShellThickness || body == nil {
            clearApproximateShellPreview()
        } else if body != nil, let mesh = approximateShellPreview,
                  miss < abs(mesh.thickness - shellThickness) {
            // Past what the mesh can show, the last one stood still: an exact
            // result nearer the current thickness takes over.
            clearApproximateShellPreview()
        }
    }

    /// Show a built shell (or its refusal) as the preview.
    func showShellBuilt(_ built: Body?, input: ShellSessionInput, sourceRevision: UInt64) {
        // Dragged past what builds: keep the part at the last thickness that
        // built (the arrow turns red) rather than the bare body.
        if built == nil, isDraggingShellThickness, shellPreview != nil, shellLastBuilt != nil {
            shellPreviewHeld = true
            return
        }
        shellPreview = built
        shellPreviewHeld = false
        shellLastBuilt = built != nil ? input : nil
        shellPreviewSourceRevision = built != nil ? sourceRevision : nil
    }

    /// Drop queued and running previews. `drain` waits for one holding the
    /// kernel gate (cancel, commit, leaving the tool); a drag crossing zero
    /// must not block the main actor, so it only revokes.
    func settleShellPreviewJobs(drain: Bool = true) {
        shellPreviewJobs.discardAll()
        shellPreviewSession.clearLatestRequest()
        shellLatestRequestSkippedValidation = false
        guard drain else {
            PreviewKernelGate.revoke()
            return
        }
        if shellPreviewSession.isSettlingDrag {
            shellPreviewSession.endSettlingDrag()
            isDraggingShellThickness = false
        }
        PreviewKernelGate.revokeAndDrain()
    }

    // MARK: Update

    /// Recompute the live shell preview (every input change calls this).
    func updateShellPreview() {
        guard case .pickingShellFaces = mode,
              shellBodyID != nil,
              let source = shellSourceBody else {
            clearApproximateShellPreview()
            settleShellPreviewJobs(drain: !isDraggingShellThickness)
            shellPreview = nil
            shellPreviewRefused = nil
            shellPreviewHeld = false
            return
        }
        requestShellPlan(source: source)
        requestShellInwardCap(source: source)
        if isDraggingShellThickness, !shellDragActive {
            // Changed while a release was still settling: an ordinary change
            // now, so it gets its own validated build.
            shellPreviewSession.endSettlingDrag()
            isDraggingShellThickness = false
        }
        // Zero: nothing to do, the plain source shows.
        guard abs(shellThickness) > 1e-6 else {
            clearApproximateShellPreview()
            settleShellPreviewJobs(drain: !isDraggingShellThickness)
            shellPreview = nil
            shellPreviewRefused = nil
            shellPreviewHeld = false
            return
        }
        let analytic = shellIsAnalytic(source)
        if isDraggingShellThickness {
            let sign = shellThickness > 0
            let refusedLimit = shellDragRefused[sign]
            let capLimit = sign ? usableShellInwardCap?.value : nil
            let hitRefused = refusedLimit.map { abs(shellThickness) >= $0 - 1e-6 } ?? false
            let hitCap = capLimit.map { abs(shellThickness) > $0 + 1e-6 } ?? false
            if hitRefused || hitCap {
                shellDragPastLimit = true
                shellPreviewHeld = true
                clearApproximateShellPreview()
                shellPreviewJobs.discardAll()
                shellPreviewSession.clearLatestRequest()
                shellLatestRequestSkippedValidation = false
                if let current = currentShellSessionInput {
                    let msg = shellPreviewRefused?.message.isEmpty == false
                        ? (shellPreviewRefused?.message ?? "")
                        : "the wall thickness is out of range for this shape"
                    shellPreviewRefused = (current, source.meshRevision, msg)
                }
                return
            }
            if shellDragPastLimit {
                shellDragPastLimit = false
                shellPreviewHeld = false
            }
            // A new side (across zero) needs its own stopgap until its first
            // exact result: the exact shown so far is the other sign's.
            if !(shellLastBuilt.map { ($0.thickness > 0) == (shellThickness > 0) } ?? false) {
                shellDragShownExact = false
            }
            // Outward on a mesh-only body is refused: never approximate it.
            if !analytic, shellThickness < 0 { clearApproximateShellPreview() }
            if !shellDragExactTooSlow {
                // Fast body: exact every tick (latest wins); the mesh only
                // until this sign's first exact result shows. Without a
                // usable mesh the last trusted one stays up.
                if !shellDragShownExact {
                    _ = buildApproximateShellPreview(source: source, armPauseTimer: false)
                }
                submitShellPreview(shellInputs(source: source, skipValidation: true))
                return
            }
            // Slow body: the mesh per tick, exact on pause or release.
            if !buildApproximateShellPreview(source: source, armPauseTimer: shellDragActive) {
                if shellDragActive, usableShellPlan != nil {
                    armApproxShellPauseTimer(expectedThickness: shellThickness)
                } else {
                    submitShellPreview(shellInputs(source: source, skipValidation: true))
                }
            }
            return
        }
        guard analytic else {
            // Mesh-only, not dragging: synchronous as before.
            clearApproximateShellPreview()
            settleShellPreviewJobs()
            shellPreviewRevision &+= 1
            let inputs = shellInputs(source: source)
            let built = Self.buildShell(inputs, revision: (1 << 61) | shellPreviewRevision)
            let sessionInput = Self.shellSessionInput(inputs)
            if built.body != nil {
                shellPreviewRefused = nil
            } else {
                shellPreviewRefused = built.isFinal
                    ? (sessionInput, source.meshRevision, built.failure ?? "")
                    : nil
            }
            shellPreviewHeld = false
            showShellBuilt(built.body, input: sessionInput, sourceRevision: source.meshRevision)
            return
        }
        // A settled change (arming, a face, the stepper, a typed value, the
        // corner): if the exact inward cap is already known and exceeded,
        // refuse immediately without calling OCCT (prevents resurrection).
        if shellThickness > 0, let cap = usableShellInwardCap, cap.isExact,
           shellThickness > cap.value + 1e-6 {
            clearApproximateShellPreview()
            settleShellPreviewJobs()
            if let current = currentShellSessionInput {
                shellPreviewRefused = (current, source.meshRevision,
                                       "the wall thickness is out of range for this shape")
            }
            shellPreview = nil
            shellLastBuilt = nil
            shellPreviewSourceRevision = nil
            shellPreviewHeld = false
            return
        }
        // A settled change (arming, a face, the stepper, a typed value, the
        // corner): the mesh at once, then the validated exact build.
        if shellCurrentInputRefused {
            clearApproximateShellPreview()
        } else if let current = currentShellSessionInput,
                  !(shellLastBuilt?.matches(current) ?? false) || shellPreviewHeld {
            if !buildApproximateShellPreview(source: source, armPauseTimer: false) {
                clearApproximateShellPreview()
            }
        }
        submitShellPreview(shellInputs(source: source, skipValidation: false))
    }

    // MARK: Drag

    /// The trustworthy state to restore when a drag is released while red.
    func captureShellDragRestore() -> ShellDragRestore {
        let trusted = abs(shellThickness) <= 1e-6 || (shellPreviewJobs.isIdle
            && (currentShellSessionInput.flatMap { shellLastBuilt?.matches($0) } ?? false)
            && (shellPreview?.brep.map(OCCTKernel.isKnownValid) ?? true))
        return ShellDragRestore(
            thickness: shellThickness,
            preview: trusted ? shellPreview : nil,
            lastBuilt: trusted ? shellLastBuilt : nil,
            sourceRevision: trusted ? shellPreviewSourceRevision : nil)
    }

    /// Clear the drag's red-arrow and monotonic-refusal bookkeeping.
    func clearShellDragLimitState() {
        shellDragPastLimit = false
        shellDragRefused = [:]
        shellDragRestore = nil
    }

    /// Record a final refusal during the live drag; if it covers the current
    /// thickness on the same side, hold past-limit (red) without re-querying.
    func noteShellDragRefusal(thickness: Double, message: String, sourceRevision: UInt64) {
        let sign = thickness > 0
        shellDragRefused[sign] = min(shellDragRefused[sign] ?? .infinity, abs(thickness))
        guard isDraggingShellThickness, (shellThickness > 0) == sign,
              abs(shellThickness) >= abs(thickness) - 1e-6 else { return }
        shellDragPastLimit = true
        shellPreviewHeld = true
        clearApproximateShellPreview()
        shellPreviewJobs.discardAll()
        shellPreviewSession.clearLatestRequest()
        shellLatestRequestSkippedValidation = false
        if let current = currentShellSessionInput {
            shellPreviewRefused = (current, sourceRevision, message)
        }
    }

    /// Released while red: restore the thickness and preview that this drag
    /// started with (matching Chamfer/Fillet). If the start had no validated
    /// preview captured, rebuild it validated off-main.
    func restoreShellDragStart() {
        let restore = shellDragRestore
        clearShellDragLimitState()
        shellPreviewHeld = false
        shellPreviewRefused = nil
        clearApproximateShellPreview()
        shellPreviewJobs.discardAll()
        shellPreviewSession.clearLatestRequest()
        shellLatestRequestSkippedValidation = false
        if shellPreviewSession.isComputingCommit { shellPreviewSession.abandonCommit() }
        shellPreviewSession.endSettlingDrag()
        isDraggingShellThickness = false
        guard let restore, case .pickingShellFaces = mode else { return }
        snapShellThickness(to: restore.thickness)
        if abs(restore.thickness) <= 1e-6 {
            shellPreview = nil
            shellLastBuilt = nil
            shellPreviewSourceRevision = nil
            return
        }
        if let preview = restore.preview {
            shellPreview = preview
            shellLastBuilt = restore.lastBuilt
            shellPreviewSourceRevision = restore.sourceRevision
            return
        }
        shellPreview = nil
        if let source = shellSourceBody {
            submitShellPreview(shellInputs(source: source, skipValidation: false))
            if !shellPreviewJobs.isIdle { shellPreviewSession.beginSettlingDrag() }
        }
    }

    /// Begin dragging Shell's arrow (`beginBlendDrag`'s shape). Refused
    /// during a commit, or when there is no arrow to grab.
    func beginShellDrag() -> Bool {
        guard case .pickingShellFaces = mode, shellBodyID != nil,
              shellArrowState != nil, !isComputingShellCommit else { return false }
        shellPreviewSession.endSettlingDrag()
        clearShellDragLimitState()
        shellDragRestore = captureShellDragRestore()
        shellDragStartThickness = shellThickness
        isDraggingShellThickness = true
        // A zero budget means no exact preview per tick at all.
        shellDragExactTooSlow = Self.exactShellDragBudget <= 0
        shellDragShownExact = false
        if let source = shellSourceBody {
            requestShellPlan(source: source)
            requestShellInwardCap(source: source)
        }
        return true
    }

    /// `delta` is world mm along the arrow (into the face, i.e. inward).
    /// Signed and free to cross zero.
    func updateShellDrag(delta: Double) {
        guard let start = shellDragStartThickness else { return }
        // The thickness is body-local: a scaled body's wall moves `scale` as far.
        let scale = max(shellSourceBody?.transform.scale ?? 1, 1e-6)
        shellThickness = Self.shellDragValue(snapped: gridSnappedLength(start + delta / scale))
    }

    func endShellDrag() {
        cancelApproxShellPauseTimer()
        shellDragStartThickness = nil
        guard isDraggingShellThickness else { return }
        if shellDragPastLimit || shellPreviewHeld {
            restoreShellDragStart()
            return
        }
        let behind = shellPreviewJobs.isBehind
        if case .pickingShellFaces = mode, let source = shellSourceBody,
           abs(shellThickness) > 1e-6, let current = currentShellSessionInput {
            let covered: Bool
            if !shellPreviewJobs.isIdle {
                covered = (shellPreviewSession.latestRequestInput?.matches(current) ?? false)
                    && !shellLatestRequestSkippedValidation
            } else if !shellPreviewHeld {
                covered = (shellLastBuilt?.matches(current) ?? false)
                    && (shellPreview?.brep.map(OCCTKernel.isKnownValid) ?? true)
            } else {
                covered = approximateShellPreview == nil // refused already unless moved on
            }
            if !covered {
                submitShellPreview(shellInputs(source: source, skipValidation: false))
            }
        } else if behind {
            shellPreviewJobs.discardAll()
            shellPreviewSession.clearLatestRequest()
            shellLatestRequestSkippedValidation = false
        }
        if shellPreviewJobs.isIdle {
            finishShellDragSettle()
        } else {
            shellPreviewSession.beginSettlingDrag()
        }
    }

    func finishShellDragSettle() {
        clearApproximateShellPreview()
        // Let go past the limit: restore the thickness the drag started with.
        if shellDragPastLimit || shellPreviewHeld {
            restoreShellDragStart()
            return
        }
        shellPreviewSession.endSettlingDrag()
        isDraggingShellThickness = false
        clearShellDragLimitState()
    }

    func finishHeldShellPromotion(_ validated: Result<BRepHandle, OCCTOpError>?,
                                  original: Body, last: ShellSessionInput) {
        shellPreviewHeld = false
        snapShellThickness(to: last.thickness)
        shellPreviewSession.endSettlingDrag()
        isDraggingShellThickness = false
        switch validated {
        case let .success(validBrep)?:
            if validBrep !== original.brep {
                var adopted = original
                guard adopted.adoptBRep(validBrep) else {
                    resubmitValidatedShellPreviewForSettle()
                    return
                }
                shellPreviewRevision &+= 1
                adopted.meshRevision = (1 << 61) | shellPreviewRevision
                shellPreview = adopted
                shellPreviewSourceRevision = shellSourceBody?.meshRevision
            }
        case .failure?:
            resubmitValidatedShellPreviewForSettle()
        case nil:
            break
        }
    }

    /// The held preview could not be promoted: rebuild it validated (a sharp
    /// result that fails validation falls back to round there) and stay
    /// settling only while that job runs.
    func resubmitValidatedShellPreviewForSettle() {
        guard case .pickingShellFaces = mode, let source = shellSourceBody else { return }
        submitShellPreview(shellInputs(source: source, skipValidation: false))
        if !shellPreviewJobs.isIdle { shellPreviewSession.beginSettlingDrag() }
    }

    /// Set the thickness without the didSet rebuilding the preview.
    func snapShellThickness(to value: Double) {
        guard shellThickness != value else { return }
        suppressShellPreviewUpdate = true
        shellThickness = value
        suppressShellPreviewUpdate = false
    }
}
