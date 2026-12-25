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
        guard !isComputingFaceCommit, !isEditingOffsetFaceStep else { return }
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
              let body = faceToolSource(context),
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
                fresh.stepEdit = context.stepEdit
                if context.stepEdit != nil { fresh.blendFeature = nil }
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
        // A reopened offset step stays an offset.
        guard !isComputingFaceCommit, !isEditingOffsetFaceStep else { return }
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
        guard let source = faceToolSource(context), source.brep != nil else {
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
        // A step reopened from History: unchanged closes with no kernel run.
        if offsetFaceStepCommitSettled(context, distance: distance) { return }
        guard abs(distance) > 1e-4,
              let source = faceToolSource(context) else {
            cancelTool()
            return
        }
        // Refuse up front an offset the body's history could not record.
        guard context.stepEdit != nil || offsetFaceCommitPlan(context, source: source) != nil else { return }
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
                  let live = self.faceToolSource(current), live.id == id,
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
        cancelToolReplay()
    }

    /// The tool's own Cancel: stop its Done, whichever stage it is in.
    func cancelToolCommit() {
        abandonFaceCommit()
        cancelRevolveCommit()
    }

    /// Stop the current tool's Done between the touch search and its landing
    /// (the replay, or the mesh boolean). The card's Cancel, the tool's own
    /// Cancel, and switching the same tool to something else (a path, axis
    /// or section pick, back to Extrude) stop it and leave nothing recorded;
    /// the tool's preview stays so Done can be pressed again. A tool closed
    /// because the person moved on keeps its Done, as before.
    func cancelToolReplay() {
        guard isRunningToolCommit, let ticket = toolCommit?.ticket else { return }
        toolCommit = nil
        session.cancelRebuild(ticket)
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
        // A reopened step: the kernel built it, so it goes into the step.
        if context.stepEdit != nil {
            if case let .failure(error) = validatedCommitBody(after) {
                reportFailure(L("The face could not be offset: \(error.message)."))
                return
            }
            writeOffsetFaceStep(context, distance: distance)
            return
        }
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

    /// Shared commit tail: honor the Boolean badge override with the bodies
    /// the tool touches (`TouchSearch`, found before this is called; one
    /// pushed into on Auto → subtract, else union), or add a new stand-alone
    /// body from the preview.
    func commitToolResult(
        preview: Body,
        mergeTool: Euclid.Mesh,
        title: String,
        context: ToolContext,
        touched: [TouchedBody]
    ) {
        // A step edited from History is written into that step, never added.
        guard context.stepEdit == nil else { cancelTool(); return }
        // A commit whose replay or mesh boolean is still queued or running
        // owns the tool until it lands; a second commit meanwhile is ignored.
        guard !isRunningToolCommit else { return }
        if context.booleanOverride == .newBody {
            addStandaloneToolBody(preview: preview, title: title, context: context)
            return
        }
        // Inflated a hair so a heavy mesh in flush contact is still named.
        let toolBounds = mergeTool.bounds
        let gate = Euclid.Bounds(
            min: toolBounds.min - Vector(1e-3, 1e-3, 1e-3),
            max: toolBounds.max + Vector(1e-3, 1e-3, 1e-3))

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
        let generation = toolGeneration
        /// False once the tool this commit came from is gone: the commit
        /// still lands, but no message, mode or selection change follows.
        var ui: Bool { generation == toolGeneration }
        func refuse(_ message: String) { if ui { errorMessage = message } }
        /// A stage now queued or running keeps the card up (see `toolCommit`).
        func track(_ ticket: RebuildTicket) {
            if ui, !ticket.isLanded { toolCommit = (ticket, generation) }
        }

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
            // Everything that reads the replay's result runs once it lands.
            track(session.recordAndRebuild([node], extra: hides, title: title) { [weak self] in
                guard let self else { return }
                if ui { self.toolCommit = nil }
                if self.session.lastEvalErrors[node.id] == nil {
                    if self.replayIsSound(targets[0]) {
                        self.finishToolCommitIfCurrent(ui)
                        return
                    }
                    self.session.rollBackLandedStep()
                    refuse(MeshSeamKit.refusalMessage(for: targets[0].target.name))
                    return // the tool stays up
                }
                self.session.rollBackLandedStep()
                meshFallback()
            })
            return
        }
        meshFallback()

        /// Every target's mesh result, made off the main actor in the
        /// queue's turn from the bodies as they are then; `land` gets the
        /// replacements once they land. A refused cut changes nothing.
        func buildReplacements(_ land: @escaping @MainActor ([ReplaceBodyCommand]) -> Void) {
            track(session.enqueueWork { [weak self] in
                guard let self else { return { _ in {} } }
                let lives = targets.compactMap { self.session.document.body(with: $0.target.id) }
                guard lives.count == targets.count else {
                    // A target is gone: nothing to cut, the tool stays up.
                    let gone: @MainActor () -> Void = { if ui { self.toolCommit = nil } }
                    return { _ in gone }
                }
                var extrude: ToolMeshCommit.Extrude?
                if case .extrude(let distance) = context.kind {
                    extrude = (outer: context.profile, holes: context.holes,
                               extras: context.extraProfiles.map { (profile: $0.profile, holes: $0.holes) },
                               plane: context.plane, distance: distance, symmetric: context.symmetric)
                }
                let commit = ToolMeshCommit(
                    // An async replay + undo, or a move, may have run since
                    // `targets` was captured: then the mesh is made again.
                    targets: zip(targets, lives).map { entry, live in
                        (live: live, worldTarget: live.meshRevision == entry.target.meshRevision
                            && live.transform == entry.target.transform ? entry.worldTarget : nil)
                    },
                    mergeTool: mergeTool, kind: kind, extrude: extrude)
                let finish: @MainActor (ToolMeshCommit.Outcome) -> Void = { outcome in
                    if ui { self.toolCommit = nil }
                    switch outcome {
                    case .cancelled:
                        return
                    case .refused(let message, let closesTool):
                        refuse(message)
                        if closesTool, ui { self.cancelTool() }
                    case .replaced(let results):
                        var replacements: [ReplaceBodyCommand] = []
                        for (snapshot, result) in zip(lives, results) {
                            guard let live = self.session.document.body(with: snapshot.id) else { return }
                            // Changed while the boolean ran: never apply a stale mesh.
                            guard live.meshRevision == snapshot.meshRevision,
                                  live.transform == snapshot.transform else {
                                buildReplacements(land)
                                return
                            }
                            var after = result
                            after.name = live.name
                            replacements.append(ReplaceBodyCommand(title: title, before: live, after: after))
                        }
                        land(replacements)
                    }
                }
                return { token in
                    let outcome = commit.run(token: token)
                    return { finish(outcome) }
                }
            })
        }

        // The mesh path: the fallback when the replay reports an error, and
        // the path for multi-body cuts and non-feature targets.
        func meshFallback() {
            // Each mesh cut can take seconds (a coil), so when history owns
            // every body the replay goes first and the meshes are made only
            // if it fails.
            if targets.count > 1 {
                let nodes = targets.compactMap { ownedNode(for: $0.target) }
                if nodes.count == targets.count {
                    replay(nodes, extra: hides)
                    return
                }
            }
            // Work every target out before changing any: a refused cut changes
            // nothing and leaves the tool up.
            buildReplacements { replacements in
                // A cut through several bodies: one history step for each body
                // that has history, or the next rebuild would bring the uncut
                // body back. Bodies without history are replaced in the same
                // undo step.
                if targets.count > 1 {
                    var nodes: [FeatureNode] = []
                    var unowned: [DocumentCommand] = []
                    for (entry, replacement) in zip(targets, replacements) {
                        if let node = ownedNode(for: entry.target) {
                            nodes.append(node)
                        } else {
                            unowned.append(replacement)
                        }
                    }
                    if !nodes.isEmpty {
                        // Before an undo tapped while the meshes were made.
                        replay(nodes, extra: unowned + hides, ahead: true)
                        return
                    }
                }
                meshCommit(replacements)
            }
        }

        /// This commit's boolean on one body that has history.
        func ownedNode(for target: Body) -> FeatureNode? {
            guard let owner = featureNode(owning: target.id) else { return nil }
            return toolFeatureNode(
                context: context,
                boolean: BooleanIntent(
                    op: kind.featureOp,
                    resolvedTargets: [BodyRef(producer: owner.id, bodyID: target.id)]),
                outputBodyIDs: [target.id])
        }

        /// Record one history step per body; the meshes if any of them fails.
        func replay(_ nodes: [FeatureNode], extra: [DocumentCommand], ahead: Bool = false) {
            track(session.recordAndRebuild(nodes, extra: extra, title: title, ahead: ahead) { [weak self] in
                guard let self else { return }
                if ui { self.toolCommit = nil }
                let replayed = nodes.allSatisfy { self.session.lastEvalErrors[$0.id] == nil }
                    && targets.allSatisfy { self.session.document.body(with: $0.target.id) != nil }
                if replayed, targets.allSatisfy(self.replayIsSound) {
                    self.finishToolCommitIfCurrent(ui)
                    return
                }
                self.session.rollBackLandedStep()
                buildReplacements(meshCommit)
            })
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
            let node = targets.count == 1 ? ownedNode(for: targets[0].target) : nil
            if let node { commands.append(AppendFeatureCommand(node: node)) }
            if commands.count == 1 {
                session.perform(commands[0])
            } else {
                // Multi-body cut is one undo step.
                session.perform(CompositeCommand(title: title, commands: commands))
            }
            // The step is recorded without a replay, which is what would have
            // left the warning on its row.
            if let node, context.loftDesign != nil, session.document.body(with: targets[0].target.id)?.brep == nil {
                session.lastEvalWarnings[node.id] = Self.loftMeshWarning(context)
            }
            finishToolCommitIfCurrent(ui)
        }
    }

    /// A replayed cut left its body whole: a solid, or a mesh that wasn't
    /// torn open (the evaluator's fallback when OCCT declines).
    func replayIsSound(_ entry: TouchedBody) -> Bool {
        guard let after = session.document.body(with: entry.target.id) else { return true }
        if after.brep != nil { return true }
        return !MeshSeamKit.boolean(
            after.euclidMesh().transformed(by: after.transform.euclid), opened: entry.worldTarget)
    }

    /// `finishToolCommit` when the commit's tool is still the one up;
    /// otherwise only the save it owes.
    func finishToolCommitIfCurrent(_ current: Bool) {
        if current {
            noteLoftCommitResult()
            finishToolCommit()
        } else {
            session.scheduleSave()
        }
    }

    /// The tool is down. Nothing stays selected — the tap that ended it
    /// was on empty space, and a second tap to clear the body was a chore.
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
        guard context.stepEdit == nil else { cancelTool(); return }
        let bodyID = BodyID()
        let hides = consumedSketchHideCommands(context)
        let generation = toolGeneration
        /// False once the tool this commit came from is gone (see
        /// `commitToolResult`).
        var ui: Bool { generation == toolGeneration }
        func track(_ ticket: RebuildTicket) {
            if ui, !ticket.isLanded { toolCommit = (ticket, generation) }
        }
        // A new stand-alone tool body is a `.newBody` history node; replaying
        // it makes the body the evaluator's B-rep (see `commitToolResult`).
        // The preview mesh below is the fallback when the replay errors.
        if let node = toolFeatureNode(
            context: context,
            boolean: BooleanIntent(op: .newBody, resolvedTargets: []),
            outputBodyIDs: [bodyID]) {
            track(session.recordAndRebuild([node], extra: hides, title: title) { [weak self] in
                guard let self else { return }
                if ui { self.toolCommit = nil }
                if self.session.lastEvalErrors[node.id] == nil,
                   self.session.document.bodies.contains(where: { $0.id == bodyID }) {
                    self.finishToolCommitIfCurrent(ui)
                    return
                }
                self.session.rollBackLandedStep()
                meshCommit()
            })
            return
        }
        meshCommit()

        // The preview mesh, when the replay errored. Made only here, and off
        // the main actor: turning an exact preview's display triangles into
        // a mesh can take seconds.
        func meshCommit() {
            let centroidWorld = context.plane.toWorld(context.profile.centroid)
            let finish: @MainActor (Body) -> Void = { [weak self] made in
                guard let self else { return }
                if ui { self.toolCommit = nil }
                var body = made
                body.name = self.session.document.newBodyName(
                    for: body.id, taken: Set(self.session.document.bodies.map(\.name)))
                var commands: [DocumentCommand] = [AddBodyCommand(body: body, title: title)]
                commands.append(contentsOf: hides)
                if let node = self.toolFeatureNode(
                    context: context,
                    boolean: BooleanIntent(op: .newBody, resolvedTargets: []),
                    outputBodyIDs: [bodyID]) {
                    commands.append(AppendFeatureCommand(node: node))
                }
                if commands.count == 1 {
                    self.session.perform(commands[0])
                } else {
                    self.session.perform(CompositeCommand(title: title, commands: commands))
                }
                self.finishToolCommitIfCurrent(ui)
            }
            track(session.enqueueWork {
                { _ in
                    var transform = Transform3D.identity
                    transform.translation = centroidWorld
                    let localMesh = preview.euclidMesh().translated(
                        by: Vector(-centroidWorld.x, -centroidWorld.y, -centroidWorld.z)
                    )
                    let body = Body(
                        id: bodyID,
                        name: title,
                        transform: transform,
                        primitive: nil,
                        euclidMesh: localMesh,
                        revision: preview.meshRevision
                    )
                    return { finish(body) }
                }
            })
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
        // A loft hides its sections' sketches below, and only those.
        if context.loftDesign == nil, let id = context.sketchID,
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
        for id in context.loftSections.compactMap(\.sketchID) where !ids.contains(id) {
            ids.append(id)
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
