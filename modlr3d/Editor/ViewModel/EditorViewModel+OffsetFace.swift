//
//  EditorViewModel+OffsetFace.swift
//  modlr3d
//
//  Extracted from EditorViewModel.swift: Offset Face (spec §4.2).
//

import Foundation
import SwiftData
import Observation
import os
import simd
import Euclid
import ImageIO

extension EditorViewModel {
    /// The Offset Face tool on the face under `seedTriangle`, or nil when
    /// `body` has no B-rep (a mesh has no surfaces to offset) or nothing
    /// pickable is there. A flat face keeps its outline and plane, so the
    /// arrow stands at its centre and the bar's Extrude switch can take over;
    /// a curved face has no outline, so the arrow stands where it was tapped,
    /// along the outward normal there.
    func offsetFaceContext(body: Body, seedTriangle: Int) -> ToolContext? {
        guard OCCTKernel.useOCCTAsSourceOfTruth, let brep = body.brep,
              var target = OffsetFaceKit.target(in: body.render, seedTriangle: seedTriangle)
        else { return nil }
        // A round opens on its radius.
        if target.surface != .planar {
            target.blendRadius = OCCTKernel.blendRadius(
                brep, at: target.samplePoint, tolerance: OCCTKernel.matchTolerance(for: brep))
        }
        var context: ToolContext
        if target.surface == .planar,
           let face = FaceTopology.planarFace(in: body.render, seedTriangle: seedTriangle) {
            context = faceContext(body: body, face: face)
        } else {
            let transform = body.transform
            let normal = simd_normalize(transform.rotation.act(target.normal))
            let plane = SketchPlane.readable(origin: transform.applying(to: target.samplePoint),
                                             normal: normal)
            context = ToolContext(
                profile: Profile(loop: [], kind: .polygonal, sourceEntityIDs: []),
                holes: [], plane: plane, sketchID: nil, sourceBody: body.id,
                faceTriangles: target.triangles, curvedRegion: true, kind: .extrude(distance: 0))
        }
        context.offsetTargets = [target]
        context.offsetDistanceType = target.defaultDistanceType
        context.blendFeature = blendFeature(of: body, triangles: target.triangles)
        if target.blendRadius != nil,
           let axis = OCCTKernel.blendAxis(brep, at: target.samplePoint,
                                           tolerance: OCCTKernel.matchTolerance(for: brep)) {
            context.roundAxis = [axis.start, axis.end]
        }
        return context
    }

    /// The fillet or chamfer feature that made the face covering `triangles`
    /// of `body`, if one did.
    func blendFeature(of body: Body, triangles: [Int]) -> (id: FeatureID, kind: BlendKind)? {
        guard let id = blendFeatureID(of: body, triangles: triangles),
              let node = session.document.features.node(id) else { return nil }
        switch node.kind {
        case .fillet: return (id, .fillet)
        case .chamfer: return (id, .chamfer)
        default: return nil
        }
    }

    /// The fillet or chamfer of `body` that made the face made of
    /// `triangles`: by the face's kernel name first (the blend that minted
    /// it, confirmed along its edge's line — it finds a round that meets a
    /// chamfer), by the distance test for an unnamed face.
    func blendFeatureID(of body: Body, triangles: [Int]) -> FeatureID? {
        let graph = session.document.features
        let mesh = body.render
        var points: [SIMD3<Double>] = []
        points.reserveCapacity(triangles.count * 3)
        for t in triangles where t < mesh.triangleCount {
            for k in 0..<3 { points.append(SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3 + k])])) }
        }
        if let name = mintElementName(body: body, triangle: triangles.first),
           let id = graph.blendFeature(forBody: body.id, named: name, facePoints: points) {
            return id
        }
        return graph.blendFeature(forBody: body.id, facePoints: points)
    }

    /// The bar's Edit Fillet / Edit Chamfer: leave Offset Face for the blend
    /// feature that made the face, with its edges and size.
    func editPickedFaceBlend() {
        guard !isComputingFaceCommit else { return }
        guard let id = toolContext?.blendFeature?.id else { return }
        _ = beginBlendEdit(id)
    }

    /// An additive tap (Shift, or the multi-select chip) while Offset Face is
    /// armed: another face of the same body joins the offset, or a face
    /// already in it leaves (the last one stays). False when the tap is not
    /// that, so it selects bodies as before.
    func toggleOffsetFace(hit: PickHit) -> Bool {
        guard case .faceSelected(let bodyID) = mode, var context = toolContext,
              context.isOffsetFace else { return false }
        guard !isComputingFaceCommit else { return true }
        guard hit.bodyID == bodyID,
              let body = session.document.body(with: bodyID),
              let target = OffsetFaceKit.target(in: body.render, seedTriangle: hit.triangleIndex)
        else { return false }
        let picked = Set(target.triangles)
        if let index = context.offsetTargets.firstIndex(where: { Set($0.triangles) == picked }) {
            guard context.offsetTargets.count > 1 else { return true }
            context.offsetTargets.remove(at: index)
            // The arrow stands on the first face: when that one leaves, move
            // the arrow (plane, normal, outline) onto the new first face.
            if index == 0, let seed = context.offsetTargets[0].triangles.first,
               var fresh = offsetFaceContext(body: body, seedTriangle: seed) {
                fresh.offsetTargets = context.offsetTargets
                fresh.kind = context.kind
                fresh.offsetDistanceType = context.offsetDistanceType
                fresh.previewRevision = context.previewRevision
                fresh.preview = context.preview
                context = fresh
            }
        } else {
            context.offsetTargets.append(target)
        }
        // The first face keeps the arrow; the highlight covers them all.
        context.faceTriangles = context.offsetTargets.flatMap(\.triangles)
        if !context.offsetDistanceTypes.contains(context.offsetDistanceType) {
            context.offsetDistanceType = .offset
        }
        clearApproximateFacePreview(dropLoop: true)
        rebuildToolPreview(&context)
        toolContext = context
        return true
    }

    /// The bar's Extrude ⇄ Offset Face switch. Extrude needs one flat face
    /// (it builds that face's prism); Offset Face needs a B-rep body.
    func setFaceExtrudes(_ extrudes: Bool) {
        guard !isComputingFaceCommit else { return }
        guard var context = toolContext, !context.offsetTargets.isEmpty,
              context.faceExtrudes != extrudes else { return }
        if extrudes, context.curvedRegion || context.offsetTargets.count > 1 {
            showNotice(L("Only a single flat face can be extruded."))
            return
        }
        resetExtrudeEntryClaim()
        context.faceExtrudes = extrudes
        context.preview = nil
        offsetFaceRefusal = nil
        clearApproximateFacePreview(dropLoop: true)
        rebuildToolPreview(&context)
        toolContext = context
    }

    func setOffsetDistanceType(_ type: OffsetFaceKit.DistanceType) {
        guard !isComputingFaceCommit else { return }
        guard var context = toolContext, context.offsetDistanceType != type,
              context.offsetDistanceTypes.contains(type) else { return }
        let reblended = context.reblendsFace
        context.offsetDistanceType = type
        // On a round, Offset moves the surface while Radius / Diameter re-make
        // the round: the same arrow distance means another shape, so start
        // the new reading from the face as it is.
        if context.reblendsFace != reblended {
            context.kind = .extrude(distance: 0)
            context.preview = nil
            offsetFaceRefusal = nil
            clearApproximateFacePreview(dropLoop: true)
            rebuildToolPreview(&context)
        }
        toolContext = context
    }

    /// Offset by the number typed for the current distance type. False when
    /// that number cannot be reached (a radius of zero, a negative total).
    @discardableResult
    func setOffsetFaceDisplayValue(_ value: Double) -> Bool {
        guard let context = toolContext, context.isOffsetFace else { return false }
        offsetFaceValueTyped = true
        defer { offsetFaceValueTyped = false }
        guard context.offsetTargets.count == 1, context.offsetDistanceType != .offset else {
            setExtrudeDistance(value)
            return true
        }
        let scale = max(sourceScale(context), 1e-6)
        guard let offset = OffsetFaceKit.offset(
            for: value / scale, type: context.offsetDistanceType,
            target: context.offsetTargets[0]) else { return false }
        setExtrudeDistance(offset * scale)
        return true
    }

    /// The source body with its picked faces offset by `distance` (world
    /// millimetres, along the outward normal) — the one kernel call the
    /// preview and the commit share, and the one replay makes
    /// (`FeatureGraph.evalOffsetFace`), in body-local space. `forCommit`
    /// selects the commit kernel deadline and failure capture while leaving
    /// `euclid` lazy (`nil`).
    func offsetFaceResult(_ context: ToolContext, distance: Double, id: BodyID,
                                  revision: UInt64, forCommit: Bool)
        -> Result<Body, OCCTOpError> {
        offsetFaceInputs(context, distance: distance).flatMap {
            Self.buildFacePreview($0, id: id, revision: revision, forCommit: forCommit)
        }
    }

    /// Offset Face's kernel inputs for `distance`, taken on the main actor.
    /// A preview frame gets a short leash in `buildFacePreview`, the commit
    /// 10 s (not the constructive 30 s) so a hopeless offset is refused with
    /// "exceeded the kernel deadline" before the app looks hung.
    func offsetFaceInputs(_ context: ToolContext, distance: Double,
                                  skipValidation: Bool = false)
        -> Result<FacePreviewInputs, OCCTOpError> {
        guard let sourceID = context.sourceBody,
              let source = session.document.body(with: sourceID),
              source.brep != nil else {
            return .failure(.kernelRefused(L("this body is a mesh, with no surfaces to offset")))
        }
        let local = distance / max(source.transform.scale, 1e-6)
        let points = context.offsetTargets.map(\.samplePoint)
        let op: FacePreviewInputs.Op
        if context.reblendsFace,
           let radius = OffsetFaceKit.blendRadius(for: local, target: context.offsetTargets[0]) {
            guard radius > 1e-6 else {
                return .failure(.kernelRefused(L("The blend radius must have a positive value")))
            }
            op = .reblend(points: points, radius: radius)
        } else {
            // One flat face: its outline, for the checked offset.
            let flat = context.offsetTargets.count == 1 && !context.curvedRegion
                ? context.faceTriangles.first.flatMap {
                    FaceTopology.planarFace(in: source.render, seedTriangle: $0)
                }
                : nil
            op = .offset(points: points, local: local, flat: flat)
        }
        return .success(FacePreviewInputs(source: source, distance: distance,
                                          isOffsetFace: true, op: op,
                                          skipValidation: skipValidation))
    }

    /// Commit Offset Face: replace the body with the offset solid and, on a
    /// feature-owned body whose picked faces all have a signature, record an
    /// `.offsetFace` node so it replays after an upstream edit.
    func commitOffsetFace(_ context: ToolContext, distance: Double) {
        guard abs(distance) > 1e-4,
              let sourceID = context.sourceBody,
              let source = session.document.body(with: sourceID) else {
            cancelTool()
            return
        }
        // Refuse up front an offset the body's history could not record.
        guard offsetFaceCommitPlan(context, source: source) != nil else { return }
        // The preview already refused exactly this: say so, no second run.
        if let refused = context.offsetFaceRefused,
           abs(refused.distance - distance) < 1e-9,
           refused.sourceRevision == source.meshRevision {
            reportFailure(L("The face could not be offset: \(refused.message)."))
            return
        }
        // The preview the arrow shows is this very result: keep it. Only the
        // kernel call is expensive, and it already ran.
        if let built = reusableOffsetFacePreview(context, source: source, distance: distance) {
            // An older preview job still on the kernel: the document must not
            // change under it, and nothing waits for it. Show the card, stop
            // anything new and finish from here once the queue is idle.
            if !facePreviewJobs.isIdle {
                facePreviewJobs.discardAll()
                facePreviewSession.clearLatestRequest()
                faceLatestRequestSkippedValidation = false
                PreviewKernelGate.revoke()
                facePreviewSession.deferCommitUntilIdle(distance)
                return
            }
            performOffsetFaceCommit(context, distance: distance, source: source, after: built)
            return
        }
        let inputs: FacePreviewInputs
        switch offsetFaceInputs(context, distance: distance) {
        case let .success(value):
            inputs = value
        case let .failure(error):
            reportFailure(L("The face could not be offset: \(error.message)."))
            return
        }
        // A background job for exactly this distance is outstanding: wait
        // for it (the overlay shows) and commit from its result.
        if !facePreviewJobs.isIdle,
           let latest = facePreviewSession.latestRequestInput, abs(latest - distance) < 1e-9 {
            facePreviewSession.deferCommitUntilIdle(distance)
            return
        }
        // Otherwise the kernel runs off the main actor, behind any preview
        // job still holding the gate: nothing here waits for it.
        facePreviewJobs.discardAll()
        faceLatestRequestSkippedValidation = false
        isDraggingFace = false
        PreviewKernelGate.revoke()
        let token = facePreviewSession.beginDetachedCommit()
        let dispatchedChangeCount = session.changeCount
        let id = source.id
        Task { [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) {
                Self.buildFacePreview(inputs, id: id, revision: 0, forCommit: true,
                                      privateCopy: true, cancelToken: token.occtToken)
            }.value
            guard let self, self.facePreviewSession.finishDetachedCommit(token) else { return }
            // The tool, its value and the document must be what they were.
            guard let current = self.toolContext, current.isOffsetFace,
                  current.sourceBody == context.sourceBody,
                  case .extrude(let now) = current.kind, abs(now - distance) < 1e-9,
                  self.session.changeCount == dispatchedChangeCount,
                  let live = self.session.document.body(with: id),
                  live.meshRevision == source.meshRevision else { return }
            switch outcome {
            case let .success(after):
                self.performOffsetFaceCommit(current, distance: distance, source: live, after: after)
            case let .failure(error):
                // The tool stays armed so the distance can be changed.
                self.reportFailure(L("The face could not be offset: \(error.message)."))
            }
        }
    }

    /// Abandon a commit waiting for the kernel ("Cancel" on the card, or the
    /// tool closing): its result is dropped and the tool stays as it is.
    func cancelFaceCommit() {
        abandonFaceCommit()
    }

    func abandonFaceCommit() {
        facePreviewSession.abandonCommit()
    }

    /// The face preview as the commit's body, when it is exactly what a fresh
    /// build would give: a kernel result for this distance, built from this
    /// source. Same B-rep and render mesh, under the source's id and name, with
    /// the revision a commit build has.
    func reusableBRepBody(from context: ToolContext, source: Body,
                                  distance: Double, usePreviewTransform: Bool = false) -> Body? {
        guard context.previewReplacesSource,
              let built = context.lastBuiltDistance, abs(built - distance) < 1e-9,
              context.previewSourceRevision == source.meshRevision,
              let preview = context.preview, let brep = preview.brep,
              OCCTKernel.isKnownValid(brep) else { return nil }
        var body = Body(id: source.id, name: source.name,
                        transform: usePreviewTransform ? preview.transform : source.transform,
                        primitive: nil, render: preview.render, revision: 0)
        body.edges = preview.edges
        body.brep = brep
        body.euclid = nil
        return body
    }

    func reusableOffsetFacePreview(_ context: ToolContext, source: Body,
                                           distance: Double) -> Body? {
        guard context.isPendingValid, !context.extrudesFacePrism else { return nil }
        return reusableBRepBody(from: context, source: source, distance: distance)
    }

    /// Where the offset is recorded, or nil (after saying why) when a body
    /// with a history cannot record it.
    func offsetFaceCommitPlan(_ context: ToolContext, source: Body)
        -> (owner: FeatureNode?, refs: [FaceRef]?)? {
        // A feature-owned body is rebuilt from its history on every upstream
        // edit, undo or reload: an offset that cannot be recorded there would
        // vanish at the next rebuild. Only flat and cylindrical faces have a
        // `FaceSignature` to record, so refuse the others up front.
        let owner = featureNode(owning: source.id)
        let refs = owner.flatMap { offsetFaceRefs(context, source: source, creator: $0.id) }
        if owner != nil, refs == nil {
            reportFailure(context.blendFeature?.kind == .fillet
                ? L("This round can't be recorded in the history, so the change would be lost at the next rebuild. Use Edit Fillet to change its radius.")
                : L("Only flat and cylindrical faces can be offset on a body with a history: this face could not be recorded, so the offset would be lost at the next rebuild."))
            return nil
        }
        return (owner, refs)
    }

    func performOffsetFaceCommit(_ context: ToolContext, distance: Double,
                                         source: Body, after: Body) {
        guard let (owner, refs) = offsetFaceCommitPlan(context, source: source) else { return }
        let validatedAfter: Body
        switch validatedCommitBody(after) {
        case let .success(valid):
            validatedAfter = valid
        case let .failure(error):
            reportFailure(L("The face could not be offset: \(error.message)."))
            return
        }
        let sourceID = source.id
        let title = L("Offset Face")
        let replace = ReplaceBodyCommand(title: title, before: source, after: validatedAfter)
        let local = distance / max(source.transform.scale, 1e-6)
        if let owner, let refs {
            let bodyRef = BodyRef(producer: owner.id, bodyID: sourceID)
            let kind: FeatureKind
            if context.reblendsFace,
               let radius = OffsetFaceKit.blendRadius(for: local, target: context.offsetTargets[0]) {
                kind = .blendRadius(body: bodyRef, faces: refs, radius: Expr(value: radius))
            } else {
                kind = .offsetFace(body: bodyRef, faces: refs, distance: Expr(value: local))
            }
            let node = FeatureNode(name: title, kind: kind, outputBodyIDs: [sourceID])
            session.perform(CompositeCommand(
                title: title, commands: [replace, AppendFeatureCommand(node: node)]))
        } else {
            session.perform(replace)
        }
        toolContext = nil
        deselectAfterModification()
        session.scheduleSave()
    }

    /// One `FaceRef` per picked face, or nil when one of them is a surface a
    /// `FaceSignature` cannot describe (a cone, a sphere, a blend): that
    /// offset is kept, but not as a feature that could replay wrongly.
    func offsetFaceRefs(_ context: ToolContext, source: Body,
                                creator: FeatureID) -> [FaceRef]? {
        var refs: [FaceRef] = []
        for target in context.offsetTargets {
            guard let signature = target.signature else { return nil }
            refs.append(FaceRef(
                body: BodyRef(producer: creator, bodyID: source.id), creator: creator,
                role: .derived(index: 0), signature: signature,
                elementName: mintElementName(body: source, triangle: target.triangles.first)))
        }
        return refs.isEmpty ? nil : refs
    }

    /// Command Search ▸ Offset Face. A selected face switches to it (from
    /// the bar's Extrude, or from a pull opened some other way). With no face
    /// selected there is nothing to arm: a tap on a face opens Offset Face,
    /// so the notice says that.
    func beginOffsetFace() -> Bool {
        if case .faceSelected(let bodyID) = mode, let context = toolContext {
            if !context.offsetTargets.isEmpty {
                setFaceExtrudes(false)
                return true
            }
            guard let body = session.document.body(with: bodyID),
                  let seed = context.faceTriangles.first else { return false }
            guard let offset = offsetFaceContext(body: body, seedTriangle: seed) else {
                showNotice(body.brep == nil || !OCCTKernel.useOCCTAsSourceOfTruth
                    ? L("This body is a mesh: it has no surfaces to offset.")
                    : L("This face can't be offset."))
                return false
            }
            toolContext = offset
            return true
        }
        // Nothing to arm without a face: say how to get one, and report that
        // the command did not run (Command Search, the agent bridge).
        if !session.document.bodies.isEmpty {
            showNotice(L("Tap a face to offset it."))
        }
        return false
    }

    func commitRevolve(_ context: ToolContext, angle: Double, elevation: Double) {
        // Signed: a negative angle turns the other way.
        guard abs(angle) > 1e-6, let preview = context.preview,
              let plan = revolvePlan(for: context) else {
            cancelTool()
            return
        }
        // The revolved solid has no push/pull direction: no subtract sample;
        // overlapping bodies merge by union, otherwise it's a new body. The
        // scan for them takes the light mesh: the exact solid's display
        // triangles (tens of thousands on a round section) would hold the
        // main actor for seconds.
        commitToolResult(
            preview: preview,
            mergeTool: ApproximateRevolve.euclidMesh(plan, angleDegrees: angle, elevation: elevation),
            sample: nil,
            title: L("Revolve"),
            context: context
        )
    }

    /// Shared commit tail: honor the Boolean badge override, or scan candidate
    /// bodies for an automatic boolean (inside `sample` → subtract,
    /// overlapping → union), else add a new stand-alone body from the preview.
    func commitToolResult(
        preview: Body,
        mergeTool: Euclid.Mesh,
        sample: Vector?,
        title: String,
        context: ToolContext,
        presetTouched: [(target: Body, worldTarget: Euclid.Mesh, pushesIn: Bool)]? = nil,
        kernelIntersectScan: Bool = true
    ) {
        // A commit whose replay is still queued or in flight owns the tool
        // until its `then` lands; a second commit meanwhile is ignored.
        guard !(toolCommitOutstanding && session.isRebuildPending) else { return }
        if context.booleanOverride == .newBody {
            addStandaloneToolBody(preview: preview, title: title, context: context)
            return
        }
        // Intersect asks the kernel, in the background, which body the tool
        // really meets; the scan below would run a mesh intersection per
        // body on the main actor.
        if presetTouched == nil, kernelIntersectScan, context.booleanOverride == .intersect,
           beginIntersectScan(preview: preview, mergeTool: mergeTool, sample: sample,
                              title: title, context: context) {
            return
        }

        // Scan: which bodies does the tool touch, and does it push into any?
        // "Touch" requires REAL overlap volume — a body merely flush against
        // the tool (shared wall) intersects into zero-volume slivers and must
        // stay untouched, or extrudes would grab adjacent bodies.
        //
        // An EXPLICIT Union is the exception: a boss sketched on a face and
        // extruded away from it touches the body only along that face — zero
        // overlap volume — and "Union" is the user saying "join it anyway".
        // Found building a part by touch (2026-09-04):
        // the stepped tower extruded off the base's face with Result = Union
        // came back as a SECOND body. The flush contact leaves zero-volume
        // sliver polygons in the intersection (the very signal Auto had to
        // stop trusting), so an explicit union accepts contact as touching.
        // AABB gate before any CSG: bodies nowhere near the tool cost
        // nothing. Inflated a hair so flush contact (explicit Union) passes.
        let toolBounds = mergeTool.bounds
        let gate = Euclid.Bounds(
            min: toolBounds.min - Vector(1e-3, 1e-3, 1e-3),
            max: toolBounds.max + Vector(1e-3, 1e-3, 1e-3))
        var touched: [(target: Body, worldTarget: Euclid.Mesh, pushesIn: Bool)] = presetTouched ?? []
        for target in presetTouched == nil ? booleanCandidates(for: context) : [] {
            guard context.sourceBody == target.id
                    || gate.intersects(Self.worldBounds(of: target)) else { continue }
            let worldTarget = target.euclidMesh().transformed(by: target.transform.euclid)
            let pushesIn = sample.map { worldTarget.intersects($0) } ?? false
            let overlap = worldTarget.intersection(mergeTool)
            let touches = pushesIn
                || context.sourceBody == target.id
                || KernelOps.volume(of: overlap) > 1e-4
                || (context.booleanOverride == .union && !overlap.polygons.isEmpty)
            if touches {
                touched.append((target, worldTarget, pushesIn))
            }
        }

        // An explicit boolean aimed at a heavy mesh gets told why nothing
        // happened, instead of a silent stand-alone body or a stall.
        if touched.isEmpty, context.booleanOverride != .auto,
           let heavy = BooleanCandidacy.heavyBodies(in: session.document.bodies)
               .first(where: { gate.intersects(Self.worldBounds(of: $0)) }) {
            errorMessage = BooleanCandidacy.refusalMessage(for: heavy)
            return
        }

        let kind: BooleanKind
        switch context.booleanOverride {
        case .auto:
            guard !touched.isEmpty else {
                addStandaloneToolBody(preview: preview, title: title, context: context)
                return
            }
            kind = touched.contains { $0.pushesIn } ? .subtract : .union
        case .union:
            guard !touched.isEmpty else {
                // Spec §4.1: a Union touching no body stays a separate body.
                addStandaloneToolBody(preview: preview, title: title, context: context)
                return
            }
            kind = .union
        case .subtract, .intersect:
            guard !touched.isEmpty else {
                // Keep the tool active so the user can adjust and retry.
                errorMessage = L("The \(Localization.midSentence(LKey(context.booleanOverride.rawValue))) result is empty — the tool doesn't touch any body.")
                return
            }
            kind = context.booleanOverride == .subtract ? .subtract : .intersect
        case .newBody:
            return // handled above
        }

        // Cut scope (spec §4.1): a subtract applies to EVERY intersected
        // body; union/intersect keep the first touched target.
        let targets = kind == .subtract ? touched : [touched[0]]
        let hides = consumedSketchHideCommands(context)
        /// False once the tool this commit came from is gone: the commit
        /// still lands, but no message, mode or selection change follows.
        var ui = true
        func refuse(_ message: String) { if ui { errorMessage = message } }

        // Phase D: a SINGLE feature-owned target replays through the graph, so
        // the committed body is the evaluator's result — an OCCT B-rep with
        // analytic holes, STEP export and fast blends — not the Euclid mesh the
        // preview was drawn from. Found live 2026-09-03: a touch-committed cut
        // left the body mesh-only (a 25 mm hole came out a 48-gon, 0.29 %
        // small) while the same node over the agent bridge stayed exact,
        // because the node was appended here but never evaluated. The mesh
        // result below stays the fallback when the replay reports an error,
        // and the path for multi-body cuts and non-feature targets, which the
        // evaluators can't replay.
        if targets.count == 1,
           let targetOwner = featureNode(owning: targets[0].target.id),
           let node = toolFeatureNode(
               context: context,
               boolean: BooleanIntent(
                   op: kind.featureOp,
                   resolvedTargets: [BodyRef(
                       producer: targetOwner.id, bodyID: targets[0].target.id)]),
               outputBodyIDs: [targets[0].target.id]) {
            toolCommitOutstanding = true
            let generation = toolGeneration
            // Everything that reads the replay's result runs once it lands.
            session.recordAndRebuild([node], extra: hides, title: title) { [weak self] in
                guard let self else { return }
                self.toolCommitOutstanding = false
                ui = generation == self.toolGeneration
                if self.session.lastEvalErrors[node.id] == nil {
                    if self.replayIsSound(targets[0]) {
                        self.finishToolCommitIfCurrent(ui)
                        return
                    }
                    self.session.undo()
                    refuse(MeshSeamKit.refusalMessage(for: targets[0].target.name))
                    return // the tool stays up
                }
                self.session.undo()
                meshFallback()
            }
            return
        }
        meshFallback()

        func buildReplacements() -> [ReplaceBodyCommand]? {
            var replacements: [ReplaceBodyCommand] = []
            for entry in targets {
                // Re-fetch live before-state: an async replay + undo may have
                // run since `targets` was captured, so `entry.target` could
                // hold a stale meshRevision.
                guard let live = session.document.body(with: entry.target.id) else { return nil }
                let worldTarget = live.meshRevision == entry.target.meshRevision
                    ? entry.worldTarget
                    : live.euclidMesh().transformed(by: live.transform.euclid)
                // Every kind, not just a cut: a union through the mesh below
                // drops an analytic target (an imported part) to facets for good.
                if case .extrude(let distance) = context.kind {
                    switch ExtrudeCutKit.cut(
                        live, outer: context.profile, holes: context.holes,
                        extras: context.extraProfiles.map { (profile: $0.profile, holes: $0.holes) },
                        plane: context.plane, distance: distance, symmetric: context.symmetric,
                        kind: kind
                    ) {
                    case .cut(let after):
                        replacements.append(ReplaceBodyCommand(title: title, before: live, after: after))
                        continue
                    case .failed(let message):
                        refuse(message)
                        return nil // the tool stays up
                    case .declined:
                        break // a mesh body: cut as a mesh, below
                    }
                }
                let merged: Euclid.Mesh
                switch kind {
                case .union:
                    merged = worldTarget.union(mergeTool).makeWatertight()
                case .subtract:
                    merged = worldTarget.subtracting(mergeTool).makeWatertight()
                case .intersect:
                    merged = worldTarget.intersection(mergeTool).makeWatertight()
                }
                guard !merged.polygons.isEmpty else {
                    refuse(kind == .intersect
                        ? L("The intersection is empty — the bodies don't overlap.")
                        : L("The cut removed the entire body."))
                    if ui { cancelTool() }
                    return nil
                }
                guard !MeshSeamKit.boolean(merged, opened: worldTarget) else {
                    refuse(MeshSeamKit.refusalMessage(for: live.name))
                    return nil // the tool stays up
                }

                // Preserve the pivot; rotation/scale bake into the mesh.
                let pivot = live.transform.translation
                var transform = Transform3D.identity
                transform.translation = pivot
                let localMesh = merged.translated(by: Vector(-pivot.x, -pivot.y, -pivot.z))
                let after = Body(
                    id: live.id,
                    name: live.name,
                    transform: transform,
                    primitive: nil,
                    euclidMesh: localMesh,
                    revision: 0 // assigned by the command
                )
                replacements.append(ReplaceBodyCommand(title: title, before: live, after: after))
            }
            return replacements
        }

        // The mesh path: the fallback when the replay reports an error, and
        // the path for multi-body cuts and non-feature targets.
        func meshFallback() {
            // Work every target out before changing any: a refused cut changes
            // nothing and leaves the tool up.
            guard let replacements = buildReplacements() else { return }

            // A cut through several bodies: one history step for each body that
            // has history, or the next rebuild would bring the uncut body back.
            // Bodies without history are replaced in the same undo step.
            if targets.count > 1 {
                var nodes: [FeatureNode] = []
                var unowned: [DocumentCommand] = []
                for (entry, replacement) in zip(targets, replacements) {
                    if let owner = featureNode(owning: entry.target.id),
                       let node = toolFeatureNode(
                           context: context,
                           boolean: BooleanIntent(
                               op: kind.featureOp,
                               resolvedTargets: [BodyRef(producer: owner.id, bodyID: entry.target.id)]),
                           outputBodyIDs: [entry.target.id]) {
                        nodes.append(node)
                    } else {
                        unowned.append(replacement)
                    }
                }
                if !nodes.isEmpty {
                    toolCommitOutstanding = true
                    let generation = toolGeneration
                    session.recordAndRebuild(nodes, extra: unowned + hides, title: title) { [weak self] in
                        guard let self else { return }
                        self.toolCommitOutstanding = false
                        ui = generation == self.toolGeneration
                        let replayed = nodes.allSatisfy { self.session.lastEvalErrors[$0.id] == nil }
                        if replayed, targets.allSatisfy(self.replayIsSound) {
                            self.finishToolCommitIfCurrent(ui)
                            return
                        }
                        self.session.undo()
                        if let freshReplacements = buildReplacements() {
                            meshCommit(freshReplacements)
                        }
                    }
                    return
                }
            }
            meshCommit(replacements)
        }

        func meshCommit(_ replacements: [ReplaceBodyCommand]) {
            var commands: [DocumentCommand] = replacements
            // Spec §11: sketches auto-hide once a tool consumes
            // them into a body, in the same undo step.
            commands.append(contentsOf: hides)
            // Record the tool's feature node with the resolved boolean intent even
            // on this mesh path (as before the replay above existed), but only for
            // a SINGLE feature-owned target — the evaluators apply one boolean
            // into one target, so a multi-body cut or a non-feature target
            // couldn't be faithfully replayed.
            if targets.count == 1,
               let targetOwner = featureNode(owning: targets[0].target.id),
               let node = toolFeatureNode(
                   context: context,
                   boolean: BooleanIntent(
                       op: kind.featureOp,
                       resolvedTargets: [BodyRef(
                           producer: targetOwner.id, bodyID: targets[0].target.id)]),
                   outputBodyIDs: [targets[0].target.id]) {
                commands.append(AppendFeatureCommand(node: node))
            }
            if commands.count == 1 {
                session.perform(commands[0])
            } else {
                // Multi-body cut is one undo step.
                session.perform(CompositeCommand(title: title, commands: commands))
            }
            finishToolCommitIfCurrent(ui)
        }
    }

    /// An Extrude Intersect's scan, off the main actor: the first body near
    /// the tool whose kernel intersection with it is not empty, then the
    /// usual commit with that body (none near: the usual "empty" refusal).
    /// A body the kernel declines (an empty or multi-solid result, a failure)
    /// goes to the mesh scan, which tells those apart. False when the kernel
    /// cannot answer at all (a mesh-only body near the tool, no OCCT).
    func beginIntersectScan(preview: Body, mergeTool: Euclid.Mesh, sample: Vector?,
                                    title: String, context: ToolContext) -> Bool {
        guard OCCTKernel.useOCCTAsSourceOfTruth,
              case .extrude(let distance) = context.kind, abs(distance) > 1e-4 else { return false }
        let toolBounds = mergeTool.bounds
        let gate = Euclid.Bounds(
            min: toolBounds.min - Vector(1e-3, 1e-3, 1e-3),
            max: toolBounds.max + Vector(1e-3, 1e-3, 1e-3))
        let candidates = booleanCandidates(for: context).filter {
            context.sourceBody == $0.id || gate.intersects(Self.worldBounds(of: $0))
        }
        guard candidates.allSatisfy({ $0.brep != nil }) else { return false }
        let outer = context.profile, holes = context.holes, plane = context.plane
        let extras = context.extraProfiles.map { (profile: $0.profile, holes: $0.holes) }
        let symmetric = context.symmetric
        let token = facePreviewSession.beginDetachedCommit()
        let dispatchedChangeCount = session.changeCount
        Task { [weak self] in
            // `.none`: bodies near the tool, but the kernel built none.
            let scan: BodyID?? = await Task.detached(priority: .userInitiated) {
                OCCTKernel.withCancelToken(token.occtToken) { () -> BodyID?? in
                    for target in candidates {
                        if case .cut = ExtrudeCutKit.cut(
                            target, outer: outer, holes: holes, extras: extras, plane: plane,
                            distance: distance, symmetric: symmetric, kind: .intersect) {
                            return .some(target.id)
                        }
                    }
                    // Bodies near the tool, none built: let the mesh scan
                    // say whether they miss it or the kernel gave up.
                    return candidates.isEmpty ? .some(nil) : .none
                }
            }.value
            guard let self, self.facePreviewSession.finishDetachedCommit(token) else { return }
            guard let current = self.toolContext, current.instance == context.instance,
                  current.booleanOverride == .intersect, current.symmetric == symmetric,
                  case .extrude(let now) = current.kind, abs(now - distance) < 1e-9,
                  self.session.changeCount == dispatchedChangeCount else { return }
            guard let found = scan else {
                self.commitToolResult(preview: preview, mergeTool: mergeTool, sample: sample,
                                      title: title, context: current, kernelIntersectScan: false)
                return
            }
            var touched: [(target: Body, worldTarget: Euclid.Mesh, pushesIn: Bool)] = []
            if let hit = found, let live = self.session.document.body(with: hit) {
                touched = [(live, live.euclidMesh().transformed(by: live.transform.euclid), false)]
            }
            self.commitToolResult(preview: preview, mergeTool: mergeTool, sample: sample,
                                  title: title, context: current, presetTouched: touched)
        }
        return true
    }

    /// A replayed cut left its body whole: a solid, or a mesh that wasn't
    /// torn open (the evaluator's fallback when OCCT declines).
    func replayIsSound(
        _ entry: (target: Body, worldTarget: Euclid.Mesh, pushesIn: Bool)
    ) -> Bool {
        guard let after = session.document.body(with: entry.target.id) else { return true }
        if after.brep != nil { return true }
        return !MeshSeamKit.boolean(
            after.euclidMesh().transformed(by: after.transform.euclid), opened: entry.worldTarget)
    }

    /// `finishToolCommit` when the commit's tool is still the one up;
    /// otherwise only the save it owes.
    func finishToolCommitIfCurrent(_ current: Bool) {
        if current { finishToolCommit() } else { session.scheduleSave() }
    }

    func finishToolCommit() {
        toolContext = nil
        deselectAfterModification()
        session.scheduleSave()
    }

    /// A finished transformation or modification leaves nothing selected
    /// (2026-12-04): the tap outside that ends it also clears, instead of
    /// handing back the whole body for another tap to drop.
    func deselectAfterModification() {
        selection = []
        mode = .idle
    }

    /// A tool closed by its Cancel leaves nothing selected (2026-12-16), like
    /// a finished modification: handing back the whole body only made the
    /// person tap again to drop it. Only for the user-facing Cancel that
    /// closes a tool — the internal `reset…State` helpers never touch
    /// `selection` (gotcha 7), and sub-step cancels stay in the tool.
    func finishToolCancel() {
        toolContext = nil
        faceMoveActive = false
        faceScaleActive = false
        faceRotateActive = false
        selectedImageID = nil
        deselectAfterModification()
    }

    /// New stand-alone body from the preview, pivot at the profile centroid.
    func addStandaloneToolBody(preview: Body, title: String, context: ToolContext) {
        let bodyID = BodyID()
        let hides = consumedSketchHideCommands(context)
        /// False once the tool this commit came from is gone (see
        /// `commitToolResult`).
        var ui = true
        // A new stand-alone tool body is a `.newBody` history node; replaying
        // it makes the body the evaluator's B-rep (see `commitToolResult`).
        // The preview mesh below is the fallback when the replay errors.
        if let node = toolFeatureNode(
            context: context,
            boolean: BooleanIntent(op: .newBody, resolvedTargets: []),
            outputBodyIDs: [bodyID]) {
            toolCommitOutstanding = true
            let generation = toolGeneration
            session.recordAndRebuild([node], extra: hides, title: title) { [weak self] in
                guard let self else { return }
                self.toolCommitOutstanding = false
                ui = generation == self.toolGeneration
                if self.session.lastEvalErrors[node.id] == nil,
                   self.session.document.bodies.contains(where: { $0.id == bodyID }) {
                    self.finishToolCommitIfCurrent(ui)
                    return
                }
                self.session.undo()
                meshCommit()
            }
            return
        }
        meshCommit()

        // The preview mesh, when the replay errored. Made only here: turning
        // an exact preview's display triangles into a mesh can take seconds.
        func meshCommit() {
            let centroidWorld = context.plane.toWorld(context.profile.centroid)
            var transform = Transform3D.identity
            transform.translation = centroidWorld
            let localMesh = preview.euclidMesh().translated(
                by: Vector(-centroidWorld.x, -centroidWorld.y, -centroidWorld.z)
            )

            let name = session.document.uniqueBodyName(base: title)
            let body = Body(
                id: bodyID,
                name: name,
                transform: transform,
                primitive: nil,
                euclidMesh: localMesh,
                revision: preview.meshRevision
            )
            var commands: [DocumentCommand] = [AddBodyCommand(body: body, title: title)]
            commands.append(contentsOf: hides)
            if let node = toolFeatureNode(
                context: context,
                boolean: BooleanIntent(op: .newBody, resolvedTargets: []),
                outputBodyIDs: [bodyID]) {
                commands.append(AppendFeatureCommand(node: node))
            }
            if commands.count == 1 {
                session.perform(commands[0])
            } else {
                session.perform(CompositeCommand(title: title, commands: commands))
            }
            finishToolCommitIfCurrent(ui)
        }
    }

    /// Hide-the-consumed-sketch commands for a committing tool
    /// (spec §11): every sketch that fed the new body — the profile's
    /// sketch, each loft section's, and any sweep-spine sketch — auto-hides
    /// in the same undo step. Face pulls have no sketch, and already-hidden
    /// sketches need no command.
    func consumedSketchHideCommands(_ context: ToolContext) -> [DocumentCommand] {
        var ids: [SketchID] = []
        // The profile's sketch hides only when this tool used up all of it.
        // A sketch with other regions left (overlapping or touching shapes,
        // one region extruded) stays visible so those regions can be
        // extruded or edited next.
        if let id = context.sketchID,
           let sketch = session.document.sketches.first(where: { $0.id == id }) {
            // Used = this tool's regions plus every region an earlier feature
            // built from the same sketch (its recorded seed point).
            let earlierSeeds = session.document.features.nodes
                .filter { !$0.suppressed }
                .flatMap { $0.kind.profileRefs }
                .filter { $0.sketchID == id }
                .compactMap(\.seedPoint)
            let used = [(context.profile, context.holes)]
                + context.extraProfiles.map { ($0.profile, $0.holes) }
            if !Self.sketchHasRegionsBeyond(used, earlierSeeds: earlierSeeds, in: sketch) {
                ids.append(id)
            }
        }
        for entry in context.loftProfiles where !ids.contains(entry.sketchID) {
            ids.append(entry.sketchID)
        }
        if !context.sweepPathEntityIDs.isEmpty {
            for sketch in session.document.sketches
            where !ids.contains(sketch.id) && sketch.entities.contains(where: {
                context.sweepPathEntityIDs.contains($0.id)
            }) {
                ids.append(sketch.id)
            }
        }
        return ids.compactMap { id in
            guard let sketch = session.document.sketches.first(where: { $0.id == id }),
                  !sketch.isHidden
            else { return nil }
            return SetItemVisibilityCommand(item: .sketch(id), isHidden: true)
        }
    }

    func cancelTool() {
        toolContext = nil
        // A commit still in flight no longer owns the tool; its landing
        // clears nothing that matters, so the guard must not wait for it.
        toolCommitOutstanding = false
        extrudeDragAnchor = nil
        cachedPullWorldBody = nil
        faceMoveActive = false
        faceScaleActive = false
        faceRotateActive = false
        switch mode {
        case .extruding, .faceSelected, .pickingRevolveAxis,
             .pickingSweepPath, .pickingLoftProfiles:
            mode = .idle
        default:
            break
        }
    }
}
