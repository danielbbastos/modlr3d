//
//  ToolPill.swift
//  modlr3d
//
//  The top tool pill for the Extrude-family tools: what is armed and on how
//  many picks (head), the options button, Cancel and Apply (actions), and
//  the instruction (description). It hangs from the top edge in the top
//  bar's row, like the sketch hint; `EditorView.topBarToolPill` places it
//  and `ToolPillLayout` decides how its three segments wrap.
//

import SwiftUI

/// The three segments' one-line widths, measured on hidden copies.
struct ToolPillWidths: Equatable {
    var head: CGFloat = 0
    var actions: CGFloat = 0
    var description: CGFloat = 0

    var isMeasured: Bool { head > 0 && actions > 0 }
}

struct ToolPill: View {
    @Bindable var viewModel: EditorViewModel
    var arrangement: ToolPillLayout.Arrangement = .twoLines
    /// nil: the pill's own width (one line wide).
    var width: CGFloat?

    static let segmentSpacing: CGFloat = 12
    static let horizontalPadding: CGFloat = 18

    var body: some View {
        Group {
            switch arrangement {
            case .oneLine:
                HStack(spacing: Self.segmentSpacing) {
                    head
                    actions(measuring: false)
                }
            case .twoLines:
                VStack(spacing: 6) {
                    HStack(spacing: Self.segmentSpacing) {
                        head
                        actions(measuring: false)
                    }
                    ToolPillDescription(viewModel: viewModel)
                }
            case .threeLines:
                VStack(spacing: 6) {
                    head
                    actions(measuring: false)
                    ToolPillDescription(viewModel: viewModel)
                }
            }
        }
        .padding(.horizontal, Self.horizontalPadding)
        .padding(.vertical, 8)
        .frame(width: width)
        .fixedSize(horizontal: width == nil, vertical: false)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
    }

    // MARK: Segments

    var head: some View { ToolPillHead(viewModel: viewModel) }

    /// `measuring`: the hidden copy that takes the actions' width has no
    /// live options button (two popover anchors would fight over the flag).
    func actions(measuring: Bool) -> some View {
        HStack(spacing: 8) {
            if viewModel.toolOptionsLocation == .topPill, viewModel.toolHasOptions {
                if measuring {
                    Color.clear.frame(width: 28, height: 28)
                } else {
                    ToolOptionsButton(viewModel: viewModel)
                }
            }
            Button("Cancel") { viewModel.cancelToolFromPill() }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("ToolCancelButton")
            Button("Apply") { viewModel.applyToolSettled() }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!ToolPillState.canApply(viewModel))
                .accessibilityIdentifier("ToolApplyButton")
        }
        .fixedSize()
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
        case .offsetPlane: return L("Offset Plane")
        case .sweep: return L("Sweep")
        case .loft: return L("Loft")
        }
    }

    static func systemImage(_ vm: EditorViewModel) -> String? {
        if vm.faceMoveActive { return "arrow.up.and.down.and.arrow.left.and.right" }
        if vm.faceScaleActive { return "arrow.down.left.and.arrow.up.right" }
        if vm.faceRotateActive { return "arrow.clockwise" }
        guard let outline = vm.toolOutline else { return nil }
        switch vm.mode {
        case .pickingRevolveAxis: return "arrow.trianglehead.2.clockwise.rotate.90"
        case .pickingSweepPath: return "scribble.variable"
        case .pickingLoftProfiles: return "square.stack.3d.up"
        default: break
        }
        switch outline.kind {
        case .extrude:
            if outline.offsetFace { return nil } // the custom glyph
            return outline.cylinderRadius != nil ? "circle.dashed" : "arrow.up.to.line"
        case .revolve: return "arrow.trianglehead.2.clockwise.rotate.90"
        case .offsetPlane: return "square.3.layers.3d.top.filled"
        case .sweep: return "scribble.variable"
        case .loft: return "square.stack.3d.up"
        }
    }

    static func pickCount(_ vm: EditorViewModel) -> String? {
        guard let outline = vm.toolOutline else { return nil }
        return ToolPillText.pickCount(
            offsetFace: outline.offsetFace, offsetFaceCount: outline.offsetFaceCount,
            hasSourceBody: outline.hasSourceBody, hasSketch: outline.hasSketch,
            sweepPathCount: outline.sweepPathCount, loftProfileCount: outline.loftProfileCount,
            isSweep: outline.kind == .sweep || vm.mode == .pickingSweepPath,
            isLoft: outline.kind == .loft || vm.mode == .pickingLoftProfiles)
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
        case .pickingRevolveAxis: return L("Tap a sketch line to use as the axis")
        case .pickingSweepPath: return sweepText(outline)
        case .pickingLoftProfiles: return loftText(outline)
        default: break
        }
        switch outline.kind {
        case .extrude:
            if outline.offsetFace { return L("Drag the arrow to move the face") }
            if outline.curvedRegion { return L("Curved face — no push/pull or transform") }
            if vm.mode == .extruding { return L("Drag the arrow, or type a distance") }
            return L("Face selected — drag it to push or pull")
        case .revolve: return L("Drag to sweep, or type an angle")
        case .offsetPlane: return L("Drag the arrow, or type a distance")
        case .sweep: return sweepText(outline)
        case .loft: return loftText(outline)
        }
    }

    private static func sweepText(_ outline: EditorViewModel.ToolOutline) -> String {
        let count = outline.sweepPathCount
        return count == 0
            ? L("Tap sketch lines or arcs to build the path")
            : LCount(count, one: "\(count) path segment", other: "\(count) path segments")
    }

    private static func loftText(_ outline: EditorViewModel.ToolOutline) -> String {
        let count = outline.loftProfileCount
        return LCount(count, one: "\(count) section — tap more profile fills",
                      other: "\(count) sections — tap more profile fills")
    }

    /// Apply needs something to apply: a path for Sweep, two sections for
    /// Loft, and not the axis pick.
    static func canApply(_ vm: EditorViewModel) -> Bool {
        guard let outline = vm.toolOutline else { return false }
        switch vm.mode {
        case .pickingRevolveAxis: return false
        case .pickingSweepPath: return outline.sweepPathCount > 0
        case .pickingLoftProfiles: return outline.loftProfileCount >= 2
        default: break
        }
        switch outline.kind {
        case .sweep: return outline.sweepPathCount > 0
        case .loft: return outline.loftProfileCount >= 2
        default: return true
        }
    }
}

private struct ToolPillHead: View {
    let viewModel: EditorViewModel

    var body: some View {
        HStack(spacing: 6) {
            if let symbol = ToolPillState.systemImage(viewModel) {
                Image(systemName: symbol)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(SelectedToolStyle.amber)
                    .frame(width: 20, height: 20)
            } else {
                SketchToolIcon(kind: .offsetFace, selected: true, color: SelectedToolStyle.amber)
                    .frame(width: 20, height: 20)
            }
            Text(ToolPillState.title(viewModel))
                .font(.subheadline.weight(.semibold))
            if let count = ToolPillState.pickCount(viewModel) {
                Text(count)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .fixedSize()
    }
}

/// The instruction line. Wraps (centred) to whatever width the pill has.
struct ToolPillDescription: View {
    let viewModel: EditorViewModel

    var body: some View {
        Text(ToolPillState.description(viewModel))
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("ToolPillDescription")
    }
}

/// Hidden one-line copies of the three segments, each reporting its width.
struct ToolPillMeasure: View {
    let viewModel: EditorViewModel
    @Binding var widths: ToolPillWidths

    var body: some View {
        let pill = ToolPill(viewModel: viewModel)
        VStack(alignment: .leading, spacing: 0) {
            pill.head
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { widths.head = $0 }
            pill.actions(measuring: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { widths.actions = $0 }
            Text(ToolPillState.description(viewModel))
                .font(.subheadline)
                .fixedSize()
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { widths.description = $0 }
        }
        .fixedSize()
        .hidden()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
