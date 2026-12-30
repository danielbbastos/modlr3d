//
//  EditorViewModel+BodyTools.swift
//  modlr3d
//
//  The body-mode tools that share the top tool pill and the options window
//  with the Extrude family (`BodyTool`): which one is armed, and the pill's
//  Cancel and Apply for each. No bottom bar is drawn for them.
//

import Foundation

extension EditorViewModel {
    /// The armed body tool, if any (`BodyTool.active`).
    var activeBodyTool: BodyTool? {
        BodyTool.active(mode: mode, scaleEntryActive: scaleEntryActive,
                        editingPrimitive: editingPrimitiveBody?.primitive != nil,
                        faceMoveActive: isFaceTranslateActive)
    }

    /// The armed body tool draws the top tool pill.
    var bodyToolPillTool: BodyTool? {
        guard let tool = activeBodyTool, tool.usesToolPill else { return nil }
        return tool
    }

    /// A Modify-group body tool is armed: the rail shows the Modify submenu.
    var modifyBodyToolArmed: Bool { activeBodyTool?.isModifyGroup ?? false }

    /// The pill's Apply is enabled.
    var canApplyBodyTool: Bool {
        switch activeBodyTool {
        case .chamfer, .fillet: canCommitBlend
        case .shell: canCommitShell
        case .replaceFace: canCommitReplaceFace
        case .deleteFace: canCommitDeleteFace
        case .axis: canCommitAxis
        case .plane: canCommitPlane
        case .rotate: isRotateAroundAxisOpen ? (rotateAroundAxisState?.canApply == true) : (rotateAxisState?.hasAxis == true)
        case .pattern:
            patternState.map {
                if $0.linear != nil { return canApplyLinearPattern }
                if $0.circular != nil { return canApplyCircularPattern }
                if $0.path != nil { return canApplyPathPattern }
                return true
            } ?? false
        case .move: bodyStepEdit != nil
        case .translate: translateTool?.canApply ?? false
        case .mirror: armedMirrorTool?.canApply ?? (bodyStepEdit != nil)
        case .scale: (scaleTool?.canApply ?? true) && !isCommittingScale
        case .primitive: true
        case .union, .subtract, .intersect: canCommitBooleanTool
        case .imprint, nil: false
        }
    }

    /// The pill's Cancel (and Escape) for a body tool.
    func cancelBodyTool() {
        showToolOptions = false
        switch activeBodyTool {
        case .chamfer, .fillet: cancelBlend()
        case .shell: cancelShell()
        case .replaceFace: cancelReplaceFace()
        case .deleteFace: cancelDeleteFace()
        case .imprint: cancelImprint()
        case .axis: cancelAxisTool()
        case .plane: cancelPlaneTool()
        case .scale: cancelScaleEntry()
        case .rotate: cancelRotateAxis()
        case .pattern: cancelPattern()
        case .move: cancelBodyStepEdit()
        case .translate: cancelTranslate()
        case .mirror:
            if armedMirrorTool != nil { cancelMirrorTool() } else { cancelBodyStepEdit() }
        case .primitive:
            loadPrimitiveDraft() // what was typed is not wanted
            finishEditing()
        case .union, .subtract, .intersect:
            cancelBooleanPicking()
            selection.removeAll()
        case nil: break
        }
    }

    /// The pill's Apply (and Return) for a body tool.
    func applyBodyTool() {
        guard canApplyBodyTool else { return }
        showToolOptions = false
        switch activeBodyTool {
        case .chamfer, .fillet: commitBlend()
        case .shell: commitShell()
        case .replaceFace: commitReplaceFace()
        case .deleteFace: commitDeleteFace()
        case .axis: commitAxis()
        case .plane: commitPlane()
        case .scale:
            if scaleTool != nil { applyScaleTool() } else { commitScale(factor: scalePendingFactor) }
        case .rotate: commitRotateAxis()
        case .pattern: commitPattern()
        case .move: applyBodyStepEdit()
        case .translate: applyTranslateTool()
        case .mirror:
            if armedMirrorTool != nil { applyMirrorTool() } else { applyBodyStepEdit() }
        case .primitive:
            commitPrimitiveDraft()
            finishEditing()
        case .union, .subtract, .intersect: commitBooleanTool()
        case .imprint, nil: break
        }
    }

    /// The primitive edit's fields (W/D/H, R/H or R), as typed in the options
    /// window, pushed as one undoable resize when they differ from the body.
    func commitPrimitiveDraft() {
        guard let id = mode.primitiveBodyID else { return }
        commitPrimitiveDraft(for: id)
        // The draft follows what the body now is (a clamp to 0.01, say).
        loadPrimitiveDraft()
    }

    func loadPrimitiveDraft() {
        primitiveDraftBase = editingPrimitiveBody?.primitive
        primitiveDraft = primitiveDraftBase.map(PrimitiveFields.values(for:)) ?? []
    }

    /// `mode` left or changed the primitive being edited, whatever did it (a
    /// row in Items, another tool): sizes typed so far count, as with Done.
    func primitiveEditChanged(from old: EditorMode) {
        if let id = old.primitiveBodyID { commitPrimitiveDraft(for: id) }
        loadPrimitiveDraft()
    }

    private func commitPrimitiveDraft(for id: BodyID) {
        guard let spec = session.document.body(with: id)?.primitive, spec == primitiveDraftBase,
              let newSpec = PrimitiveFields.spec(from: primitiveDraft, like: spec)
        else { return }
        // Nothing typed: no resize, so opening and closing the window never
        // adds an undo step.
        if newSpec != spec { commitPrimitiveSpec(newSpec, for: id) }
    }
}

/// The primitive edit's fields, as plain values.
enum PrimitiveFields {
    static func labels(for spec: PrimitiveSpec) -> [String] {
        switch spec {
        case .box: ["W", "D", "H"]
        case .cylinder: ["R", "H"]
        case .sphere: ["R"]
        }
    }

    static func values(for spec: PrimitiveSpec) -> [Double] {
        switch spec {
        case let .box(w, d, h): [w, d, h]
        case let .cylinder(r, h): [r, h]
        case let .sphere(r): [r]
        }
    }

    static func spec(from values: [Double], like spec: PrimitiveSpec) -> PrimitiveSpec? {
        let sane = values.map { max($0, 0.01) }
        switch spec {
        case .box where sane.count >= 3:
            return .box(width: sane[0], depth: sane[1], height: sane[2])
        case .cylinder where sane.count >= 2:
            return .cylinder(radius: sane[0], height: sane[1])
        case .sphere where sane.count >= 1:
            return .sphere(radius: sane[0])
        default:
            return nil
        }
    }
}
