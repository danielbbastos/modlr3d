//
//  ToolOptionsModel.swift
//  modlr3d
//
//  The pure decisions behind the Extrude-family tool options: where the
//  options button sits, how the top tool pill wraps, what the pill counts,
//  and which rail rows the Modify submenu lights. Values in, values out, so
//  the unit tests need no view and no document.
//

import CoreGraphics
import Foundation

/// Where the small sliders button that opens the tool options window sits
/// (Settings ▸ Interface ▸ Tool Settings Location), for every tool that has options.
nonisolated enum ModifyToolOptionsLocation: String, CaseIterable, Sendable {
    /// Beside the value pill riding the arrow.
    case valuePill
    /// After the active tool's label on the rail.
    case railLabel
    /// In the top tool pill, before the tool's name.
    case topPill

    static let `default`: ModifyToolOptionsLocation = .valuePill

    var title: String {
        switch self {
        case .valuePill: L("Value Pill on the Arrow")
        case .railLabel: L("Beside the Tool Label")
        case .topPill: L("Top Tool Pill")
        }
    }

    /// Where the button really goes. The value pill is not always on screen
    /// (no arrow before a sweep's first path piece or a loft's second
    /// section, on a curved region, or during a face move / scale / rotate),
    /// nor is a lit row on the rail (a primitive edit, a reopened Move step);
    /// the top pill is always there.
    func effective(hasValuePill: Bool, hasActiveRailRow: Bool = true) -> ModifyToolOptionsLocation {
        switch self {
        case .valuePill: hasValuePill ? .valuePill : .topPill
        case .railLabel: hasActiveRailRow ? .railLabel : .topPill
        case .topPill: .topPill
        }
    }
}

/// How the top tool pill's three segments (head: options, glyph, name, pick
/// count; actions: Cancel, Apply; description) share the free width.
nonisolated enum ToolPillLayout {
    enum Arrangement: Equatable, Sendable {
        /// Head and actions on one line, with no description to show.
        case oneLine
        /// Head and actions on the first line, the description beneath.
        case twoLines
        /// Head, actions and description each on a line.
        case threeLines
    }

    /// Chosen from the segments' one-line ("ideal") widths. The description
    /// always has a line of its own under the head and actions (absent when
    /// its width is zero), wrapped to `available` however long; the head and
    /// actions split onto two lines only when they do not fit side by side.
    static func arrangement(available: CGFloat, head: CGFloat, actions: CGFloat,
                            description: CGFloat, spacing: CGFloat = 12) -> Arrangement {
        func row(_ widths: [CGFloat]) -> CGFloat {
            let shown = widths.filter { $0 > 0 }
            return shown.reduce(0, +) + spacing * CGFloat(max(shown.count - 1, 0))
        }
        if row([head, actions]) <= available { return description > 0 ? .twoLines : .oneLine }
        return .threeLines
    }

    /// Kept clear left of the view cube: its axis letters reach past it.
    static let cubeGap: CGFloat = 20

    struct Placement: Equatable, Sendable {
        /// Hung under the top bar's row, left of the view cube.
        var belowBar: Bool
        var width: CGFloat
        var centerX: CGFloat
    }

    /// Where the pill goes. In the bar: centred at its ideal width when that
    /// clears both groups of buttons, else as wide as the free gap
    /// [`gapMin`, `gapMax`]. When that gap cannot hold the head or the
    /// actions (an iPhone in portrait), it hangs below the bar in the strip
    /// from `margin` to just left of the view cube (`cubeMinX`). `padding` is
    /// both sides' together.
    static func placement(container: CGFloat, gapMin: CGFloat, gapMax: CGFloat, cubeMinX: CGFloat,
                          head: CGFloat, actions: CGFloat, description: CGFloat, padding: CGFloat,
                          spacing: CGFloat = 12, margin: CGFloat = 12) -> Placement {
        let mid = container / 2
        let ideal = max(head + actions + spacing, description) + padding
        let measured = head > 0 && actions > 0
        if measured, ideal <= 2 * min(mid - gapMin, gapMax - mid) {
            return Placement(belowBar: false, width: ideal, centerX: mid)
        }
        let gap = max(0, gapMax - gapMin)
        let tooNarrow = measured ? gap - padding < max(head, actions) : gap - padding <= 0
        guard tooNarrow else {
            return Placement(belowBar: false, width: gap, centerX: (gapMin + gapMax) / 2)
        }
        let stripMax = cubeMinX - cubeGap
        let strip = max(0, stripMax - margin)
        let width = max(0, min(measured ? ideal : strip, strip))
        // Centred if that clears the cube, else ending at the strip's end.
        let centerX = mid + width / 2 <= stripMax ? mid : max(margin + width / 2, stripMax - width / 2)
        return Placement(belowBar: true, width: width, centerX: centerX)
    }

    /// Greedy line breaking of `widths`, in order: each row takes items
    /// while they fit `available`, and at least one.
    static func rows(widths: [CGFloat], available: CGFloat, spacing: CGFloat) -> [Range<Int>] {
        var rows: [Range<Int>] = []
        var start = 0
        var used: CGFloat = 0
        for (i, w) in widths.enumerated() {
            if i > start, used + spacing + w > available {
                rows.append(start..<i)
                start = i
                used = w
            } else {
                used += (i > start ? spacing : 0) + w
            }
        }
        if start < widths.count { rows.append(start..<widths.count) }
        return rows
    }

    /// How far below the safe area's top the chrome under a pill hung below
    /// the bar starts (`pillBottom` global, 0: no such pill).
    static func chromeTop(margin: CGFloat, pillBottom: CGFloat, safeTop: CGFloat, gap: CGFloat = 8) -> CGFloat {
        pillBottom <= 0 ? margin : max(margin, pillBottom - safeTop + gap)
    }
}

/// What the pill and the rail say about the armed tool and its picks.
nonisolated enum ToolPillText {
    /// "1 face", "3 faces", "1 profile", "2 sections", "3 path segments";
    /// nil when there is nothing to count. `profileCount`: profiles picked
    /// in several sketches.
    static func pickCount(offsetFace: Bool, offsetFaceCount: Int, hasSourceBody: Bool,
                          hasSketch: Bool, sweepPathCount: Int, loftProfileCount: Int,
                          isSweep: Bool, isLoft: Bool, profileCount: Int = 1) -> String? {
        if isLoft {
            return LCount(loftProfileCount, one: "\(loftProfileCount) section",
                          other: "\(loftProfileCount) sections")
        }
        if isSweep {
            return LCount(sweepPathCount, one: "\(sweepPathCount) path segment",
                          other: "\(sweepPathCount) path segments")
        }
        if offsetFace {
            return LCount(offsetFaceCount, one: "\(offsetFaceCount) face", other: "\(offsetFaceCount) faces")
        }
        if hasSourceBody { return L("1 face") }
        if hasSketch, profileCount > 1 {
            return LCount(profileCount, one: "\(profileCount) profile", other: "\(profileCount) profiles")
        }
        if hasSketch { return L("1 profile") }
        return nil
    }
}

/// Which Modify-submenu rows are lit or allowed (the rail that replaces the
/// main one while a tool is armed).
nonisolated enum ToolRailRules {
    /// Where the pill's Cancel goes: back to the plain extrude from a
    /// revolve-axis / sweep-path / loft-profile pick, else the tool closes.
    enum CancelRoute: Equatable, Sendable {
        case revolveAxisPick, sweepPathPick, loftProfilePick, tool
    }

    static func cancelRoute(pickingRevolveAxis: Bool, pickingSweepPath: Bool,
                            pickingLoftProfiles: Bool) -> CancelRoute {
        if pickingRevolveAxis { return .revolveAxisPick }
        if pickingSweepPath { return .sweepPathPick }
        if pickingLoftProfiles { return .loftProfilePick }
        return .tool
    }

    /// Revolve, Sweep and Loft start from a plain profile extrude:
    /// reachable from it, from another of their picks, or from a built
    /// Revolve / Sweep / Loft on the same profile (each first returns to the
    /// plain extrude, `EditorViewModel.returnToProfileExtrude`).
    static func canSwitchProfileTool(hasSketch: Bool, extruding: Bool, picking: Bool) -> Bool {
        hasSketch && (extruding || picking)
    }

    /// The armed tool shows the Extrude Distance field (a plain extrude, not
    /// Offset Face, Diameter, a face transform or another tool's pick).
    static func showsExtrudeDistance(isExtrudeKind: Bool, offsetFace: Bool, isDiameter: Bool,
                                     faceTransformActive: Bool, picking: Bool) -> Bool {
        isExtrudeKind && !offsetFace && !isDiameter && !faceTransformActive && !picking
    }

    /// The options button's place when the on-arrow value pill is the
    /// choice: it needs the pill to be drawn right now.
    static func valuePillUsable(toolHasValuePill: Bool, onScreen: Bool) -> Bool {
        toolHasValuePill && onScreen
    }

    /// Extrude is lit for the plain pull, not while Offset Face is on or a
    /// revolve axis / sweep path / loft pick has taken over.
    static func extrudeActive(isExtrudeKind: Bool, offsetFace: Bool, picking: Bool) -> Bool {
        isExtrudeKind && !offsetFace && !picking
    }

    /// Offset Face needs an offsettable face picked (or to be on already).
    static func offsetFaceEnabled(offsetFace: Bool, canOffsetFace: Bool) -> Bool {
        offsetFace || canOffsetFace
    }

    /// The tool's options have something to show: not a face move / scale /
    /// rotate, and not a curved region that cannot be pulled.
    static func hasOptions(faceTransformActive: Bool, curvedRegion: Bool, offsetFace: Bool) -> Bool {
        !faceTransformActive && (!curvedRegion || offsetFace)
    }
}

/// The body-mode tools that share the top tool pill and the options window
/// with the Extrude family (no bottom bar): the Modify edits that pick on a
/// body, Reference ▸ Plane / Axis, and Scale, Rotate, Pattern and the
/// primitive edit.
nonisolated enum BodyTool: Equatable, Sendable {
    case chamfer, fillet, shell, replaceFace, deleteFace, imprint
    case axis, plane
    case scale, rotate, pattern, translate
    /// A Move / Rotate / Scale or Mirror step reopened from History.
    case move, mirror
    case primitive
    case union, subtract, intersect

    /// The tool the editor is in, if it is one of these. Scale's numeric
    /// entry rides on top of whatever mode it was opened from, so it wins.
    @MainActor
    static func active(
        mode: EditorMode,
        scaleEntryActive: Bool,
        editingPrimitive: Bool,
        faceMoveActive: Bool = false
    ) -> BodyTool? {
        if scaleEntryActive { return .scale }
        switch mode {
        case .pickingBlendEdges(let kind): return kind == .chamfer ? .chamfer : .fillet
        case .pickingShellFaces: return .shell
        case .pickingReplaceFace: return .replaceFace
        case .pickingDeleteFaces: return .deleteFace
        case .pickingImprintSketch: return .imprint
        case .pickingAxisReferences: return .axis
        case .pickingPlaneReferences: return .plane
        case .rotatingAroundAxis: return .rotate
        case .patterning: return .pattern
        case .translating: return .translate
        case .faceSelected where faceMoveActive: return .translate
        case .editingMoveStep: return .move
        case .editingMirrorStep, .pickingMirrorSource, .pickingMirrorPlane: return .mirror
        case .editingPrimitive: return editingPrimitive ? .primitive : nil
        case .pickingBooleanTool(let kind): return BodyTool(boolean: kind)
        default: return nil
        }
    }

    /// A Modify-group tool: the rail swaps to the Modify submenu with its
    /// row lit, as for the Extrude family.
    var isModifyGroup: Bool {
        switch self {
        case .chamfer, .fillet, .shell, .replaceFace, .deleteFace, .imprint: true
        case .union, .subtract, .intersect: true
        default: false
        }
    }

    init(boolean kind: BooleanKind) {
        switch kind {
        case .union: self = .union
        case .subtract: self = .subtract
        case .intersect: self = .intersect
        }
    }

    /// The boolean this tool is, if it is one.
    var booleanKind: BooleanKind? {
        switch self {
        case .union: .union
        case .subtract: .subtract
        case .intersect: .intersect
        default: nil
        }
    }

    /// The tool draws the top tool pill (Imprint keeps its own prompt pill).
    var usesToolPill: Bool { self != .imprint }

    /// The tool has something for the options window. Delete Face and
    /// Replace Face have no parameter (Replace Face's Flip sits in the pill);
    /// legacy Rotate has its angle once the axis is set, while Rotate Around
    /// Axis always shows its options.
    func hasOptions(rotateHasAxis: Bool, rotateAroundAxisOpen: Bool = false) -> Bool {
        switch self {
        case .deleteFace, .replaceFace, .imprint: false
        case .rotate: rotateAroundAxisOpen || rotateHasAxis
        default: true
        }
    }

    /// The tool has a draggable arrow with pills beside it, where the options
    /// button goes while they are drawn. The rest are picks, or (Rotate) a
    /// drag anywhere, with no arrow.
    var hasValuePill: Bool {
        switch self {
        case .chamfer, .fillet, .shell, .plane, .scale, .pattern, .move, .primitive, .translate: true
        case .replaceFace, .deleteFace, .imprint, .axis, .rotate, .mirror,
             .union, .subtract, .intersect: false
        }
    }

    /// The rail has a row for it. A primitive edit and a reopened Move step
    /// have none: Move/Rotate may be lit then, which is not theirs.
    var hasRailRow: Bool { self != .primitive && self != .move }

    /// Where the options button goes for these tools: beside the value pill
    /// only while it is drawn, and beside the rail label only while the tool's
    /// row is lit there.
    func optionsLocation(_ setting: ModifyToolOptionsLocation,
                         pillOnScreen: Bool, railRowLit: Bool) -> ModifyToolOptionsLocation {
        setting.effective(
            hasValuePill: ToolRailRules.valuePillUsable(toolHasValuePill: hasValuePill, onScreen: pillOnScreen),
            hasActiveRailRow: hasRailRow && railRowLit)
    }
}

/// What the pill says for the body tools: a short status beside the title
/// (a count, or a refusal shown in orange) and the instruction beneath.
nonisolated enum BodyToolText {
    struct Status: Equatable {
        var text: String
        var isFailure: Bool

        init(text: String, isFailure: Bool) {
            self.text = isFailure ? Localization.sentenceCase(text) : text
            self.isFailure = isFailure
        }
    }

    /// Chamfer / Fillet: the kernel's refusal while edges are picked, else
    /// the edge count.
    static func blendStatus(edgeCount: Int, failure: String?) -> Status? {
        guard edgeCount > 0 else { return nil }
        if let failure { return Status(text: failure, isFailure: true) }
        return Status(text: LCount(edgeCount, one: "\(edgeCount) edge selected",
                                   other: "\(edgeCount) edges selected"), isFailure: false)
    }

    static func blendInstruction(kindTitle: String, edgeCount: Int) -> String {
        edgeCount == 0
            ? L("Tap edges to \(Localization.midSentence(kindTitle))")
            : L("Drag to resize, or set the size in the options")
    }

    /// Shell: the kernel's refusal of the current input, else the open-face
    /// count.
    static func shellStatus(hasBody: Bool, openFaces: Int, failure: String? = nil) -> Status? {
        guard hasBody else { return nil }
        if let failure { return Status(text: failure, isFailure: true) }
        guard openFaces > 0 else { return nil }
        return Status(text: LCount(openFaces, one: "\(openFaces) face open", other: "\(openFaces) faces open"),
                      isFailure: false)
    }

    static func shellSelectionCount(hasBody: Bool, openFaces: Int) -> String? {
        if openFaces > 0 { return SelectionCountText.text(edges: 0, faces: openFaces, bodies: 0) }
        if hasBody { return SelectionCountText.text(edges: 0, faces: 0, bodies: 1) }
        return nil
    }

    static func shellInstruction(hasBody: Bool, openFaces: Int = 0) -> String {
        if !hasBody { return L("Tap a body to shell") }
        return openFaces > 0
            ? L("Drag the arrow or set the thickness")
            : L("Tap faces to open (or Apply for a closed hollow)")
    }

    /// Replace Face is a two-stage pick: say which stage, or why the kit
    /// refused.
    static func replaceFaceStatus(refusal: String?) -> Status? {
        guard let refusal, !refusal.isEmpty else { return nil }
        return Status(text: refusal, isFailure: true)
    }

    static func replaceFaceSelectionCount(hasSource: Bool, hasTarget: Bool) -> String? {
        let count = (hasSource ? 1 : 0) + (hasTarget ? 1 : 0)
        return SelectionCountText.text(edges: 0, faces: count, bodies: 0)
    }

    static func replaceFaceInstruction(hasSource: Bool, hasTarget: Bool) -> String {
        if !hasSource { return L("Tap the face to replace") }
        if !hasTarget { return L("Now tap the face to move it to") }
        return L("Ready — Apply to replace")
    }

    /// A picked face with no preview: the neighbours cannot close the gap.
    static func deleteFaceStatus(hasBody: Bool, count: Int, hasPreview: Bool) -> Status? {
        guard hasBody, count > 0 else { return nil }
        if !hasPreview { return Status(text: L("The surrounding faces can't heal that"), isFailure: true) }
        return Status(text: LCount(count, one: "\(count) face to delete", other: "\(count) faces to delete"),
                      isFailure: false)
    }

    static func deleteFaceSelectionCount(hasBody: Bool, faceCount: Int) -> String? {
        if faceCount > 0 { return SelectionCountText.text(edges: 0, faces: faceCount, bodies: 0) }
        if hasBody { return SelectionCountText.text(edges: 0, faces: 0, bodies: 1) }
        return nil
    }

    static func deleteFaceInstruction(hasBody: Bool) -> String {
        hasBody ? L("Tap the faces to delete") : L("Tap a body to edit")
    }

    /// A reopened transform step is named after what it does, as its glyph
    /// is: Scale, else Rotate, else Move.
    enum MoveStepTitle: Equatable { case move, rotate, scale }

    static func moveStepTitle(_ delta: Transform3D) -> MoveStepTitle {
        if abs(delta.scale - 1) > 1e-9 { return .scale }
        if abs(abs(delta.rotation.real) - 1) > 1e-9 { return .rotate }
        return .move
    }

    static func moveStepName(_ title: MoveStepTitle) -> String {
        switch title {
        case .move: L("Move")
        case .rotate: L("Rotate Around Axis")
        case .scale: L("Scale")
        }
    }

    static var moveStepInstruction: String { L("Drag the arrows or rings, or set the values") }
    static var mirrorStepInstruction: String { L("Tap a face or plane to mirror across") }

    static var rotateAroundAxisTitle: String { L("Rotate Around Axis") }

    static func rotateInstruction(hasAxis: Bool) -> String {
        hasAxis ? L("Drag to rotate (5° steps), or type an angle") : L("Tap a sketch line, or pick a world axis")
    }
}

/// What is picked, as the rail and the info bar count it: "1 plane, 2 edges, 1 body".
/// Always planes, shapes, edges, faces, bodies, leaving out the kinds with none.
nonisolated enum SelectionCountText {
    static func text(planes: Int = 0, shapes: Int = 0, edges: Int, faces: Int, bodies: Int) -> String? {
        var parts: [String] = []
        if planes > 0 { parts.append(LCount(planes, one: "\(planes) plane", other: "\(planes) planes")) }
        if shapes > 0 { parts.append(LCount(shapes, one: "\(shapes) shape", other: "\(shapes) shapes")) }
        if edges > 0 { parts.append(LCount(edges, one: "\(edges) edge", other: "\(edges) edges")) }
        if faces > 0 { parts.append(LCount(faces, one: "\(faces) face", other: "\(faces) faces")) }
        if bodies > 0 { parts.append(LCount(bodies, one: "\(bodies) body", other: "\(bodies) bodies")) }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }
}
