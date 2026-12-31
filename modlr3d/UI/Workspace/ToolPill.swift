//
//  ToolPill.swift
//  modlr3d
//
//  The top tool pill for the Extrude-family tools: what is armed and on how
//  many picks, after the options button (head), Cancel and Apply (actions),
//  and the instruction (description). It hangs from the top edge in the top
//  bar's row, like the sketch hint, or below the bar where the row has no
//  room (an iPhone in portrait); `EditorView.topBarToolPill` places it and
//  `ToolPillLayout` decides how its three segments wrap.
//

import SwiftUI

/// The three segments' one-line widths, measured on hidden copies.
struct ToolPillWidths: Equatable {
    var head: CGFloat = 0
    var actions: CGFloat = 0
    var description: CGFloat = 0

    var isMeasured: Bool { head > 0 && actions > 0 }
}

/// One extra button in the pill's actions (Plane's Clear, Rotate's world
/// axes, Replace Face's Flip).
struct ToolPillExtra: Identifiable {
    let id: String
    let title: String
    /// Drawn selected (a toggle that is on).
    var isOn = false
    let action: () -> Void
}

/// Everything the pill shows for the armed tool, decided in one place
/// (`make`): the Extrude family from `ToolPillState`, the body tools
/// (`BodyTool`) from their own state.
struct ToolPillContent {
    enum Glyph: Equatable {
        case system(String)
        case modify(ModifyToolIconKind)
        case reference(ReferenceToolIconKind)
    }

    var glyph: Glyph
    var title: String
    /// A count or a stage beside the title, or a refusal (`statusIsFailure`)
    /// drawn in orange on its own line below the description.
    var status: String?
    var statusIsFailure = false
    var statusID: String?
    /// Counts and stages shown inline next to the title.
    var inlineStatus: String? { statusIsFailure ? nil : status }
    /// Orange refusal/failure message shown on its own line below the description.
    var failureStatus: String? { statusIsFailure ? status.map(Localization.sentenceCase) : nil }
    /// A short live note after the status (the blend drag's ceiling), shown
    /// with the window closed.
    var note: String?
    var noteID: String?
    var description: String
    var descriptionID = "ToolPillDescription"
    var showsOptions: Bool
    var showsCancel = true
    var showsApply = true
    /// With no Cancel button, Escape still runs `cancel` (primitive editing).
    var escapeEnds = false
    var applyTitle = L("Apply")
    var applyEnabled: Bool
    /// Return applies (the body tools; the Extrude family's Distance field
    /// keeps Return for itself).
    var applyIsDefaultAction = false
    var cancelID = "ToolCancelButton"
    var applyID = "ToolApplyButton"
    var extras: [ToolPillExtra] = []
    var cancel: () -> Void
    var apply: () -> Void

    @MainActor
    static func make(_ vm: EditorViewModel) -> ToolPillContent {
        let options = vm.toolOptionsLocation == .topPill && vm.toolHasOptions
        if (vm.toolOutline == nil || vm.isFaceTranslateActive), let tool = vm.bodyToolPillTool {
            return body(tool, vm, showsOptions: options)
        }
        return ToolPillContent(
            glyph: ToolPillState.glyph(vm),
            title: ToolPillState.title(vm),
            status: ToolPillState.pickCount(vm),
            description: ToolPillState.description(vm),
            showsOptions: options,
            applyEnabled: ToolPillState.canApply(vm),
            cancel: { vm.cancelToolFromPill() },
            apply: { vm.applyToolSettled() })
    }

    /// The body tool's status (count, stage or refusal) alone, without
    /// building the rest of the pill, for the top pill.
    @MainActor
    static func bodyStatus(_ tool: BodyTool, _ vm: EditorViewModel) -> BodyToolText.Status? {
        switch tool {
        case .chamfer, .fillet:
            let count = vm.blendSelectedEdges.isEmpty ? 0 : vm.blendSelectedEdgeCount
            return BodyToolText.blendStatus(edgeCount: count, failure: vm.blendPreviewFailure)
        case .shell:
            return BodyToolText.shellStatus(hasBody: vm.shellBodyID != nil,
                                            openFaces: vm.shellSelectedFaces.count,
                                            failure: vm.shellRefusalMessage)
        case .replaceFace:
            return BodyToolText.replaceFaceStatus(refusal: vm.replaceFaceRefusal)
        case .deleteFace:
            return BodyToolText.deleteFaceStatus(
                hasBody: vm.deleteFaceBodyID != nil, count: vm.deleteFaceTargets.count,
                hasPreview: vm.deleteFacePreview != nil)
        case .union, .subtract, .intersect:
            return vm.booleanToolStatus
        default:
            return nil
        }
    }

    static func bodyGlyph(
        _ tool: BodyTool,
        axisConstruction: AxisConstruction = .automatic,
        planeConstruction: PlaneConstruction = .offset,
        linearPatternActive: Bool = false,
        circularPatternActive: Bool = false,
        pathPatternActive: Bool = false,
        patternKind: EditorViewModel.PatternState.Kind? = nil,
        moveStepDelta: Transform3D = .identity
    ) -> Glyph {
        switch tool {
        case .chamfer: .modify(.chamfer)
        case .fillet: .modify(.fillet)
        case .shell: .modify(.shell)
        case .replaceFace: .modify(.replaceFace)
        case .deleteFace: .modify(.deleteFace)
        case .axis: .reference(.axisConstruction(axisConstruction))
        case .plane: .reference(.planeConstruction(planeConstruction))
        case .scale: .modify(.scale)
        case .rotate: .modify(.rotate)
        case .pattern:
            if linearPatternActive {
                .modify(.patternLinear)
            } else if circularPatternActive {
                .modify(.patternCircular)
            } else if pathPatternActive {
                .modify(.patternAlongPath)
            } else {
                switch patternKind {
                case .circular: .modify(.patternCircular)
                case .alongPath: .modify(.patternAlongPath)
                case .linear, nil: .modify(.patternLinear)
                }
            }
        case .move:
            switch BodyToolText.moveStepTitle(moveStepDelta) {
            case .move: .modify(.translate)
            case .rotate: .modify(.rotate)
            case .scale: .modify(.scale)
            }
        case .mirror: .modify(.mirror)
        case .primitive: .system("cube")
        case .union, .subtract, .intersect:
            .modify(ModifyToolIconKind(tool.booleanKind ?? .union))
        case .translate: .modify(.translate)
        case .imprint: .system("cube")
        }
    }

    @MainActor
    private static func body(_ tool: BodyTool, _ vm: EditorViewModel, showsOptions: Bool) -> ToolPillContent {
        var content = ToolPillContent(
            glyph: bodyGlyph(
                tool,
                axisConstruction: vm.axisConstruction,
                planeConstruction: vm.planeConstruction,
                linearPatternActive: vm.linearPattern != nil,
                circularPatternActive: vm.circularPattern != nil,
                pathPatternActive: vm.pathPattern != nil,
                patternKind: vm.patternState?.kind,
                moveStepDelta: vm.moveStep?.delta ?? .identity
            ),
            title: "", description: "", showsOptions: showsOptions,
            applyEnabled: vm.canApplyBodyTool, applyIsDefaultAction: true,
            cancel: {
                vm.cancelBodyTool()
                // A tool closed by its Cancel leaves nothing selected. Blend,
                // Shell, Replace/Delete Face and Imprint already do this in
                // their own cancel; these five reset without it.
                switch tool {
                case .axis, .plane, .scale, .rotate, .pattern, .move, .mirror, .translate: vm.finishToolCancel()
                default: break
                }
            }, apply: { vm.applyBodyTool() })
        func setStatus(_ status: BodyToolText.Status?) {
            content.status = status?.text
            content.statusIsFailure = status?.isFailure ?? false
        }
        switch tool {
        case .chamfer, .fillet:
            let kind: BlendKind = tool == .chamfer ? .chamfer : .fillet
            let count = vm.blendSelectedEdges.isEmpty ? 0 : vm.blendSelectedEdgeCount
            content.title = kind.title
            setStatus(bodyStatus(tool, vm))
            if content.statusIsFailure { content.statusID = "BlendFailureHint" }
            content.description = BodyToolText.blendInstruction(kindTitle: kind.title, edgeCount: count)
            // The largest size a drag builds (past it the arrow turns red):
            // in the pill, not only the window.
            if let cap = vm.blendDragMax {
                let shown = AppSettings.shared.unit.display(fromMM: cap)
                content.note = L("max \(shown.formatted(.number.precision(.fractionLength(0...1))))")
                content.noteID = "BlendMaxHint"
            }
            content.cancelID = "BlendCancel"
            content.applyID = "BlendApply"
        case .shell:
            content.title = L("Shell")
            setStatus(bodyStatus(tool, vm))
            content.description = BodyToolText.shellInstruction(
                hasBody: vm.shellBodyID != nil, openFaces: vm.shellSelectedFaces.count)
            content.cancelID = "ShellCancel"
            content.applyID = "ShellApply"
        case .replaceFace:
            content.title = L("Replace Face")
            setStatus(bodyStatus(tool, vm))
            content.description = BodyToolText.replaceFaceInstruction(
                hasSource: vm.replaceSourceFace != nil, hasTarget: vm.replaceTargetPlane != nil)
            content.cancelID = "ReplaceFaceCancel"
            content.applyID = "ReplaceFaceApply"
            if vm.replaceSourceFace != nil {
                content.extras = [ToolPillExtra(id: "ReplaceFaceFlip", title: L("Flip"),
                                                isOn: vm.replaceFaceFlip,
                                                action: { vm.replaceFaceFlip.toggle() })]
            }
        case .deleteFace:
            content.title = L("Delete Face")
            setStatus(bodyStatus(tool, vm))
            content.description = BodyToolText.deleteFaceInstruction(hasBody: vm.deleteFaceBodyID != nil)
            content.cancelID = "DeleteFaceCancel"
            content.applyID = "DeleteFaceApply"
        case .axis:
            content.title = L("Axis")
            // Automatic names what its picks make; the prompt says what to tap.
            if vm.axisConstruction == .automatic, !vm.axisPicks.isEmpty {
                content.status = vm.axisConstructionLabel
            }
            content.description = vm.axisToolPrompt
            content.descriptionID = "AxisToolPrompt"
            content.cancelID = "AxisCancel"
            content.applyID = "AxisApply"
            if !vm.axisPicks.isEmpty {
                content.extras = [ToolPillExtra(id: "AxisClear", title: L("Clear"),
                                                action: { vm.clearAxisPicks() })]
            }
        case .plane:
            content.title = L("Plane")
            content.description = vm.planeToolPrompt
            content.descriptionID = "PlaneToolPrompt"
            content.cancelID = "PlaneCancel"
            content.applyID = "PlaneApply"
            if !vm.planePicks.isEmpty {
                content.extras = [ToolPillExtra(id: "PlaneClear", title: L("Clear"),
                                                action: { vm.clearPlanePicks() })]
            }
        case .scale:
            content.title = ScaleToolText.title
            if let state = vm.scaleTool {
                setStatus(ScaleToolText.status(state: state))
                content.description = ScaleToolText.instruction(state: state)
            } else {
                content.description = L("Uniform, about the body pivot")
            }
            content.cancelID = "ScaleCancel"
            content.applyID = "ScaleApply"
        case .rotate:
            content.title = L("Rotate Around Axis")
            if let state = vm.rotateAroundAxisState {
                content.description = state.instruction
                if let failure = state.failureMessage {
                    content.status = failure
                    content.statusIsFailure = true
                    content.statusID = "RotateAxisFailureHint"
                } else if vm.rotateAroundAxisPreviewEntries.values.contains(where: { $0.warning != nil }) {
                    content.note = L("Mesh result")
                    content.noteID = "RotateAxisMeshHint"
                }
                content.showsApply = state.canApply
            } else {
                let hasAxis = vm.rotateAxisState?.hasAxis == true
                content.description = BodyToolText.rotateInstruction(hasAxis: hasAxis)
                if !hasAxis {
                    content.extras = [
                        ToolPillExtra(id: "RotateAxisX", title: "X", action: { vm.setRotateWorldAxis(.x) }),
                        ToolPillExtra(id: "RotateAxisY", title: "Y", action: { vm.setRotateWorldAxis(.y) }),
                        ToolPillExtra(id: "RotateAxisZ", title: "Z", action: { vm.setRotateWorldAxis(.z) }),
                    ]
                }
            }
            content.cancelID = "RotateAxisCancel"
            content.applyID = "RotateAxisApply"
        case .pattern:
            if vm.linearPattern != nil {
                content.title = LinearPatternText.title
                setStatus(vm.linearPatternStatus)
                content.description = LinearPatternText.instruction
                if vm.currentLinearResult?.meshLost == true {
                    content.note = L("Mesh result")
                    content.noteID = "BooleanMeshHint"
                }
            } else if let circular = vm.circularPattern {
                content.title = CircularPatternText.title
                setStatus(vm.circularPatternStatus)
                content.description = circular.pickingCenter
                    ? CircularPatternText.pickCenterInstruction
                    : CircularPatternText.instruction
                if vm.currentLinearResult?.meshLost == true {
                    content.note = L("Mesh result")
                    content.noteID = "BooleanMeshHint"
                }
            } else if let path = vm.pathPattern {
                content.title = PathPatternText.title
                setStatus(vm.pathPatternStatus)
                switch path.pickMode {
                case .bodies:
                    content.description = PathPatternText.pickBodiesInstruction
                case .targets:
                    content.description = PathPatternText.pickTargetsInstruction
                case .path:
                    if !path.hasValidPath {
                        content.description = PathPatternText.pickPathInstruction
                    } else if path.distanceType == .total {
                        content.description = PathPatternText.totalInstruction
                    } else {
                        content.description = PathPatternText.dragInstruction
                    }
                }
                if vm.currentLinearResult?.meshLost == true {
                    content.note = L("Mesh result")
                    content.noteID = "BooleanMeshHint"
                }
            } else {
                content.title = vm.patternState?.kind == .circular ? L("Pattern – Circular") : L("Pattern")
                content.description = L("Set the pattern in the options, then Apply")
            }
            content.cancelID = "PatternCancel"
            content.applyID = "PatternApply"
        case .move:
            // Named and drawn as `ToolGlyphs.glyph(for: .transform)` is.
            let title = BodyToolText.moveStepTitle(vm.moveStep?.delta ?? .identity)
            content.title = BodyToolText.moveStepName(title)
            content.description = BodyToolText.moveStepInstruction
            content.cancelID = "MoveStepCancel"
            content.applyID = "MoveStepApply"
        case .mirror:
            content.title = MirrorToolText.title
            if let state = vm.armedMirrorTool {
                setStatus(MirrorToolText.status(state: state))
                content.description = MirrorToolText.instruction(state: state)
                content.cancelID = "MirrorCancel"
                content.applyID = "MirrorApply"
            } else {
                content.description = BodyToolText.mirrorStepInstruction
                content.cancelID = "MirrorStepCancel"
                content.applyID = "MirrorStepApply"
            }
        case .primitive:
            content.title = vm.editingPrimitiveBody?.primitive?.displayName ?? ""
            // Done is the only button; Escape still ends the edit.
            content.showsCancel = false
            content.escapeEnds = true
            content.applyTitle = L("Done")
            content.applyID = "PrimitiveDone"
        case .union, .subtract, .intersect:
            let kind = tool.booleanKind ?? .union
            content.title = BooleanToolText.title(kind)
            setStatus(bodyStatus(tool, vm))
            content.description = BooleanToolText.instruction(kind)
            if vm.booleanCurrentResult?.meshLost == true {
                content.note = L("Mesh result")
                content.noteID = "BooleanMeshHint"
            }
            content.cancelID = "BooleanCancel"
            content.applyID = "BooleanApply"
        case .translate:
            content.title = TranslateToolText.title
            if let state = vm.translateTool {
                setStatus(TranslateToolText.status(state: state))
                content.description = TranslateToolText.instruction(state: state)
            }
            content.cancelID = "TranslateCancel"
            content.applyID = "TranslateApply"
        case .imprint:
            break
        }
        return content
    }
}

struct ToolPill: View {
    @Bindable var viewModel: EditorViewModel
    var arrangement: ToolPillLayout.Arrangement = .twoLines
    /// nil: the pill's own width (one line wide).
    var width: CGFloat?
    /// Below the top bar, where the width may not fit the head or the
    /// actions on one line: they wrap instead of overflowing.
    var wraps = false

    /// The pill's frame on screen, for the options window to open under;
    /// nothing drawn depends on it.
    private final class Place { var frame: CGRect = .zero }
    @State private var place = Place()

    static let segmentSpacing: CGFloat = 12
    static let horizontalPadding: CGFloat = 18

    private var content: ToolPillContent { ToolPillContent.make(viewModel) }

    var body: some View {
        let content = content
        Group {
            switch arrangement {
            case .oneLine:
                if let failure = content.failureStatus, !failure.isEmpty {
                    VStack(spacing: 6) {
                        HStack(spacing: Self.segmentSpacing) {
                            head
                            actions(measuring: false)
                        }
                        ToolPillFailureStatus(text: failure,
                                              identifier: content.statusID ?? "ToolPillStatus")
                    }
                } else {
                    HStack(spacing: Self.segmentSpacing) {
                        head
                        actions(measuring: false)
                    }
                }
            case .twoLines:
                VStack(spacing: 6) {
                    HStack(spacing: Self.segmentSpacing) {
                        head
                        actions(measuring: false)
                    }
                    ToolPillDescription(text: content.description, identifier: content.descriptionID)
                    ToolPillFailureStatus(text: content.failureStatus,
                                          identifier: content.statusID ?? "ToolPillStatus")
                }
            case .threeLines:
                VStack(spacing: 6) {
                    head
                    actions(measuring: false)
                    ToolPillDescription(text: content.description, identifier: content.descriptionID)
                    ToolPillFailureStatus(text: content.failureStatus,
                                          identifier: content.statusID ?? "ToolPillStatus")
                }
            }
        }
        .padding(.horizontal, Self.horizontalPadding)
        .padding(.vertical, 8)
        .frame(width: width)
        .fixedSize(horizontal: width == nil, vertical: false)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { place.frame = $0 }
    }

    // MARK: Segments

    var head: some View { head(measuring: false) }

    /// The options button leads the line, so the settings sit with the tool
    /// they belong to and Cancel and Apply keep the far end to themselves.
    /// `measuring`: the hidden copy that takes the width has no live button
    /// (UI tests would find two).
    func head(measuring: Bool) -> some View {
        let content = content
        return HStack(spacing: 10) {
            if content.showsOptions {
                if measuring {
                    Color.clear.frame(width: 28, height: 28)
                } else {
                    ToolOptionsButton(viewModel: viewModel, pill: { place.frame })
                }
            }
            ToolPillHead(content: content, wraps: wraps)
        }
    }

    /// `measuring`: the hidden copy that takes the actions' width has no
    /// keyboard shortcuts.
    func actions(measuring: Bool) -> some View {
        let content = content
        return ToolPillActionsLayout {
            ForEach(content.extras) { extra in
                Button(extra.title, action: extra.action)
                    .buttonStyle(.bordered)
                    .tint(extra.isOn ? Color.accentColor : nil)
                    .controlSize(.small)
                    .accessibilityAddTraits(extra.isOn ? .isSelected : [])
                    .accessibilityIdentifier(measuring ? "" : extra.id)
            }
            if content.showsCancel {
                Button(L("Cancel"), action: content.cancel)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .keyboardShortcut(measuring ? nil : .cancelAction)
                    .accessibilityIdentifier(measuring ? "" : content.cancelID)
            }
            if content.showsApply {
                Button(content.applyTitle, action: content.apply)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!content.applyEnabled)
                    // Not while a field in the options window is being typed
                    // into: there Return must only commit the typed value, never
                    // Apply a stale one.
                    .keyboardShortcut(!measuring && content.applyIsDefaultAction && !viewModel.toolOptionsEntryActive
                                      ? .defaultAction : nil)
                    .accessibilityIdentifier(measuring ? "" : content.applyID)
            }
            if !measuring, !content.showsCancel, content.escapeEnds {
                // Hidden: Escape ends the edit with no Cancel button drawn.
                Button("", action: content.cancel)
                    .keyboardShortcut(.cancelAction)
                    .frame(width: 0, height: 0)
                    .opacity(0)
                    .accessibilityHidden(true)
            }
        }
        // Wrapping takes the pill's width; otherwise (and measuring) one row.
        .fixedSize(horizontal: measuring || !wraps, vertical: true)
    }
}

/// Reads what the armed tool is, for the pill's head and description.
enum ToolPillState {
    static func title(_ vm: EditorViewModel) -> String {
        if vm.faceMoveActive { return L("Move Face") }
        if vm.faceScaleActive { return L("Scale Face") }
        if vm.faceRotateActive { return L("Rotate Face") }
        guard let outline = vm.toolOutline else { return "" }
        switch vm.mode {
        case .pickingRevolveAxis: return L("Revolve")
        case .pickingSweepPath: return L("Sweep")
        case .pickingLoftProfiles: return L("Loft")
        default: break
        }
        switch outline.kind {
        case .extrude:
            if outline.offsetFace { return L("Offset Face") }
            if outline.cylinderRadius != nil { return L("Diameter") }
            return L("Extrude")
        case .revolve: return L("Revolve")
        case .sweep: return L("Sweep")
        case .loft: return L("Loft")
        }
    }

    static func glyph(_ vm: EditorViewModel) -> ToolPillContent.Glyph {
        glyph(
            mode: vm.mode,
            outlineKind: vm.toolOutline?.kind,
            offsetFace: vm.toolOutline?.offsetFace ?? false,
            cylinderRadius: vm.toolOutline?.cylinderRadius,
            faceMoveActive: vm.faceMoveActive,
            faceScaleActive: vm.faceScaleActive,
            faceRotateActive: vm.faceRotateActive
        )
    }

    static func glyph(
        mode: EditorMode,
        outlineKind: EditorViewModel.ToolOutline.Kind?,
        offsetFace: Bool = false,
        cylinderRadius: Double? = nil,
        faceMoveActive: Bool = false,
        faceScaleActive: Bool = false,
        faceRotateActive: Bool = false
    ) -> ToolPillContent.Glyph {
        if faceMoveActive { return .modify(.translate) }
        if faceScaleActive { return .modify(.scale) }
        if faceRotateActive { return .modify(.rotate) }
        guard let outlineKind else { return .modify(.offsetFace) }
        switch mode {
        case .pickingRevolveAxis: return .modify(.revolve)
        case .pickingSweepPath: return .modify(.sweep)
        case .pickingLoftProfiles: return .modify(.loft)
        default: break
        }
        switch outlineKind {
        case .extrude:
            if offsetFace { return .modify(.offsetFace) }
            return cylinderRadius != nil ? .system(ToolGlyphs.diameter) : .modify(.extrude)
        case .revolve: return .modify(.revolve)
        case .sweep: return .modify(.sweep)
        case .loft: return .modify(.loft)
        }
    }

    static func pickCount(_ vm: EditorViewModel) -> String? {
        guard let outline = vm.toolOutline else { return nil }
        return ToolPillText.pickCount(
            offsetFace: outline.offsetFace, offsetFaceCount: outline.offsetFaceCount,
            hasSourceBody: outline.hasSourceBody, hasSketch: outline.hasSketch,
            sweepPathCount: outline.sweepPathCount, loftProfileCount: outline.loftProfileCount,
            isSweep: outline.kind == .sweep || vm.mode == .pickingSweepPath,
            isLoft: outline.kind == .loft || vm.mode == .pickingLoftProfiles,
            profileCount: outline.spansSketches ? outline.pickedProfileCount : 1)
    }

    /// The instruction. A notice (a refusal) takes the line over, so the
    /// reason lands where the person is looking.
    static func description(_ vm: EditorViewModel) -> String {
        if let notice = vm.notice { return notice }
        if vm.faceMoveActive { return L("Drag to shear the solid") }
        if vm.faceScaleActive { return L("Drag to taper the solid") }
        if vm.faceRotateActive { return L("Drag a ring to tilt the solid") }
        guard let outline = vm.toolOutline else { return "" }
        switch vm.mode {
        case .pickingRevolveAxis: return L("Tap a line, edge or axis to revolve around")
        case .pickingSweepPath: return sweepText(outline, vm)
        case .pickingLoftProfiles: return loftText(outline, vm)
        default: break
        }
        switch outline.kind {
        case .extrude:
            if outline.spansSketches {
                let n = outline.pickedProfileCount
                return LCount(n, one: "\(n) profile selected. Tap Loft to join them.",
                              other: "\(n) profiles selected. Tap Loft to join them.")
            }
            if outline.offsetFace { return L("Drag the arrow to move the face") }
            if outline.curvedRegion { return L("Curved face — no push/pull or transform") }
            if vm.mode == .extruding { return L("Drag the arrow, or type a distance") }
            return L("Face selected — drag it to push or pull")
        case .revolve: return vm.revolveInvalidReason.map(Localization.sentenceCase) ?? L("Drag the ring to turn, or the arrow to raise")
        case .sweep: return sweepText(outline, vm)
        case .loft: return loftText(outline, vm)
        }
    }

    private static func sweepText(_ outline: EditorViewModel.ToolOutline, _ vm: EditorViewModel) -> String {
        if vm.sweepPicksProfile { return L("Tap the profile to sweep") }
        if outline.sweepPathCount == 0 { return L("Tap sketch lines or arcs to build the path") }
        return vm.sweepInvalidReason.map(Localization.sentenceCase) ?? L("Drag the arrow to twist, or tap lines to change the path")
    }

    private static func loftText(_ outline: EditorViewModel.ToolOutline, _ vm: EditorViewModel) -> String {
        if outline.loftProfileCount < 2 { return vm.loftHint }
        return vm.loftInvalidReason.map(Localization.sentenceCase) ?? vm.loftHint
    }

    /// Apply needs something to apply: a path for Sweep, two sections for
    /// Loft, and not the axis pick.
    static func canApply(_ vm: EditorViewModel) -> Bool {
        // Profiles of several sketches: nothing to apply until Loft.
        guard let outline = vm.toolOutline, !outline.spansSketches else { return false }
        switch vm.mode {
        case .pickingRevolveAxis: return false
        case .pickingSweepPath: return outline.sweepPathCount > 0
        case .pickingLoftProfiles: return outline.loftProfileCount >= 2 && vm.loftInvalidReason == nil
        default: break
        }
        switch outline.kind {
        // Outside the pick a sweep always has its path, even when its Done
        // was cancelled.
        case .sweep: return true
        case .loft: return outline.loftProfileCount >= 2 && vm.loftInvalidReason == nil
        default: return true
        }
    }
}

private struct ToolPillHead: View {
    let content: ToolPillContent
    /// Long statuses (refusals) take two lines, then truncate, rather than
    /// run past a narrow pill.
    var wraps = false

    var body: some View {
        HStack(spacing: 6) {
            switch content.glyph {
            case .system(let symbol):
                Image(systemName: symbol)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(SelectedToolStyle.amber)
                    .frame(width: 28, height: 28)
            case .modify(let kind):
                ModifyToolIcon(kind: kind)
                    .frame(width: 28, height: 28)
            case .reference(let kind):
                ReferenceToolIcon(kind: kind)
                    .frame(width: 28, height: 28)
            }
            Text(content.title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .fixedSize()
            if let status = content.inlineStatus {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(wraps ? 2 : 1)
                    .accessibilityIdentifier(content.statusID ?? "ToolPillStatus")
            }
            if let note = content.note {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(wraps ? 2 : 1)
                    .accessibilityIdentifier(content.noteID ?? "ToolPillNote")
            }
        }
        .fixedSize(horizontal: !wraps, vertical: true)
    }
}

/// The pill's buttons: one row like an `HStack(spacing: 8)` with no width
/// proposed (measuring, in the bar), else broken onto centred rows that fit
/// the width (`ToolPillLayout.rows`). Each button stays one view, so its
/// identifier and shortcut exist once.
private struct ToolPillActionsLayout: Layout {
    var spacing: CGFloat = 8
    var rowSpacing: CGFloat = 8

    private func rows(_ sizes: [CGSize], _ width: CGFloat?) -> [Range<Int>] {
        guard let width, width.isFinite else { return sizes.isEmpty ? [] : [0..<sizes.count] }
        return ToolPillLayout.rows(widths: sizes.map(\.width), available: width, spacing: spacing)
    }

    private func rowSize(_ sizes: [CGSize], _ row: Range<Int>) -> CGSize {
        CGSize(width: sizes[row].reduce(0) { $0 + $1.width } + spacing * CGFloat(max(row.count - 1, 0)),
               height: sizes[row].map(\.height).max() ?? 0)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let rows = rows(sizes, proposal.width).map { rowSize(sizes, $0) }
        return CGSize(width: rows.map(\.width).max() ?? 0,
                      height: rows.reduce(0) { $0 + $1.height } + rowSpacing * CGFloat(max(rows.count - 1, 0)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        var y = bounds.minY
        for row in rows(sizes, proposal.width) {
            let size = rowSize(sizes, row)
            var x = bounds.midX - size.width / 2
            for i in row {
                subviews[i].place(at: CGPoint(x: x, y: y + size.height / 2), anchor: .leading,
                                  proposal: ProposedViewSize(sizes[i]))
                x += sizes[i].width + spacing
            }
            y += size.height + rowSpacing
        }
    }
}

/// The instruction line. Wraps (centred) to whatever width the pill has.
struct ToolPillDescription: View {
    let text: String
    var identifier = "ToolPillDescription"

    var body: some View {
        if !text.isEmpty {
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(identifier)
        }
    }
}

/// The orange refusal/failure message, always on its own line under the
/// description.
struct ToolPillFailureStatus: View {
    let text: String?
    var identifier = "ToolPillStatus"

    var body: some View {
        if let text, !text.isEmpty {
            // Concrete colour for a refusal, not hierarchical (gotcha 10).
            Text(text)
                .font(.caption)
                .foregroundStyle(Color.orange)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(identifier)
        }
    }
}

/// Hidden one-line copies of the three segments, each reporting its width.
struct ToolPillMeasure: View {
    let viewModel: EditorViewModel
    @Binding var widths: ToolPillWidths

    var body: some View {
        let pill = ToolPill(viewModel: viewModel)
        let content = ToolPillContent.make(viewModel)
        VStack(alignment: .leading, spacing: 0) {
            pill.head(measuring: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { widths.head = $0 }
            pill.actions(measuring: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { widths.actions = $0 }
            VStack(spacing: 0) {
                if !content.description.isEmpty {
                    Text(content.description)
                        .font(.subheadline)
                        .fixedSize()
                }
                if let failure = content.failureStatus, !failure.isEmpty {
                    Text(failure)
                        .font(.caption)
                        .fixedSize()
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { widths.description = $0 }
        }
        .fixedSize()
        .hidden()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Hands taps on the pill back to it while it sits in the navigation bar's
/// row. The pill is drawn by the page, UNDER the bar (a UIKit view above
/// the page that claims every touch inside its frame, empty glass
/// included), so Cancel and Apply never saw a tap. Placed behind the pill,
/// this puts a touch-forwarding view in the bar over the pill's frame: a
/// tap there is hit-tested in the page instead, where the pill's buttons
/// are.
struct NavigationBarTouchPassthrough: UIViewRepresentable {
    func makeUIView(context: Context) -> Anchor { Anchor() }

    func updateUIView(_ view: Anchor, context: Context) { view.setNeedsLayout() }

    static func dismantleUIView(_ view: Anchor, coordinator: ()) { view.detach() }

    final class Anchor: UIView {
        private let forwarder = Forwarder()

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { detach() } else { setNeedsLayout() }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            // After SwiftUI and the bar have placed themselves.
            DispatchQueue.main.async { [weak self] in self?.place() }
        }

        // SwiftUI moves the pill (`.offset`) without resizing it.
        override var center: CGPoint { didSet { setNeedsLayout() } }

        func detach() { forwarder.removeFromSuperview() }

        private func place() {
            guard window != nil, let page = pageView,
                  let bar = page.next.flatMap(Self.navigationController)?.navigationBar
                      ?? Self.navigationBar(in: window)
            else { return detach() }
            let frame = bar.convert(bounds, from: self).intersection(bar.bounds)
            guard !frame.isNull, !frame.isEmpty else { return detach() }
            forwarder.target = page
            forwarder.frame = frame
            if forwarder.superview !== bar { bar.addSubview(forwarder) } else { bar.bringSubviewToFront(forwarder) }
        }

        /// The root view of the page's view controller: what the pill is
        /// drawn in.
        private var pageView: UIView? {
            var responder: UIResponder? = self
            while let current = responder {
                if let controller = current as? UIViewController { return controller.view }
                responder = current.next
            }
            return nil
        }

        private static func navigationController(_ responder: UIResponder) -> UINavigationController? {
            var current: UIResponder? = responder
            while let r = current {
                if let nav = r as? UINavigationController { return nav }
                if let vc = r as? UIViewController, let nav = vc.navigationController { return nav }
                current = r.next
            }
            return nil
        }

        private static func navigationBar(in view: UIView?) -> UINavigationBar? {
            guard let view else { return nil }
            if let bar = view as? UINavigationBar { return bar }
            for sub in view.subviews {
                if let bar = navigationBar(in: sub) { return bar }
            }
            return nil
        }
    }

    /// The view in the bar: its touches are hit-tested in `target`.
    final class Forwarder: UIView {
        weak var target: UIView?

        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            guard let target, self.point(inside: point, with: event) else { return nil }
            return target.hitTest(convert(point, to: target), with: event)
        }
    }
}
