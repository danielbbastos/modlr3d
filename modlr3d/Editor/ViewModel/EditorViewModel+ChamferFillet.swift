//
//  EditorViewModel+ChamferFillet.swift
//  modlr3d
//
//  Extracted from EditorViewModel.swift: Chamfer / Fillet (Phase E, spec §4.3).
//

import Foundation
import SwiftData
import Observation
import os
import simd
import Euclid
import ImageIO

extension EditorViewModel {
    /// Arm Chamfer/Fillet from the Modify palette: the next taps toggle the
    /// convex edges of a body. A body must already be selected or tappable.
    func beginBlend(_ kind: BlendKind) {
        // Edges picked on one body are where the blend starts.
        let picked = livePick.edges
        let pickedBody = Set(picked.map(\.bodyID)).count == 1 ? picked.first?.bodyID : nil
        cancelTransientPicks()
        cancelTool()
        blendSelectedEdges = []
        blendSelectionBRepID = nil
        blendBodyID = selection.count == 1 ? selection.first : nil
        // Blend edge picking owns the viewport now. Keeping the source body
        // selected left its transform gizmo visible, and ViewportView gives
        // those controls first refusal on taps. Retain the source identity in
        // blendBodyID, but remove the ordinary selection so the newly armed
        // tool gets an unobstructed picking surface.
        selection.removeAll()
        blendKindOpen = false
        blendValue = 1
        blendPreview = nil
        mode = .pickingBlendEdges(kind)
        if let id = pickedBody, let body = session.document.body(with: id) {
            blendBodyID = id
            blendSelectedEdges = picked.flatMap(\.edges)
            blendSelectionBRepID = body.brep.map(ObjectIdentifier.init)
            updateBlendPreview()
        }
    }

    /// The face under `seedTriangle` (its smooth region when curved, its
    /// flat face otherwise), if a fillet or chamfer of this body made it:
    /// reopen that feature. False when no blend made it.
    func beginBlendEditFromFace(body: Body, seedTriangle: Int) -> Bool {
        let mesh = body.render
        let triangles: [Int]
        if let smooth = FaceTopology.smoothRegion(in: mesh, seedTriangle: seedTriangle), smooth.isCurved {
            triangles = smooth.triangles
        } else if let face = FaceTopology.planarFace(in: mesh, seedTriangle: seedTriangle) {
            triangles = face.triangles
        } else {
            return false
        }
        guard let id = blendFeatureID(of: body, triangles: triangles) else {
            return false
        }
        return beginBlendEdit(id)
    }

    /// The tapped edge, when it is a smooth (tangent) one, if a fillet of
    /// this body made it: reopen that fillet. False otherwise.
    func beginBlendEditFromTangentEdge(body: Body, hit: PickHit) -> Bool {
        let inverse = simd_inverse(body.transform.matrixFloat)
        let local4 = inverse * SIMD4(hit.worldPoint, 1)
        let local = SIMD3<Float>(local4.x, local4.y, local4.z)
        let edges = EdgeTopology.selectableEdges(from: body.render)
        guard let nearest = edges.min(by: {
            Self.pointSegmentDistance(local, $0.start, $0.end) < Self.pointSegmentDistance(local, $1.start, $1.end)
        }), simd_dot(nearest.normalA, nearest.normalB) > 0.99 else { return false }
        let points = [nearest.start, nearest.midpoint, nearest.end].map { SIMD3<Double>($0) }
        guard let id = session.document.features.blendFeature(forBody: body.id, facePoints: points) else {
            return false
        }
        return beginBlendEdit(id)
    }

    /// Re-enter edge picking for an existing chamfer/fillet, seeded with the
    /// edges and size it already has (spec: additive edit-mode selection).
    ///
    /// The edges are resolved against the body the feature CONSUMED, not the
    /// one it produced — see `DocumentSession.inputBody(for:bodyID:)`.
    /// Returns false when the feature is not a blend, or when its input can no
    /// longer be replayed.
    @discardableResult
    func beginBlendEdit(_ id: FeatureID) -> Bool {
        guard let node = session.document.features.node(id) else { return false }
        let kind: BlendKind
        let refs: [EdgeRef]
        let amount: Double
        let bodyRef: BodyRef
        switch node.kind {
        case let .fillet(body, edges, radius):
            kind = .fillet; refs = edges; amount = radius.value; bodyRef = body
        case let .chamfer(body, edges, setback):
            kind = .chamfer; refs = edges; amount = setback.value; bodyRef = body
        default:
            return false
        }
        guard let source = session.inputBody(for: id, bodyID: bodyRef.bodyID) else {
            reportFailure(L("Couldn't rebuild the shape this blend started from."))
            return false
        }

        cancelTransientPicks()
        cancelTool()

        // Resolve each stored EdgeRef back to a live edge. Unresolvable ones are
        // dropped rather than failing the whole edit: an upstream change may
        // have removed one edge of a chain, and re-picking is exactly how the
        // user fixes that.
        let aabb = source.render.localAABB
        let scale = Double(simd_length(aabb.max - aabb.min))
        let available = EdgeTopology.selectableEdges(from: source.render)
        var byKernelEdge = [Int: [Int]]()
        for (i, edge) in available.enumerated() {
            if let k = edge.kernelEdge {
                byKernelEdge[k, default: []].append(i)
            }
        }
        var seenIndices = Set<Int>()
        var selected: [SelectableEdge] = []
        var resolvedAll = true
        for ref in refs {
            guard let resolved = EdgeTopology.resolve(ref.signature, in: available, sizeScale: scale)
            else {
                resolvedAll = false
                continue
            }
            if let id = resolved.kernelEdge, let group = byKernelEdge[id] {
                for idx in group where seenIndices.insert(idx).inserted {
                    selected.append(available[idx])
                }
            } else if let idx = available.firstIndex(of: resolved), seenIndices.insert(idx).inserted {
                selected.append(resolved)
            }
        }
        blendSelectedEdges = selected
        blendSelectionBRepID = selected.isEmpty ? nil : source.brep.map(ObjectIdentifier.init)

        blendEditingFeature = id
        blendEditBodyRef = bodyRef
        blendEditSource = source
        blendBodyID = bodyRef.bodyID
        blendValue = amount
        blendPreview = nil
        mode = .pickingBlendEdges(kind)
        updateBlendPreview(asRecorded: resolvedAll)
        return true
    }

    /// The History row's reference re-pick, when the kind has one: blends
    /// re-pick edges, shell and delete-face re-pick faces (G8 reference
    /// rows). The label is the context-menu item.
    func referenceEditLabel(_ id: FeatureID) -> String? {
        switch session.document.features.node(id)?.kind {
        case .fillet, .chamfer: return L("Edit Edges")
        case .shell, .deleteFace: return L("Edit Faces")
        case .boolean: return L("Edit Tool")
        case .mirror, .pattern, .transform, .scale: return L("Edit Body")
        case .pushPull, .moveFace, .scaleFace, .rotateFace: return L("Edit Face")
        case .extrude, .draftExtrude, .revolve, .sweep: return L("Edit Profile")
        case .loft: return L("Edit Sections")
        default: return nil
        }
    }

    /// Re-enter the pick mode that edits a feature's references, seeded with
    /// what it has; false when the kind has none or its input cannot replay.
    @discardableResult
    func beginReferenceEdit(_ id: FeatureID) -> Bool {
        switch session.document.features.node(id)?.kind {
        case .fillet, .chamfer: return beginBlendEdit(id)
        case .shell: return beginShellEdit(id)
        case .deleteFace: return beginDeleteFaceEdit(id)
        case .boolean: return beginBooleanEdit(id)
        case .mirror, .pattern, .transform, .scale: return beginFeatureBodyEdit(id)
        case .pushPull, .moveFace, .scaleFace, .rotateFace: return beginFeatureFaceEdit(id)
        case .extrude, .draftExtrude, .revolve, .sweep, .loft: return beginFeatureProfileEdit(id)
        default: return false
        }
    }

    /// Whether a History row offers "Edit Edges".
    func isBlendFeature(_ id: FeatureID) -> Bool {
        switch session.document.features.node(id)?.kind {
        case .fillet, .chamfer: return true
        default: return false
        }
    }

    /// User-facing Cancel: drop the pick and leave nothing selected.
    func cancelBlend() {
        guard case .pickingBlendEdges = mode else { return }
        resetBlendState()
        finishToolCancel()
    }

    /// The size typed in the pill beside the arrow: set it and apply, as the
    /// options window's field does. Nothing for text that is no size; zero is
    /// one only for a reopened blend, which it removes.
    func commitBlendArrowEdit(_ text: String) {
        guard !isComputingBlendCommit, let typed = ExpressionEvaluator.evaluate(text),
              typed > 0 || (typed == 0 && blendEditingFeature != nil) else { return }
        blendValue = AppSettings.shared.unit.mm(fromDisplay: typed)
        applyBodyTool()
    }

    /// Internal reset (delete / undo / arming another tool): clears the blend
    /// state WITHOUT touching `selection` — deleteSelection deletes whatever is
    /// in `selection`, so mutating it here would change what gets deleted.
    func resetBlendState() {
        if case .pickingBlendEdges = mode { editingExtrudeArrow = false }
        // A background preview still running belongs to the pick that is
        // closing; and the commit's history work must not overlap it.
        blendDragCapGeneration &+= 1
        blendDragStartValue = nil
        blendDragMax = nil
        blendDragCaps = [:]
        blendDragCapPending = []
        blendDragInBackground = false
        isDraggingBlendSize = false
        clearBlendDragLimitState()
        clearApproximateBlendPreview(dropEdges: true)
        abandonBlendCommit()
        settleBlendPreviewJobs()
        blendLatestRequestSkippedValidation = false
        blendPreviewSourceCopy = FacePreviewSourceCopy()
        blendKindOpen = false
        blendSelectedEdges = []
        blendSelectionBRepID = nil
        blendBodyID = nil
        blendPreview = nil
        blendPreviewSourceRevision = nil
        blendPreviewRefused = nil
        // Clearing the EDIT state here is what stops a cancelled edit leaking
        // into the next blend: `commitBlend` branches on `blendEditingFeature`,
        // so a stale one would make a fresh pick silently overwrite the edges
        // of whatever feature was last opened from the History panel.
        blendEditingFeature = nil
        blendEditBodyRef = nil
        blendEditSource = nil
        if case .pickingBlendEdges = mode { mode = .idle }
    }

    /// The blend result for the current pick, branching on the source's
    /// kernel exactly like `FeatureGraph.evalEdgeBlend` (2026-08-25 review,
    /// C4): a brep body blends in OCCT (`BRepFilletAPI`), so the user
    /// previews and commits the same class of geometry replay will later
    /// produce — the Euclid mesh blend on an OCCT tessellation is the
    /// documented malformed-facets path. Both the brep and the edge
    /// midpoints are body-LOCAL, so no transform juggling is needed. Nil
    /// when the blend fails (too-big radius) — preview shows invalid.
    func blendedBody(_ kind: BlendKind, source: Body, revision: UInt64) -> Body? {
        let built = Self.buildBlendResult(blendInputs(kind, source: source), revision: revision)
        blendPreviewFailure = built.failure
        if built.body != nil {
            blendPreviewSourceRevision = source.meshRevision
            blendPreviewRefused = nil
        } else {
            blendPreviewRefused = built.isFinal
                ? (kind, blendValue, blendSelectedEdges.map(\.midpoint),
                   source.meshRevision, built.failure ?? "")
                : nil
        }
        return built.body
    }

    func blendSelectionMatchesBRep(of source: Body) -> Bool {
        guard let brep = source.brep, let selectionBRepID = blendSelectionBRepID else { return false }
        return ObjectIdentifier(brep) == selectionBRepID
    }

    func blendInputs(_ kind: BlendKind, source: Body,
                             skipValidation: Bool = false) -> BlendPreviewInputs {
        func d3(_ v: SIMD3<Float>) -> SIMD3<Double> { SIMD3(Double(v.x), Double(v.y), Double(v.z)) }
        let analytic = OCCTKernel.useOCCTAsSourceOfTruth && source.brep != nil
        let edgeIndices = (analytic && blendSelectionMatchesBRep(of: source))
            ? EdgeTopology.uniformKernelEdgeIDs(from: blendSelectedEdges.map(\.kernelEdge))
            : nil
        return BlendPreviewInputs(
            kind: kind, isFillet: kind == .fillet, value: blendValue, source: source,
            midpoints: analytic ? blendSelectedEdges.map { d3($0.midpoint) } : nil,
            edgeIndices: edgeIndices,
            specs: analytic ? [] : blendSelectedEdges.map {
                BlendEdgeSpec(
                    p0: d3($0.start), p1: d3($0.end),
                    normalA: d3($0.normalA), normalB: d3($0.normalB),
                    isConvex: $0.isConvex)
            },
            meshRefusal: L("This \(Localization.midSentence(kind.title)) can't be built on "
                + "these edges at this size — try a smaller value."),
            edgeKey: blendSelectedEdges.map(\.midpoint),
            skipValidation: skipValidation)
    }

    func cancelApproxBlendPauseTimer() {
        approxBlendPauseGeneration &+= 1
    }

    func clearApproximateBlendPreview(dropEdges: Bool = false) {
        cancelApproxBlendPauseTimer()
        approximateBlendPreview = nil
        approximateBlendResult = nil
        approxBlendResultJobs.discardAll()
        if dropEdges { approxBlendEdges = nil }
    }

    func startApproximateBlendResultJob(_ job: PreviewJobQueue<ApproximateResult.Request>.Job) {
        let request = job.request
        Task { [weak self] in
            let output = await Task.detached(priority: .userInitiated) {
                ApproximateResult.compute(request)
            }.value
            self?.finishApproximateBlendResultJob(job, output: output)
        }
    }

    func finishApproximateBlendResultJob(_ job: PreviewJobQueue<ApproximateResult.Request>.Job,
                                                 output: ApproximateResult.Output?) {
        let (show, next) = approxBlendResultJobs.finish(job.id)
        if let next { startApproximateBlendResultJob(next) }
        // Late for a drag that ended, or a failed CSG: keep what shows.
        guard show, let output, approximateBlendPreview != nil,
              case .pickingBlendEdges = mode, blendBodyID == job.request.source.id else { return }
        approxBlendResultRevision &+= 1
        approximateBlendResult = (mesh: output.mesh, edges: output.edges,
                                  value: job.request.value, revision: approxBlendResultRevision)
    }

    func buildApproximateBlendPreview(kind: BlendKind, source: Body, value: Double,
                                              armPauseTimer: Bool = true) -> Bool {
        let edges: [ApproximatePreview.BlendEdge]
        if let cached = approxBlendEdges {
            edges = cached
        } else {
            let built = ApproximatePreview.blendEdges(from: blendSelectedEdges)
            guard !built.isEmpty else { return false }
            approxBlendEdges = built
            edges = built
        }

        let local = Float(value / max(source.transform.scale, 1e-6))
        let isAdditive = edges.allSatisfy { !$0.isConvex }
        // The blend's solid (the wedge it removes or the fill it adds), padded
        // off the source's faces: out of the body to carve, into it to fuse.
        let longest = edges.map { simd_length($0.end - $0.start) }.max() ?? 0
        let pad = Self.approxSlabPad(extent: longest)
        // One wedge per chain of edges; none when the size is too big for
        // the curve, so the exact build shows instead of garbage.
        guard let parts = ApproximatePreview.blendWedges(edges, kind: kind, size: local,
                                                         pad: isAdditive ? -pad : pad) else { return false }
        let mesh = ApproximatePreview.merged(parts)
        guard mesh.triangleCount > 0 else { return false }

        let tangentEdges = ApproximatePreview.blendTangentEdges(edges, kind: kind, size: local)
        approxBlendRevision &+= 1
        approximateBlendPreview = (mesh: mesh, kind: kind, value: value,
                                   isAdditive: isAdditive, revision: approxBlendRevision,
                                   edges: tangentEdges)
        let request = ApproximateResult.Request(source: source, slab: mesh, isAdditive: isAdditive,
                                                value: value, cache: approxBlendSourceCache,
                                                slabEdges: tangentEdges, pad: pad, slabParts: parts)
        if let job = approxBlendResultJobs.submit(request) { startApproximateBlendResultJob(job) }

        approxBlendPauseGeneration &+= 1
        guard armPauseTimer else { return true }
        let gen = approxBlendPauseGeneration
        let expectedKind = kind
        let expectedValue = value
        let expectedEdges = blendSelectedEdges.map(\.midpoint)
        let delay = Self.approxPauseDelay
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, self.approxBlendPauseGeneration == gen, self.blendDragInBackground else { return }
            self.submitPausedBlendPreview(
                expectedKind: expectedKind,
                expectedValue: expectedValue,
                expectedEdges: expectedEdges
            )
        }
        return true
    }

    func submitPausedBlendPreview(
        expectedKind: BlendKind,
        expectedValue: Double,
        expectedEdges: [SIMD3<Float>]
    ) {
        guard case .pickingBlendEdges(let kind) = mode,
              kind == expectedKind,
              abs(blendValue - expectedValue) < 1e-6,
              blendValue > 1e-6,
              blendSelectedEdges.map(\.midpoint) == expectedEdges,
              !blendDragPastLimit,
              let source = blendSource,
              !(blendEditingFeature.map { hasLaterFeatures(than: $0) } ?? false) else { return }
        submitBlendPreview(blendInputs(kind, source: source, skipValidation: isDraggingBlendSize))
    }

    func submitBlendPreview(_ inputs: BlendPreviewInputs) {
        blendLatestRequestSkippedValidation = inputs.skipValidation
        blendPreviewSession.noteSubmitted(
            BlendSessionInput(kind: inputs.kind, value: inputs.value, edgeKey: inputs.edgeKey))
        if let job = blendPreviewJobs.submit(inputs) { startBlendPreviewJob(job) }
    }

    func startBlendPreviewJob(_ job: PreviewJobQueue<BlendPreviewInputs>.Job) {
        let request = job.request
        let ticket = PreviewKernelGate.ticket()
        let cache = blendPreviewSourceCopy
        Task { [weak self] in
            // The budget times the build only: not the task hop, nor the
            // per-drag source copy a job may make first.
            let (built, elapsed) = await Task.detached(priority: .userInitiated) {
                () -> ((body: Body?, failure: String?, isFinal: Bool), TimeInterval) in
                let copied = cache.copySeconds
                let started = Date()
                let built = Self.buildBlendResult(request, revision: 0, ticket: ticket, sourceCopy: cache)
                let spent = Date().timeIntervalSince(started) - (cache.copySeconds - copied)
                return (built, max(0, spent))
            }.value
            self?.finishBlendPreviewJob(job, built: built, elapsed: elapsed)
        }
    }

    func finishBlendPreviewJob(_ job: PreviewJobQueue<BlendPreviewInputs>.Job,
                                       built: (body: Body?, failure: String?, isFinal: Bool),
                                       elapsed: TimeInterval = 0) {
        let (show, next) = blendPreviewJobs.finish(job.id)
        // A slow exact preview turns the rest of this drag back to the
        // approximate mesh per tick (exact on pause).
        if isDraggingBlendSize, blendDragInBackground, elapsed > Self.exactBlendDragBudget {
            blendDragExactTooSlow = true
        }
        if let next { startBlendPreviewJob(next) }
        defer {
            if blendPreviewJobs.isIdle {
                if let tapped = blendPreviewSession.consumePendingCommit(),
                   case .pickingBlendEdges(let kind) = mode,
                   kind == tapped.kind,
                   abs(blendValue - tapped.value) < 1e-9,
                   blendSelectedEdges.map(\.midpoint) == tapped.edgeKey {
                    commitBlend()
                }
                // A rounded-up release still waits for the maximum.
                if blendPreviewSession.isSettlingDrag, blendDragRoundedRelease?.refused != true {
                    finishBlendDragSettle()
                }
            }
        }
        guard show, case .pickingBlendEdges = mode,
              blendBodyID == job.request.source.id,
              blendSelectedEdges.map(\.midpoint) == job.request.edgeKey else { return }
        blendPreviewRevision &+= 1
        var body = built.body
        // High-bit revision space so preview revisions never collide with
        // the document's own mesh revisions in the GPU cache.
        body?.meshRevision = Self.blendPreviewRevisionBase | blendPreviewRevision
        if body == nil, isDraggingBlendSize {
            handleBlendDragRefusal(job.request, built: built)
            return
        }
        blendPreviewFailure = built.failure
        if body != nil {
            blendPreviewSourceRevision = job.request.source.meshRevision
            blendPreviewRefused = nil
        } else {
            blendPreviewRefused = built.isFinal
                ? (job.request.kind, job.request.value, job.request.edgeKey,
                   job.request.source.meshRevision, built.failure ?? "")
                : nil
        }
        showBlendBuilt(body, kind: job.request.kind, value: job.request.value)
        // A fast drag swaps its stopgap mesh for the first exact result and
        // keeps the latest exact one from then on.
        if isDraggingBlendSize, blendDragInBackground, !blendDragExactTooSlow, body != nil {
            blendDragShownExact = true
            clearApproximateBlendPreview()
            return
        }
        // A slow drag keeps showing its mesh result until it settles
        // (`finishBlendDragSettle`).
        if case .pickingBlendEdges(let currentKind) = mode,
           currentKind == job.request.kind,
           abs(job.request.value - blendValue) < 1e-6,
           !isDraggingBlendSize {
            clearApproximateBlendPreview()
        }
    }

    /// A size drag's build came back empty (`isDraggingBlendSize`). A final
    /// refusal is recorded as this drag's limit for its kind; while the
    /// finger is down the arrow turns red when the size showing is at or
    /// past it. A refusal for a bigger size than the current one (the
    /// finger already came back), or a build that timed out or was dropped
    /// mid-drag, leaves what is showing alone. Once released, a settling
    /// build that gave no body for ANY reason goes back to where the drag
    /// started: nothing else is coming to match the size showing.
    func handleBlendDragRefusal(_ request: BlendPreviewInputs,
                                built: (body: Body?, failure: String?, isFinal: Bool)) {
        if blendDragInBackground {
            guard built.isFinal else { return }
            noteBlendDragRefusal(kind: request.kind, value: request.value, failure: built.failure)
            return
        }
        // Released: the settle's own build gave nothing.
        guard case .pickingBlendEdges(let current) = mode, current == request.kind,
              abs(request.value - blendValue) < 1e-6 else { return }
        if blendDragRoundedRelease != nil {
            // Snapping may have pushed a good size over the maximum: wait
            // for it (`settleRoundedRelease`). An Apply was for the size refused.
            blendDragRoundedRelease?.refused = true
            if blendPreviewSession.isComputingCommit { blendPreviewSession.abandonCommit() }
            return
        }
        goBackToBlendDragStart()
    }

    /// The largest size of `kind` arrived after the release (nil: not
    /// known). A size that snapping alone pushed over it settles at the
    /// maximum; one waiting on it with nothing to settle at goes back.
    func settleRoundedRelease(kind: BlendKind, cap: Double?) {
        guard let release = blendDragRoundedRelease, release.kind == kind else { return }
        blendDragRoundedRelease = nil
        guard blendPreviewSession.isSettlingDrag, case .pickingBlendEdges(let current) = mode,
              current == kind, let source = blendSource else { return }
        if let cap, blendValue > cap + 1e-6, release.raw <= cap + 1e-6 {
            suppressBlendPreviewUpdate = true
            blendValue = cap
            suppressBlendPreviewUpdate = false
            submitBlendPreview(blendInputs(kind, source: source, skipValidation: false))
        } else if release.refused {
            goBackToBlendDragStart()
        }
    }

    /// Back to where this drag started. A start the previous release had
    /// not finished settling is settled again first, the way a release at
    /// that size would be; if it does not build either, the last good state
    /// comes back (`restoreBlendDragStart`).
    func goBackToBlendDragStart() {
        guard let start = blendDragUnconfirmedStart, let source = blendSource,
              case .pickingBlendEdges(let current) = mode else {
            restoreBlendDragStart()
            return
        }
        blendDragUnconfirmedStart = nil
        blendDragPastLimit = false
        blendDragRefused = [:]
        if blendPreviewSession.isComputingCommit { blendPreviewSession.abandonCommit() }
        if current != start.kind { mode = .pickingBlendEdges(start.kind) }
        suppressBlendPreviewUpdate = true
        blendValue = start.value
        suppressBlendPreviewUpdate = false
        blendPreviewFailure = nil
        clearApproximateBlendPreview(dropEdges: true)
        submitBlendPreview(blendInputs(start.kind, source: source, skipValidation: false))
        blendPreviewSession.beginSettlingDrag()
    }

    /// Record a final refusal of `value` during the live drag, and go past
    /// the limit when it covers the size showing.
    func noteBlendDragRefusal(kind: BlendKind, value: Double, failure: String?) {
        blendDragRefused[kind] = min(blendDragRefused[kind] ?? .infinity, value)
        guard case .pickingBlendEdges(let current) = mode, current == kind,
              blendValue >= value - 1e-6 else { return }
        enterBlendDragPastLimit(kind: kind, value: blendValue)
        blendPreviewFailure = failure
    }

    /// The drag's size is past the limit: the arrow turns red and follows
    /// the finger at `value`; nothing is built, the document's own body shows.
    func enterBlendDragPastLimit(kind: BlendKind, value: Double) {
        blendDragPastLimit = true
        if case .pickingBlendEdges(let current) = mode, current != kind {
            mode = .pickingBlendEdges(kind)
        }
        suppressBlendPreviewUpdate = true
        blendValue = value
        suppressBlendPreviewUpdate = false
        clearApproximateBlendPreview()
        blendPreviewJobs.discardAll()
        blendPreviewSession.clearLatestRequest()
        blendLatestRequestSkippedValidation = false
        blendPreview = nil
        // On the way back the approximate stopgap shows again at once.
        blendDragShownExact = false
    }

    /// The drag's red-arrow bookkeeping, cleared when a drag and its
    /// release are over.
    func clearBlendDragLimitState() {
        blendDragPastLimit = false
        blendDragRestore = nil
        blendDragUnconfirmedStart = nil
        blendDragRoundedRelease = nil
        blendDragLastDelta = nil
        blendDragLastRaw = nil
        blendDragRefused = [:]
    }

    /// The trustworthy state to go back to when this drag is let go past
    /// the limit: the preview only when it is the settled, validated build
    /// of the current kind and size (else it is rebuilt on restore).
    func captureBlendDragRestore(_ kind: BlendKind) -> BlendDragRestore {
        let trusted = blendValue <= 1e-6 || (blendPreviewJobs.isIdle
            && (blendLastBuilt.map { $0.kind == kind && abs($0.value - blendValue) < 1e-9 } ?? false)
            && (blendPreview?.brep.map(OCCTKernel.isKnownValid) ?? true))
        return BlendDragRestore(
            kind: kind, value: blendValue,
            preview: trusted ? blendPreview : nil,
            lastBuilt: trusted ? blendLastBuilt : nil,
            sourceRevision: trusted ? blendPreviewSourceRevision : nil,
            failure: blendPreviewFailure)
    }

    /// Released while red (or the release's own build gave nothing): the
    /// arrow, kind and size go back to where THIS drag started, with the
    /// preview that size had then. Intentionally the starting size, not
    /// the last size that built nor the maximum: letting go past the limit
    /// means "not this", so nothing the drag passed through is kept. An
    /// edge tapped directly starts at 0, so that is the plain solid.
    /// Never waits for the kernel: a start with no trustworthy preview is
    /// rebuilt (validated) in the background.
    func restoreBlendDragStart() {
        let restore = blendDragRestore
        clearBlendDragLimitState()
        clearApproximateBlendPreview(dropEdges: true)
        blendPreviewJobs.discardAll()
        blendPreviewSession.clearLatestRequest()
        blendLatestRequestSkippedValidation = false
        // An Apply waiting on a refused size must not commit.
        if blendPreviewSession.isComputingCommit { blendPreviewSession.abandonCommit() }
        blendPreviewSession.endSettlingDrag()
        isDraggingBlendSize = false
        blendDragInBackground = false
        guard let restore, case .pickingBlendEdges(let current) = mode else { return }
        if current != restore.kind { mode = .pickingBlendEdges(restore.kind) }
        suppressBlendPreviewUpdate = true
        blendValue = restore.value
        suppressBlendPreviewUpdate = false
        blendPreviewFailure = restore.failure
        if restore.value <= 1e-6 || blendSelectedEdges.isEmpty {
            blendPreview = blendNoSizePreview()
            blendPreviewFailure = nil
            return
        }
        if let preview = restore.preview {
            blendPreview = preview
            blendLastBuilt = restore.lastBuilt
            blendPreviewSourceRevision = restore.sourceRevision
            return
        }
        blendPreview = nil
        if blendEditingFeature.map({ hasLaterFeatures(than: $0) }) ?? false {
            // Whole-history edits preview on the main actor, as ever.
            updateBlendPreview()
        } else if let source = blendSource {
            submitBlendPreview(blendInputs(restore.kind, source: source, skipValidation: false))
        }
    }

    /// The preview with no size (or no edges): while EDITING, the body
    /// without the blend; otherwise none (the document's body shows).
    func blendNoSizePreview() -> Body? {
        blendEditSource.map {
            var body = $0
            blendPreviewRevision &+= 1
            body.meshRevision = Self.blendPreviewRevisionBase | blendPreviewRevision
            return body
        }
    }

    /// Drop the size drag's queued and running previews: one not yet at the
    /// kernel never reaches it, one holding the gate is waited for.
    func settleBlendPreviewJobs() {
        blendPreviewJobs.discardAll()
        blendPreviewSession.clearLatestRequest()
        blendLatestRequestSkippedValidation = false
        if blendPreviewSession.isSettlingDrag {
            // A release's settle abandoned. (Mid-drag, whole-history
            // previews come here too: the drag's restore point stays.)
            blendPreviewSession.endSettlingDrag()
            isDraggingBlendSize = false
            clearBlendDragLimitState()
        }
        PreviewKernelGate.revokeAndDrain()
    }

    /// Show a built blend (or its refusal) as the preview.
    func showBlendBuilt(_ built: Body?, kind: BlendKind, value: Double) {
        blendPreview = built
        blendLastBuilt = built != nil ? (kind, value) : nil
        if built == nil { blendPreviewSourceRevision = nil }
    }

    /// Recompute the live blend preview (edge toggles and size edits call this).
    /// `asRecorded`: the edit has just opened with nothing changed, so the
    /// document already shows what the whole history makes of it.
    func updateBlendPreview(asRecorded: Bool = false) {
        guard case .pickingBlendEdges(let kind) = mode, let source = blendSource else {
            clearApproximateBlendPreview(dropEdges: true)
            settleBlendPreviewJobs()
            blendPreview = nil
            blendPreviewFailure = nil
            return
        }
        guard !blendSelectedEdges.isEmpty, blendValue > 1e-6 else {
            clearApproximateBlendPreview(dropEdges: true)
            // While EDITING, an empty pick still has something to show: the
            // body without the blend. Falling through to nil would display the
            // document's copy, which still has the old blend on it — so
            // deselecting every edge would look like it did nothing.
            blendPreview = blendNoSizePreview()
            blendPreviewFailure = nil
            blendLastBuilt = nil
            settleBlendPreviewJobs()
            return
        }
        // Past the limit nothing is built: the document's body shows.
        if blendDragPastLimit, isDraggingBlendSize {
            enterBlendDragPastLimit(kind: kind, value: blendValue)
            return
        }
        let wholeHistory = blendEditingFeature.map { hasLaterFeatures(than: $0) } ?? false
        // A size drag builds a pure-mesh approximation per tick and runs the
        // exact kernel preview on pause or release (latest wins). Not while
        // editing a blend later features build on: that preview replays the
        // history, on the main actor.
        if blendDragInBackground, !wholeHistory, isDraggingBlendSize, !blendDragExactTooSlow {
            // Fast body: the exact preview every tick (latest wins); the mesh
            // approximation only until the drag's first exact result shows.
            if !blendDragShownExact,
               !buildApproximateBlendPreview(kind: kind, source: source, value: blendValue,
                                             armPauseTimer: false) {
                clearApproximateBlendPreview()
            }
            submitBlendPreview(blendInputs(kind, source: source, skipValidation: true))
            return
        }
        if blendDragInBackground, !wholeHistory {
            if !buildApproximateBlendPreview(kind: kind, source: source, value: blendValue) {
                clearApproximateBlendPreview()
                submitBlendPreview(blendInputs(kind, source: source, skipValidation: isDraggingBlendSize))
            }
            return
        }
        clearApproximateBlendPreview(dropEdges: true)
        settleBlendPreviewJobs()
        blendPreviewRevision &+= 1
        // High-bit revision space so preview revisions never collide with
        // the document's own mesh revisions in the GPU cache.
        let built = blendedBody(
            kind, source: source, revision: Self.blendPreviewRevisionBase | blendPreviewRevision)
        if built == nil, isDraggingBlendSize {
            // Refused mid-drag (or on a whole-history release): red arrow;
            // `endBlendDrag` restores when let go there.
            if blendPreviewRefused != nil {
                noteBlendDragRefusal(kind: kind, value: blendValue, failure: blendPreviewFailure)
            }
            return
        }
        showBlendBuilt(built, kind: kind, value: blendValue)
        // Editing a blend that later features build on: show the whole
        // history with the new size, not the blend alone on its input body,
        // which dropped every later feature (a chamfer made after this
        // fillet vanished while the fillet was selected).
        if asRecorded, blendPreview != nil, wholeHistory, !session.isRebuildPending,
           session.lastEvalErrors.isEmpty, var full = session.document.body(with: source.id) {
            full.meshRevision = Self.blendPreviewRevisionBase | blendPreviewRevision
            blendPreview = full
            return
        }
        if blendPreview != nil, wholeHistory, let featureID = blendEditingFeature,
           let after = editedBlendKind(kind, source: source),
           let bodies = session.previewBodies(editing: featureID, to: after),
           var full = bodies.first(where: { $0.id == source.id }) {
            full.meshRevision = Self.blendPreviewRevisionBase | blendPreviewRevision
            blendPreview = full
        }
    }

    func beginBlendDrag() -> Bool {
        guard case let .pickingBlendEdges(kind) = mode, !blendSelectedEdges.isEmpty,
              !isComputingBlendCommit else { return false }
        // A drag begun while the last release still settles starts at a size
        // not confirmed yet: it keeps that drag's restore point behind it
        // (alone, when the size is already known not to build). Zero needs
        // no build, so it is a start like any other.
        let keepRestore = blendPreviewSession.isSettlingDrag && blendDragRestore != nil
            && blendValue > 1e-6
        let unconfirmed = keepRestore && blendDragRoundedRelease?.refused != true
        blendPreviewSession.endSettlingDrag()
        let restore = keepRestore ? blendDragRestore : captureBlendDragRestore(kind)
        clearBlendDragLimitState()
        blendDragRestore = restore
        blendDragUnconfirmedStart = unconfirmed ? (kind, blendValue) : nil
        blendDragStartValue = blendValue
        isDraggingBlendSize = true
        blendDragInBackground = true
        // A zero budget means no exact preview per tick at all.
        blendDragExactTooSlow = Self.exactBlendDragBudget <= 0
        blendDragShownExact = false
        // Computed off the main actor once per drag (a handful of fillet
        // builds), never blocking touch-down or ticks.
        blendDragCapGeneration &+= 1
        blendDragMax = nil
        blendDragCaps = [:]
        blendDragCapPending = []
        if blendKindOpen {
            blendDragSignedStart = kind == .chamfer ? blendValue : -blendValue
        } else {
            requestBlendDragCap(kind)
        }
        return true
    }

    /// Compute the largest blend of `kind` the selected edges take off the
    /// main actor on a private deep copy, then publish it if the same drag is
    /// still active, or settle a release that was rounded up without it.
    func requestBlendDragCap(_ kind: BlendKind) {
        guard OCCTKernel.useOCCTAsSourceOfTruth, let source = blendSource, let brep = source.brep
        else { return }
        let midpoints = blendSelectedEdges.map { edge -> SIMD3<Double> in
            SIMD3(Double(edge.midpoint.x), Double(edge.midpoint.y), Double(edge.midpoint.z))
        }
        let isFillet = kind == .fillet
        let generation = blendDragCapGeneration
        let ticket = PreviewKernelGate.ticket()
        blendDragCapPending.insert(kind)
        Task { [weak self] in
            let cap = await Task.detached(priority: .userInitiated) { () -> Double? in
                guard let copy = PreviewKernelGate.run(ticket, { OCCTKernel.deepCopy(brep) }) ?? nil else {
                    return nil
                }
                #if DEBUG
                if Thread.isMainThread { BlendPreviewDebug.recordCapQueryOnMain() }
                if BlendPreviewDebug.capDelay > 0 { Thread.sleep(forTimeInterval: BlendPreviewDebug.capDelay) }
                #endif
                let tolerance = OCCTKernel.matchTolerance(for: copy)
                let found = isFillet
                    ? OCCTKernel.maxFilletRadius(copy, at: midpoints, tolerance: tolerance)
                    : OCCTKernel.maxChamferDistance(copy, at: midpoints, tolerance: tolerance)
                return found > 0 ? found : nil
            }.value
            guard let self, self.blendDragCapGeneration == generation else { return }
            self.blendDragCapPending.remove(kind)
            guard self.blendDragStartValue != nil else {
                self.settleRoundedRelease(kind: kind, cap: cap)
                return
            }
            self.blendDragCaps[kind] = .some(cap)
            if !self.blendKindOpen {
                self.blendDragMax = cap
            }
            // The finger may have stopped past the newly known cap.
            if let delta = self.blendDragLastDelta { self.updateBlendDrag(delta: delta) }
        }
    }

    /// A drag's size and whether it is past the limit. `raw` is the size
    /// under the finger, `snapped` the grid-snapped one, `cap` the largest
    /// size the kernel builds (nil: not known), `refused` the smallest size
    /// it refused in this drag. Past the cap the size follows the finger
    /// (no clamp); below it the cap is a snap target too, so the maximum
    /// stays reachable with grid snapping on.
    nonisolated static func blendDragSize(raw: Double, snapped: Double, cap: Double?,
                                          refused: Double?) -> (value: Double, pastLimit: Bool) {
        let eps = 1e-6
        var value = snapped
        if let cap {
            if raw > cap + eps {
                return (snapped > cap + eps ? snapped : raw, true)
            }
            if snapped > cap || abs(cap - raw) < abs(snapped - raw) { value = cap }
        }
        if let refused, value >= refused - eps { return (value, true) }
        return (value, false)
    }

    /// `delta` is world mm along the arrow's pointing direction (into the body).
    /// Past the largest size that builds the arrow turns red and keeps
    /// following the finger, and the part shows as it was before the blend.
    func updateBlendDrag(delta: Double) {
        guard let start = blendDragStartValue,
              case .pickingBlendEdges(let current) = mode else { return }
        blendDragLastDelta = delta
        let kind: BlendKind
        let raw: Double
        let cap: Double?
        if blendKindOpen {
            let (chosen, size) = Self.blendSignedSize(blendDragSignedStart + delta)
            if let chosen, blendDragCaps[chosen] == nil {
                blendDragCaps[chosen] = .some(nil)
                requestBlendDragCap(chosen)
            }
            kind = chosen ?? current
            raw = size
            cap = blendDragCaps[kind] ?? nil
        } else {
            kind = current
            raw = max(0, start + delta)
            cap = blendDragMax
        }
        blendDragLastRaw = raw
        let sized = Self.blendDragSize(raw: raw, snapped: max(0, gridSnappedLength(raw)),
                                       cap: cap, refused: blendDragRefused[kind])
        if sized.pastLimit {
            let pastCap = cap.map { raw > $0 + 1e-6 } ?? false
            enterBlendDragPastLimit(kind: kind, value: sized.value)
            if pastCap { blendPreviewFailure = nil }
            return
        }
        let wasPast = blendDragPastLimit
        blendDragPastLimit = false
        if wasPast { blendPreviewFailure = nil }
        let kindChanged = kind != current
        if kindChanged { mode = .pickingBlendEdges(kind) }
        if sized.value != blendValue {
            blendValue = sized.value   // didSet recomputes the preview
        } else if wasPast || kindChanged {
            // Same size, other kind or back from red: didSet would not fire.
            updateBlendPreview()
        }
    }

    /// Let go of the size arrow. Past the limit (red) everything goes back
    /// to where the drag started (`restoreBlendDragStart`); otherwise the
    /// size settles in the background, and a settle that does not build
    /// goes back to the start as well.
    func endBlendDrag() {
        cancelApproxBlendPauseTimer()
        approxBlendEdges = nil
        blendDragStartValue = nil
        blendDragMax = nil
        let raw = blendDragLastRaw
        blendDragLastDelta = nil
        blendDragLastRaw = nil
        blendDragInBackground = false
        if blendDragPastLimit {
            goBackToBlendDragStart()
            return
        }
        if let raw, case .pickingBlendEdges(let kind) = mode, blendDragCapPending.contains(kind),
           blendValue > raw + 1e-6 {
            blendDragRoundedRelease = BlendDragRoundedRelease(kind: kind, raw: raw)
        }
        let wholeHistory = blendEditingFeature.map { hasLaterFeatures(than: $0) } ?? false
        if !wholeHistory {
            let behind = blendPreviewJobs.isBehind
            let edgeKey = blendSelectedEdges.map(\.midpoint)
            if case .pickingBlendEdges(let kind) = mode,
               let source = blendSource, !blendSelectedEdges.isEmpty, blendValue > 1e-6 {
                let current = BlendSessionInput(kind: kind, value: blendValue, edgeKey: edgeKey)
                let covered: Bool
                if !blendPreviewJobs.isIdle {
                    covered = (blendPreviewSession.latestRequestInput == current)
                        && !blendLatestRequestSkippedValidation
                } else {
                    covered = (blendLastBuilt.map {
                        $0.kind == kind && abs($0.value - blendValue) < 1e-9
                    } ?? false) && (blendPreview?.brep.map(OCCTKernel.isKnownValid) ?? true)
                }
                if !covered {
                    submitBlendPreview(blendInputs(kind, source: source, skipValidation: false))
                }
            } else if behind {
                blendPreviewJobs.discardAll()
                blendPreviewSession.clearLatestRequest()
                blendLatestRequestSkippedValidation = false
            }
            if blendPreviewJobs.isIdle {
                finishBlendDragSettle()
            } else {
                blendPreviewSession.beginSettlingDrag()
            }
            return
        }
        // Editing a blend with downstream history replays synchronously.
        let behind = blendPreviewJobs.isBehind
        settleBlendPreviewJobs()
        if behind { updateBlendPreview() }
        if blendDragPastLimit {
            restoreBlendDragStart()
            return
        }
        isDraggingBlendSize = false
        clearBlendDragLimitState()
    }

    func finishBlendDragSettle() {
        clearApproximateBlendPreview()
        blendPreviewSession.endSettlingDrag()
        isDraggingBlendSize = false
        clearBlendDragLimitState()
    }

    /// Tap while a blend is armed: pick the body, find the nearest convex edge to
    /// the tap, and toggle it in the selection. Tapping a second body restarts
    /// the pick on that body (a blend stays single-body).
    func handleBlendEdgeTap(ray: Ray, kind: BlendKind) {
        guard !isComputingBlendCommit else { return }
        // A tap just off a body beside an edge adds that edge, as on it.
        let onBody = HitTester.pickBody(ray: ray, in: scene)
        let beside = onBody == nil ? blendEdgeToAddBeside(ray: ray) : nil
        guard let hit = onBody ?? beside?.hit else {
            // A tap in empty space finishes the tool: apply what is showing,
            // or leave when there is nothing to apply. Not while a release
            // still settles: what it settles at may be applicable.
            if canCommitBlend { commitBlend() } else if !isSettlingBlendDrag { cancelBlend() }
            return
        }
        // While editing, edges must come from the body the feature CONSUMED —
        // the document's copy already carries the blend, so its edges are the
        // rounded ones, which are not what the feature names.
        let editing = blendEditingFeature != nil
        guard let body = (editing && hit.bodyID == blendBodyID)
                ? blendEditSource
                : session.document.body(with: hit.bodyID)
        else { return }

        // An edit stays on its own body: tapping elsewhere would have to
        // re-target the feature, which is not what "edit these edges" means.
        if editing && hit.bodyID != blendBodyID { return }

        if blendBodyID != hit.bodyID
            || (!blendSelectedEdges.isEmpty && body.brep != nil && !blendSelectionMatchesBRep(of: body)) {
            blendBodyID = hit.bodyID
            blendSelectedEdges = []
            blendSelectionBRepID = nil
            blendPreview = nil
        }
        // Convert the world hit to body-local space (edges live in local space).
        let inverse = simd_inverse(body.transform.matrixFloat)
        let local4 = inverse * SIMD4(hit.worldPoint, 1)
        let localPoint = SIMD3<Float>(local4.x, local4.y, local4.z)

        // Concave edges are pickable too: a blend there FILLS the corner
        // instead of cutting it away (`KernelOps.blendEdges`). They used to be
        // filtered out here, which made an internal corner simply unpickable —
        // the tap found the nearest CONVEX edge somewhere else on the body and
        // selected that instead, so it read as a mis-hit rather than as a
        // missing feature.
        let edges = EdgeTopology.selectableEdges(from: body.render)
        guard let nearest = beside?.edge ?? edges.min(by: {
            Self.pointSegmentDistance(localPoint, $0.start, $0.end)
                < Self.pointSegmentDistance(localPoint, $1.start, $1.end)
        }) else { return }

        func isSelected(_ edge: SelectableEdge) -> Int? { blendSelectionIndex(of: edge) }

        // A tap on the FACE — well clear of every edge — blends every edge of
        // that planar face at once (bug report e07493b5: "tap the top of a
        // cube and chamfer all four corners of that side"); near an edge the
        // tap still means that one edge, as it always has. So does a tap beside
        // the body.
        if onBody != nil, let faceEdges = blendFaceEdges(
            body: body, hit: hit, ray: ray, nearest: nearest, edges: edges) {
            // Toggle the face's edges as a unit: all selected → deselect all.
            if faceEdges.allSatisfy({ isSelected($0) != nil }) {
                for edge in faceEdges {
                    if let idx = isSelected(edge) { blendSelectedEdges.remove(at: idx) }
                }
            } else {
                for edge in faceEdges where isSelected(edge) == nil {
                    blendSelectedEdges.append(edge)
                }
            }
            blendSelectionBRepID = blendSelectedEdges.isEmpty ? nil : body.brep.map(ObjectIdentifier.init)
            updateBlendPreview()
            return
        }

        // A curved rim (cylinder top, rounded pocket) tessellates into many
        // short segments; expand the pick to the whole tangent-continuous chain
        // so one tap blends the full rim. A straight edge is its own chain.
        let chain = EdgeTopology.smoothChain(containing: nearest, in: edges)

        // Toggle the chain as a unit: fully selected → deselect it all.
        if chain.allSatisfy({ isSelected($0) != nil }) {
            for edge in chain {
                if let idx = isSelected(edge) { blendSelectedEdges.remove(at: idx) }
            }
        } else {
            for edge in chain where isSelected(edge) == nil {
                blendSelectedEdges.append(edge)
            }
        }
        blendSelectionBRepID = blendSelectedEdges.isEmpty ? nil : body.brep.map(ObjectIdentifier.init)
        updateBlendPreview()
    }

    /// The edge a tap just off a body adds to the blend. Such a tap only ever
    /// adds: beside an edge already picked, or beside another body while edges
    /// are picked, it is nil and the tap is the empty one that finishes the
    /// tool. Taking an edge away, or starting over on another body, needs a
    /// tap on the body itself.
    private func blendEdgeToAddBeside(ray: Ray) -> (hit: PickHit, edge: SelectableEdge)? {
        // Look on the body as it was before the blend, whose edges are the
        // ones picked. Beside a wide round the preview's nearest edge is the
        // round's border, which can lie closer to the opposite edge.
        var unblended = scene
        if let source = blendSource {
            unblended.bodies.removeAll { $0.id == source.id || $0.id == approxBlendPreviewID }
            unblended.bodies.append(BodyDrawable(
                id: source.id,
                renderMesh: source.render,
                edges: source.edges,
                meshRevision: source.meshRevision,
                modelMatrix: source.transform.matrixFloat,
                baseColor: SIMD4(repeating: 1),
                selectionState: SelectionStateNone.rawValue
            ))
        }
        guard let beside = edgeBesideBody(ray: ray, in: unblended) else { return nil }
        if blendEditingFeature != nil || !blendSelectedEdges.isEmpty {
            guard beside.hit.bodyID == blendBodyID, blendSelectionIndex(of: beside.edge) == nil
            else { return nil }
        }
        return (beside.hit, beside.edge)
    }

    private func blendSelectionIndex(of edge: SelectableEdge) -> Int? {
        blendSelectedEdges.firstIndex { simd_length($0.midpoint - edge.midpoint) < 1e-4 }
    }

    /// The selectable edges bounding the planar face under a tap, when the
    /// tap is a FACE tap: clear of every edge on screen, on a flat face whose
    /// whole boundary is selectable edges. A facet of a curved wall is not —
    /// its sides are smooth — so a tap on a cylinder's wall still picks the
    /// nearest rim, as before. Nil = not a face tap.
    func blendFaceEdges(body: Body, hit: PickHit, ray: Ray,
                                nearest: SelectableEdge,
                                edges: [SelectableEdge]) -> [SelectableEdge]? {
        guard let control = cameraControl else { return nil }
        let toLocal = simd_inverse(body.transform.matrixFloat)
        let local4 = toLocal * SIMD4(hit.worldPoint, 1)
        let local = SIMD3<Float>(local4.x, local4.y, local4.z)
        // Nearest point on the nearest edge, projected: the clearance is judged
        // on screen so it means the same thing zoomed in or out.
        let ab = nearest.end - nearest.start
        let len2 = simd_length_squared(ab)
        let t = len2 > 1e-12 ? max(0, min(1, simd_dot(local - nearest.start, ab) / len2)) : 0
        let onEdge4 = body.transform.matrixFloat * SIMD4(nearest.start + ab * t, 1)
        guard let tapScreen = control.worldToScreenPoint(SIMD3<Double>(hit.worldPoint)),
              let edgeScreen = control.worldToScreenPoint(
                SIMD3<Double>(Double(onEdge4.x), Double(onEdge4.y), Double(onEdge4.z))),
              hypot(tapScreen.x - edgeScreen.x, tapScreen.y - edgeScreen.y)
                > Self.blendFaceTapClearancePoints
        else { return nil }

        // The face under the tap, picked on the ORIGINAL mesh: while the live
        // preview replaces the body in `scene`, the hit's triangle index
        // refers to the preview's mesh.
        let originalScene = ViewportScene(bodies: [BodyDrawable(
            id: body.id,
            renderMesh: body.render,
            edges: body.edges,
            meshRevision: body.meshRevision,
            modelMatrix: body.transform.matrixFloat,
            baseColor: SIMD4(0.72, 0.74, 0.78, 1),
            selectionState: SelectionStateNone.rawValue
        )])
        guard let originalHit = HitTester.pickBody(ray: ray, in: originalScene),
              let face = FaceTopology.planarFace(
                  in: body.render, seedTriangle: originalHit.triangleIndex)
        else { return nil }

        // Edges lying on the face's boundary loops (outline and holes), and
        // every loop segment covered by one — otherwise this "face" is a
        // facet with smooth sides.
        let n = SIMD3(Double(face.normal.x), Double(face.normal.y), Double(face.normal.z))
        let loops = [face.outline] + face.holes
        let tolerance = 1e-2
        func onBoundary(_ p: SIMD3<Float>) -> Bool {
            let d = SIMD3<Double>(Double(p.x), Double(p.y), Double(p.z)) - face.origin
            guard abs(simd_dot(d, n)) < tolerance else { return false }
            let uv = SIMD2(simd_dot(d, face.basisX), simd_dot(d, face.basisY))
            return loops.contains { loop in
                loop.indices.contains { i in
                    KernelOps.distanceToSegment(uv, loop[i], loop[(i + 1) % loop.count]) < tolerance
                }
            }
        }
        let boundary = edges.filter {
            onBoundary($0.start) && onBoundary($0.end) && onBoundary($0.midpoint)
        }
        guard !boundary.isEmpty else { return nil }
        for loop in loops {
            for i in loop.indices {
                let mid = (loop[i] + loop[(i + 1) % loop.count]) / 2
                let world = face.origin + face.basisX * mid.x + face.basisY * mid.y
                let midF = SIMD3<Float>(Float(world.x), Float(world.y), Float(world.z))
                guard boundary.contains(where: {
                    Self.pointSegmentDistance(midF, $0.start, $0.end) < Float(tolerance)
                }) else { return nil }
            }
        }
        return boundary
    }

    /// Mints `EdgeRef`s for every segment in `edges` (retaining full curved-rim
    /// coverage for `FeatureGraph.blendFeature`), computing `edgeNames` at most
    /// once per call and caching resolved names by `kernelEdge` when the
    /// selection matches `source.brep`.
    func mintedEdgeRefs(for edges: [SelectableEdge], bodyRef: BodyRef, source: Body) -> [EdgeRef] {
        let edgeNames: [Int: EdgeName]
        let brepForNames: BRepHandle?
        let tolerance: Double
        if let brep = source.brep,
           session.lastNamingRevisions[source.id] == source.meshRevision,
           let names = session.lastKernelNames[source.id], !names.isEmpty {
            edgeNames = ElementNaming.edgeNames(
                adjacency: OCCTKernel.edgeFaceAdjacency(brep), names: names)
            brepForNames = brep
            tolerance = OCCTKernel.matchTolerance(for: brep)
        } else {
            edgeNames = [:]
            brepForNames = nil
            tolerance = 0
        }
        let trustKernelEdge = blendSelectionMatchesBRep(of: source)
        var cachedNamesByKernelEdge: [Int: EdgeName?] = [:]
        return edges.map { edge in
            let faceNames: EdgeName?
            if let brep = brepForNames {
                if trustKernelEdge, let id = edge.kernelEdge {
                    if let cached = cachedNamesByKernelEdge[id] {
                        faceNames = cached
                    } else {
                        let resolved = edgeNames[id]
                        cachedNamesByKernelEdge[id] = resolved
                        faceNames = resolved
                    }
                } else {
                    let mid = edge.midpoint
                    let index = OCCTKernel.nearestEdgeIndex(
                        brep, to: SIMD3(Double(mid.x), Double(mid.y), Double(mid.z)),
                        tolerance: tolerance)
                    faceNames = index.flatMap { edgeNames[$0] }
                }
            } else {
                faceNames = nil
            }
            return EdgeRef(body: bodyRef, signature: EdgeTopology.signature(of: edge),
                           faceNames: faceNames)
        }
    }

    /// The edited blend feature as the current pick and size describe it.
    func editedBlendKind(_ kind: BlendKind, source: Body) -> FeatureKind? {
        guard let bodyRef = blendEditBodyRef else { return nil }
        let edgeRefs = mintedEdgeRefs(for: blendSelectedEdges, bodyRef: bodyRef, source: source)
        // A size left as it was keeps its variable.
        let size: Expr
        switch blendEditingFeature.flatMap({ session.document.features.node($0)?.kind }) {
        case let .fillet(_, _, old)?, let .chamfer(_, _, old)?: size = old.setting(blendValue)
        default: size = Expr(value: blendValue)
        }
        return kind == .fillet
            ? .fillet(body: bodyRef, edges: edgeRefs, radius: size)
            : .chamfer(body: bodyRef, edges: edgeRefs, setback: size)
    }

    /// Whether any active feature comes after `id` in the history.
    func hasLaterFeatures(than id: FeatureID) -> Bool {
        let graph = session.document.features
        guard let index = graph.index(of: id) else { return false }
        return index + 1 < (graph.rollbackIndex ?? graph.nodes.count)
    }

    /// Apply the blend: build the new mesh live and record a `.chamfer`/`.fillet`
    /// feature node so it rebuilds parametrically. The EdgeRefs pin each edge by
    /// signature against the owning feature's body.
    func commitBlend() {
        guard !isComputingBlendCommit, !blendDragPastLimit,
              blendDragRoundedRelease?.refused != true else { return }
        cancelApproxBlendPauseTimer()
        // A reopened blend taken down to zero is removed, so the edge is
        // sharp again (and the next pick of it chooses its kind anew).
        if case .pickingBlendEdges = mode, let featureID = blendEditingFeature,
           blendValue <= 1e-6 {
            settleBlendPreviewJobs()
            resetBlendState()
            deleteFeature(featureID)
            finishBlendWithNothingSelected()
            return
        }
        guard case .pickingBlendEdges(let kind) = mode,
              let bodyID = blendBodyID,
              let source = blendSource,
              !blendSelectedEdges.isEmpty,
              blendValue > 1e-6   // a zero-size node would error on replay
        else { return }

        // Editing an existing feature: change the node and let the rebuild
        // produce the geometry, exactly as `editFeatureDistance` does. The
        // live-preview path below would instead REPLACE the body and append a
        // SECOND blend node on top of the first.
        if let featureID = blendEditingFeature, let after = editedBlendKind(kind, source: source) {
            settleBlendPreviewJobs()
            prepareForHistoryChange()
            resetBlendState()
            session.editFeature(featureID, to: after) { [weak self] in
                self?.session.scheduleSave()
            }
            finishBlendWithNothingSelected()
            return
        }

        let edgeKey = blendSelectedEdges.map(\.midpoint)
        let currentInput = BlendSessionInput(kind: kind, value: blendValue, edgeKey: edgeKey)
        if let refused = blendPreviewRefused,
           refused.kind == kind, abs(refused.value - blendValue) < 1e-9,
           refused.edgeKey == edgeKey, refused.sourceRevision == source.meshRevision {
            reportFailure(refused.message.isEmpty
                ? L("The \(Localization.midSentence(kind.title)) produced no geometry.")
                : refused.message)
            return
        }

        // Reuse the live preview when it's current (it already carries the
        // OCCT brep for analytic bodies — C4); else defer or compute off-main.
        if var preview = blendPreview,
           blendPreviewSourceRevision == source.meshRevision,
           (source.brep == nil || blendSelectionMatchesBRep(of: source)),
           preview.brep.map(OCCTKernel.isKnownValid) ?? (source.brep == nil),
           let shown = blendLastBuilt, shown.kind == kind, abs(shown.value - blendValue) < 1e-9 {
            if !blendPreviewJobs.isIdle {
                blendPreviewJobs.discardAll()
                blendPreviewSession.clearLatestRequest()
                blendLatestRequestSkippedValidation = false
                PreviewKernelGate.revoke()
                blendPreviewSession.deferCommitUntilIdle(currentInput)
                return
            }
            preview.meshRevision = 0 // assigned by the command
            performBlendCommit(kind: kind, value: blendValue, bodyID: bodyID, source: source, after: preview)
            return
        }

        if !blendPreviewJobs.isIdle, blendPreviewSession.latestRequestInput == currentInput {
            blendPreviewSession.deferCommitUntilIdle(currentInput)
            return
        }

        let inputs = blendInputs(kind, source: source)
        let value = blendValue
        blendPreviewJobs.discardAll()
        blendLatestRequestSkippedValidation = false
        clearApproximateBlendPreview(dropEdges: true)
        blendDragInBackground = false
        isDraggingBlendSize = false
        PreviewKernelGate.revoke()
        let token = blendPreviewSession.beginDetachedCommit()
        let dispatchedChangeCount = session.changeCount
        Task { [weak self] in
            let built = await Task.detached(priority: .userInitiated) {
                Self.buildBlendResult(inputs, revision: 0, privateCopy: true, cancelToken: token.occtToken)
            }.value
            guard let self, self.blendPreviewSession.finishDetachedCommit(token) else { return }
            guard case .pickingBlendEdges(let nowKind) = self.mode, nowKind == kind,
                  self.blendBodyID == bodyID,
                  abs(self.blendValue - value) < 1e-9,
                  self.blendSelectedEdges.map(\.midpoint) == edgeKey,
                  self.session.changeCount == dispatchedChangeCount,
                  let live = self.session.document.body(with: bodyID),
                  live.meshRevision == source.meshRevision else { return }
            if let after = built.body {
                self.performBlendCommit(kind: kind, value: value, bodyID: bodyID, source: live, after: after)
            } else {
                self.reportFailure(built.failure
                    ?? L("The \(Localization.midSentence(kind.title)) produced no geometry."))
            }
        }
    }

    /// Abandon a blend commit waiting for the kernel ("Cancel" on the card).
    func cancelBlendCommit() {
        abandonBlendCommit()
    }

    func abandonBlendCommit() {
        blendPreviewSession.abandonCommit()
    }

    func performBlendCommit(kind: BlendKind, value: Double, bodyID: BodyID,
                                    source: Body, after: Body) {
        let validatedAfter: Body
        switch validatedCommitBody(after) {
        case let .success(valid):
            validatedAfter = valid
        case let .failure(error):
            reportFailure(error.message)
            return
        }
        let replace = ReplaceBodyCommand(title: kind.title, before: source, after: validatedAfter)

        // Record a parametric node only for a feature-owned body (else geometry
        // only, like mirror — a seed/import body can't be replayed).
        if let owner = featureNode(owning: bodyID) {
            let bodyRef = BodyRef(producer: owner.id, bodyID: bodyID)
            let edgeRefs = mintedEdgeRefs(for: blendSelectedEdges, bodyRef: bodyRef, source: source)
            let node = FeatureNode(
                name: kind.title,
                kind: kind == .fillet
                    ? .fillet(body: bodyRef, edges: edgeRefs, radius: Expr(value: value))
                    : .chamfer(body: bodyRef, edges: edgeRefs, setback: Expr(value: value)),
                outputBodyIDs: [bodyID])
            session.perform(CompositeCommand(
                title: kind.title, commands: [replace, AppendFeatureCommand(node: node)]))
        } else {
            session.perform(replace)
        }
        resetBlendState()
        finishBlendWithNothingSelected()
        session.scheduleSave()
    }

    /// A finished blend leaves nothing selected, as the reference modeller
    /// does: selecting the whole body afterwards meant the next tap or
    /// Delete acted on a body the user never picked.
    func finishBlendWithNothingSelected() {
        selection.removeAll()
        mode = .idle
    }
}
