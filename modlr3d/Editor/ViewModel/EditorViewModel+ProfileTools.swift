//
//  EditorViewModel+ProfileTools.swift
//  modlr3d
//
//  Extracted from EditorViewModel.swift: Profile re-pick, extrude/revolve, extrude arrow pill.
//

import Foundation
import SwiftData
import Observation
import os
import simd
import Euclid
import ImageIO

extension EditorViewModel {
    /// Re-enter a profile pick for an existing extrude / draft extrude /
    /// revolve / sweep node: the next tapped sketch fill becomes its profile.
    /// A loft opens in the Loft tool (`beginLoftEdit`). False for other kinds.
    @discardableResult
    func beginFeatureProfileEdit(_ id: FeatureID) -> Bool {
        guard let node = session.document.features.node(id) else { return false }
        switch node.kind {
        case .extrude, .draftExtrude, .revolve, .sweep: break
        case .loft: return beginLoftEdit(id)
        default: return false
        }
        cancelTransientPicks()
        cancelTool()
        selection = Set(node.outputBodyIDs.filter { session.document.body(with: $0) != nil })
        mode = .pickingFeatureProfile(id)
        return true
    }

    func cancelFeatureProfilePick() {
        if case .pickingFeatureProfile = mode { mode = .idle }
    }

    /// The same sketch region: same sketch, same loop entities, same holes —
    /// the seed point and entity order are incidental to how it was tapped.
    static func sameProfile(_ a: ProfileRef, _ b: ProfileRef) -> Bool {
        a.sketchID == b.sketchID
            && Set(a.entityIDs) == Set(b.entityIDs)
            && Set(a.holeEntityIDs.map { Set($0) }) == Set(b.holeEntityIDs.map { Set($0) })
    }

    func handleFeatureProfileTap(featureID: FeatureID, ray: Ray) {
        guard let node = session.document.features.node(featureID) else { cancelFeatureProfilePick(); return }
        // Hidden sketches count too: the sketch an extrude consumed is usually
        // hidden, and the whole point is to point the node at a profile again.
        guard let hit = profileHit(ray: ray, includeHidden: true) else { return }
        let ref = profileRef(profile: hit.profile, holes: hit.holes, sketchID: hit.sketchID)
        let plane = PlaneRef(source: .sketch(hit.sketchID))
        let after: FeatureKind
        switch node.kind {
        case let .extrude(profile, _, distance, symmetric, boolean, _):
            guard !Self.sameProfile(profile, ref) else { cancelFeatureProfilePick(); return }
            // Extra profiles belonged to the old sketch region; the re-pick is one profile.
            after = .extrude(profile: ref, plane: plane, distance: distance,
                             symmetric: symmetric, boolean: boolean, extraProfiles: [])
        case let .draftExtrude(profile, _, distance, taperAngle, symmetric, boolean):
            guard !Self.sameProfile(profile, ref) else { cancelFeatureProfilePick(); return }
            after = .draftExtrude(profile: ref, plane: plane, distance: distance,
                                  taperAngle: taperAngle, symmetric: symmetric, boolean: boolean)
        case let .revolve(profile, _, axis, angle, boolean, elevation):
            guard !Self.sameProfile(profile, ref) else { cancelFeatureProfilePick(); return }
            after = .revolve(profile: ref, plane: plane, axis: axis, angle: angle, boolean: boolean,
                             elevation: elevation)
        case let .sweep(profile, _, spine, boolean, helix, design):
            guard !Self.sameProfile(profile, ref) else { cancelFeatureProfilePick(); return }
            after = .sweep(profile: ref, plane: plane, spine: spine, boolean: boolean, helix: helix,
                           design: design)
        default:
            cancelFeatureProfilePick()
            return
        }
        cancelFeatureProfilePick()
        prepareForHistoryChange()
        // The selection follows only if nothing moved the editor on meanwhile.
        let modeAtCall = mode
        session.editFeature(featureID, to: after) { [weak self] in
            guard let self else { return }
            self.session.save()
            if self.mode == modeAtCall {
                let produced = node.outputBodyIDs.filter { self.session.document.body(with: $0) != nil }
                if let first = produced.first {
                    self.selection = Set(produced)
                    self.mode = .selected(first)
                }
            }
        }
    }

    /// A planar `FaceRef` on `source` from a seed triangle — the signature
    /// `pushPullFaceRef` mints, without needing a tool context.
    func planarFaceRef(on source: Body, seedTriangle seed: Int, bodyRef: BodyRef) -> FaceRef? {
        guard let face = FaceTopology.planarFace(in: source.render, seedTriangle: seed) else { return nil }
        let n = SIMD3<Double>(Double(face.normal.x), Double(face.normal.y), Double(face.normal.z))
        var area = abs(Profile.signedArea(face.outline))
        for hole in face.holes { area -= abs(Profile.signedArea(hole)) }
        let signature = FaceSignature(
            kind: .planar, normal: n, centroid: face.origin,
            area: max(area, 0), planeOffset: simd_dot(n, face.origin))
        let role: FaceRole
        if case .primitive(let spec, _)? = session.document.features.node(bodyRef.producer)?.kind,
           case .box = spec {
            role = .boxFace(Self.boxFace(for: n))
        } else {
            role = .derived(index: 0)
        }
        return FaceRef(body: bodyRef, creator: bodyRef.producer, role: role, signature: signature,
                       elementName: mintElementName(body: source, triangle: seed))
    }

    func handleFeatureFaceTap(featureID: FeatureID, ray: Ray) {
        guard let node = session.document.features.node(featureID),
              let current = Self.faceOperand(of: node.kind),
              let source = featureFaceEditSource
        else { cancelFeatureFacePick(); return }
        guard let hit = HitTester.pickBody(ray: ray, in: scene) else { return }
        // The edit stays on its own body.
        guard hit.bodyID == current.body.bodyID else { return }
        // The document's copy already carries the push / move: re-pick the
        // face on the replayed INPUT (the shell and delete-face edits' trap).
        let originalScene = ViewportScene(bodies: [BodyDrawable(
            id: source.id, renderMesh: source.render, edges: source.edges,
            meshRevision: source.meshRevision, modelMatrix: source.transform.matrixFloat,
            baseColor: SIMD4(0.72, 0.74, 0.78, 1), selectionState: SelectionStateNone.rawValue)])
        guard let originalHit = HitTester.pickBody(ray: ray, in: originalScene),
              let ref = planarFaceRef(on: source, seedTriangle: originalHit.triangleIndex, bodyRef: current.body)
        else {
            errorMessage = L("Tap a flat face — only planar faces can be re-picked here.")
            return
        }
        let after: FeatureKind
        switch node.kind {
        case let .pushPull(_, distance, pushMode): after = .pushPull(face: ref, distance: distance, mode: pushMode)
        case let .moveFace(_, delta): after = .moveFace(face: ref, delta: delta)
        case let .scaleFace(_, factor): after = .scaleFace(face: ref, factor: factor)
        case let .rotateFace(_, angle, axis): after = .rotateFace(face: ref, angle: angle, axis: axis)
        default: cancelFeatureFacePick(); return
        }
        let bodyID = current.body.bodyID
        cancelFeatureFacePick()
        prepareForHistoryChange()
        // The selection follows only if nothing moved the editor on meanwhile.
        let modeAtCall = mode
        session.editFeature(featureID, to: after) { [weak self] in
            guard let self else { return }
            self.session.save()
            if self.mode == modeAtCall {
                if self.session.document.body(with: bodyID) != nil {
                    self.selection = [bodyID]
                    self.mode = .selected(bodyID)
                }
            }
        }
    }

    func handleFeatureBodyTap(featureID: FeatureID, ray: Ray) {
        guard let hit = HitTester.pickBody(ray: ray, in: scene) else { return }
        guard let node = session.document.features.node(featureID) else { cancelFeatureBodyPick(); return }
        // Same rules as a boolean's tool: feature-produced, and produced
        // BEFORE this node so the replay can find it.
        guard let owner = featureNode(owning: hit.bodyID) else {
            errorMessage = L("Only a body created by a feature can be re-picked here — this one is an import or copy.")
            return
        }
        if let ownerIndex = session.document.features.index(of: owner.id),
           let selfIndex = session.document.features.index(of: featureID),
           ownerIndex >= selfIndex {
            errorMessage = L("Pick a body created before this \(Localization.midSentence(node.name)) in the history.")
            return
        }
        let ref = BodyRef(producer: owner.id, bodyID: hit.bodyID)
        let after: FeatureKind
        switch node.kind {
        case let .mirror(body, plane, keepOriginal):
            guard body != ref else { cancelFeatureBodyPick(); return }
            after = .mirror(body: ref, plane: plane, keepOriginal: keepOriginal)
        case let .pattern(body, spec):
            guard body != ref else { cancelFeatureBodyPick(); return }
            after = .pattern(body: ref, spec: spec)
        case let .transform(body, delta):
            guard body != ref else { cancelFeatureBodyPick(); return }
            after = .transform(body: ref, delta: delta)
        default:
            cancelFeatureBodyPick()
            return
        }
        mode = .idle
        prepareForHistoryChange()
        let hitBodyID = hit.bodyID
        // The selection follows only if nothing moved the editor on meanwhile.
        let modeAtCall = mode
        session.editFeature(featureID, to: after) { [weak self] in
            guard let self else { return }
            self.session.save()
            if self.mode == modeAtCall {
                if self.session.document.body(with: hitBodyID) != nil {
                    self.selection = [hitBodyID]
                    self.mode = .selected(hitBodyID)
                }
            }
        }
    }

    func handleBooleanToolTap(kind: BooleanKind, targetID: BodyID, ray: Ray) {
        guard let hit = HitTester.pickBody(ray: ray, in: scene) else { return }
        // Tapping the target itself used to do nothing at all, which after a
        // Union reads as "subtract is broken": the two parts are ONE body
        // now, so the "second one" the user taps is the body being edited
        // (bug report a1ee4e4a, 2026-09-05). Say so.
        guard hit.bodyID != targetID else {
            showNotice(L("That's the body already selected — tap a different body to \(LKey(kind.rawValue)). "
                       + "After a Union the parts are one body; undo the union to \(LKey(kind.rawValue)) them."))
            return
        }
        if let featureID = booleanEditingFeature {
            // Rewrite the node's tool and let the rebuild do the CSG. The tool
            // must be feature-produced (else the node could not replay) and
            // created BEFORE the boolean (replay order), like a fresh boolean.
            guard let node = session.document.features.node(featureID),
                  case let .boolean(nodeKind, target, _) = node.kind
            else { cancelBooleanPicking(); return }
            guard let owner = featureNode(owning: hit.bodyID) else {
                errorMessage = L("Only a body created by a feature can be the tool — this one is an import or copy.")
                return
            }
            if let ownerIndex = session.document.features.index(of: owner.id),
               let selfIndex = session.document.features.index(of: featureID),
               ownerIndex >= selfIndex {
                errorMessage = L("Pick a body created before this \(LKey(nodeKind.rawValue)) in the history.")
                return
            }
            let tools = [BodyRef(producer: owner.id, bodyID: hit.bodyID)]
            booleanEditingFeature = nil
            prepareForHistoryChange()
            session.editFeature(featureID, to: .boolean(kind: nodeKind, target: target, tools: tools)) { [weak self] in
                self?.session.save()
            }
            selection = [targetID]
            mode = .selected(targetID)
            return
        }
        runBoolean(kind, targetID: targetID, toolID: hit.bodyID)
    }

    func runBoolean(_ kind: BooleanKind, targetID: BodyID, toolID: BodyID) {
        guard let target = session.document.body(with: targetID),
              let toolIndex = session.document.bodyIndex(of: toolID)
        else { return }
        let tool = session.document.bodies[toolIndex]

        // A tool that never reaches the target's bounds cannot cut or
        // intersect it. The CSG would hand the target back unchanged and the
        // commit would look like nothing happened — say why instead.
        if kind != .union,
           !Self.worldBounds(of: target).intersects(Self.worldBounds(of: tool)) {
            showNotice(L("“\(tool.name)” doesn't touch “\(target.name)” — move them so they overlap, then \(LKey(kind.rawValue))."))
            return
        }

        isComputingBoolean = true
        mode = .idle
        let token = CancelToken()
        booleanCancelToken = token
        // Snapshot the document generation: the CSG below runs detached, and
        // the "Computing…" card blocks nothing, so the user can undo, delete
        // or move either body meanwhile. Committing the stale result then
        // would bake pre-edit transforms into the document (review, S3).
        let dispatchedChangeCount = session.changeCount

        if OCCTKernel.useOCCTAsSourceOfTruth,
           let targetBrep = target.brep,
           let toolBrep = tool.brep {
            Task { [weak self] in
                let outcome = await Task.detached(priority: .userInitiated) { () -> BooleanBuildOutcome in
                    guard !token.isCancelled else { return .cancelled }
                    guard let copies: (BRepHandle, BRepHandle) = PreviewKernelGate.run({
                        guard let tc = OCCTKernel.deepCopy(targetBrep),
                              let bc = OCCTKernel.deepCopy(toolBrep) else { return nil }
                        return (tc, bc)
                    }) else {
                        return .failed(L("The \(LKey(kind.rawValue)) could not copy the solids."))
                    }
                    #if DEBUG
                    if BooleanRunDebug.buildDelay > 0 {
                        Thread.sleep(forTimeInterval: BooleanRunDebug.buildDelay)
                    }
                    #endif
                    guard !token.isCancelled else { return .cancelled }
                    var targetCopy = target
                    targetCopy.brep = copies.0
                    var toolCopy = tool
                    toolCopy.brep = copies.1
                    #if DEBUG
                    BooleanRunDebug.recordOCCT()
                    #endif
                    return OCCTKernel.withCancelToken(token.occtToken) {
                        switch OCCTKernel.composedBooleanResult(kind, target: targetCopy, tool: toolCopy) {
                        case let .success(result):
                            guard !token.isCancelled else { return .cancelled }
                            var composed = Body(
                                id: target.id,
                                name: target.name,
                                transform: .identity,
                                primitive: nil,
                                euclidMesh: Euclid.Mesh([]),
                                revision: 0
                            )
                            guard composed.adoptBRep(result.handle) else { return .empty }
                            return .body(composed)
                        case let .failure(error):
                            return .failed(L("The \(LKey(kind.rawValue)) failed: \(error.message)"))
                        case nil:
                            return .empty
                        }
                    }
                }.value
                self?.finishBooleanRun(
                    kind: kind, target: target, toolIndex: toolIndex, tool: tool,
                    token: token, dispatchedChangeCount: dispatchedChangeCount, outcome: outcome)
            }
            return
        }

        Task { [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) { () -> BooleanBuildOutcome in
                #if DEBUG
                BooleanRunDebug.recordEuclidFallback()
                #endif
                let mesh = KernelOps.boolean(kind, target: target, tool: tool) {
                    token.isCancelled
                }
                guard !token.isCancelled else { return .cancelled }
                guard !mesh.polygons.isEmpty else { return .empty }
                let before = target.euclidMesh().transformed(by: target.transform.euclid)
                if MeshSeamKit.boolean(mesh, opened: before) {
                    return .failed(MeshSeamKit.refusalMessage(for: target.name))
                }
                return .body(Body(
                    id: target.id,
                    name: target.name,
                    transform: .identity,
                    primitive: nil,
                    euclidMesh: mesh,
                    revision: 0
                ))
            }.value
            self?.finishBooleanRun(
                kind: kind, target: target, toolIndex: toolIndex, tool: tool,
                token: token, dispatchedChangeCount: dispatchedChangeCount, outcome: outcome)
        }
    }

    func finishBooleanRun(
        kind: BooleanKind, target: Body, toolIndex: Int, tool: Body,
        token: CancelToken, dispatchedChangeCount: Int, outcome: BooleanBuildOutcome
    ) {
        if booleanCancelToken === token {
            isComputingBoolean = false
            booleanCancelToken = nil
        }
        guard !token.isCancelled else { return }
        guard session.changeCount == dispatchedChangeCount else {
            showNotice(
                L("The \(LKey(kind.rawValue)) was discarded — the model changed while it was computing.")
            )
            return
        }
        let composed: Body
        switch outcome {
        case .cancelled:
            return
        case .empty:
            errorMessage =
                L("The \(LKey(kind.rawValue)) operation produced no geometry — the bodies may not overlap.")
            return
        case .failed(let message):
            reportFailure(message)
            return
        case .body(let body):
            composed = body
        }
        let boolean = BooleanCommand(
            kind: kind,
            targetBefore: target,
            toolIndex: toolIndex,
            toolBefore: tool,
            result: composed
        )
        // Phase D (Task C2): record a `.boolean` feature node when BOTH the
        // target and tool are feature-produced, so replay can reconstruct
        // them before re-applying the CSG. If either is a non-feature body
        // (import/copy), skip — the node couldn't be faithfully replayed.
        if let node = booleanFeatureNode(kind: kind, target: target, tool: tool) {
            session.perform(CompositeCommand(
                title: LKey(kind.rawValue.capitalized),
                commands: [boolean, AppendFeatureCommand(node: node)]))
        } else {
            session.perform(boolean)
        }
        selection = [target.id]
        mode = .selected(target.id)
        session.scheduleSave()
    }

    func cancelBooleanComputation() {
        booleanCancelToken?.isCancelled = true
        booleanCancelToken = nil
        isComputingBoolean = false
    }

    /// The top pill's Apply: whatever is typed in the Distance field is
    /// what the person means, even without a Return first.
    func applyToolSettled() {
        if extrudeEntry.isFocused || extrudeEntry.padOpen, let outline = toolOutline,
           ToolRailRules.showsExtrudeDistance(
               isExtrudeKind: outline.kind == .extrude, offsetFace: outline.offsetFace,
               isDiameter: outline.cylinderRadius != nil, faceTransformActive: faceTransformActive,
               picking: isPickingProfileTool) {
            guard let typed = ExpressionEvaluator.evaluate(extrudeEntry.text) else {
                errorMessage = L("Couldn't read \"\(extrudeEntry.text)\" as a distance.")
                return
            }
            setExtrudeDistance(AppSettings.shared.unit.mm(fromDisplay: typed))
        }
        showToolOptions = false
        commitTool()
    }

    /// Typed text belongs to the tool it was typed in.
    func resetExtrudeEntryClaim() {
        extrudeEntry.isFocused = false
        extrudeEntry.padOpen = false
    }

    /// The tool pill's Cancel: back to the extrude from a pick, else close.
    func cancelToolFromPill() {
        switch ToolRailRules.cancelRoute(
            pickingRevolveAxis: mode == .pickingRevolveAxis, pickingSweepPath: mode == .pickingSweepPath,
            pickingLoftProfiles: mode == .pickingLoftProfiles) {
        case .revolveAxisPick: cancelRevolveAxisPick()
        case .sweepPathPick: cancelSweepPathPick()
        case .loftProfilePick: cancelLoftProfilePick()
        case .tool:
            // Closing the tool leaves nothing selected; the pick sub-steps
            // above only step back inside the tool.
            cancelToolCommit()
            cancelTool()
            finishToolCancel()
        }
    }

    /// The rail's "Cancel selection": drop the tool and what is picked.
    func cancelToolSelection() {
        showToolOptions = false
        if toolOutline == nil, modifyBodyToolArmed {
            cancelBodyTool()
            return
        }
        cancelToolCommit()
        cancelTool()
        deselectAfterModification()
    }

    /// The profile (with holes) under the ray, across all sketches, with the
    /// world-space hit distance (rays are unit-direction).
    func profileHit(
        ray: Ray, includeHidden: Bool = false
    ) -> (profile: Profile, holes: [Profile], plane: SketchPlane, sketchID: SketchID, distance: Float)? {
        var best: (profile: Profile, holes: [Profile], plane: SketchPlane, sketchID: SketchID, distance: Float)?
        for sketch in session.document.sketches where includeHidden || !sketch.isHidden {
            let plane = sketch.plane
            let planePoint = SIMD3<Float>(Float(plane.origin.x), Float(plane.origin.y), Float(plane.origin.z))
            let n = plane.normal
            let planeNormal = SIMD3<Float>(Float(n.x), Float(n.y), Float(n.z))
            guard let t = ray.intersect(planePoint: planePoint, planeNormal: planeNormal) else {
                continue
            }
            let world = ray.point(at: t)
            let local = plane.toLocal(SIMD3(Double(world.x), Double(world.y), Double(world.z)))
            let candidates = ProfileDetector.profiles(at: local, in: sketch)
            guard let innermost = candidates.first else { continue }
            if best == nil || t < best!.distance {
                let all = ProfileDetector.detectProfiles(in: sketch)
                let holes = ProfileDetector.holes(of: innermost, among: all)
                // A used-up region is not drawn outside its sketch, so it is
                // not there to tap either (re-picks pass includeHidden).
                if !includeHidden, !mode.isSketching,
                   isUsedUp(innermost, holes: holes, sketchID: sketch.id) { continue }
                best = (innermost, holes, plane, sketch.id, t)
            }
        }
        return best
    }

    /// Whether a live feature was built from this region.
    private func isUsedUp(_ profile: Profile, holes: [Profile], sketchID: SketchID) -> Bool {
        featureSeeds(of: sketchID).contains { seed in
            profile.contains(seed) && !holes.contains { $0.contains(seed) }
        }
    }

    /// The closed shapes picked whole among `picked`, as a tap on each one's
    /// fill would give them: a picked shape directly inside another picked one
    /// is its hole, and regions a feature was built from are left out.
    func closedShapes(_ picked: Set<UUID>, in sketch: Sketch) -> [(profile: Profile, holes: [Profile])] {
        let all = ProfileDetector.detectProfiles(in: sketch)
        var shapes: [(profile: Profile, holes: [Profile])] = []
        for profile in all.sorted(by: { abs($0.area) > abs($1.area) })
        where !profile.sourceEntityIDs.isEmpty && profile.sourceEntityIDs.isSubset(of: picked)
            && !shapes.contains(where: { $0.holes.contains { $0.id == profile.id } }) {
            shapes.append((profile, ProfileDetector.holes(of: profile, among: all)))
        }
        return shapes.filter { !isUsedUp($0.profile, holes: $0.holes, sketchID: sketch.id) }
    }

    /// Arm Extrude on closed shapes of one sketch, all of them at once.
    /// False when there are none.
    @discardableResult
    func startExtrude(shapes: [(profile: Profile, holes: [Profile])], of sketch: Sketch) -> Bool {
        guard let first = shapes.first else { return false }
        startExtrude(with: (first.profile, first.holes, sketch.plane, sketch.id, 0),
                     extras: Array(shapes.dropFirst()))
        toolContext?.armedFromSelection = true
        return true
    }

    /// Tap on a filled profile arms the Extrude command at ZERO distance:
    /// just the pull arrow + numeric bar, no geometry until the user drags
    /// the arrow or types a height. Committing at 0 cancels.
    func startExtrude(
        with hit: (profile: Profile, holes: [Profile], plane: SketchPlane, sketchID: SketchID, distance: Float),
        extras: [(profile: Profile, holes: [Profile])] = []
    ) {
        selection.removeAll()
        var context = ToolContext(
            profile: hit.profile,
            holes: hit.holes,
            plane: hit.plane,
            sketchID: hit.sketchID,
            kind: .extrude(distance: 0)
        )
        context.extraProfiles = extras
        context.pickedProfiles = [loftToolSection(hit)] + extras.map {
            loftToolSection(($0.profile, $0.holes, hit.plane, hit.sketchID, 0))
        }
        rebuildToolPreview(&context)
        toolContext = context
        mode = .extruding
    }

    /// Body-mode "Modify" group: arm a 3D-create operation. It starts on the
    /// closed shapes already selected; with none, the next viewport tap on a
    /// sketch region applies it.
    func beginCreate(_ tool: CreateTool) {
        cancelTransientPicks()
        let picks = modelSketchSelection, order = selectedSketchEntityOrder
        cancelTool()
        selection.removeAll()
        if startCreate(tool, from: picks, order: order) {
            selectedSketchEntityIDs.removeAll()
        } else {
            pendingCreateTool = tool
        }
    }

    /// Begin `tool` on a selection made before it. Extrude takes every closed
    /// shape of one sketch, Loft every one as a section; Revolve and Sweep
    /// take a single one, and Sweep the open lines and curves as its path.
    /// False when the selection does not say what to build.
    private func startCreate(_ tool: CreateTool, from picks: [(sketch: Sketch, ids: Set<UUID>)],
                             order: [UUID]) -> Bool {
        let found = picks.map { (sketch: $0.sketch, shapes: closedShapes($0.ids, in: $0.sketch)) }
            .filter { !$0.shapes.isEmpty }
        guard let first = found.first else { return false }
        let count = found.reduce(0) { $0 + $1.shapes.count }
        // What a shape is made of (its holes, and shapes already used up) is
        // no path.
        let outlines = Set(picks.flatMap { pick in
            ProfileDetector.detectProfiles(in: pick.sketch).map(\.sourceEntityIDs)
                .filter { $0.isSubset(of: pick.ids) }.joined()
        })
        switch tool {
        case .extrude:
            guard found.count == 1 else { return false }
            return startExtrude(shapes: first.shapes, of: first.sketch)
        case .revolve:
            guard count == 1, startExtrude(shapes: first.shapes, of: first.sketch) else { return false }
            beginRevolveAxisPick()
        case .sweep:
            guard count == 1, startExtrude(shapes: first.shapes, of: first.sketch) else { return false }
            beginSweepPathPick()
            addSweepPath(order.filter { !outlines.contains($0) })
        case .loft:
            // The sections in the order their shapes were picked.
            func rank(_ section: LoftToolSection) -> Int {
                order.firstIndex { section.input.profile.sourceEntityIDs.contains($0) } ?? order.count
            }
            let sections = found.flatMap { pick in
                pick.shapes.map { loftToolSection(($0.profile, $0.holes, pick.sketch.plane, pick.sketch.id, 0)) }
            }.sorted { rank($0) < rank($1) }
            guard startExtrude(shapes: first.shapes, of: first.sketch), var context = toolContext else { return false }
            context.pickedProfiles = sections
            armFirstPicked(&context)
            toolContext = context
            beginLoftProfilePick()
        }
        return true
    }

    func cancelCreate() { pendingCreateTool = nil }

    /// Consume a pending Modify-group operation on a region tap: build the
    /// extrude context (same as a plain fill tap), then route into the specific
    /// operation's existing pick flow. An empty tap just cancels.
    func applyPendingCreate(_ tool: CreateTool, ray: Ray) {
        pendingCreateTool = nil
        guard let fill = profileHit(ray: ray) else { return }
        selectedImageID = nil
        startExtrude(with: fill)
        switch tool {
        case .extrude: break                 // extrude bar is already up
        case .revolve: beginRevolveAxisPick()
        case .sweep:   beginSweepPathPick()
        case .loft:    beginLoftProfilePick()
        }
    }

    /// Drag starting on the selected face pulls it (push/pull on bodies).
    func beginFacePull(ray: Ray) -> Bool {
        guard case .faceSelected(let bodyID) = mode,
              let context = toolContext,
              let hit = HitTester.pickBody(ray: ray, in: scene),
              hit.bodyID == bodyID,
              context.faceTriangles.contains(hit.triangleIndex)
        else { return false }
        return beginToolDrag(ray: ray)
    }

    func rebuildToolPreview(_ context: inout ToolContext) {
        let mesh: Euclid.Mesh
        switch context.kind {
        case .extrude(let distance):
            if !faceDragInBackground {
                clearApproximateFacePreview()
            }
            // Face push/pull: preview the whole modified body so the viewport
            // matches the committed result (no overlapping-prism z-fighting).
            // The Offset Face bar's Extrude switch is Extrude
            // instead: the face's own prism, added pulled out and cut pushed
            // in, previewed as that prism (below) — moving the face with
            // its round is what Offset Face does.
            if context.isFaceOperation, !context.extrudesFacePrism {
                context.previewReplacesSource = true
                if abs(distance) <= 1e-4 {
                    facePreviewJobs.discardAll()
                    facePreviewSession.clearLatestRequest()
                    faceLatestRequestSkippedValidation = false
                    clearApproximateFacePreview()
                    context.preview = nil
                    context.previewSourceRevision = nil
                    context.isPendingValid = true
                    offsetFaceRefusal = nil
                    return
                }
                let skipValidation = faceDragInBackground && isDraggingFace && !suppressApproximatePreview
                // Offset Face previews its own kernel result: there is no
                // mesh fallback, a refusal shows as a red arrow and a reason.
                if context.isOffsetFace {
                    let inputs = offsetFaceInputs(context, distance: distance,
                                                  skipValidation: skipValidation)
                    // A drag runs the kernel in the background (latest wins);
                    // the result lands in `finishFacePreviewJob`.
                    if faceDragInBackground, case let .success(inputs) = inputs {
                        if !suppressApproximatePreview, !context.reblendsFace {
                            if isFastFaceDragTick {
                                fastFaceDragStopgap(context, source: inputs.source,
                                                    distance: distance, isAdditive: distance > 0)
                            } else {
                                if buildApproximateFacePreview(context, source: inputs.source,
                                                               distance: distance, isAdditive: distance > 0) {
                                    return
                                }
                                clearApproximateFacePreview()
                            }
                        }
                        submitFacePreview(inputs)
                        return
                    }
                    if offsetFaceValueTyped, case let .success(inputs) = inputs {
                        // A typed value: nothing newer-looking than it may
                        // be shown, and nothing here waits for the kernel.
                        // It lands like a released drag's last frame
                        // (`finishFaceDragSettle`), which also ends any drag
                        // state — none can be on while a value is typed.
                        facePreviewJobs.discardAll()
                        facePreviewSession.clearLatestRequest()
                        faceLatestRequestSkippedValidation = false
                        clearApproximateFacePreview()
                        PreviewKernelGate.revoke()
                        submitFacePreview(inputs)
                        facePreviewSession.beginSettlingDrag()
                        return
                    }
                    settleFacePreviewJobs()
                    context.previewRevision += 1
                    let outcome = inputs.flatMap {
                        Self.buildFacePreview($0, id: toolPreviewID,
                                              revision: context.previewRevision, forCommit: false)
                    }
                    applyOffsetFaceOutcome(outcome, distance: distance,
                                           sourceRevision: try? inputs.get().source.meshRevision,
                                           to: &context)
                    return
                }
                // An analytic body previews the commit's own kernel result, so
                // what the drag shows is what Extrude keeps — rounds carried
                // along included, which the mesh preview cannot do.
                if OCCTKernel.useOCCTAsSourceOfTruth, context.cylinderFace == nil,
                   context.booleanOverride == .auto,
                   let sourceID = context.sourceBody,
                   let source = session.document.body(with: sourceID), source.brep != nil {
                    let inputs = pushPullInputs(context, source: source, distance: distance,
                                                skipValidation: skipValidation)
                    if faceDragInBackground, let inputs {
                        if !suppressApproximatePreview {
                            if isFastFaceDragTick {
                                fastFaceDragStopgap(context, source: source,
                                                    distance: distance, isAdditive: distance > 0)
                            } else {
                                if buildApproximateFacePreview(context, source: source,
                                                               distance: distance, isAdditive: distance > 0) {
                                    return
                                }
                                clearApproximateFacePreview()
                            }
                        }
                        submitFacePreview(inputs)
                        return
                    }
                    settleFacePreviewJobs()
                    context.previewRevision += 1
                    if let inputs, case let .success(exact) = Self.buildFacePreview(
                        inputs, id: toolPreviewID, revision: context.previewRevision,
                        forCommit: false) {
                        context.preview = exact
                        context.isPendingValid = true
                        context.lastBuiltDistance = distance
                        context.previewSourceRevision = inputs.source.meshRevision
                        return
                    }
                }
                if !suppressApproximatePreview {
                    clearApproximateFacePreview()
                }
                meshFacePreview(&context, distance: distance)
                return
            }
            // A prism shows beside its body, never in its place — except the
            // face's own prism, whose result is shown below.
            if context.extrudesFacePrism {
                let skipValidation = faceDragInBackground && isDraggingFace && !suppressApproximatePreview
                if abs(distance) <= 1e-4 {
                    clearApproximateFacePreview()
                } else if faceDragInBackground, !suppressApproximatePreview,
                          context.extraProfiles.isEmpty, !context.symmetric,
                          let inputs = facePrismInputs(context, distance: distance,
                                                       skipValidation: skipValidation),
                          case let .prism(_, _, _, _, _, _, _, op, _) = inputs.op,
                          // No mesh stand-in shows an intersection: the exact
                          // job below holds the last result until it lands.
                          op != OCCTKernel.booleanOp(.intersect) {
                    let isAdditive = op != OCCTKernel.booleanOp(.subtract)
                    if isFastFaceDragTick, faceDragShownExact,
                       let shown = toolContext, shown.extrudesFacePrism,
                       shown.previewReplacesSource, let held = shown.preview,
                       Self.sameSide(shown.lastBuiltDistance, distance) {
                        // Fast mode after the first exact result: no main-actor
                        // prism mesh per tick. Hold the last exact result and
                        // submit the exact job; its outcome sets validity.
                        context.preview = held
                        context.previewReplacesSource = true
                        context.prismTool = nil
                        context.isPendingValid = true
                        submitFacePreview(inputs)
                        return
                    } else if isFastFaceDragTick {
                        // Falls through to the exact submission below.
                        fastFaceDragStopgap(context, source: inputs.source,
                                            distance: distance, isAdditive: isAdditive)
                    } else if buildApproximateFacePreview(context, source: inputs.source,
                                                   distance: distance, isAdditive: isAdditive) {
                        context.prismTool = nil
                        return
                    } else {
                        clearApproximateFacePreview()
                    }
                }
            }
            context.previewReplacesSource = false
            context.prismTool = nil
            mesh = extrudeSolidMesh(context, distance: distance)
        case .revolve:
            // The ring's own preview: the mesh at once, the exact off-main.
            refreshRevolvePreview(&context)
            return
        case .sweep:
            // The Sweep tool's own preview: the mesh at once, the exact off-main.
            refreshSweepPreview(&context)
            return
        case .loft:
            // The Loft tool's own preview: the mesh at once, the exact off-main.
            refreshLoftPreview(&context)
            return
        }
        updatePendingValidity(&context, toolMesh: mesh)
        guard !mesh.polygons.isEmpty else {
            if context.extrudesFacePrism {
                facePreviewJobs.discardAll()
                facePreviewSession.clearLatestRequest()
                faceLatestRequestSkippedValidation = false
                context.previewReplacesSource = false
                context.lastBuiltDistance = nil
                context.previewSourceRevision = nil
                context.facePrismRefused = nil
            }
            context.preview = nil
            return
        }
        context.previewRevision += 1
        context.preview = Body(
            id: toolPreviewID,
            name: "Tool Preview",
            transform: .identity,
            primitive: nil,
            euclidMesh: mesh,
            revision: context.previewRevision
        )
        // The Offset Face bar's Extrude: show what the Boolean leaves, the
        // old shape ghosted (report 2026-12-10) — not the
        // prism drawn over an untouched body. The kernel runs like every
        // face preview: in the background during a drag, gated otherwise.
        if context.extrudesFacePrism, case let .extrude(distance) = context.kind {
            context.prismTool = context.preview
            let skipValidation = faceDragInBackground && isDraggingFace && !suppressApproximatePreview
            if let inputs = facePrismInputs(context, distance: distance, skipValidation: skipValidation) {
                if faceDragInBackground {
                    // Hold the last result (or the prism) until this lands.
                    // Never across zero: a cut held while the drag now grows
                    // (or the reverse) would show the wrong result.
                    if let shown = toolContext, shown.extrudesFacePrism,
                       shown.previewReplacesSource, let held = shown.preview,
                       Self.sameSide(shown.lastBuiltDistance, distance) {
                        context.preview = held
                        context.previewReplacesSource = true
                    } else {
                        context.previewReplacesSource = false
                        context.lastBuiltDistance = nil
                        context.previewSourceRevision = nil
                    }
                    submitFacePreview(inputs)
                    return
                }
                settleFacePreviewJobs()
                applyFacePrismOutcome(
                    Self.buildFacePreview(inputs, id: toolPreviewID, revision: context.previewRevision,
                                          forCommit: false),
                    distance: distance, sourceRevision: inputs.source.meshRevision, to: &context)
            } else {
                facePreviewJobs.discardAll()
                facePreviewSession.clearLatestRequest()
                faceLatestRequestSkippedValidation = false
                context.previewReplacesSource = false
                context.lastBuiltDistance = nil
                context.previewSourceRevision = nil
                context.facePrismRefused = nil
            }
        }
    }

    /// A held face-prism result built at `built` may stand in for `distance`
    /// only on the same side of zero (both cut or both grow).
    nonisolated static func sameSide(_ built: Double?, _ distance: Double) -> Bool {
        guard let built else { return false }
        return (built > 0) == (distance > 0)
    }

    /// The Euclid extrude solid for `context` at `distance`.
    func extrudeSolidMesh(_ context: ToolContext, distance: Double) -> Euclid.Mesh {
        var solid = KernelOps.extrude(
            profile: context.profile,
            holes: context.holes,
            in: context.plane,
            distance: distance,
            symmetric: context.symmetric
        )
        for extra in context.extraProfiles {
            solid = solid.union(KernelOps.extrude(
                profile: extra.profile,
                holes: extra.holes,
                in: context.plane,
                distance: distance,
                symmetric: context.symmetric
            ))
        }
        return solid
    }

    func facePrismToolBody(_ context: ToolContext, distance: Double,
                                   revision: UInt64) -> Body? {
        let mesh = extrudeSolidMesh(context, distance: distance)
        guard !mesh.polygons.isEmpty else { return nil }
        return Body(
            id: toolPreviewID,
            name: "Tool Preview",
            transform: .identity,
            primitive: nil,
            euclidMesh: mesh,
            revision: revision
        )
    }

    /// The kernel inputs of a face-prism Extrude preview; nil when the body
    /// has no B-rep or the Result is New Body (the plain prism preview then
    /// stays). Intersect runs here too, off the main actor like the others.
    func facePrismInputs(_ context: ToolContext, distance: Double,
                                 skipValidation: Bool = false) -> FacePreviewInputs? {
        let kind: BooleanKind
        switch context.booleanOverride {
        case .auto: kind = distance > 0 ? .union : .subtract
        case .union: kind = .union
        case .subtract: kind = .subtract
        case .intersect: kind = .intersect
        case .newBody: return nil
        }
        guard OCCTKernel.useOCCTAsSourceOfTruth, abs(distance) > 1e-4,
              let sourceID = context.sourceBody,
              let source = session.document.body(with: sourceID), source.brep != nil
        else { return nil }
        // Only a cut backs off the face: an Intersect started inside the body
        // would keep a 1 µm slab of it when the prism points away.
        let z = OCCTKernel.extrudeZRange(distance: distance, symmetric: context.symmetric,
                                         cut: kind == .subtract)
        return FacePreviewInputs(
            source: source, distance: distance, isOffsetFace: false,
            op: .prism(outer: context.profile.loop, conic: OCCTKernel.ConicSpec(context.profile.kind),
                       segments: context.profile.segments,
                       holes: OCCTKernel.extrudeHoles(context.holes), plane: context.plane,
                       zMin: z.zMin, zMax: z.zMax, booleanOp: OCCTKernel.booleanOp(kind),
                       faceSamplePoint: context.offsetTargets.first?.samplePoint),
            isPrism: true,
            skipValidation: skipValidation)
    }

    /// Show a face-prism Extrude result: the body it leaves, in place of the
    /// body; a refusal shows the plain prism beside it instead.
    func applyFacePrismOutcome(_ outcome: Result<Body, OCCTOpError>, distance: Double,
                                       sourceRevision: UInt64?, to context: inout ToolContext) {
        switch outcome {
        case let .success(body):
            context.preview = body
            context.previewReplacesSource = true
            context.lastBuiltDistance = distance
            context.previewSourceRevision = sourceRevision
            context.facePrismRefused = nil
        case let .failure(error):
            context.preview = context.prismTool
                ?? facePrismToolBody(context, distance: distance, revision: context.previewRevision)
            context.previewReplacesSource = false
            context.lastBuiltDistance = nil
            context.previewSourceRevision = nil
            if let sourceRevision, error.isFinal {
                context.facePrismRefused = (distance, sourceRevision, error.message)
            } else {
                context.facePrismRefused = nil
            }
        }
    }

    /// Operation-validity feedback (spec §18), throttled to preview rebuilds.
    /// Cheap: bounds prefilters; real CSG runs only when a wipeout cut is
    /// plausible. Intersect reads bounds alone.
    func updatePendingValidity(_ context: inout ToolContext, toolMesh: Euclid.Mesh) {
        context.isPendingValid = true
        guard case .extrude(let distance) = context.kind,
              abs(distance) > 1e-4,
              context.booleanOverride != .newBody,
              !toolMesh.polygons.isEmpty
        else { return }

        let toolBounds = toolMesh.bounds
        let n = context.plane.normal
        let sign: Double = distance >= 0 ? 1 : -1
        let sampleWorld = context.plane.toWorld(context.profile.centroid) + n * sign * 0.01
        let sample = Vector(sampleWorld.x, sampleWorld.y, sampleWorld.z)

        var intersectHasOverlap = false
        for target in booleanCandidates(for: context) {
            let bounds = Self.worldBounds(of: target)
            guard toolBounds.intersects(bounds) else { continue }
            switch context.booleanOverride {
            case .intersect:
                // Bounds only: a CSG intersection here ran on the main actor
                // on every preview rebuild. The kernel's result (the face's
                // prism in the background, the commit's scan) refuses an
                // empty one.
                intersectHasOverlap = true
            case .subtract, .auto:
                // Cut wipeout only possible when the tool encloses the body.
                let mayCut = context.booleanOverride == .subtract || bounds.intersects(sample)
                if mayCut, toolBounds.contains(bounds) {
                    let worldTarget = target.euclidMesh().transformed(by: target.transform.euclid)
                    if worldTarget.subtracting(toolMesh).polygons.isEmpty {
                        context.isPendingValid = false
                        return
                    }
                }
            case .union, .newBody:
                break
            }
        }
        if context.booleanOverride == .intersect {
            context.isPendingValid = intersectHasOverlap
        }
    }

    /// Bodies a tool commit could combine with: the pull's source body, or
    /// every body for sketch-profile tools.
    func booleanCandidates(for context: ToolContext) -> [Body] {
        if let source = context.sourceBody {
            return session.document.body(with: source).map { [$0] } ?? []
        }
        // Heavy imported meshes are scenery, never CSG operands
        // (`BooleanCandidacy`) — the scan that took Extrude down.
        return BooleanCandidacy.toolTargets(in: session.document.bodies)
    }

    /// World-space AABB from the render mesh's local AABB (cheap — no Euclid
    /// mesh rebuild).
    nonisolated static func worldBounds(of body: Body) -> Euclid.Bounds {
        let aabb = body.render.localAABB
        var lo = SIMD3<Double>(.infinity, .infinity, .infinity)
        var hi = -lo
        for i in 0..<8 {
            let corner = SIMD3<Double>(
                Double((i & 1) == 0 ? aabb.min.x : aabb.max.x),
                Double((i & 2) == 0 ? aabb.min.y : aabb.max.y),
                Double((i & 4) == 0 ? aabb.min.z : aabb.max.z)
            )
            let world = body.transform.applying(to: corner)
            lo = simd_min(lo, world)
            hi = simd_max(hi, world)
        }
        return Euclid.Bounds(
            min: Vector(lo.x, lo.y, lo.z),
            max: Vector(hi.x, hi.y, hi.z)
        )
    }

    /// While extruding a sketch profile, tapping another fill in the same
    /// sketch adds it to the tool (multi-profile extrude). At distance 0 a
    /// fill of another sketch is picked too (for Loft), and with more than
    /// one picked a tap on a picked one takes it out.
    func addProfileToExtrude(ray: Ray) -> Bool {
        // A Done is looking for touched bodies: the profiles are fixed meanwhile.
        guard !isComputingFaceCommit else { return false }
        guard var context = toolContext, case .extrude(let distance) = context.kind,
              let sketchID = context.sketchID, context.sourceBody == nil,
              let hit = profileHit(ray: ray),
              !hit.profile.sourceEntityIDs.isEmpty
        else { return false }
        let atZero = abs(distance) <= 1e-4
        if context.pickedProfiles.isEmpty {
            context.pickedProfiles = [LoftToolSection(
                ref: .profile(profileRef(profile: context.profile, holes: context.holes, sketchID: sketchID)),
                input: LoftSectionInput(profile: context.profile, holes: context.holes, plane: context.plane),
                sketchID: sketchID)]
        }
        let ids = hit.profile.sourceEntityIDs
        if let index = context.pickedProfiles.firstIndex(where: {
            $0.sketchID == hit.sketchID && $0.input.profile.sourceEntityIDs == ids
                && $0.input.profile.contains(hit.profile.interiorPoint)
        }) {
            if context.armedFromSelection, atZero, context.pickedProfiles.count == 1 {
                toolContext?.armedFromSelection = false
                return true
            }
            // A single pick, or one at a distance, falls through to commit.
            guard atZero, context.pickedProfiles.count > 1 else { return false }
            context.pickedProfiles.remove(at: index)
            armFirstPicked(&context)
        } else if context.armedFromSelection, atZero, context.pickedProfiles.count == 1,
                  hit.sketchID == sketchID,
                  hit.holes.contains(where: { $0.sourceEntityIDs == context.profile.sourceEntityIDs }) {
            // The shape just drawn is this fill's hole: both together would
            // fill it, so the tap goes over to the fill.
            context.pickedProfiles = [loftToolSection(hit)]
            armFirstPicked(&context)
        } else if hit.sketchID == sketchID {
            // Tapping an already-included fill falls through to commit.
            guard context.profile.sourceEntityIDs != ids,
                  !context.extraProfiles.contains(where: { $0.profile.sourceEntityIDs == ids })
            else { return false }
            context.extraProfiles.append((hit.profile, hit.holes))
            context.pickedProfiles.append(loftToolSection(hit))
        } else {
            // Another sketch: only before anything is pulled, and not through
            // a body in front of it (as `selectFaceOrBody`).
            guard atZero else { return false }
            if let body = HitTester.pickBody(ray: ray, in: scene),
               hit.distance > body.distance * 1.001 + 1e-2 { return false }
            context.pickedProfiles.append(loftToolSection(hit))
        }
        context.armedFromSelection = false
        rebuildToolPreview(&context)
        toolContext = context
        return true
    }

    /// Arm the tool on the first picked profile, with the others of its sketch.
    private func armFirstPicked(_ context: inout ToolContext) {
        guard let first = context.pickedProfiles.first else { return }
        context.profile = first.input.profile
        context.holes = first.input.holes
        context.plane = first.input.plane
        context.sketchID = first.sketchID
        context.extraProfiles = context.pickedProfiles.dropFirst()
            .filter { $0.sketchID == first.sketchID }
            .map { ($0.input.profile, $0.input.holes) }
    }

    func setExtrudeDistance(_ distance: Double) {
        guard var context = toolContext, case .extrude(let current) = context.kind,
              !isComputingFaceCommit, !context.spansSketches else { return }
        // A pan delivers `.changed` at up to the display rate; snapping and
        // sub-pixel jitter make many consecutive events resolve to the SAME
        // distance. Skip the (expensive) CSG rebuild when nothing moved so the
        // drag stays responsive instead of backing up behind redundant rebuilds.
        guard abs(distance - current) > 1e-6 else { return }
        context.kind = .extrude(distance: distance)
        rebuildToolPreview(&context)
        toolContext = context
    }

    func sourceScale(_ context: ToolContext) -> Double {
        context.sourceBody.flatMap { session.document.body(with: $0) }?.transform.scale ?? 1
    }

    func beginExtrudeArrowEdit() { editingExtrudeArrow = true }

    /// Commit a typed value from the on-arrow pill: set the distance/diameter
    /// (Enter commits the feature, matching the bottom bar).
    func commitExtrudeArrowEdit(_ text: String) {
        defer { editingExtrudeArrow = false }
        if case .pickingPlaneReferences = mode {
            commitPlaneOffsetArrowEdit(text)
            return
        }
        if case .pickingShellFaces = mode {
            commitShellArrowEdit(text)
            return
        }
        guard let typed = ExpressionEvaluator.evaluate(text),
              let context = toolContext, case .extrude = context.kind
        else { return }
        // The pill shows and edits the DISPLAY unit; the tool works in mm.
        let value = AppSettings.shared.unit.mm(fromDisplay: typed)
        if context.isOffsetFace {
            // Offset Face's pill reads like its bar: signed, or a radius.
            if !setOffsetFaceDisplayValue(value) {
                showNotice(L("That value can't be reached by offsetting this face."))
                return
            }
        } else if let cyl = context.cylinderFace {
            setExtrudeDistance(value / 2 - cyl.radius)
        } else {
            // Honor an explicitly typed sign ("-5" pushes inward); when no sign
            // is typed, keep the current drag direction (the pill shows |dist|).
            let hasExplicitSign = text.contains("-") || text.contains("+")
            let signed: Double
            if hasExplicitSign {
                signed = value
            } else {
                signed = (context.distance ?? 0) < 0 ? -abs(value) : abs(value)
            }
            setExtrudeDistance(context.symmetric ? signed / 2 : signed)
        }
        commitTool()
    }

    func cancelExtrudeArrowEdit() { editingExtrudeArrow = false }

    /// Whether `end` would resolve for the armed extrude: something lies
    /// ahead along the current direction (Blind always does). The same
    /// query `resolveExtrudeEnd` makes, without applying it or reporting.
    func extrudeEndAvailable(_ end: ExtrudeEnd) -> Bool {
        if end == .blind { return true }
        guard let context = toolContext, case .extrude(let current) = context.kind else { return false }
        let sign: Double = current < 0 ? -1 : 1
        return ExtrudeEndKit.resolve(end, plane: context.plane, seed: context.profile.centroid,
                                     direction: sign * context.plane.normal,
                                     symmetric: context.symmetric,
                                     bodies: session.document.bodies) != nil
    }

    /// Extrude end condition (Through All / Up To Next): resolve it against
    /// the document's bodies from the profile's centroid along the current
    /// direction, apply it as the tool's distance and return the value in
    /// mm (signed like the current distance). nil when nothing lies ahead —
    /// the caller tells the person and leaves the distance alone.
    @discardableResult
    func resolveExtrudeEnd(_ end: ExtrudeEnd) -> Double? {
        guard let context = toolContext, case .extrude(let current) = context.kind else { return nil }
        let sign: Double = current < 0 ? -1 : 1
        let direction = sign * context.plane.normal
        guard let mm = ExtrudeEndKit.resolve(end, plane: context.plane, seed: context.profile.centroid,
                                             direction: direction, symmetric: context.symmetric,
                                             bodies: session.document.bodies) else {
            errorMessage = L("\(end.title): nothing ahead of the sketch along the extrude direction.")
            return nil
        }
        // With Symmetric on the field is per side; Through All resolved the
        // farther reach already, so it is the per-side value as it stands.
        let signed = sign * mm
        setExtrudeDistance(signed)
        return signed
    }

    func setExtrudeSymmetric(_ symmetric: Bool) {
        guard !isComputingFaceCommit else { return }
        guard var context = toolContext, case .extrude = context.kind,
              context.symmetric != symmetric
        else { return }
        context.symmetric = symmetric
        rebuildToolPreview(&context)
        toolContext = context
    }

    func setBooleanOverride(_ result: BooleanOverride) {
        guard !isComputingFaceCommit, !isComputingRevolveCommit, !isComputingSweepCommit,
              !isComputingLoftCommit else { return }
        guard var context = toolContext, context.booleanOverride != result else { return }
        context.booleanOverride = result
        context.resultSettled = true
        // Validity depends on the pending result kind.
        rebuildToolPreview(&context)
        toolContext = context
    }

    /// Signed degrees, ±360 flat or many turns elevated (`applyRevolveAngle`):
    /// the mesh at once, the exact build off the main actor.
    func setRevolveAngle(_ angle: Double) {
        revolveActiveHandle = .angle
        applyRevolveAngle(angle)
    }

    /// Signed mm along the axis, 0 flat (`applyRevolveElevation`).
    func setRevolveElevation(_ elevation: Double) {
        revolveActiveHandle = .elevation
        applyRevolveElevation(elevation)
    }

    /// Commits whichever profile tool is active (extrude or revolve).
    func commitTool() {
        // A commit already waiting for the kernel: further input is ignored.
        guard !isComputingFaceCommit else { return }
        cancelApproxPauseTimer()
        cachedPullWorldBody = nil
        // A late background preview must neither land on the committed
        // body nor run the kernel while the commit does. Offset Face,
        // analytic Push/Pull and Face-Prism Extrude handle their own jobs
        // without blocking the main actor.
        let handlesOwnJobs: Bool
        if let context = toolContext, context.isFaceOperation, case .extrude = context.kind {
            handlesOwnJobs = true
        } else if toolContext?.angle != nil || toolContext?.sweepDesign != nil || toolContext?.loftDesign != nil {
            // Revolve, Sweep and Loft wait for their own exact build without blocking.
            handlesOwnJobs = true
        } else {
            handlesOwnJobs = false
        }
        if !handlesOwnJobs { settleFacePreviewJobs() }
        guard let context = toolContext else {
            cancelTool()
            return
        }
        switch context.kind {
        case .extrude(let distance):
            commitExtrude(context, distance: distance)
        case .revolve:
            commitRevolveWhenReady()
        case .sweep:
            commitSweepWhenReady()
        case .loft:
            commitLoftWhenReady()
        }
    }
}
