//
//  EditorViewModel+ShellAndDirect.swift
//  modlr3d
//
//  Extracted from EditorViewModel.swift: Shell, Delete Face, Replace Face, Imprint Edge, Pattern.
//

import Foundation
import SwiftData
import Observation
import os
import simd
import Euclid
import ImageIO

extension EditorViewModel {
    /// Arm Shell from the Modify palette: the next taps toggle planar faces
    /// open; the shell bar drives the wall thickness.
    func beginShell() {
        // Capture picked faces before cancelling the armed tool or passive
        // picks. Do not rely on `currentMixedState()`, which returns nil when
        // the face tool has a pending distance (that distance is discarded).
        var picked: [(bodyID: BodyID, triangles: [Int])] = []
        switch mode {
        case .faceSelected, .extruding:
            if let context = toolContext,
               let sourceBody = context.sourceBody,
               context.sketchID == nil,
               context.loftDesign == nil,
               context.stepEdit == nil {
                let sets = context.offsetTargets.isEmpty
                    ? [context.faceTriangles]
                    : context.offsetTargets.map(\.triangles)
                for triangles in sets where !triangles.isEmpty {
                    picked.append((bodyID: sourceBody, triangles: triangles))
                }
            }
        default:
            break
        }
        for item in livePick.faces where !item.triangles.isEmpty {
            guard let body = session.document.body(with: item.bodyID),
                  body.meshRevision == item.meshRevision else { continue }
            picked.append((bodyID: item.bodyID, triangles: item.triangles))
        }

        // Resolve captured faces against live bodies before cancelling state.
        let pickedBodyIDs = Set(picked.map(\.bodyID))
        var resolvedBodyID: BodyID?
        var resolvedFaces: [PlanarFace] = []
        var sawCurvedFace = false
        if pickedBodyIDs.count == 1,
           let targetID = pickedBodyIDs.first,
           let body = session.document.body(with: targetID) {
            resolvedBodyID = targetID
            var seenKeys = Set<Set<Int>>()
            for entry in picked {
                guard let seed = entry.triangles.first else { continue }
                guard let face = FaceTopology.planarFace(in: body.render, seedTriangle: seed),
                      entry.triangles.count <= face.triangles.count else {
                    sawCurvedFace = true
                    continue
                }
                let key = Set(face.triangles)
                if seenKeys.insert(key).inserted {
                    resolvedFaces.append(face)
                }
            }
        }

        cancelTransientPicks()
        cancelTool()

        if pickedBodyIDs.count > 1 {
            shellSelectedFaces = []
            shellBodyID = nil
        } else if let targetID = resolvedBodyID {
            shellBodyID = targetID
            shellSelectedFaces = resolvedFaces
            if sawCurvedFace {
                errorMessage = L("Only flat faces can be opened — tap a planar face.")
            }
        } else {
            shellSelectedFaces = []
            shellBodyID = selection.count == 1 ? selection.first : nil
        }

        suppressShellPreviewUpdate = true
        shellThickness = shellBodyID
            .flatMap { session.document.body(with: $0) }
            .map(Self.defaultShellThickness(for:)) ?? 2
        shellCorner = .sharp
        suppressShellPreviewUpdate = false
        shellPreview = nil
        mode = .pickingShellFaces
        updateShellPreview()
    }

    /// Re-enter face picking for an existing shell, seeded with the open faces
    /// and thickness it already has — the History row's "Edit Faces", the
    /// same additive edit mode as `beginBlendEdit`. Faces resolve against the
    /// body the feature CONSUMED (`DocumentSession.inputBody`), never the
    /// hollow result. False when the node is not a shell or its input cannot
    /// be replayed.
    @discardableResult
    func beginShellEdit(_ id: FeatureID) -> Bool {
        guard let node = session.document.features.node(id),
              case let .shell(bodyRef, openFaces, thickness, corner) = node.kind
        else { return false }
        guard let source = session.inputBody(for: id, bodyID: bodyRef.bodyID) else {
            reportFailure(L("Couldn't rebuild the shape this shell started from."))
            return false
        }
        cancelTransientPicks()
        cancelTool()
        // Unresolvable faces are dropped, not fatal: re-picking is the repair.
        let naming = SignatureNaming()
        shellSelectedFaces = openFaces.compactMap { naming.resolve($0, in: source, table: nil)?.planar }
        shellEditingFeature = id
        shellEditBodyRef = bodyRef
        shellEditSource = source
        shellBodyID = bodyRef.bodyID
        suppressShellPreviewUpdate = true
        shellThickness = thickness.value
        shellCorner = corner ?? .round  // nil: written before corners, built round
        suppressShellPreviewUpdate = false
        shellPreview = nil
        mode = .pickingShellFaces
        updateShellPreview()
        return true
    }

    /// 2 mm, clamped to a quarter of the body's smallest extent so the default
    /// never eats the body (a 2 mm plate would otherwise arm invalid).
    private static func defaultShellThickness(for body: Body) -> Double {
        let aabb = body.render.localAABB
        let size = aabb.max - aabb.min
        let minDim = Double(min(size.x, min(size.y, size.z))) * body.transform.scale
        guard minDim > 1e-6 else { return 2 }
        let fitted = min(2, minDim / 4)
        // Round to a tidy 0.1 mm step so the bar shows a friendly number.
        return max(0.1, (fitted * 10).rounded() / 10)
    }

    // MARK: Shell arrow drag and value pill

    /// A snapped drag value with -0 cleaned to 0.
    nonisolated static func shellDragValue(snapped: Double) -> Double {
        snapped == 0 ? 0 : snapped
    }

    /// A value typed into the arrow's pill, in the display unit, its sign as
    /// typed; then applied like the Thickness field's submit (a typed 0 only
    /// sets it — there is nothing to apply).
    func commitShellArrowEdit(_ text: String) {
        guard !isComputingShellCommit,
              let typed = ExpressionEvaluator.evaluate(text) else { return }
        let value = AppSettings.shared.unit.mm(fromDisplay: typed)
        shellThickness = value == 0 ? 0 : value
        guard abs(shellThickness) > 1e-6 else { return }
        applyBodyTool()
    }

    /// Close every open face (the options form's chip "x").
    func clearShellFaces() {
        guard case .pickingShellFaces = mode, !isComputingShellCommit,
              !shellSelectedFaces.isEmpty else { return }
        shellSelectedFaces = []
        updateShellPreview()
    }

    /// One options-form step (0.1 in the DISPLAY unit), rounded so repeated
    /// steps don't accumulate float dust. Returns millimetres.
    nonisolated static func shellSteppedThickness(_ mm: Double, by steps: Int,
                                                  unit: DisplayUnit) -> Double {
        let shown = unit.display(fromMM: mm)
        let next = ((shown * 10).rounded() + Double(steps)) / 10
        let result = unit.mm(fromDisplay: next)
        return abs(result) < 1e-12 ? 0 : result
    }

    func stepShellThickness(by steps: Int) {
        guard !isComputingShellCommit else { return }
        shellThickness = Self.shellSteppedThickness(shellThickness, by: steps,
                                                    unit: AppSettings.shared.unit)
    }

    /// User-facing Cancel: drop the pick and leave nothing selected.
    func cancelShell() {
        guard case .pickingShellFaces = mode else { return }
        resetShellState()
        finishToolCancel()
    }

    /// Internal reset (delete / undo / arming another tool): clears the shell
    /// state WITHOUT touching `selection` (same contract as `resetBlendState`).
    func resetShellState() {
        abandonShellCommit()
        settleShellPreviewJobs()
        clearApproximateShellPreview()
        approxShellPlanGeneration &+= 1   // a plan still building is dropped
        approxShellPlan = nil
        approxShellPlanPending = nil
        isDraggingShellThickness = false
        shellDragExactTooSlow = false
        shellDragShownExact = false
        shellPreviewHeld = false
        clearShellDragLimitState()
        cancelShellInwardCapSearch()
        shellLatestRequestSkippedValidation = false
        shellOpenPointsCache = nil
        shellArrowAnchorCache = nil
        shellPreviewSourceCopy = FacePreviewSourceCopy()
        shellSelectedFaces = []
        shellBodyID = nil
        shellPreview = nil
        shellLastBuilt = nil
        shellPreviewSourceRevision = nil
        shellPreviewRefused = nil
        shellEditingFeature = nil
        shellEditBodyRef = nil
        shellEditSource = nil
        shellDragStartThickness = nil
        if case .pickingShellFaces = mode {
            editingExtrudeArrow = false
            mode = .idle
        }
    }

    /// Tap while Shell is armed: pick the body, toggle the tapped planar face
    /// open/closed. Switching bodies restarts the pick on the new body.
    func handleShellFaceTap(ray: Ray) {
        guard !isComputingShellCommit else { return }
        guard let hit = HitTester.pickBody(ray: ray, in: scene) else { return }
        // Editing an existing shell: faces come from the CONSUMED body (the
        // document's copy is already hollow), and the edit stays on its body.
        let editing = shellEditingFeature != nil
        if editing && hit.bodyID != shellBodyID { return }
        guard let body = editing ? shellEditSource : session.document.body(with: hit.bodyID)
        else { return }
        if shellBodyID != hit.bodyID {
            settleShellPreviewJobs()
            clearApproximateShellPreview()
            approxShellPlanGeneration &+= 1   // the old body's plan is dropped
            approxShellPlan = nil
            approxShellPlanPending = nil
            shellPreviewHeld = false
            clearShellDragLimitState()
            cancelShellInwardCapSearch()
            isDraggingShellThickness = false
            shellBodyID = hit.bodyID
            shellSelectedFaces = []
            shellPreview = nil
            shellLastBuilt = nil
            shellPreviewSourceRevision = nil
            shellPreviewRefused = nil
            shellDragStartThickness = nil
            suppressShellPreviewUpdate = true
            shellThickness = Self.defaultShellThickness(for: body)
            suppressShellPreviewUpdate = false
        }
        // While the live preview replaces the body in `scene`, the hit's
        // triangle index refers to the PREVIEW mesh. Re-pick against the
        // ORIGINAL body so the face comes from the mesh the shell recomputes
        // from — this is also what makes tapping an already-open face (through
        // the preview's hole) toggle it closed again.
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
                  in: body.render, seedTriangle: originalHit.triangleIndex) else {
            errorMessage = L("Only flat faces can be opened — tap a planar face.")
            return
        }
        // Toggle: same triangle set already picked → close it again.
        let key = Set(face.triangles)
        if let idx = shellSelectedFaces.firstIndex(where: { Set($0.triangles) == key }) {
            shellSelectedFaces.remove(at: idx)
        } else {
            shellSelectedFaces.append(face)
        }
        updateShellPreview()
    }

    /// Apply the shell: replace the body's mesh and record a `.shell` feature
    /// node so it rebuilds parametrically. Open faces pin by geometric
    /// signature against the owning feature's body (same scheme as push/pull).
    func commitShell() {
        guard !isComputingShellCommit else { return }
        cancelApproxShellPauseTimer()
        guard case .pickingShellFaces = mode,
              let bodyID = shellBodyID,
              let source = session.document.body(with: bodyID),
              abs(shellThickness) > 1e-6,
              let currentInput = currentShellSessionInput
        else { return }

        // Editing an existing node: change the node and let the rebuild
        // produce the geometry (as `commitBlend` does while editing). The
        // live-preview path below would REPLACE the body and append a second
        // shell node on top of the first.
        if let featureID = shellEditingFeature, let bodyRef = shellEditBodyRef,
           let input = shellEditSource {
            settleShellPreviewJobs()
            let faceRefs = shellSelectedFaces.map {
                Self.shellFaceRef(face: $0, bodyRef: bodyRef, creator: bodyRef.producer,
                                  elementName: mintElementName(body: input, triangle: $0.triangles.first))
            }
            // A thickness left as it was keeps its variable.
            var wall = Expr(value: shellThickness)
            if case let .shell(_, _, old, _)? = session.document.features.node(featureID)?.kind {
                wall = old.setting(shellThickness)
            }
            let after = FeatureKind.shell(
                body: bodyRef, openFaces: faceRefs, thickness: wall,
                corner: shellCorner)
            prepareForHistoryChange()
            resetShellState()
            session.editFeature(featureID, to: after) { [weak self] in
                self?.session.scheduleSave()
            }
            deselectAfterModification()
            return
        }

        if OCCTKernel.useOCCTAsSourceOfTruth, source.brep != nil {
            if let refused = shellPreviewRefused,
               refused.input.matches(currentInput),
               refused.sourceRevision == source.meshRevision {
                reportFailure(refused.message.isEmpty
                    ? L("The shell produced no geometry — try a thinner wall.")
                    : refused.message)
                return
            }
            // Reuse only a validated exact result of exactly this input: a
            // drag tick's unvalidated B-rep, a held one or the mesh never.
            if var preview = shellPreview, !shellPreviewHeld,
               shellPreviewSourceRevision == source.meshRevision,
               shellLastBuilt?.matches(currentInput) == true,
               let brep = preview.brep, OCCTKernel.isKnownValid(brep) {
                if !shellPreviewJobs.isIdle {
                    shellPreviewJobs.discardAll()
                    shellPreviewSession.clearLatestRequest()
                    PreviewKernelGate.revoke()
                    shellPreviewSession.deferCommitUntilIdle(currentInput)
                    return
                }
                preview.meshRevision = 0
                performShellCommit(bodyID: bodyID, thickness: shellThickness,
                                   corner: shellCorner, source: source, after: preview)
                return
            }
            if !shellPreviewJobs.isIdle,
               shellPreviewSession.latestRequestInput?.matches(currentInput) == true,
               !shellLatestRequestSkippedValidation {
                shellPreviewSession.deferCommitUntilIdle(currentInput)
                return
            }
            let inputs = shellInputs(source: source)
            let thickness = shellThickness
            let corner = shellCorner
            shellPreviewJobs.discardAll()
            shellLatestRequestSkippedValidation = false
            clearApproximateShellPreview()
            shellDragStartThickness = nil
            isDraggingShellThickness = false
            PreviewKernelGate.revoke()
            let token = shellPreviewSession.beginDetachedCommit()
            let dispatchedChangeCount = session.changeCount
            Task { [weak self] in
                let built = await Task.detached(priority: .userInitiated) {
                    Self.buildShell(inputs, revision: 0, privateCopy: true, cancelToken: token.occtToken)
                }.value
                guard let self, self.shellPreviewSession.finishDetachedCommit(token) else { return }
                guard case .pickingShellFaces = self.mode,
                      self.currentShellSessionInput?.matches(currentInput) == true,
                      self.session.changeCount == dispatchedChangeCount,
                      let live = self.session.document.body(with: bodyID),
                      live.meshRevision == source.meshRevision else { return }
                if let after = built.body {
                    self.performShellCommit(bodyID: bodyID, thickness: thickness,
                                            corner: corner, source: live, after: after)
                } else {
                    self.reportFailure(built.failure
                        ?? L("The shell produced no geometry — try a thinner wall."))
                }
            }
            return
        }

        settleShellPreviewJobs()
        clearApproximateShellPreview()
        let after: Body
        if var preview = shellPreview, !shellPreviewHeld,
           shellLastBuilt?.matches(currentInput) == true {
            preview.meshRevision = 0 // assigned by the command
            after = preview
        } else if let computed = Self.buildShell(shellInputs(source: source), revision: 0).body {
            after = computed
        } else {
            reportFailure(L("The shell produced no geometry — try a thinner wall."))
            // A failed commit is not a Cancel: the body stays selected.
            resetShellState()
            if session.document.body(with: bodyID) != nil {
                mode = .selected(bodyID)
                selection = [bodyID]
            } else {
                mode = .idle
            }
            return
        }
        performShellCommit(bodyID: bodyID, thickness: shellThickness, corner: shellCorner,
                           source: source, after: after)
    }

    /// Abandon a shell commit waiting for the kernel ("Cancel" on the card).
    func cancelShellCommit() {
        abandonShellCommit()
    }

    func abandonShellCommit() {
        shellPreviewSession.abandonCommit()
    }

    func performShellCommit(bodyID: BodyID, thickness: Double, corner: ShellCorner,
                                    source: Body, after: Body) {
        let replace = ReplaceBodyCommand(title: L("Shell"), before: source, after: after)

        // Parametric node only for a feature-owned body (same rule as blends).
        if let owner = featureNode(owning: bodyID) {
            let bodyRef = BodyRef(producer: owner.id, bodyID: bodyID)
            let faceRefs = shellSelectedFaces.map {
                Self.shellFaceRef(face: $0, bodyRef: bodyRef, creator: owner.id,
                                  elementName: mintElementName(
                                      body: source,
                                      triangle: $0.triangles.first))
            }
            let node = FeatureNode(
                name: L("Shell"),
                kind: .shell(
                    body: bodyRef, openFaces: faceRefs,
                    thickness: Expr(value: thickness), corner: corner),
                outputBodyIDs: [bodyID])
            session.perform(CompositeCommand(
                title: L("Shell"), commands: [replace, AppendFeatureCommand(node: node)]))
        } else {
            session.perform(replace)
        }
        resetShellState()
        deselectAfterModification()
        session.scheduleSave()
    }

    /// Arm Delete Face from the Modify palette. The next taps toggle faces.
    func beginDeleteFace() {
        cancelTransientPicks()
        cancelTool()
        deleteFaceTargets = []
        deleteFaceBodyID = selection.count == 1 ? selection.first : nil
        deleteFacePreview = nil
        mode = .pickingDeleteFaces
    }

    /// Re-enter face picking for an existing delete-face node, seeded with
    /// the faces it removes — "Edit Faces" on its History row. Faces resolve
    /// against the consumed body (the document's copy no longer has them).
    @discardableResult
    func beginDeleteFaceEdit(_ id: FeatureID) -> Bool {
        guard let node = session.document.features.node(id),
              case let .deleteFace(bodyRef, faces) = node.kind
        else { return false }
        guard let source = session.inputBody(for: id, bodyID: bodyRef.bodyID) else {
            reportFailure(L("Couldn't rebuild the shape this delete started from."))
            return false
        }
        cancelTransientPicks()
        cancelTool()
        let naming = SignatureNaming()
        deleteFaceTargets = faces.compactMap { ref in
            guard let resolved = naming.resolve(ref, in: source, table: nil),
                  let seed = resolved.planar?.triangles.first ?? resolved.cylinder?.triangles.first
            else { return nil }
            return DeleteFaceKit.target(in: source.render, seedTriangle: seed)
        }
        deleteFaceEditingFeature = id
        deleteFaceEditBodyRef = bodyRef
        deleteFaceEditSource = source
        deleteFaceBodyID = bodyRef.bodyID
        deleteFacePreview = nil
        mode = .pickingDeleteFaces
        updateDeleteFacePreview()
        return true
    }

    /// User-facing Cancel: drop the pick and leave nothing selected.
    func cancelDeleteFace() {
        guard case .pickingDeleteFaces = mode else { return }
        resetDeleteFaceState()
        finishToolCancel()
    }

    /// Internal reset (delete / undo / arming another tool): clears the pick
    /// WITHOUT touching `selection` (same contract as `resetShellState`).
    func resetDeleteFaceState() {
        deleteFaceTargets = []
        deleteFaceBodyID = nil
        deleteFacePreview = nil
        deleteFaceEditingFeature = nil
        deleteFaceEditBodyRef = nil
        deleteFaceEditSource = nil
        if case .pickingDeleteFaces = mode { mode = .idle }
    }

    /// Tap while Delete Face is armed: pick the body, toggle the tapped face.
    /// Switching bodies restarts the pick on the new one.
    func handleDeleteFaceTap(ray: Ray) {
        guard let hit = HitTester.pickBody(ray: ray, in: scene) else { return }
        // Editing an existing delete: faces come from the CONSUMED body, and
        // the edit stays on its body (same rule as the shell and blend edits).
        let editing = deleteFaceEditingFeature != nil
        if editing && hit.bodyID != deleteFaceBodyID { return }
        guard let body = editing ? deleteFaceEditSource : session.document.body(with: hit.bodyID)
        else { return }
        if deleteFaceBodyID != hit.bodyID {
            deleteFaceBodyID = hit.bodyID
            deleteFaceTargets = []
            deleteFacePreview = nil
        }
        guard body.brep != nil else {
            // Say why, once, instead of letting every tap do nothing.
            showNotice(L("Delete Face needs an analytic body — this one is mesh-only."))
            return
        }
        // The live preview stands in for the body in `scene`, so the hit's
        // triangle index refers to the PREVIEW mesh. Re-pick against the
        // ORIGINAL so the face comes from the mesh the heal recomputes from —
        // this is also what lets a second tap un-pick a face that the preview
        // has already removed (same trap as the shell pick).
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
              let target = DeleteFaceKit.target(
                  in: body.render, seedTriangle: originalHit.triangleIndex) else {
            showNotice(L("That surface isn't a face this tool can remove."))
            return
        }
        if let idx = deleteFaceTargets.firstIndex(of: target) {
            deleteFaceTargets.remove(at: idx)
        } else {
            deleteFaceTargets.append(target)
        }
        updateDeleteFacePreview()
    }

    /// The healed solid for the current pick, or nil when OCCT cannot close
    /// the gap. Shared by the preview and the commit so what you see is what
    /// you get.
    func healedBody(source: Body, revision: UInt64) -> Body? {
        guard let brep = source.brep, !deleteFaceTargets.isEmpty else { return nil }
        guard let healed = OCCTKernel.removingFaces(
            brep,
            at: deleteFaceTargets.map(\.samplePoint),
            tolerance: OCCTKernel.matchTolerance(for: brep)) else { return nil }
        var result = Body(
            id: source.id, name: source.name, transform: source.transform,
            primitive: nil, euclidMesh: Euclid.Mesh([]), revision: revision)
        guard result.adoptBRep(healed) else { return nil }
        return result
    }

    func updateDeleteFacePreview() {
        guard case .pickingDeleteFaces = mode,
              deleteFaceBodyID != nil,
              let source = deleteFaceSourceBody
        else {
            deleteFacePreview = nil
            return
        }
        deleteFacePreviewRevision &+= 1
        deleteFacePreview = healedBody(
            source: source, revision: (1 << 57) | deleteFacePreviewRevision)
    }

    /// Apply: replace the body with the healed solid and record a
    /// `.deleteFace` node so it rebuilds parametrically.
    func commitDeleteFace() {
        guard case .pickingDeleteFaces = mode,
              let bodyID = deleteFaceBodyID,
              let source = session.document.body(with: bodyID),
              !deleteFaceTargets.isEmpty
        else { return }

        // Editing an existing node: rewrite its faces and let the rebuild
        // heal — never a second node on top of the first.
        if let featureID = deleteFaceEditingFeature, let bodyRef = deleteFaceEditBodyRef,
           let input = deleteFaceEditSource {
            let faceRefs = deleteFaceTargets.map {
                FaceRef(body: bodyRef, creator: bodyRef.producer,
                        role: .derived(index: 0), signature: $0.signature,
                        elementName: mintElementName(body: input, triangle: $0.triangles.first))
            }
            prepareForHistoryChange()
            resetDeleteFaceState()
            session.editFeature(featureID, to: .deleteFace(body: bodyRef, faces: faceRefs)) { [weak self] in
                self?.session.save()
            }
            deselectAfterModification()
            return
        }

        // Reuse the live preview when current — it already carries the healed
        // brep, and recomputing risks the two disagreeing.
        let after: Body
        if var preview = deleteFacePreview {
            preview.meshRevision = 0 // assigned by the command
            after = preview
        } else if let computed = healedBody(source: source, revision: 0) {
            after = computed
        } else {
            reportFailure(L("The surrounding faces could not heal — "
                + "try deleting fewer faces, or a different one."))
            return
        }
        let replace = ReplaceBodyCommand(title: L("Delete Face"), before: source, after: after)

        // Parametric node only for a feature-owned body (same rule as blends
        // and shell).
        if let owner = featureNode(owning: bodyID) {
            let bodyRef = BodyRef(producer: owner.id, bodyID: bodyID)
            let faceRefs = deleteFaceTargets.map {
                FaceRef(body: bodyRef, creator: owner.id,
                        role: .derived(index: 0), signature: $0.signature,
                        elementName: mintElementName(
                            body: source,
                            triangle: $0.triangles.first))
            }
            let node = FeatureNode(
                name: L("Delete Face"),
                kind: .deleteFace(body: bodyRef, faces: faceRefs),
                outputBodyIDs: [bodyID])
            session.perform(CompositeCommand(
                title: L("Delete Face"),
                commands: [replace, AppendFeatureCommand(node: node)]))
        } else {
            session.perform(replace)
        }
        deleteFaceTargets = []
        deleteFaceBodyID = nil
        deleteFacePreview = nil
        deselectAfterModification()
        session.save()
    }

    /// Arm Replace Face: the next tap picks the face to move, the one after
    /// it picks the face to move it onto.
    func beginReplaceFace() {
        let seedPlane = selection.isEmpty ? selectedPlane?.plane : nil
        cancelTransientPicks()
        cancelTool()
        replaceFaceBodyID = selection.count == 1 ? selection.first : nil
        replaceSourceFace = nil
        replaceTargetPlane = nil
        replaceSeedTargetPlane = seedPlane
        replaceFaceFlip = false
        replaceFacePreview = nil
        replaceFaceRefusal = nil
        mode = .pickingReplaceFace
    }

    func cancelReplaceFace() {
        guard case .pickingReplaceFace = mode else { return }
        resetReplaceFaceState()
        finishToolCancel()
    }

    /// Internal reset — never touches `selection` (same contract as the other
    /// picks).
    func resetReplaceFaceState() {
        replaceFaceBodyID = nil
        replaceSourceFace = nil
        replaceTargetPlane = nil
        replaceSeedTargetPlane = nil
        replaceFacePreview = nil
        replaceFaceRefusal = nil
        if case .pickingReplaceFace = mode { mode = .idle }
    }

    /// The planar face under a tap, picked against the body's ORIGINAL mesh so
    /// the live preview standing in for it cannot skew the hit.
    func planarFaceUnderTap(ray: Ray, body: Body) -> PlanarFace? {
        let originalScene = ViewportScene(bodies: [BodyDrawable(
            id: body.id,
            renderMesh: body.render,
            edges: body.edges,
            meshRevision: body.meshRevision,
            modelMatrix: body.transform.matrixFloat,
            baseColor: SIMD4(0.72, 0.74, 0.78, 1),
            selectionState: SelectionStateNone.rawValue
        )])
        guard let hit = HitTester.pickBody(ray: ray, in: originalScene) else { return nil }
        return FaceTopology.planarFace(in: body.render, seedTriangle: hit.triangleIndex)
    }

    /// Move a plane from `from`'s local space into `into`'s. Identity for the
    /// usual case of two feature bodies, but not for a body the user moved.
    private static func convertPlane(
        origin: SIMD3<Double>, normal: SIMD3<Double>,
        from source: Transform3D, into destination: Transform3D
    ) -> (origin: SIMD3<Double>, normal: SIMD3<Double>) {
        let toWorld = source.matrix
        let fromWorld = simd_inverse(destination.matrix)
        let worldOrigin = toWorld * SIMD4(origin, 1)
        let localOrigin = fromWorld * worldOrigin
        // A normal is a direction: rotate it, never translate it.
        let worldNormal = toWorld * SIMD4(normal, 0)
        let localNormal = fromWorld * SIMD4(worldNormal.x, worldNormal.y, worldNormal.z, 0)
        let n = SIMD3<Double>(localNormal.x, localNormal.y, localNormal.z)
        let len = simd_length(n)
        return (SIMD3(localOrigin.x, localOrigin.y, localOrigin.z),
                len > 1e-12 ? n / len : SIMD3<Double>(0, 1, 0))
    }

    func handleReplaceFaceTap(ray: Ray) {
        guard let hit = HitTester.pickBody(ray: ray, in: scene),
              let body = session.document.body(with: hit.bodyID) else { return }

        // Stage 1 — the face to move. It has to be planar: the kit resolves a
        // replace into the prism between two PARALLEL planes, and a curved
        // face has no single plane to be parallel to.
        guard let source = replaceSourceFace, let sourceID = replaceFaceBodyID else {
            guard let face = planarFaceUnderTap(ray: ray, body: body) else {
                showNotice(L("Replace Face needs a flat face — tap a planar one."))
                return
            }
            replaceFaceBodyID = body.id
            replaceSourceFace = face
            replaceTargetPlane = nil
            replaceFacePreview = nil
            replaceFaceRefusal = nil
            if let seedPlane = replaceSeedTargetPlane {
                replaceTargetPlane = Self.convertPlane(
                    origin: seedPlane.origin, normal: simd_normalize(seedPlane.normal),
                    from: .identity, into: body.transform)
                updateReplaceFacePreview()
            }
            return
        }

        // Stage 2 — the face to move it ONTO, which may be on another body.
        guard let sourceBody = session.document.body(with: sourceID) else {
            resetReplaceFaceState()
            return
        }
        guard let target = planarFaceUnderTap(ray: ray, body: body) else {
            showNotice(L("The target has to be a flat face too."))
            return
        }
        let targetNormal = SIMD3<Double>(
            Double(target.normal.x), Double(target.normal.y), Double(target.normal.z))
        replaceTargetPlane = Self.convertPlane(
            origin: target.origin, normal: targetNormal,
            from: body.transform, into: sourceBody.transform)
        _ = source
        updateReplaceFacePreview()
    }

    /// The replaced body for the current pick, plus the refusal text when the
    /// kit says no. Shared by preview and commit.
    func replacedBody(
        source: Body, revision: UInt64
    ) -> (body: Body?, refusal: String?) {
        guard let face = replaceSourceFace, let target = replaceTargetPlane else {
            return (nil, nil)
        }
        let plan: ReplaceFaceKit.Plan
        do {
            plan = try ReplaceFaceKit.plan(
                face: face, targetOrigin: target.origin,
                targetNormal: target.normal, flip: replaceFaceFlip)
        } catch {
            return (nil, FeatureGraph.replaceRefusalText(error))
        }
        if OCCTKernel.useOCCTAsSourceOfTruth, let brep = source.brep,
           let replaced = ReplaceFaceKit.applyBRep(to: brep, face: face, plan: plan) {
            var result = Body(
                id: source.id, name: source.name, transform: source.transform,
                primitive: nil, euclidMesh: Euclid.Mesh([]), revision: revision)
            guard result.adoptBRep(replaced) else {
                return (nil, L("the replaced solid could not be built"))
            }
            return (result, nil)
        }
        guard let mesh = ReplaceFaceKit.apply(
            to: source.euclidMesh(), face: face, plan: plan), !mesh.polygons.isEmpty else {
            return (nil, L("the replaced solid came out empty"))
        }
        return (Body(id: source.id, name: source.name, transform: source.transform,
                     primitive: nil, euclidMesh: mesh, revision: revision), nil)
    }

    func updateReplaceFacePreview() {
        guard case .pickingReplaceFace = mode,
              let bodyID = replaceFaceBodyID,
              let source = session.document.body(with: bodyID)
        else {
            replaceFacePreview = nil
            return
        }
        replaceFacePreviewRevision &+= 1
        let outcome = replacedBody(
            source: source, revision: (1 << 56) | replaceFacePreviewRevision)
        replaceFacePreview = outcome.body
        replaceFaceRefusal = outcome.refusal
    }

    /// Apply the replace and record a `.replaceFace` node for a feature-owned
    /// body so it rebuilds.
    func commitReplaceFace() {
        guard case .pickingReplaceFace = mode,
              let bodyID = replaceFaceBodyID,
              let source = session.document.body(with: bodyID),
              let face = replaceSourceFace,
              let target = replaceTargetPlane
        else { return }

        let after: Body
        if var preview = replaceFacePreview {
            preview.meshRevision = 0 // assigned by the command
            after = preview
        } else {
            let outcome = replacedBody(source: source, revision: 0)
            guard let computed = outcome.body else {
                let reason = outcome.refusal ?? L("the operation failed")
                reportFailure(L("Couldn't replace that face — \(reason)."))
                return
            }
            after = computed
        }
        let replace = ReplaceBodyCommand(title: L("Replace Face"), before: source, after: after)

        if let owner = featureNode(owning: bodyID) {
            let bodyRef = BodyRef(producer: owner.id, bodyID: bodyID)
            let faceRef = FaceRef(
                body: bodyRef, creator: owner.id, role: .derived(index: 0),
                signature: SignatureNaming.signature(planar: face),
                elementName: mintElementName(body: source,
                                             triangle: face.triangles.first))
            let node = FeatureNode(
                name: L("Replace Face"),
                kind: .replaceFace(
                    face: faceRef,
                    targetOrigin: PointWrapper(target.origin),
                    targetNormal: PointWrapper(target.normal),
                    flip: replaceFaceFlip),
                outputBodyIDs: [bodyID])
            session.perform(CompositeCommand(
                title: L("Replace Face"),
                commands: [replace, AppendFeatureCommand(node: node)]))
        } else {
            session.perform(replace)
        }
        resetReplaceFaceState()
        deselectAfterModification()
        session.save()
    }

    /// A `FaceRef` pinning an open face by geometric signature in body-local
    /// space (mirrors `pushPullFaceRef`; role is only a resolve tiebreak).
    private static func shellFaceRef(
        face: PlanarFace, bodyRef: BodyRef, creator: FeatureID,
        elementName: ElementName? = nil
    ) -> FaceRef {
        let n = SIMD3<Double>(
            Double(face.normal.x), Double(face.normal.y), Double(face.normal.z))
        var area = abs(Profile.signedArea(face.outline))
        for hole in face.holes { area -= abs(Profile.signedArea(hole)) }
        let signature = FaceSignature(
            kind: .planar, normal: n, centroid: face.origin,
            area: max(area, 0), planeOffset: simd_dot(n, face.origin))
        return FaceRef(
            body: bodyRef, creator: creator,
            role: .derived(index: 0), signature: signature,
            elementName: elementName)
    }

    func tapIsNearBodyEdge(hit: PickHit, body: Body) -> Bool {
        // Only from a flat face: a tap on a curved wall is the wall (its
        // rims are exactly where an edge-on view puts a wall tap, and the
        // radial edit is what the wall means — CylinderGrowShotUITests).
        // The native rim click observed 2026-09-13 was from the cap side.
        if FaceTopology.smoothRegion(in: body.render, seedTriangle: hit.triangleIndex)?.isCurved == true {
            return false
        }
        // Measured in WORLD units at the camera's current scale, never on
        // screen: a screen-space test has no depth, and perspective draws a
        // box's hidden bottom edges inward under its top face, where a tap
        // on the face lands within a few points of them (PlanesUITests
        // testSketchOnFaceThenExtrudeNewBody, 2026-09-13).
        let inverse = simd_inverse(body.transform.matrixFloat)
        let local4 = inverse * SIMD4(hit.worldPoint, 1)
        let local = SIMD3<Float>(local4.x, local4.y, local4.z)
        let perPoint = worldPerPoint / max(body.transform.scale, 1e-9)
        let baseReach = Float(Self.edgeTapPoints * perPoint)
        let maxReach = Float(edgeTapReachPoints * perPoint)

        var nearest: (distance: Float, start: SIMD3<Float>, end: SIMD3<Float>)?
        func consider(_ a: SIMD3<Float>, _ b: SIMD3<Float>) {
            let d = Self.pointSegmentDistance(local, a, b)
            if d < (nearest?.distance ?? .infinity) { nearest = (d, a, b) }
        }
        // A B-rep body already carries the kernel's edges (seams omitted);
        // test those segments directly instead of rebuilding selectableEdges
        // over the render mesh on every tap.
        if let segments = body.render.kernelEdgeSegments {
            var i = 0
            while i + 1 < segments.count {
                consider(segments[i], segments[i + 1])
                i += 2
            }
        } else {
            let flattest = cos(Self.edgeTapMinimumDihedralDegrees * .pi / 180)
            for edge in EdgeTopology.selectableEdges(from: body.render)
            where simd_dot(edge.normalA, edge.normalB) <= flattest {
                consider(edge.start, edge.end)
            }
        }
        guard let nearest, nearest.distance <= maxReach else { return false }
        if nearest.distance <= baseReach { return true }

        // Past the pointer's reach (touch only): no more than a quarter of
        // the face's width there, so a narrow face keeps the pointer's reach.
        guard let face = FaceTopology.planarFace(in: body.render, seedTriangle: hit.triangleIndex)
        else { return false }
        let width = Self.faceChordWidth(face: face, localPoint: local,
                                        edgeDirection: nearest.end - nearest.start)
        let reach = Self.touchEdgeReach(faceWidth: width, base: Double(baseReach),
                                        maximum: Double(maxReach))
        return Double(nearest.distance) <= reach
    }

    /// The edge reach of the current tap, in points: wider for a Pencil or
    /// finger than for a pointer.
    var edgeTapReachPoints: Double {
        tapInput == .pointer ? Self.edgeTapPoints : Self.edgeTapTouchPoints
    }

    /// A touch tap's edge reach on a face `faceWidth` wide (same units as
    /// `base`/`maximum`): a quarter of the width, never below `base` nor
    /// above `maximum`. No width known keeps `base`.
    nonisolated static func touchEdgeReach(faceWidth: Double?, base: Double, maximum: Double) -> Double {
        guard let faceWidth else { return base }
        return min(maximum, max(base, faceWidth / 4))
    }

    /// Width of `face` through `localPoint`, measured perpendicular to an
    /// edge running along `edgeDirection` (body-local). Nil when the chord
    /// does not cross the boundary on both sides.
    nonisolated static func faceChordWidth(
        face: PlanarFace, localPoint: SIMD3<Float>, edgeDirection: SIMD3<Float>
    ) -> Double? {
        let p = SIMD3<Double>(localPoint) - face.origin
        let d = SIMD3<Double>(edgeDirection)
        let point = SIMD2(simd_dot(p, face.basisX), simd_dot(p, face.basisY))
        let along = SIMD2(simd_dot(d, face.basisX), simd_dot(d, face.basisY))
        guard simd_length(along) > 1e-12 else { return nil }
        let unit = simd_normalize(along)
        return chordWidth(through: point, direction: SIMD2(-unit.y, unit.x),
                          loops: [face.outline] + face.holes)
    }

    /// Length of the chord of the region bounded by `loops` (closed
    /// polygons) along the line through `point` in `direction`: from the
    /// nearest boundary crossing on one side to the nearest on the other.
    nonisolated static func chordWidth(
        through point: SIMD2<Double>, direction: SIMD2<Double>, loops: [[SIMD2<Double>]]
    ) -> Double? {
        let dirLength = simd_length(direction)
        guard dirLength > 1e-12 else { return nil }
        let u = direction / dirLength
        var ahead = Double.infinity
        var behind = -Double.infinity
        for loop in loops where loop.count >= 2 {
            for i in 0..<loop.count {
                let a = loop[i]
                let b = loop[(i + 1) % loop.count]
                let e = b - a
                // Solve point + s·u = a + t·e.
                let denom = u.x * e.y - u.y * e.x
                guard abs(denom) > 1e-12 else { continue }
                let w = a - point
                let s = (w.x * e.y - w.y * e.x) / denom
                let t = (w.x * u.y - w.y * u.x) / denom
                guard t >= 0, t <= 1 else { continue }
                if s >= 0 { ahead = min(ahead, s) } else { behind = max(behind, s) }
            }
        }
        guard ahead.isFinite, behind.isFinite else { return nil }
        return ahead - behind
    }

    /// A tap that just missed a body beside one of its edges: the nearest
    /// sharp (or kernel) edge within the tap's reach of the ray, and a ray
    /// in the same direction moved to pass a hair inside the solid at that
    /// edge, with its hit. Without this, half of a silhouette edge's target
    /// lies off the body and a tap there deselects. Nil when no edge is in
    /// reach or the moved ray does not land on that body by that edge
    /// (an edge hidden behind the body). `pickScene` searches other bodies
    /// than the ones on screen.
    func edgeBesideBody(
        ray: Ray, in pickScene: ViewportScene? = nil
    ) -> (ray: Ray, hit: PickHit, edge: SelectableEdge)? {
        let scene = pickScene ?? self.scene
        struct Candidate {
            var bodyID: BodyID
            var distance: Float
            var depth: Float
            var edgePoint: SIMD3<Float>
            var target: SIMD3<Float>
            var edge: SelectableEdge
        }
        let flattest = cos(Self.edgeTapMinimumDihedralDegrees * .pi / 180)
        let reachWorld = Float(edgeTapReachPoints * worldPerPoint)
        let nudgeWorld = Float(Self.edgeBesideNudgePoints * worldPerPoint)
        var candidates: [Candidate] = []
        for drawable in scene.bodies where !drawable.isTranslucent {
            let matrix = drawable.modelMatrix
            let scale = simd_length(SIMD3(matrix.columns.0.x, matrix.columns.0.y, matrix.columns.0.z))
            guard scale > 1e-9 else { continue }
            let reach = reachWorld / scale
            let localRay = ray.transformed(by: simd_inverse(matrix))
            let mesh = drawable.renderMesh
            let aabb = mesh.localAABB
            let grow = SIMD3<Float>(repeating: reach)
            guard HitTester.slabTest(ray: localRay, min: aabb.min - grow, max: aabb.max + grow)
            else { continue }
            let isKernel = mesh.kernelEdgeSegments != nil
            for edge in EdgeTopology.selectableEdges(from: mesh)
            where isKernel || simd_dot(edge.normalA, edge.normalB) <= flattest {
                let closest = Self.rayClosestApproach(
                    origin: localRay.origin, direction: localRay.direction,
                    start: edge.start, end: edge.end)
                guard closest.distance <= reach else { continue }
                let inward = -(edge.normalA + edge.normalB)
                let inwardLength = simd_length(inward)
                guard inwardLength > 1e-6 else { continue }
                let target = closest.segmentPoint + inward / inwardLength * (nudgeWorld / scale)
                let edge4 = matrix * SIMD4(closest.segmentPoint, 1)
                let target4 = matrix * SIMD4(target, 1)
                candidates.append(Candidate(
                    bodyID: drawable.id,
                    distance: closest.distance * scale,
                    depth: closest.rayParameter * scale,
                    edgePoint: SIMD3(edge4.x, edge4.y, edge4.z),
                    target: SIMD3(target4.x, target4.y, target4.z),
                    edge: edge))
            }
        }
        guard let best = candidates.map(\.distance).min() else { return nil }
        let tie = best + Float(Self.edgeBesideTiePoints * worldPerPoint)
        guard let chosen = candidates.filter({ $0.distance <= tie }).min(by: { $0.depth < $1.depth })
        else { return nil }

        let along = simd_dot(chosen.target - ray.origin, ray.direction)
        let moved = Ray(origin: chosen.target - ray.direction * along, direction: ray.direction)
        guard let hit = HitTester.pickBody(ray: moved, in: scene), hit.bodyID == chosen.bodyID,
              simd_length(hit.worldPoint - chosen.edgePoint) <= max(reachWorld, nudgeWorld * 20)
        else { return nil }
        return (moved, hit, chosen.edge)
    }

    /// Closest approach between a ray (parameter ≥ 0) and a segment: the
    /// gap, the ray parameter, and the point on the segment.
    nonisolated static func rayClosestApproach(
        origin: SIMD3<Float>, direction: SIMD3<Float>,
        start: SIMD3<Float>, end: SIMD3<Float>
    ) -> (distance: Float, rayParameter: Float, segmentPoint: SIMD3<Float>) {
        let v = end - start
        let w = origin - start
        let b = simd_dot(direction, v)
        let c = simd_dot(v, v)
        let d = simd_dot(direction, w)
        let e = simd_dot(v, w)
        var s: Float = 0
        if c > 1e-12 {
            let denom = c - b * b   // |direction| = 1
            s = denom > 1e-9 * c ? (e - d * b) / denom : e / c
            s = max(0, min(1, s))
        }
        // Clamp the ray, then re-solve the segment for that ray point.
        var t = max(0, simd_dot(start + v * s - origin, direction))
        if c > 1e-12 {
            s = max(0, min(1, simd_dot(origin + direction * t - start, v) / c))
            t = max(0, simd_dot(start + v * s - origin, direction))
        }
        let onSegment = start + v * s
        return (simd_length(origin + direction * t - onSegment), t, onSegment)
    }

    static func pointSegmentDistance(
        _ p: SIMD3<Float>, _ a: SIMD3<Float>, _ b: SIMD3<Float>
    ) -> Float {
        let ab = b - a
        let len2 = simd_dot(ab, ab)
        guard len2 > 1e-12 else { return simd_length(p - a) }
        let t = max(0, min(1, simd_dot(p - a, ab) / len2))
        return simd_length(p - (a + ab * t))
    }

    /// Tap while the split pick is armed: plane tiles win over the body
    /// (cutter planes usually pass through it), then profile fills. Taps that
    /// miss every cutter keep the pick armed.
    func handleSplitCutterTap(target: BodyID, ray: Ray) {
        guard let body = session.document.body(with: target) else {
            mode = .idle
            return
        }
        let world = body.euclidMesh().transformed(by: body.transform.euclid)
        let tiles = worldPlaneTiles + constructionPlaneTiles
        if let hit = PlanePicking.pick(ray: ray, tiles: tiles) {
            let halves = KernelOps.split(body: world, byPlane: hit.tile.plane)
            performSplit(of: body, halves: (halves.kept, halves.other))
            return
        }
        if let fill = profileHit(ray: ray) {
            let halves = KernelOps.split(
                body: world, byProfile: fill.profile, holes: fill.holes, in: fill.plane
            )
            performSplit(of: body, halves: (halves.inside, halves.outside))
        }
    }

    /// Arm Imprint Edge on the one selected body: the next tap on a sketch
    /// splits the body's faces along that sketch's curves.
    func beginImprint() {
        guard selection.count == 1, let target = selection.first,
              session.document.body(with: target) != nil
        else {
            errorMessage = L("Select one body, then choose Imprint Edge and tap the sketch to imprint.")
            return
        }
        cancelTransientPicks()
        cancelTool()
        mode = .pickingImprintSketch(target: target)
    }

    func cancelImprint() {
        if case .pickingImprintSketch = mode {
            finishToolCancel()
        }
    }

    /// The sketch under the tap: a fill first (the larger target), then any
    /// curve within pick tolerance — an open line has no fill.
    func imprintSketchHit(ray: Ray) -> SketchID? {
        if let fill = profileHit(ray: ray) { return fill.sketchID }
        let sketches = session.document.sketches
        guard let hit = SketchHitTester.nearestEntity(
            along: ray, in: sketches,
            tolerance: SketchHitTester.screenPickTolerance(worldUnitsPerPoint: worldPerPoint))
        else { return nil }
        return sketches.first { $0.entities.contains { $0.id == hit.entity.id } }?.id
    }

    func handleImprintTap(target: BodyID, ray: Ray) {
        guard let sketchID = imprintSketchHit(ray: ray) else { return }
        applyImprint(body: target, sketch: sketchID)
    }

    /// Split `bodyID`'s faces along the sketch's curves — one undo step, and
    /// an `.imprint` history node when a feature owns the body.
    @discardableResult
    func applyImprint(body bodyID: BodyID, sketch sketchID: SketchID) -> Bool {
        guard let source = session.document.body(with: bodyID),
              let sketch = session.document.sketches.first(where: { $0.id == sketchID })
        else { return false }
        let after: Body
        switch ImprintKit.imprint(source, sketches: [sketch], revision: 0) {
        case let .success(outcome):
            after = outcome.body
        case let .failure(failure):
            errorMessage = failure.message
            return false
        }
        var commands: [DocumentCommand] = [
            ReplaceBodyCommand(title: L("Imprint Edge"), before: source, after: after),
        ]
        if let owner = featureNode(owning: bodyID) {
            commands.append(AppendFeatureCommand(node: FeatureNode(
                name: L("Imprint Edge"),
                kind: .imprint(body: BodyRef(producer: owner.id, bodyID: bodyID), sketches: [sketchID]),
                outputBodyIDs: [bodyID])))
        }
        // The sketch is used up, as an extrude's is (spec §11): hide it so
        // the next tap lands on the new faces, not on its fill.
        if !sketch.isHidden {
            commands.append(SetItemVisibilityCommand(item: .sketch(sketchID), isHidden: true))
        }
        session.perform(CompositeCommand(title: L("Imprint Edge"), commands: commands))
        deselectAfterModification()
        session.save()
        return true
    }

    /// Replace the body with the first half and add the second as a new body
    /// (one undo step — Keep Originals is what undo restores); both halves
    /// end up selected. The first keeps the body's name, the second is named
    /// like a copy of it.
    func performSplit(of body: Body, halves: (Euclid.Mesh, Euclid.Mesh)) {
        guard !halves.0.polygons.isEmpty, !halves.1.polygons.isEmpty else {
            errorMessage = L("The cutter doesn't pass through the body — nothing to split.")
            return
        }
        var document = session.document // local: unique name + revision
        // First half keeps the original pivot (like commitToolResult).
        let pivotA = body.transform.translation
        var transformA = Transform3D.identity
        transformA.translation = pivotA
        let first = Body(
            id: body.id,
            name: body.name,
            transform: transformA,
            primitive: nil,
            euclidMesh: halves.0.translated(by: Vector(-pivotA.x, -pivotA.y, -pivotA.z)),
            revision: 0 // assigned by the command
        )
        // Second half pivots at its own bounds center.
        let boundsB = halves.1.bounds
        let pivotB = SIMD3(
            (boundsB.min.x + boundsB.max.x) / 2,
            (boundsB.min.y + boundsB.max.y) / 2,
            (boundsB.min.z + boundsB.max.z) / 2
        )
        var transformB = Transform3D.identity
        transformB.translation = pivotB
        let second = Body(
            name: document.uniqueBodyName(base: body.name),
            transform: transformB,
            primitive: nil,
            euclidMesh: halves.1.translated(by: Vector(-pivotB.x, -pivotB.y, -pivotB.z)),
            revision: document.nextRevision()
        )
        session.perform(CompositeCommand(title: L("Split"), commands: [
            ReplaceBodyCommand(title: L("Split"), before: body, after: first),
            AddBodyCommand(body: second, title: L("Split")),
        ]))
        selection = [body.id, second.id]
        mode = .idle
        session.save()
    }

    /// Keep every ghost instance in frame while the pattern bar is up —
    /// param changes can push instances far outside the current view.
    func fitCameraToPatternGhosts() {
        // Linear, Circular and Along Path on bodies never move the camera by themselves.
        guard case .patterning = mode, let state = patternState,
              state.linear == nil, state.circular == nil, state.path == nil,
              let body = patternSourceBody(state)
        else { return }
        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var hi = -lo
        let transforms = patternTransforms(state)
        for body in [body] + state.extraSources {
            let aabb = body.render.localAABB
            for transform in transforms {
                let matrix = Self.composedPatternTransform(transform, base: body.transform).matrixFloat
                for i in 0..<8 {
                    let corner = SIMD3<Float>(
                        (i & 1) == 0 ? aabb.min.x : aabb.max.x,
                        (i & 2) == 0 ? aabb.min.y : aabb.max.y,
                        (i & 4) == 0 ? aabb.min.z : aabb.max.z
                    )
                    let world = matrix * SIMD4(corner, 1)
                    lo = simd_min(lo, SIMD3(world.x, world.y, world.z))
                    hi = simd_max(hi, SIMD3(world.x, world.y, world.z))
                }
            }
        }
        guard lo.x <= hi.x else { return }
        cameraControl?.fitTo(bounds: (lo, hi))
    }

    /// "Pattern" in the palette: opens the pattern bar for the selected body,
    /// or — while a profile fill is armed for extrude — for the profile's
    /// sketch entities (patterned in-plane, spec §1.11).
    func beginPattern(_ kind: PatternState.Kind = .linear) {
        // Read first: closing the picks closes a step open from History.
        let armed: ToolContext? = if case .extruding = mode { toolContext } else { nil }
        cancelTransientPicks()
        if kind != .alongPath, let context = armed, case .extrude = context.kind, let sketchID = context.sketchID {
            var ids = context.profile.sourceEntityIDs
            for hole in context.holes {
                ids.formUnion(hole.sourceEntityIDs)
            }
            guard !ids.isEmpty else { return }
            cancelTool()
            var state = PatternState()
            state.kind = kind
            state.sketchID = sketchID
            state.entityIDs = ids
            patternState = state
            mode = .patterning
            return
        }
        switch kind {
        case .linear: beginLinearPattern()
        case .circular: beginCircularPattern()
        case .alongPath: beginPathPattern()
        }
    }

    func cancelPattern() {
        if case .pattern? = bodyStepEdit?.kind { bodyStepEdit = nil }
        patternState = nil
        if case .patterning = mode {
            mode = .idle
        }
    }

    /// The body a pattern copies: a reopened step's as it was before the
    /// step, else the document's.
    func patternSourceBody(_ state: PatternState) -> Body? {
        if case .pattern? = bodyStepEdit?.kind, let source = bodyStepEdit?.source { return source }
        return state.bodyID.flatMap { session.document.body(with: $0) }
    }

    /// The rotation line a pattern should use: a chosen construction axis if
    /// one is set and still exists, else the world axis through the origin.
    ///
    /// Falling back when the axis has been DELETED matters — the pattern bar
    /// can outlive the axis it references, and silently spinning about the
    /// origin is better than crashing or freezing the preview.
    func patternAxisLine(_ state: PatternState) -> (direction: SIMD3<Double>, center: SIMD3<Double>) {
        if let id = state.constructionAxisID,
           let axis = session.document.axes.first(where: { $0.id == id }) {
            return (axis.direction, axis.origin)
        }
        if let recorded = state.recordedAxis { return (recorded.direction, recorded.center) }
        return (state.axis.direction, .zero)
    }

    /// 3D instance transforms for the current parameters; the first is always
    /// identity (the original).
    func patternTransforms(_ state: PatternState) -> [Transform3D] {
        // Same source as the replay (`evalPattern`), so live and rebuilt
        // copies cannot disagree.
        PatternKit.transforms(for: patternSpec(from: state))
    }

    /// Sketch-space instance transforms (spec §1.11); circular patterns spin
    /// about the sketch-plane origin in v1.
    func sketchPatternTransforms(_ state: PatternState) -> [SketchPatternTransform] {
        switch state.kind {
        case .linear:
            return PatternKit.linearSketchTransforms(
                direction: state.axis.sketchDirection,
                spacing: state.spacing,
                count: max(1, state.count)
            )
        case .circular:
            return PatternKit.circularSketchTransforms(
                center: .zero,
                count: max(1, state.count),
                totalAngle: state.totalAngle * .pi / 180,
                rotateInstances: true
            )
        case .alongPath:
            return [.identity]
        }
    }

    /// Commit the armed pattern: one CompositeCommand adding count−1
    /// instances (bodies, or transformed sketch entities).
    func commitPattern() {
        guard case .patterning = mode, let state = patternState else { return }
        if state.linear != nil {
            commitLinearPattern()
            return
        }
        if state.circular != nil {
            commitCircularPattern()
            return
        }
        if state.path != nil {
            commitPathPattern()
            return
        }
        guard state.count >= 2 else {
            errorMessage = L("Pattern needs a quantity of at least 2.")
            return
        }
        if case .pattern? = bodyStepEdit?.kind {
            commitPatternStepEdit(state)
        } else if state.isSketchPattern {
            commitSketchPattern(state)
        } else {
            commitBodyPattern(state)
        }
    }

    func commitBodyPattern(_ state: PatternState) {
        guard let bodyID = state.bodyID,
              let body = session.document.body(with: bodyID)
        else {
            cancelPattern()
            return
        }
        var document = session.document // local: unique names + revisions
        var commands: [DocumentCommand] = []
        var ids: Set<BodyID> = [body.id]
        // Ordered copy ids (instance 1..<count) so the recorded feature node's
        // outputBodyIDs line up with `evalPattern`, which emits copies at
        // outputBodyIDs[i-1] for transform i. Same ids are used for both the
        // AddBodyCommand geometry and the recorded node, so replay reuses them.
        var copyIDs: [BodyID] = []
        for transform in patternTransforms(state).dropFirst() {
            var copy = Body(
                id: BodyID(),
                name: document.uniqueBodyName(base: body.name),
                transform: Self.composedPatternTransform(transform, base: body.transform),
                primitive: body.primitive,
                render: body.render,
                revision: document.nextRevision()
            )
            copy.euclid = body.euclid
            // Same reasoning as `FeatureGraph.evalPattern`: a copy is the same
            // body-local solid at a different placement, so it shares the
            // source's brep. Without this the LIVE pattern silently dropped
            // analytic geometry on every copy while replay kept it — the two
            // paths must agree, or a rebuild would change the model.
            copy.brep = body.brep
            document.bodies.append(copy) // keeps the next name unique
            commands.append(AddBodyCommand(body: copy, title: L("Pattern")))
            ids.insert(copy.id)
            copyIDs.append(copy.id)
        }
        guard !commands.isEmpty else { return }
        // Phase D: record a `.pattern` history node when the SOURCE body is
        // feature-owned, so the copies rebuild associatively (and the panel can
        // edit count/spacing/angle). Bundled into the SAME CompositeCommand so a
        // single undo drops every copy + the node. A pattern of an imported /
        // copied body can't be replayed, so it stays geometry-only.
        if let owner = featureNode(owning: bodyID) {
            let patternNode = FeatureNode(
                name: L("Pattern"),
                kind: .pattern(
                    body: BodyRef(producer: owner.id, bodyID: bodyID),
                    spec: patternSpec(from: state)
                ),
                outputBodyIDs: copyIDs
            )
            commands.append(AppendFeatureCommand(node: patternNode))
        }
        session.perform(CompositeCommand(title: L("Pattern"), commands: commands))
        patternState = nil
        selection = ids
        mode = .idle
        session.save()
    }

    func commitSketchPattern(_ state: PatternState) {
        guard let sketchID = state.sketchID,
              let sketch = session.document.sketches.first(where: { $0.id == sketchID })
        else {
            cancelPattern()
            return
        }
        let entities = sketch.entities.filter { state.entityIDs.contains($0.id) }
        guard !entities.isEmpty else {
            cancelPattern()
            return
        }
        var commands: [DocumentCommand] = []
        for transform in sketchPatternTransforms(state).dropFirst() {
            for entity in entities {
                for copy in PatternKit.transformed(entity, by: transform) {
                    commands.append(AddSketchEntityCommand(sketchID: sketchID, entity: copy))
                }
            }
        }
        guard !commands.isEmpty else { return }
        session.perform(CompositeCommand(title: L("Pattern"), commands: commands))
        patternState = nil
        mode = .idle
        session.save()
    }
}
