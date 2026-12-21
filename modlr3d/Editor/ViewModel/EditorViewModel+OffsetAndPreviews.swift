//
//  EditorViewModel+OffsetAndPreviews.swift
//  modlr3d
//
//  Extracted from EditorViewModel.swift: Offset construction plane, background face previews.
//

import Foundation
import SwiftData
import Observation
import os
import simd
import Euclid
import ImageIO

extension EditorViewModel {
    /// "Offset Plane" on a selected face: switch the pull to dragging a copy
    /// of the face plane along its normal.
    func beginOffsetPlane() {
        guard case .faceSelected = mode, var context = toolContext else { return }
        clearApproximateFacePreview(dropLoop: true)
        context.kind = .offsetPlane(distance: 2)
        context.preview = nil
        toolContext = context
    }

    func setOffsetPlaneDistance(_ distance: Double) {
        guard var context = toolContext, case .offsetPlane = context.kind else { return }
        context.kind = .offsetPlane(distance: distance)
        toolContext = context
    }

    /// The dragged plane: the face plane shifted along its normal, sized to
    /// cover the face outline with a margin.
    func offsetPlanePreview(
        _ context: ToolContext, distance: Double
    ) -> (plane: SketchPlane, size: Double) {
        let n = simd_normalize(context.plane.normal)
        let centroid = context.profile.centroid
        let origin = context.plane.toWorld(centroid) + n * distance
        var radius = 1.0
        for p in context.profile.loop {
            radius = max(radius, simd_length(p - centroid))
        }
        // Offset from a body face: lay the new plane out like a face sketch
        // (see `SketchPlane.readable`); offset from a sketch keeps its axes.
        let plane = context.sourceBody != nil
            ? SketchPlane.readable(origin: origin, normal: context.plane.normal)
            : SketchPlane(origin: origin, xAxis: context.plane.xAxis, yAxis: context.plane.yAxis)
        return (plane, radius * 2.5)
    }

    func commitOffsetPlane(_ context: ToolContext, distance: Double) {
        guard abs(distance) > 1e-4 else {
            cancelTool()
            return
        }
        let pending = offsetPlanePreview(context, distance: distance)
        session.perform(AddConstructionPlaneCommand(
            plane: ConstructionPlane(plane: pending.plane, size: pending.size)
        ))
        toolContext = nil
        selection.removeAll()
        mode = .idle
        session.scheduleSave()
    }

    func commitExtrude(_ context: ToolContext, distance: Double) {
        if context.isOffsetFace {
            commitOffsetFace(context, distance: distance)
            return
        }
        guard abs(distance) > 1e-4 else {
            cancelTool()
            return
        }

        // Face push/pull modifies its own body directly (coincident-wall-safe
        // truncation/extension), not via a same-cross-section boolean.
        if context.isFaceOperation, context.booleanOverride == .auto,
           !context.extrudesFacePrism {
            commitFaceOperation(context, distance: distance)
            return
        }

        if commitFacePrismIfSingleBody(context, distance: distance) {
            return
        }
        if context.extrudesFacePrism, context.preview == nil || approximateFacePreview != nil {
            var rebuilt = context
            faceDragInBackground = false
            clearApproximateFacePreview(dropLoop: true)
            rebuildToolPreview(&rebuilt)
            toolContext = rebuilt
        }
        guard let activeContext = toolContext, let preview = activeContext.preview else {
            cancelTool()
            return
        }
        settleFacePreviewJobs()

        // Automatic boolean: pulled away from a body →
        // union; pushed into a body → subtract; touching nothing → new body.
        let n = activeContext.plane.normal
        let sign: Double = distance >= 0 ? 1 : -1
        let sampleWorld = activeContext.plane.toWorld(activeContext.profile.centroid) + n * sign * 0.01
        let sample = Vector(sampleWorld.x, sampleWorld.y, sampleWorld.z)

        commitToolResult(
            preview: activeContext.prismTool ?? preview,
            mergeTool: overlapExtrudeTool(activeContext, distance: distance),
            sample: sample,
            title: L("Extrude"),
            context: activeContext
        )
    }

    /// The source body's world mesh after a face push/pull. Robust against
    /// coincident walls (the failure mode of a same-cross-section boolean):
    /// - inward push (distance < 0) removes the face's own prism
    ///   (`KernelOps.pushPlanarFaceIn`: a half-space cut when that is the same);
    /// - outward pull (distance > 0) unions a flush prism (union tolerates the
    ///   coincident side walls, merging them into one continuous wall).
    /// Returns nil when the source body is gone or the result is empty.
    /// Enter radial push/pull on a plain cylinder: the pull arrow points
    /// radially outward at the tap point, and dragging edits the radius.
    func beginCylinderRadial(
        body: Body, cylinder cyl: FaceTopology.CylindricalFace, hit: PickHit
    ) {
        let transform = body.transform
        let worldAxisDir = simd_normalize(transform.rotation.act(cyl.axisDir))
        let worldAxisPoint = transform.applying(to: cyl.axisPoint)
        let hitWorld = SIMD3<Double>(Double(hit.worldPoint.x), Double(hit.worldPoint.y), Double(hit.worldPoint.z))
        let along = simd_dot(hitWorld - worldAxisPoint, worldAxisDir)
        let onAxis = worldAxisPoint + worldAxisDir * along
        var radialWorld = hitWorld - onAxis
        radialWorld = simd_length(radialWorld) < 1e-9 ? SIMD3(1, 0, 0) : simd_normalize(radialWorld)

        // Plane whose normal is the outward radial: pull arrow points outward.
        let xAxis = worldAxisDir
        var yAxis = simd_cross(radialWorld, worldAxisDir)
        yAxis = simd_length(yAxis) < 1e-9
            ? simd_normalize(simd_cross(radialWorld, SIMD3(0, 1, 0)))
            : simd_normalize(yAxis)
        var plane = SketchPlane(origin: hitWorld, xAxis: xAxis, yAxis: yAxis)
        if simd_dot(plane.normal, radialWorld) < 0 {
            plane = SketchPlane(origin: hitWorld, xAxis: xAxis, yAxis: -yAxis)
        }

        // A tiny profile centred at the plane origin anchors the pull arrow.
        let tiny: [SIMD2<Double>] = [
            SIMD2(-0.001, -0.001), SIMD2(0.001, -0.001),
            SIMD2(0.001, 0.001), SIMD2(-0.001, 0.001),
        ]
        toolContext = ToolContext(
            profile: Profile(loop: tiny, kind: .polygonal, sourceEntityIDs: []),
            holes: [],
            plane: plane,
            sketchID: nil,
            sourceBody: body.id,
            faceTriangles: cyl.triangles,
            cylinderFace: cyl,
            kind: .extrude(distance: 0)
        )
        mode = .faceSelected(body.id)
    }

    /// - Parameter finalize: when false (the live drag preview) the expensive
    ///   `makeWatertight()` seam-weld is skipped — the raw boolean renders fine
    ///   and only the committed mesh needs to be watertight.
    func faceModifiedMesh(_ context: ToolContext, distance: Double, finalize: Bool = true) -> Euclid.Mesh? {
        guard let sourceID = context.sourceBody,
              let source = session.document.body(with: sourceID)
        else { return nil }

        // Cylindrical side push/pull: rebuild the whole cylinder at the new
        // radius (distance is the radial delta). Local params → world via the
        // body transform.
        if let cyl = context.cylinderFace {
            let newRadius = cyl.radius + distance / max(source.transform.scale, 1e-6)
            guard newRadius > 1e-3 else { return nil }
            let grown = KernelOps.cylinderAlongAxis(
                baseCenter: cyl.baseCenter,
                axisDir: cyl.axisDir,
                radius: newRadius,
                height: cyl.height,
                slices: 48
            )
            return grown.transformed(by: source.transform.euclid)
        }

        // The source is immutable for the whole drag, so deserialize + transform
        // it once and reuse the cached copy on every subsequent frame.
        let worldBody: Euclid.Mesh
        if let cached = cachedPullWorldBody {
            worldBody = cached
        } else {
            worldBody = source.euclidMesh().transformed(by: source.transform.euclid)
            cachedPullWorldBody = worldBody
        }
        let n = context.plane.normal

        if distance < 0 {
            // The drag preview: one clip, capped, instead of SplitKit's two
            // half-space booleans (one of them thrown away) every frame — but
            // only while that clip removes just the face's own prism. Past
            // that it would show the whole body sliced at the plane.
            let cutOrigin = context.plane.origin + n * distance
            if !finalize, let direct = FacePullPreview.pushed(
                worldBody, planeOrigin: cutOrigin, outward: n) {
                if KernelOps.planeCutIsFacePrism(
                    worldBody, cut: direct, profile: context.profile,
                    holes: context.holes, depth: -distance) {
                    return direct
                }
                // The clip already said the plane cut is too much: go
                // straight to the prism, not through a second plane cut.
                if let pushed = KernelOps.subtractFacePrism(
                    worldBody, profile: context.profile, holes: context.holes,
                    in: context.plane, distance: distance),
                   !pushed.polygons.isEmpty {
                    return pushed
                }
            }
            guard let pushed = KernelOps.pushPlanarFaceIn(
                worldBody, profile: context.profile, holes: context.holes,
                in: context.plane, distance: distance) else {
                facePushNotBuilt = true
                return nil
            }
            facePushNotBuilt = false
            return pushed.polygons.isEmpty ? nil : pushed
        } else {
            // Most pulls add a prism nothing of the body stands in: build that
            // directly instead of two mesh booleans per drag frame.
            if !finalize, let direct = FacePullPreview.pulled(
                worldBody, profile: context.profile, holes: context.holes,
                in: context.plane, distance: distance) {
                return direct
            }
            let prism = KernelOps.extrude(
                profile: context.profile,
                holes: context.holes,
                in: context.plane,
                distance: distance
            )
            guard !prism.polygons.isEmpty else { return nil }
            let merged = worldBody.union(prism)
            return finalize ? merged.makeWatertight() : merged
        }
    }

    /// Slightly overlapped tool (union of all profile prisms) so coplanar
    /// seams merge cleanly. Delegates to `KernelOps.overlapExtrudeTool` so the
    /// live cut and the feature-graph replay share one implementation.
    func overlapExtrudeTool(_ context: ToolContext, distance: Double) -> Euclid.Mesh {
        KernelOps.overlapExtrudeTool(
            profile: context.profile,
            holes: context.holes,
            extraProfiles: context.extraProfiles,
            in: context.plane,
            distance: distance,
            symmetric: context.symmetric
        )
    }

    /// The drag preview of a planar-face push/pull on an analytic body: the
    /// same kernel call history replay makes (`FeatureGraph.evalPushPull`), in
    /// body-local space — its inputs, taken on the main actor. Nil when there
    /// is no face to push (the mesh preview then stands in).
    func pushPullInputs(_ context: ToolContext, source: Body,
                                distance: Double,
                                skipValidation: Bool = false) -> FacePreviewInputs? {
        guard source.brep != nil, let seed = context.faceTriangles.first,
              let face = previewFace(of: source, seed: seed) else { return nil }
        return FacePreviewInputs(
            source: source, distance: distance, isOffsetFace: false,
            op: .pushPull(face: face, local: distance / max(source.transform.scale, 1e-6)),
            skipValidation: skipValidation)
    }

    /// The kernel call behind a face preview or commit, and the mesh of its
    /// result — off the main actor during a drag, under `PreviewKernelGate`
    /// either way. `forCommit` (the commit) gives the kernel 10 s instead of
    /// the preview's 1.5 s and captures a refusal; both leave `euclid` nil
    /// (rebuilt lazily on demand by `euclidMesh()`). A background job passes
    /// its `ticket`: revoked before the kernel was reached, it builds nothing.
    ///
    /// `privateCopy` (the off-main commit): the gate is held only to deep-copy
    /// the source's B-rep; the kernel then runs on that copy OUTSIDE the gate,
    /// so a drain on the main actor never waits for an abandoned build.
    ///
    /// `sourceCopy` (a background face preview job: `.offset`, `.reblend`,
    /// `.pushPull`, `.prism`): the same, but the copy is made at most once per
    /// source and kept in the cache for the next frame. The gate is held only
    /// for the copy; after a ticket check the kernel runs on the copy outside
    /// it, so closing the tool, undo and a typed value never wait for the
    /// build.
    nonisolated static func buildFacePreview(_ inputs: FacePreviewInputs, id: BodyID,
                                             revision: UInt64, forCommit: Bool,
                                             ticket: PreviewKernelGate.Ticket? = nil,
                                             privateCopy: Bool = false,
                                             sourceCopy: FacePreviewSourceCopy? = nil,
                                             cancelToken: OCCTCancelToken? = nil)
        -> Result<Body, OCCTOpError> {
        let source = inputs.source
        #if DEBUG
        let isPreviewJob = sourceCopy != nil
        if isPreviewJob { FacePreviewDebug.previewJobBegan() }
        defer { if isPreviewJob { FacePreviewDebug.previewJobEnded() } }
        #endif
        guard let liveBrep = source.brep else {
            return .failure(.kernelRefused(L("this body is a mesh, with no surfaces to offset")))
        }
        var brep = liveBrep
        if privateCopy {
            #if DEBUG
            FacePreviewDebug.record()
            #endif
            guard let copy = PreviewKernelGate.run(ticket, { OCCTKernel.deepCopy(liveBrep) }) ?? nil else {
                return .failure(.kernelRefused(L("the body could not be copied for the offset")))
            }
            brep = copy
            #if DEBUG
            if FacePreviewDebug.commitBuildDelay > 0 {
                Thread.sleep(forTimeInterval: FacePreviewDebug.commitBuildDelay)
            }
            #endif
        }
        var onCopy = privateCopy
        // The copy needs a ticket (a revoked job must not make one); without
        // one this builds on the live body under the gate, as before.
        if let cache = sourceCopy, !privateCopy, let ticket {
            let cached = cache.copy(of: liveBrep) {
                // The deep copy reads the live body: under the gate.
                guard let made = PreviewKernelGate.run(ticket, { () -> BRepHandle? in
                    #if DEBUG
                    FacePreviewDebug.recordPreviewCopy()
                    #endif
                    return OCCTKernel.deepCopy(liveBrep)
                }) else { return .failure(.superseded) }
                guard let made else {
                    return .failure(.kernelRefused(L("the body could not be copied for the offset")))
                }
                return .success(made)
            }
            let copy: BRepHandle
            switch cached {
            case let .success(value): copy = value
            case let .failure(error): return .failure(error)
            }
            guard PreviewKernelGate.isCurrent(ticket) else {
                return .failure(.superseded)
            }
            #if DEBUG
            if FacePreviewDebug.previewBuildDelay > 0 {
                Thread.sleep(forTimeInterval: FacePreviewDebug.previewBuildDelay)
            }
            #endif
            brep = copy
            onCopy = true
        }
        let compute = { () -> Result<Body, OCCTOpError> in
            #if DEBUG
            if !privateCopy { FacePreviewDebug.record() }
            #endif
            let deadline = forCommit ? 10.0 : 1.5
            var name = source.name
            var transform = source.transform
            let runKernel = { () -> Result<BRepHandle, OCCTOpError> in
                switch inputs.op {
                case let .offset(points, local, flat):
                    if let cache = sourceCopy, !privateCopy, onCopy {
                        let tolerance = OCCTKernel.matchTolerance(for: brep)
                        let planResult = cache.offsetFacePlan(for: liveBrep, points: points) {
                            OCCTKernel.prepareOffsetFacePlan(brep, at: points, tolerance: tolerance)
                        }
                        switch planResult {
                        case let .failure(error):
                            return .failure(error)
                        case let .success(plan):
                            return OCCTKernel.checkedOffsetFacesResult(
                                with: plan, source: brep, distance: local, flat: flat,
                                render: source.render, cachingRoundStrip: true,
                                capturingFailure: forCommit, deadlineSeconds: deadline)
                        }
                    }
                    return OCCTKernel.checkedOffsetFacesResultWithAncestry(
                        brep, at: points, distance: local, tolerance: OCCTKernel.matchTolerance(for: brep),
                        flat: flat, render: source.render,
                        capturingFailure: forCommit, deadlineSeconds: deadline).map(\.handle)
                case let .reblend(points, radius):
                    if let cache = sourceCopy, !privateCopy, onCopy {
                        guard radius.isFinite && radius > 1e-7 else {
                            return .failure(.kernelRefused(L("the blend radius must have a positive value")))
                        }
                        let tolerance = OCCTKernel.matchTolerance(for: brep)
                        let planResult = cache.reblendPlan(for: liveBrep, points: points) {
                            OCCTKernel.prepareReblendPlan(
                                brep, at: points, tolerance: tolerance, deadlineSeconds: deadline)
                        }
                        switch planResult {
                        case let .failure(error):
                            return .failure(error)
                        case let .success(plan):
                            return OCCTKernel.reblendResult(
                                with: plan, source: brep, radius: radius,
                                capturingFailure: forCommit, deadlineSeconds: deadline)
                        }
                    }
                    return OCCTKernel.reblendResult(
                        brep, at: points, radius: radius, tolerance: OCCTKernel.matchTolerance(for: brep),
                        capturingFailure: forCommit, deadlineSeconds: deadline)
                case let .pushPull(face, local):
                    name = forCommit ? source.name : "Tool Preview"
                    return OCCTKernel.pushPullResult(brep, face: face, render: source.render,
                                                     distance: local, cachingRoundStrip: !privateCopy)
                case let .prism(outer, conic, segments, holes, plane, zMin, zMax, op, faceSamplePoint):
                    let pivot = source.transform.translation
                    var placedTransform = Transform3D.identity
                    placedTransform.translation = pivot
                    transform = placedTransform
                    let placed: BRepHandle?
                    if source.transform == .identity {
                        placed = brep
                    } else if let cache = sourceCopy, !privateCopy, onCopy {
                        let placedResult = cache.placedCopy(for: liveBrep, transform: source.transform) {
                            guard let made = OCCTKernel.transformed(brep, by: source.transform) else {
                                return .failure(.kernelRefused(L("the face's prism could not be placed")))
                            }
                            return .success(made)
                        }
                        switch placedResult {
                        case let .success(cached): placed = cached
                        case let .failure(error): return .failure(error)
                        }
                    } else {
                        placed = OCCTKernel.transformed(brep, by: source.transform)
                    }
                    let analyticPrism: BRepHandle? = placed.flatMap { placedHandle in
                        faceSamplePoint.flatMap { localPt in
                            let worldPt = source.transform.applying(to: localPt)
                            return OCCTKernel.extrudePlanarFace(
                                placedHandle,
                                at: worldPt,
                                tolerance: OCCTKernel.matchTolerance(for: placedHandle),
                                normal: plane.normal,
                                zMin: zMin,
                                zMax: zMax)
                        }
                    }
                    if let placed,
                       let prism = analyticPrism ?? OCCTKernel.extrudeShape(
                           outerLoop: outer, outerConic: conic, holes: holes, zMin: zMin, zMax: zMax,
                           origin: plane.origin, xAxis: plane.xAxis, yAxis: plane.yAxis,
                           normal: plane.normal, outerSegments: segments) {
                        let isUnion = op == OCCTKernel.booleanOp(.union)
                        let isIntersect = op == OCCTKernel.booleanOp(.intersect)
                        switch OCCTKernel.booleanResult(placed, prism, op: op) {
                        case let .success(result):
                            if isUnion, result.solidCount > 1 {
                                return .failure(.kernelRefused(L("the prism does not join the body")))
                            } else if isIntersect, result.solidCount == 0 {
                                return .failure(.kernelRefused(L("the prism does not meet the body")))
                            } else if pivot == .zero {
                                return .success(result.handle)
                            } else {
                                var toLocal = Transform3D.identity
                                toLocal.translation = -pivot
                                if let local = OCCTKernel.transformed(result.handle, by: toLocal) {
                                    return .success(local)
                                } else {
                                    return .failure(.kernelRefused(L("the face's prism could not be placed")))
                                }
                            }
                        case let .failure(error):
                            return .failure(error)
                        }
                    } else {
                        return .failure(.kernelRefused(L("the face's prism could not be built")))
                    }
                }
            }
            let built = OCCTKernel.withCancelToken(cancelToken ?? ticket?.cancelToken) {
                inputs.skipValidation
                    ? OCCTKernel.withPreviewValidationSkipped(runKernel)
                    : runKernel()
            }
            switch built {
            case let .success(handle):
                var body = Body(id: id, name: name, transform: transform,
                                primitive: nil,
                                euclidMesh: Euclid.Mesh([]),
                                revision: revision)
                // `adoptBRep` leaves `euclid` nil for both preview and commit;
                // `euclidMesh()` rebuilds it lazily on demand.
                guard body.adoptBRep(handle) else {
                    return .failure(.invalidResult(L("the offset solid could not be meshed")))
                }
                return .success(body)
            case let .failure(error):
                return .failure(error)
            }
        }
        if onCopy { return compute() }
        return PreviewKernelGate.run(ticket, compute) ?? .failure(.superseded)
    }

    /// Show an Offset Face result (or refusal) in the tool.
    func applyOffsetFaceOutcome(_ outcome: Result<Body, OCCTOpError>, distance: Double,
                                        sourceRevision: UInt64?, to context: inout ToolContext) {
        switch outcome {
        case let .success(body):
            context.preview = body
            context.isPendingValid = true
            context.lastBuiltDistance = distance
            context.previewSourceRevision = sourceRevision
            context.offsetFaceRefused = nil
            offsetFaceRefusal = nil
        case let .failure(reason):
            context.isPendingValid = false
            offsetFaceRefusal = reason.message
            // A time-out (the preview's 1.5 s leash) is not final: the
            // commit's longer deadline may still get there. Nor is a
            // preview dropped before it built.
            if let sourceRevision, reason.isFinal {
                context.offsetFaceRefused = (distance, sourceRevision, reason.message)
            } else {
                context.offsetFaceRefused = nil
            }
            // Dragged past the limit: hold the last result that
            // built instead of dropping back to the bare body.
            if !(isDraggingFace && context.preview != nil && context.lastBuiltDistance != nil) {
                context.preview = nil
                context.lastBuiltDistance = nil
            }
        }
    }

    /// The mesh push/pull preview (a brep-less body, a cylinder face, a
    /// Boolean override, or an exact push the kernel refused). Runs on the
    /// main actor, so a drag still throttles it (`shouldSkipFacePreviewFrame`).
    func meshFacePreview(_ context: inout ToolContext, distance: Double) {
        if shouldSkipFacePreviewFrame, context.preview != nil {
            facePreviewIsStale = true
            return
        }
        let started = ProcessInfo.processInfo.systemUptime
        defer {
            facePreviewFinished = ProcessInfo.processInfo.systemUptime
            facePreviewDuration = facePreviewFinished - started
        }
        let modified = faceModifiedMesh(context, distance: distance, finalize: false)
        context.isPendingValid = !(modified?.polygons.isEmpty ?? true)
        guard let modified, !modified.polygons.isEmpty else {
            // Past the limit mid-drag: hold the last result that built.
            if !(isDraggingFace && context.preview != nil && context.lastBuiltDistance != nil) {
                context.preview = nil
                context.lastBuiltDistance = nil
                context.previewSourceRevision = nil
            }
            return
        }
        context.lastBuiltDistance = distance
        context.previewSourceRevision = nil
        context.previewRevision += 1
        context.preview = Body(
            id: toolPreviewID,
            name: "Tool Preview",
            transform: .identity,
            primitive: nil,
            euclidMesh: modified,
            revision: context.previewRevision
        )
    }

    func cancelApproxPauseTimer() {
        approxPauseGeneration &+= 1
    }

    func clearApproximateFacePreview(dropLoop: Bool = false) {
        cancelApproxPauseTimer()
        approximateFacePreview = nil
        approximateFaceResult = nil
        approxFaceResultJobs.discardAll()
        if dropLoop { approxFaceLoop = nil }
    }

    func submitApproximateFaceResult(_ request: ApproximateResult.Request) {
        if let job = approxFaceResultJobs.submit(request) { startApproximateFaceResultJob(job) }
    }

    func startApproximateFaceResultJob(_ job: PreviewJobQueue<ApproximateResult.Request>.Job) {
        let request = job.request
        Task { [weak self] in
            let output = await Task.detached(priority: .userInitiated) {
                ApproximateResult.compute(request)
            }.value
            self?.finishApproximateFaceResultJob(job, output: output)
        }
    }

    func finishApproximateFaceResultJob(_ job: PreviewJobQueue<ApproximateResult.Request>.Job,
                                                output: ApproximateResult.Output?) {
        let (show, next) = approxFaceResultJobs.finish(job.id)
        if let next { startApproximateFaceResultJob(next) }
        // Late for a drag that ended, or a failed CSG: keep what shows.
        guard show, let output, approximateFacePreview != nil,
              toolContext?.sourceBody == job.request.source.id else { return }
        approxFaceResultRevision &+= 1
        approximateFaceResult = (mesh: output.mesh, edges: output.edges,
                                 distance: job.request.value, isAdditive: job.request.isAdditive,
                                 revision: approxFaceResultRevision)
    }

    /// Fast mode's mesh approximation: only until the drag's first exact
    /// result shows, and never arming the pause timer (every tick already
    /// submits the exact preview).
    func fastFaceDragStopgap(_ context: ToolContext, source: Body,
                                     distance: Double, isAdditive: Bool) {
        guard !faceDragShownExact else { return }
        if !buildApproximateFacePreview(context, source: source, distance: distance,
                                        isAdditive: isAdditive, armPauseTimer: false) {
            clearApproximateFacePreview()
        }
    }

    func buildApproximateFacePreview(_ context: ToolContext, source: Body,
                                             distance: Double, isAdditive: Bool,
                                             armPauseTimer: Bool = true) -> Bool {
        let loop: ApproximatePreview.FaceLoop
        if let cached = approxFaceLoop {
            loop = cached
        } else {
            let triangles: [Int]
            let planarNormal: SIMD3<Float>?
            if context.isOffsetFace {
                triangles = context.offsetTargets.flatMap(\.triangles)
                if context.offsetTargets.count == 1, case .planar = context.offsetTargets[0].surface {
                    let n = context.offsetTargets[0].normal
                    planarNormal = SIMD3<Float>(Float(n.x), Float(n.y), Float(n.z))
                } else {
                    planarNormal = nil
                }
            } else {
                triangles = context.faceTriangles
                guard let seed = triangles.first,
                      let face = previewFace(of: source, seed: seed) else { return false }
                planarNormal = face.normal
            }
            guard let built = ApproximatePreview.faceLoop(
                in: source.render, triangles: triangles, planarNormal: planarNormal,
                sourceEdges: source.edges) else {
                return false
            }
            approxFaceLoop = built
            loop = built
        }

        let local = Float(distance / max(source.transform.scale, 1e-6))
        // Padded so the slab never shares a plane with the source body: the
        // result's CSG cuts with it (removed) or fuses it (added).
        var low = SIMD3<Float>(repeating: .infinity), high = SIMD3<Float>(repeating: -.infinity)
        for p in loop.positions { low = simd_min(low, p); high = simd_max(high, p) }
        let pad = Self.approxSlabPad(extent: simd_length(high - low))
        let mesh = ApproximatePreview.prism(loop, distance: local, pad: pad, carves: !isAdditive)
        let edges = ApproximatePreview.prismEdges(loop, distance: local, pad: pad, carves: !isAdditive)
        approxFaceRevision &+= 1
        approximateFacePreview = (mesh: mesh, distance: distance,
                                  isAdditive: isAdditive, revision: approxFaceRevision, edges: edges)
        submitApproximateFaceResult(.init(
            source: source, slab: mesh, isAdditive: isAdditive, value: distance,
            cache: approxFaceSourceCache,
            planarCut: isAdditive ? nil : .init(loop: loop, distance: local),
            slabEdges: edges, sourceEdges: loop.sourceEdges, pad: pad))

        guard armPauseTimer else { return true }
        approxPauseGeneration &+= 1
        let gen = approxPauseGeneration
        let expectedDistance = distance
        let delay = Self.approxPauseDelay
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, self.approxPauseGeneration == gen, self.faceDragInBackground else { return }
            self.submitPausedFacePreview(expectedDistance: expectedDistance)
        }
        return true
    }

    func submitPausedFacePreview(expectedDistance: Double) {
        guard let context = toolContext, context.isFaceOperation,
              case .extrude(let current) = context.kind,
              abs(current - expectedDistance) < 1e-6, abs(current) > 1e-4 else { return }
        let skipValidation = faceDragInBackground && isDraggingFace && !suppressApproximatePreview
        if context.extrudesFacePrism {
            if let inputs = facePrismInputs(context, distance: current, skipValidation: skipValidation) {
                submitFacePreview(inputs)
            }
        } else if context.isOffsetFace {
            if !context.reblendsFace,
               case let .success(inputs) = offsetFaceInputs(context, distance: current,
                                                            skipValidation: skipValidation) {
                submitFacePreview(inputs)
            }
        } else if OCCTKernel.useOCCTAsSourceOfTruth, context.cylinderFace == nil,
                  context.booleanOverride == .auto,
                  let sourceID = context.sourceBody,
                  let source = session.document.body(with: sourceID), source.brep != nil,
                  let inputs = pushPullInputs(context, source: source, distance: current,
                                              skipValidation: skipValidation) {
            submitFacePreview(inputs)
        }
    }

    func submitFacePreview(_ inputs: FacePreviewInputs) {
        faceLatestRequestSkippedValidation = inputs.skipValidation
        facePreviewSession.noteSubmitted(inputs.distance)
        if let job = facePreviewJobs.submit(inputs) { startFacePreviewJob(job) }
    }

    func startFacePreviewJob(_ job: PreviewJobQueue<FacePreviewInputs>.Job) {
        let id = toolPreviewID
        let request = job.request
        let ticket = PreviewKernelGate.ticket()
        let cache = facePreviewSourceCopy
        Task { [weak self] in
            // The budget times the build only: not the task hop, nor the
            // per-drag source copy a job may make first.
            let (outcome, elapsed) = await Task.detached(priority: .userInitiated) {
                () -> (Result<Body, OCCTOpError>, TimeInterval) in
                let copied = cache.copySeconds
                let started = Date()
                let outcome = Self.buildFacePreview(request, id: id, revision: 0, forCommit: false,
                                                    ticket: ticket, sourceCopy: cache)
                let spent = Date().timeIntervalSince(started) - (cache.copySeconds - copied)
                return (outcome, max(0, spent))
            }.value
            self?.finishFacePreviewJob(job, outcome: outcome, elapsed: elapsed)
        }
    }

    func finishFacePreviewJob(_ job: PreviewJobQueue<FacePreviewInputs>.Job,
                                      outcome: Result<Body, OCCTOpError>,
                                      elapsed: TimeInterval = 0) {
        // A slow exact preview turns the rest of this drag back to the
        // approximate mesh per tick (exact on pause).
        if isDraggingFace, faceDragInBackground, elapsed > Self.exactFaceDragBudget {
            faceDragExactTooSlow = true
        }
        let (show, next) = facePreviewJobs.finish(job.id)
        if let next { startFacePreviewJob(next) }
        // Whatever the result, an idle queue ends a release that waited for
        // it and lets a commit that waited for it go on.
        defer {
            if facePreviewJobs.isIdle {
                // The commit first: it judges the result at the distance it
                // was tapped at, before a release's snap-back moves the arrow.
                if let tapped = facePreviewSession.consumePendingCommit(), let context = toolContext,
                   case .extrude(let now) = context.kind, abs(now - tapped) < 1e-9 {
                    commitTool()
                }
                if facePreviewSession.isSettlingDrag { finishFaceDragSettle() }
            }
        }
        let request = job.request
        // Late for a tool that has since closed, changed body or switched
        // between Offset Face and push/pull: drop it.
        guard show, var context = toolContext, context.isFaceOperation,
              case .extrude(let current) = context.kind, abs(current) > 1e-4,
              context.sourceBody == request.source.id,
              context.isOffsetFace == request.isOffsetFace,
              context.extrudesFacePrism == request.isPrism else { return }
        context.previewRevision += 1
        let revision = context.previewRevision
        let stamped = outcome.map { body -> Body in
            var body = body
            body.meshRevision = revision
            return body
        }
        if request.isPrism {
            applyFacePrismOutcome(stamped, distance: request.distance,
                                  sourceRevision: request.source.meshRevision, to: &context)
            // A fast drag tick skips the main-actor prism (and its validity
            // check): a final refusal is what marks it invalid.
            if request.skipValidation, case let .failure(error) = stamped, error.isFinal {
                context.isPendingValid = false
            }
        } else if request.isOffsetFace {
            applyOffsetFaceOutcome(stamped, distance: request.distance,
                                   sourceRevision: request.source.meshRevision, to: &context)
        } else if case let .success(exact) = stamped {
            context.preview = exact
            context.isPendingValid = true
            context.lastBuiltDistance = request.distance
            context.previewSourceRevision = request.source.meshRevision
        } else {
            meshFacePreview(&context, distance: request.distance)
        }
        // A fast drag swaps its stopgap mesh for the first exact result and
        // keeps the latest exact one from then on (a refusal below as before).
        if isDraggingFace, faceDragInBackground, !faceDragExactTooSlow,
           case .success = stamped, context.isPendingValid {
            faceDragShownExact = true
            clearApproximateFacePreview()
            toolContext = context
            return
        }
        // A slow drag keeps showing its mesh result: the exact one takes over when
        // the drag settles (`finishFaceDragSettle`). A refusal drops the
        // approximation so the held last valid preview and the red arrow show.
        if abs(request.distance - current) < 1e-6, !isDraggingFace || !context.isPendingValid {
            clearApproximateFacePreview()
        }
        toolContext = context
    }

    /// The rest of a background face drag's release, once its last request has
    /// landed: a refusal no longer holds the last result, and letting go
    /// past the limit (red arrow) goes back to the last distance that built.
    func finishFaceDragSettle() {
        faceLatestRequestSkippedValidation = false
        facePreviewIsStale = false
        clearApproximateFacePreview()
        guard var context = toolContext, context.isFaceOperation, !context.isPendingValid,
              let last = context.lastBuiltDistance, case .extrude(let current) = context.kind,
              abs(current - last) > 1e-6 else {
            facePreviewSession.endSettlingDrag()
            isDraggingFace = false
            return
        }
        if !context.extrudesFacePrism, let preview = context.preview,
           context.isOffsetFace || preview.brep != nil {
            if let brep = preview.brep, !OCCTKernel.isKnownValid(brep) {
                facePreviewSession.beginSettlingDrag()
                let ticket = PreviewKernelGate.ticket()
                Task { [weak self] in
                    let validated = await Task.detached(priority: .userInitiated) {
                        PreviewKernelGate.run(ticket) { OCCTKernel.ensureValid(brep) }
                    }.value
                    guard let self, self.facePreviewSession.isSettlingDrag,
                          self.toolContext?.preview?.brep === brep else { return }
                    self.finishHeldFacePromotion(validated, original: preview, last: last)
                }
                return
            }
            facePreviewSession.endSettlingDrag()
            isDraggingFace = false
            // The held preview IS the result at `last`: no kernel call.
            context.kind = .extrude(distance: last)
            context.isPendingValid = true
            offsetFaceRefusal = nil
            toolContext = context
        } else {
            facePreviewSession.endSettlingDrag()
            isDraggingFace = false
            setExtrudeDistance(last)
        }
    }

    func finishHeldFacePromotion(_ validated: Result<BRepHandle, OCCTOpError>?,
                                         original: Body, last: Double) {
        facePreviewSession.endSettlingDrag()
        isDraggingFace = false
        switch validated {
        case let .success(validBrep)?:
            guard var context = toolContext, context.isFaceOperation else { return }
            if validBrep !== original.brep {
                var adopted = original
                guard adopted.adoptBRep(validBrep) else {
                    submitValidatedFaceSettleFallback(last: last)
                    return
                }
                context.previewRevision += 1
                adopted.meshRevision = context.previewRevision
                context.preview = adopted
            }
            context.kind = .extrude(distance: last)
            context.isPendingValid = true
            offsetFaceRefusal = nil
            toolContext = context
        case .failure?:
            submitValidatedFaceSettleFallback(last: last)
        case nil:
            break
        }
    }

    func submitValidatedFaceSettleFallback(last: Double) {
        let wasBackground = faceDragInBackground
        let wasSuppressed = suppressApproximatePreview
        faceDragInBackground = true
        suppressApproximatePreview = true
        setExtrudeDistance(last)
        faceDragInBackground = wasBackground
        suppressApproximatePreview = wasSuppressed
        if !facePreviewJobs.isIdle {
            facePreviewSession.beginSettlingDrag()
        }
    }

    /// Release of a background face drag without waiting for the kernel: the
    /// request already running or waiting (every drag move submitted one)
    /// lands in the background; one more is submitted only when none covers
    /// the value let go at. False when this is not a background-capable face
    /// tool (mesh fallback, cylinder face, New Body / Intersect prism, or a
    /// throttled frame) and the caller settles on the spot.
    func beginSettlingFaceDrag() -> Bool {
        guard var context = toolContext, context.isFaceOperation,
              !facePreviewIsStale, case .extrude(let current) = context.kind else { return false }
        let isAnalyticPushPull = !context.isOffsetFace && !context.extrudesFacePrism
            && context.booleanOverride == .auto && context.cylinderFace == nil
            && context.sourceBody.flatMap { session.document.body(with: $0)?.brep } != nil
        let isAnalyticPrism = context.extrudesFacePrism
            && (abs(current) <= 1e-4 || facePrismInputs(context, distance: current) != nil)
        guard (context.isOffsetFace && !context.extrudesFacePrism) || isAnalyticPushPull || isAnalyticPrism else {
            return false
        }
        if abs(current) > 1e-4 {
            let covered: Bool
            if !facePreviewJobs.isIdle {
                covered = (facePreviewSession.latestRequestInput.map { abs($0 - current) < 1e-6 } ?? false)
                    && !faceLatestRequestSkippedValidation
            } else if context.isPendingValid {
                covered = (context.lastBuiltDistance.map { abs($0 - current) < 1e-6 } ?? false)
                    && (context.preview?.brep.map(OCCTKernel.isKnownValid) ?? true)
            } else {
                covered = approximateFacePreview == nil // refused already unless the user moved on
            }
            if !covered {
                suppressApproximatePreview = true
                defer { suppressApproximatePreview = false }
                faceDragInBackground = true
                rebuildToolPreview(&context)
                faceDragInBackground = false
                toolContext = context
            }
        }
        if facePreviewJobs.isIdle {
            finishFaceDragSettle()
        } else {
            facePreviewSession.beginSettlingDrag()
        }
        return true
    }

    /// Drop the face drag's queued and running previews: one not yet at the
    /// kernel never reaches it, one holding the gate is waited for. Each
    /// background face preview job holds the gate only for its one deep copy
    /// of the source (the copy reads the live body), so the wait is at most
    /// that copy; its kernel build runs on the copy and is abandoned, never
    /// waited for. The main actor is about to compute on the spot, commit,
    /// undo or close the tool.
    func settleFacePreviewJobs() {
        clearApproximateFacePreview()
        facePreviewJobs.discardAll()
        facePreviewSession.clearLatestRequest()
        faceLatestRequestSkippedValidation = false
        // Whatever a release was waiting for is dropped with it.
        if facePreviewSession.isSettlingDrag {
            facePreviewSession.endSettlingDrag()
            isDraggingFace = false
        }
        PreviewKernelGate.revokeAndDrain()
    }

    func previewFace(of source: Body, seed: Int) -> FaceTopology.PlanarFace? {
        if let cached = cachedPreviewFace, cached.body == source.id,
           cached.revision == source.meshRevision, cached.seed == seed {
            return cached.face
        }
        guard let face = FaceTopology.planarFace(in: source.render, seedTriangle: seed)
        else { return nil }
        cachedPreviewFace = (source.id, source.meshRevision, seed, face)
        return face
    }

    /// The committed Move / Scale / Rotate Face of an analytic body, kept
    /// analytic — the same kernel call history replay makes
    /// (`FeatureGraph.analyticFaceDeform`), in body-local space so the
    /// transform is untouched. Nil (mesh fallback) for cylinder faces,
    /// brep-less bodies and any kernel refusal (a twist, a curved wall).
    func analyticFaceDeform(_ source: Body, context: ToolContext,
                                    deform: OCCTKernel.FaceDeform) -> Body? {
        guard OCCTKernel.useOCCTAsSourceOfTruth, context.cylinderFace == nil,
              let brep = source.brep, let seed = context.faceTriangles.first,
              let face = FaceTopology.planarFace(in: source.render, seedTriangle: seed),
              case let .success(handle) = OCCTKernel.faceDeformResult(
                  brep, face: face, deform: deform)
        else { return nil }
        var body = Body(id: source.id, name: source.name, transform: source.transform,
                        primitive: nil, euclidMesh: Euclid.Mesh([]), revision: 0)
        return body.adoptBRep(handle) ? body : nil
    }

    /// A world-space direction or displacement in `body`'s own frame
    /// (rotation undone, scale divided out).
    func bodyLocalVector(_ world: SIMD3<Double>, of body: Body) -> SIMD3<Double> {
        body.transform.rotation.inverse.act(world) / max(body.transform.scale, 1e-9)
    }

    /// Commit a face push/pull: reuse the exact preview when it matches, wait
    /// behind the card when an in-flight job matches, or build off the main
    /// actor on a private copy before replacing the source body (preserving the
    /// pivot, rotation/scale baked in on the mesh fallback).
    func commitFaceOperation(_ context: ToolContext, distance: Double) {
        guard let sourceID = context.sourceBody,
              let source = session.document.body(with: sourceID)
        else {
            cancelTool()
            return
        }
        if OCCTKernel.useOCCTAsSourceOfTruth, context.cylinderFace == nil, source.brep != nil {
            if let built = reusablePushPullPreview(context, source: source, distance: distance) {
                if !facePreviewJobs.isIdle {
                    facePreviewJobs.discardAll()
                    facePreviewSession.clearLatestRequest()
                    faceLatestRequestSkippedValidation = false
                    PreviewKernelGate.revoke()
                    facePreviewSession.deferCommitUntilIdle(distance)
                    return
                }
                performFaceOperationCommit(context, distance: distance, source: source, after: built)
                return
            }
            if !facePreviewJobs.isIdle,
               let latest = facePreviewSession.latestRequestInput, abs(latest - distance) < 1e-9 {
                facePreviewSession.deferCommitUntilIdle(distance)
                return
            }
            if let inputs = pushPullInputs(context, source: source, distance: distance) {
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
                    guard let current = self.toolContext, current.isFaceOperation,
                          !current.isOffsetFace, !current.extrudesFacePrism,
                          current.booleanOverride == .auto,
                          current.sourceBody == context.sourceBody,
                          case .extrude(let now) = current.kind, abs(now - distance) < 1e-9,
                          self.session.changeCount == dispatchedChangeCount,
                          let live = self.session.document.body(with: id),
                          live.meshRevision == source.meshRevision else { return }
                    switch outcome {
                    case let .success(after):
                        self.performFaceOperationCommit(current, distance: distance,
                                                        source: live, after: after)
                    case .failure:
                        self.commitMeshFaceOperation(current, distance: distance, source: live)
                    }
                }
                return
            }
        }
        settleFacePreviewJobs()
        commitMeshFaceOperation(context, distance: distance, source: source)
    }

    func reusablePushPullPreview(_ context: ToolContext, source: Body,
                                         distance: Double) -> Body? {
        guard context.isPendingValid, !context.isOffsetFace, !context.extrudesFacePrism,
              context.cylinderFace == nil else { return nil }
        return reusableBRepBody(from: context, source: source, distance: distance)
    }

    func commitMeshFaceOperation(_ context: ToolContext, distance: Double, source: Body) {
        guard let modified = faceModifiedMesh(context, distance: distance),
              !modified.polygons.isEmpty
        else {
            // A push through the whole body is the input's doing; a pull
            // that yields nothing is the app's.
            if distance < 0, facePushNotBuilt {
                reportFailure(L("The push could not be built, so nothing changed."))
            } else if distance < 0 {
                errorMessage = L("The push removed the entire body.")
            } else {
                reportFailure(L("The pull produced no geometry."))
            }
            cancelTool()
            return
        }
        let pivot = source.transform.translation
        var transform = Transform3D.identity
        transform.translation = pivot
        let localMesh = modified.translated(by: Vector(-pivot.x, -pivot.y, -pivot.z))
        let after = Body(
            id: source.id,
            name: source.name,
            transform: transform,
            primitive: nil,
            euclidMesh: localMesh,
            revision: 0
        )
        performFaceOperationCommit(context, distance: distance, source: source, after: after)
    }

    /// Ensure a body's B-rep passed `BRepCheck_Analyzer` (healing once if needed)
    /// before committing it, preserving `Body` and `BRepHandle` identity when valid.
    ///
    /// A safety net, not a validation step: it runs on the main actor, so no
    /// commit path may rely on it. Commits reuse a preview only when it is
    /// already known-valid (`reusableBRepBody`, the blend and shell reuse
    /// checks) and otherwise rebuild off-main without skipping validation;
    /// held drag previews are promoted off-main at release. A body reaching
    /// here unchecked is a bug in one of those paths.
    func validatedCommitBody(_ body: Body) -> Result<Body, OCCTOpError> {
        guard let brep = body.brep, !OCCTKernel.isKnownValid(brep) else {
            return .success(body)
        }
        switch OCCTKernel.ensureValid(brep) {
        case let .failure(error):
            return .failure(error)
        case let .success(validBrep):
            if validBrep === brep { return .success(body) }
            var healed = body
            guard healed.adoptBRep(validBrep) else {
                return .failure(.invalidResult(L("the solid could not be meshed")))
            }
            return .success(healed)
        }
    }

    func performFaceOperationCommit(_ context: ToolContext, distance: Double,
                                            source: Body, after: Body) {
        let validatedAfter: Body
        switch validatedCommitBody(after) {
        case let .success(valid):
            validatedAfter = valid
        case let .failure(error):
            reportFailure(error.message)
            return
        }
        let sourceID = source.id
        let replace = ReplaceBodyCommand(title: L("Push/Pull"), before: source, after: validatedAfter)

        // Phase D (Task C2): record a `.pushPull(.planarAxial)` feature node when
        // this is a PLANAR face op on a feature-produced body. The FaceRef pins
        // the pushed face by geometric signature so it follows the geometry after
        // an upstream edit. Cylinder-radial pulls (tranche 2) and face ops on
        // non-feature bodies are skipped (couldn't be faithfully replayed).
        if context.cylinderFace == nil,
           let owner = featureNode(owning: sourceID),
           let faceRef = pushPullFaceRef(context: context, source: source, creator: owner.id) {
            let node = FeatureNode(
                name: L("Push/Pull"),
                kind: .pushPull(
                    face: faceRef, distance: Expr(value: distance), mode: .planarAxial),
                outputBodyIDs: [sourceID])
            session.perform(CompositeCommand(
                title: L("Push/Pull"), commands: [replace, AppendFeatureCommand(node: node)]))
        } else {
            session.perform(replace)
        }
        toolContext = nil
        deselectAfterModification()
        session.scheduleSave()
    }

    /// Commit an analytic Face-Prism Extrude against its single source body
    /// without running Euclid CSG or blocking the main actor. Returns false
    /// when the prism may touch another body or OCCT doesn't own the op.
    func commitFacePrismIfSingleBody(_ context: ToolContext, distance: Double) -> Bool {
        guard context.extrudesFacePrism,
              abs(distance) > 1e-4,
              context.extraProfiles.isEmpty,
              let sourceID = context.sourceBody,
              let source = session.document.body(with: sourceID),
              let inputs = facePrismInputs(context, distance: distance),
              case let .prism(_, _, _, _, _, _, _, op, _) = inputs.op
        else { return false }
        let toolBounds = context.prismTool.map(Self.worldBounds(of:))
            ?? overlapExtrudeTool(context, distance: distance).bounds
        let gate = Euclid.Bounds(
            min: toolBounds.min - Vector(1e-3, 1e-3, 1e-3),
            max: toolBounds.max + Vector(1e-3, 1e-3, 1e-3))
        if booleanCandidates(for: context).contains(where: {
            $0.id != source.id && gate.intersects(Self.worldBounds(of: $0))
        }) {
            return false
        }
        let isSubtract = op == OCCTKernel.booleanOp(.subtract)
        if op == OCCTKernel.booleanOp(.intersect), let refused = context.facePrismRefused,
           abs(refused.distance - distance) < 1e-9,
           refused.sourceRevision == source.meshRevision {
            errorMessage = L("The Intersect in “\(source.name)” failed: \(refused.message)")
            return true
        }
        if isSubtract, let refused = context.facePrismRefused,
           abs(refused.distance - distance) < 1e-9,
           refused.sourceRevision == source.meshRevision {
            errorMessage = L("The cut in “\(source.name)” failed: \(refused.message)")
            return true
        }
        if let built = reusableFacePrismPreview(context, source: source, distance: distance) {
            if !facePreviewJobs.isIdle {
                facePreviewJobs.discardAll()
                facePreviewSession.clearLatestRequest()
                faceLatestRequestSkippedValidation = false
                PreviewKernelGate.revoke()
                facePreviewSession.deferCommitUntilIdle(distance)
                return true
            }
            performFacePrismCommit(source: source, after: built)
            return true
        }
        if !facePreviewJobs.isIdle,
           let latest = facePreviewSession.latestRequestInput, abs(latest - distance) < 1e-9 {
            facePreviewSession.deferCommitUntilIdle(distance)
            return true
        }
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
            guard let current = self.toolContext, current.extrudesFacePrism,
                  current.sourceBody == context.sourceBody,
                  current.symmetric == context.symmetric,
                  current.booleanOverride == context.booleanOverride,
                  case .extrude(let now) = current.kind, abs(now - distance) < 1e-9,
                  self.session.changeCount == dispatchedChangeCount,
                  let live = self.session.document.body(with: id),
                  live.meshRevision == source.meshRevision else { return }
            switch outcome {
            case let .success(after):
                self.performFacePrismCommit(source: live, after: after)
            case let .failure(error):
                if isSubtract {
                    self.errorMessage = L("The cut in “\(live.name)” failed: \(error.message)")
                } else if op == OCCTKernel.booleanOp(.intersect) {
                    self.errorMessage = L("The Intersect in “\(live.name)” failed: \(error.message)")
                } else if let prism = current.prismTool
                    ?? self.facePrismToolBody(current, distance: distance,
                                              revision: current.previewRevision) {
                    let n = current.plane.normal
                    let sign: Double = distance >= 0 ? 1 : -1
                    let sampleWorld = current.plane.toWorld(current.profile.centroid) + n * sign * 0.01
                    let sample = Vector(sampleWorld.x, sampleWorld.y, sampleWorld.z)
                    self.commitToolResult(
                        preview: prism,
                        mergeTool: self.overlapExtrudeTool(current, distance: distance),
                        sample: sample,
                        title: L("Extrude"),
                        context: current
                    )
                }
            }
        }
        return true
    }

    func reusableFacePrismPreview(_ context: ToolContext, source: Body,
                                          distance: Double) -> Body? {
        guard context.extrudesFacePrism else { return nil }
        return reusableBRepBody(from: context, source: source, distance: distance,
                                usePreviewTransform: true)
    }

    func performFacePrismCommit(source: Body, after: Body) {
        let validatedAfter: Body
        switch validatedCommitBody(after) {
        case let .success(valid):
            validatedAfter = valid
        case let .failure(error):
            reportFailure(error.message)
            return
        }
        let replace = ReplaceBodyCommand(title: L("Extrude"), before: source, after: validatedAfter)
        session.perform(replace)
        finishToolCommit()
    }
}
