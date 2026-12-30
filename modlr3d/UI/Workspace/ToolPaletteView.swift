//
//  ToolPaletteView.swift
//  modlr3d
//
//  Floating left tool palette. Context-sensitive: sketch tools
//  show only while sketching, body/3D tools only otherwise. Tools are described
//  as `ToolItem`s; related ones collapse into `ToolGroup`s that expand into a
//  vertical labelled column beside the palette.
//

import SwiftUI

// MARK: - Palette model (view-layer only; values captured at build time)

private enum ToolMenu { case insert }

private enum ReferenceFamily { case plane, axis }

/// Plane or Axis with its constructions listed.
private struct ReferenceMenu: Equatable {
    var family: ReferenceFamily
    /// The constructions that did not fit are open beside the rest.
    var showsMore = false
}

/// The second column a sketch-rail row can open beside the rail.
private enum ColumnKind: Equatable {
    case lineArc, spline, rectangle, more, sketchMenu

    /// The armed tools this column belongs to (More and the Sketch menu
    /// belong to none).
    func matches(_ tool: SketchTool?) -> Bool {
        switch self {
        case .lineArc: tool == .line || tool == .arc
        case .spline: tool == .spline
        case .rectangle: tool == .rect
        case .more, .sketchMenu: false
        }
    }
}

/// One cell of an open column: its label (outside the bar) and its button.
private struct ColumnCell: Identifiable {
    let id: String
    let title: String
    let mode: String?
    var dividerBefore = false
    let content: AnyView
}

private struct ToolItem: Identifiable {
    let id: String
    let label: String
    let icon: String
    var enabled: Bool = true
    var active: Bool = false
    /// Explicit accessibility identifier; nil = rely on the visible label text.
    var accessibilityID: String? = nil
    var run: () -> Void = {}
    var menu: ToolMenu? = nil
    /// Draws a custom sketch-tool glyph (`SketchToolIcon`) instead of `icon`.
    var iconKind: SketchToolIconKind? = nil
    /// Draws a Reference glyph (`ReferenceToolIcon`) instead of `icon`.
    var referenceIcon: ReferenceToolIconKind? = nil
    /// Draws a Modify or Transform glyph (`ModifyToolIcon`) instead of `icon`.
    var modifyIcon: ModifyToolIconKind? = nil
    /// Opens (or toggles) a column itself, so a tap must not close it first.
    var keepsColumn = false
    /// Its rows are listed below it: lit, but not an armed tool.
    var expanded = false
    /// A divider sits above this row in a column.
    var dividerBefore = false
    /// Overrides the rail label (title and second line) — the Sketch button
    /// shows the sketch's name and plane, Construct its On state.
    var caption: (title: String, mode: String?)? = nil
    /// A small amber count beside the label (other sketches on this plane).
    var badge: Int? = nil
    /// Drawn as an xmark in a gray tinted rounded cell (Cancel selection).
    var grayCell = false
}

private struct ToolGroup: Identifiable {
    let id: String
    let label: String
    let icon: String
    let items: [ToolItem]
    /// Draws a custom sketch-tool glyph (`SketchToolIcon`) instead of `icon`.
    var iconKind: SketchToolIconKind? = nil
}

/// One palette row: a standalone tool, or a group that opens a flyout.
private enum PaletteEntry: Identifiable {
    case item(ToolItem)
    case group(ToolGroup)
    /// The id keeps several dividers in one rail apart.
    case divider(String)
    var id: String {
        switch self {
        case .divider(let id): return "divider_" + id
        case .item(let i): return "i_" + i.id
        case .group(let g): return "g_" + g.id
        }
    }
}

/// Records each group button's frame (in the palette coordinate space) so the
/// flyout can be positioned beside the tapped group.
private struct GroupFrameKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

/// Records each palette row's frame (in the palette coordinate space) so its
/// label can be drawn outside the bar, beside the icon.
private struct RowFrameKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

struct ToolPaletteView: View {
    @Bindable var viewModel: EditorViewModel
    /// The height the palette may occupy (above the corner cluster); <= 0
    /// means unknown, so sketch mode shows every tool.
    var availableHeight: CGFloat = 0
    @Environment(\.colorScheme) private var colorScheme

    private var paletteOnRight: Bool { AppSettings.shared.paletteOnRight }

    @State private var expandedGroupID: String?
    @State private var openColumn: ColumnKind?
    /// Set while Plane or Axis lists its constructions: under the two in the
    /// centred Reference column, or beside them when that does not fit.
    @State private var referenceMenu: ReferenceMenu?
    @State private var groupFrames: [String: CGRect] = [:]
    @State private var rowFrames: [String: CGRect] = [:]
    @State private var paletteSize: CGSize = .zero

    private static let rowPitch: CGFloat = 50
    private static let cellHeight: CGFloat = 40
    /// A divider inside a column (9) and the row spacing after it.
    private static let columnDividerPitch: CGFloat = 19
    /// A cell (44) and the column's padding.
    private static let columnWidth: CGFloat = 52
    /// Rail padding (12) plus the two dividers (under the Sketch button and
    /// above Construct, 9 + 10pt of spacing each), less the spacing a column
    /// of rows never has after its last row.
    private static let sketchFixedHeight: CGFloat = 40
    /// Body mode: rail padding (12) less the spacing after the last row.
    private static let bodyFixedHeight: CGFloat = 2
    /// The Modify submenu's pinned rows: Cancel selection (a row pitch) and
    /// the divider under it (9 + 10pt of spacing).
    private static let submenuPinnedHeight: CGFloat = rowPitch + 19

    var body: some View {
        Group {
            if viewModel.mode.isSketching {
                paletteColumn(spacing: 10, verticalPadding: 6)
            } else {
                // The rail itself swaps to the Modify submenu while a tool
                // is armed: `.id` makes it a new view, `.transition` fades.
                // Rows that do not fit go into the More column
                // (`ModifyRailLayout`); the rail never scrolls.
                paletteColumn(spacing: 10, verticalPadding: 6)
                    // `.contain` keeps every tool button its own element.
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("ToolPalette")
                    .id(railID)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .animation(.snappy(duration: 0.2), value: railID)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .shadow(color: .black.opacity(0.15), radius: 10, y: 3)
        .coordinateSpace(name: "palette")
        .onGeometryChange(for: CGSize.self) { $0.size } action: { paletteSize = $0 }
        .onPreferenceChange(GroupFrameKey.self) { groupFrames = $0 }
        .onPreferenceChange(RowFrameKey.self) { rowFrames = $0 }
        .overlay(alignment: .topLeading) { labelsOverlay }
        .overlay(alignment: paletteOnRight ? .topTrailing : .topLeading) { optionsButtonOverlay }
        .onChange(of: optionsRow != nil, initial: true) { _, lit in viewModel.railRowLit = lit }
        .onDisappear { viewModel.railRowLit = false }
        .overlay(alignment: paletteOnRight ? .topTrailing : .topLeading) { flyoutOverlay }
        .overlay(alignment: paletteOnRight ? .topTrailing : .topLeading) { columnOverlay }
        .overlay(alignment: paletteOnRight ? .topTrailing : .topLeading) { referenceOverlay }
        // A context flip (enter/leave sketch or rail switch) closes any open flyout.
        .onChange(of: railID) { _, _ in dismissFlyouts() }
        .onChange(of: viewModel.selectionToolContext) { _, _ in
            if openColumn == .more { openColumn = nil }
        }
        .onChange(of: viewModel.mode.isSketching) { _, _ in
            // Exit Sketch may ask for a group to open in the same pass.
            if viewModel.openPaletteGroupRequest == nil { dismissFlyouts() }
        }
        .onChange(of: viewModel.openPaletteGroupRequest) { _, request in openRequestedGroup(request) }
        // A tap on empty canvas closes any open group or column; with
        // Plane or Axis expanded, it first goes back to just those two.
        .onChange(of: viewModel.emptyCanvasTapCount) { _, _ in
            withAnimation(.snappy(duration: 0.18)) {
                if referenceMenu != nil { referenceMenu = nil } else { dismissFlyouts() }
            }
        }
        .onAppear { openRequestedGroup(viewModel.openPaletteGroupRequest) }
        // Arming another tool closes a column that belongs to the old one.
        .onChange(of: viewModel.mode.sketchTool) { _, tool in
            guard let open = openColumn else { return }
            if !open.matches(tool) { openColumn = nil }
        }
        .onChange(of: viewModel.isPickingSketchPlane) { _, picking in
            if !picking, expandedGroupID == "Sketch" { expandedGroupID = nil }
        }
    }

    /// A column is open and its anchor row is on the rail.
    private var columnIsShowing: Bool {
        openColumn.map { rowFrames[columnAnchorID($0)] != nil } ?? false
    }

    /// Open the group a view-model action asked for (Exit Sketch opens
    /// Transform with the armed tool selected), then consume the request.
    private func openRequestedGroup(_ request: String?) {
        guard let request else { return }
        viewModel.openPaletteGroupRequest = nil
        guard !viewModel.mode.isSketching, !showsSubmenu, !showsSelectionRail else { return }
        openColumn = nil
        referenceMenu = nil
        withAnimation(.snappy(duration: 0.18)) { expandedGroupID = request }
    }

    private func dismissFlyouts() {
        expandedGroupID = nil
        openColumn = nil
        referenceMenu = nil
    }

    private func paletteColumn(spacing: CGFloat, verticalPadding: CGFloat) -> some View {
        VStack(spacing: spacing) {
            ForEach(entries) { entry in
                Group {
                    switch entry {
                    case .item(let item): toolView(item)
                    case .group(let group): groupButton(group)
                    case .divider: Self.divider
                    }
                }
                .background(GeometryReader { geo in
                    Color.clear.preference(key: RowFrameKey.self,
                                           value: [entry.id: geo.frame(in: .named("palette"))])
                })
            }
        }
        .padding(.vertical, verticalPadding)
        .padding(.horizontal, 4)
    }

    /// The line between groups of rows. Fixed width: a bare Rectangle is
    /// greedy and would stretch the rail across the viewport.
    private static var divider: some View {
        Rectangle().fill(Color(uiColor: .separator))
            .frame(width: 32, height: 1)
            .padding(.vertical, 4)
    }

    // MARK: - Labels beside the bar

    /// Title (and current submode, if any) of each palette row.
    private func rowLabel(_ entry: PaletteEntry) -> (title: String, mode: String?) {
        switch entry {
        case .divider: return ("", nil)
        case .group(let g): return (g.label, nil)
        case .item(let i):
            if let caption = i.caption { return caption }
            if let kind = i.iconKind { return (kind.railTitle, kind.modeTitle) }
            return (i.label, nil)
        }
    }

    /// Every row's label, drawn outside the bar beside its icon (right of the
    /// bar, or left when the palette is on the right). Purely visual: no hit
    /// testing, hidden from accessibility (the buttons carry their labels),
    /// and hidden while a flyout is open so the two never overlap.
    private var labelsOverlay: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                ForEach(entries) { entry in
                    if case .divider = entry {
                        EmptyView()
                    } else if let frame = rowFrames[entry.id],
                              // A scrolling rail: no label for a row
                              // scrolled out of the bar.
                              frame.minY >= -1, frame.maxY <= geo.size.height + 1 {
                        let label = rowLabel(entry)
                        RailLabel(title: label.title, mode: label.mode, trailing: paletteOnRight,
                                  badge: { if case .item(let i) = entry { return i.badge }; return nil }())
                            .fixedSize()
                            .frame(width: 0, height: frame.height,
                                   alignment: paletteOnRight ? .trailing : .leading)
                            .offset(x: paletteOnRight ? -8 : geo.size.width + 8, y: frame.minY)
                    }
                }
            }
        }
        .opacity(expandedGroupID == nil && !columnIsShowing && !referenceOnRail ? 1 : 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // MARK: - Entries by context

    private var entries: [PaletteEntry] {
        if viewModel.mode.isSketching { return sketchLayout.shown }
        return referenceOnRail ? referenceRows.map(PaletteEntry.item) : bodyLayout.shown
    }

    /// Which body rail is showing; a change fades one into the other.
    private var railID: String {
        referenceOnRail ? "reference" : showsSubmenu ? "submenu" : showsSelectionRail ? "selection" : "main"
    }

    /// A tool is armed on a face or profile, or a Modify-group tool (Chamfer
    /// … Imprint Edge) is picking: the rail is the Modify submenu.
    private var showsSubmenu: Bool {
        !viewModel.mode.isSketching && (viewModel.toolOutline != nil
            || (viewModel.modifyBodyToolArmed && viewModel.selectionRailHold == nil))
    }

    /// Contextual selection rail when bodies, planes, or sketch shapes are
    /// selected in model mode without an active Modify submenu tool.
    private var showsSelectionRail: Bool {
        !viewModel.mode.isSketching && !showsSubmenu && viewModel.showsSelectionToolRail
    }

    /// The main body rail's rows, in priority order.
    private var mainRows: [PaletteEntry] {
        // Delete sits in the bottom-left cluster beside Undo/Redo, as in sketch mode.
        [.item(sketchItem), .group(modifyGroup), .group(transformGroup),
         .group(constructGroup), .item(measureItem)]
    }

    /// The body rail (main, selection, or Modify submenu): pinned rows, the
    /// rows that fit, then More when some do not; the rest go in the More
    /// column. The lit row always stays on the rail.
    private var bodyLayout: (shown: [PaletteEntry], hidden: [PaletteEntry]) {
        let submenu = showsSubmenu
        let selectionRail = showsSelectionRail
        // A selection with no tool armed leads the rail with Cancel
        // selection too.
        let pinsCancel = submenu || selectionRail || viewModel.selectionCountText != nil
        let pinned = pinsCancel ? submenuPinned : []
        let rows = submenu ? submenuEntries : selectionRail ? selectionRailEntries : mainRows
        let byID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let split = ModifyRailLayout.split(
            rows: rows.map(\.id), available: availableHeight,
            active: rows.first(where: Self.isActive)?.id, rowPitch: Self.rowPitch,
            fixedHeight: Self.bodyFixedHeight + (pinsCancel ? Self.submenuPinnedHeight : 0))
        let shown = pinned + split.rail.compactMap { byID[$0] }
            + (split.showsMore ? [.item(moreItem)] : [])
        return (shown, split.more.compactMap { byID[$0] })
    }

    // MARK: - Modify submenu (a tool is armed)

    private var isPickingRevolveAxis: Bool { viewModel.mode == .pickingRevolveAxis }
    private var isPickingSweepPath: Bool { viewModel.mode == .pickingSweepPath }
    private var isPickingLoftProfiles: Bool { viewModel.mode == .pickingLoftProfiles }

    /// The count under "Cancel selection": "1 face", "3 faces", "1 profile".
    private func pickCountText(_ outline: EditorViewModel.ToolOutline) -> String? {
        ToolPillText.pickCount(
            offsetFace: outline.offsetFace, offsetFaceCount: outline.offsetFaceCount,
            hasSourceBody: outline.hasSourceBody, hasSketch: outline.hasSketch,
            sweepPathCount: outline.sweepPathCount, loftProfileCount: outline.loftProfileCount,
            isSweep: outline.kind == .sweep || isPickingSweepPath,
            isLoft: outline.kind == .loft || isPickingLoftProfiles,
            profileCount: outline.spansSketches ? outline.pickedProfileCount : 1)
    }

    /// The count under Cancel selection while a body tool is armed: always
    /// the items selected, never a failure message.
    private func bodyToolCountText(_ tool: BodyTool) -> String? {
        switch tool {
        case .chamfer, .fillet:
            let count = viewModel.blendSelectedEdges.isEmpty ? 0 : viewModel.blendSelectedEdgeCount
            return SelectionCountText.text(edges: count, faces: 0, bodies: 0)
        case .shell:
            return BodyToolText.shellSelectionCount(
                hasBody: viewModel.shellBodyID != nil,
                openFaces: viewModel.shellSelectedFaces.count)
        case .deleteFace:
            return BodyToolText.deleteFaceSelectionCount(
                hasBody: viewModel.deleteFaceBodyID != nil,
                faceCount: viewModel.deleteFaceTargets.count)
        case .replaceFace:
            return BodyToolText.replaceFaceSelectionCount(
                hasSource: viewModel.replaceSourceFace != nil,
                hasTarget: viewModel.replaceTargetPlane != nil)
        case .union, .subtract, .intersect:
            return viewModel.booleanToolCountText
        default:
            return nil
        }
    }

    /// Cancel selection (with the pick count under it) and its divider: the
    /// Modify submenu's pinned rows.
    private var submenuPinned: [PaletteEntry] {
        let count = viewModel.toolOutline.flatMap(pickCountText)
            ?? viewModel.bodyToolPillTool.flatMap(bodyToolCountText)
            ?? viewModel.selectionRailSubtitle
            ?? viewModel.selectionRailHold?.subtitle
            ?? viewModel.selectionCountText
        let cancel = ToolItem(
            id: "CancelSelection", label: L("Cancel selection"), icon: "xmark",
            accessibilityID: "CancelSelectionButton",
            run: { viewModel.cancelToolSelection() },
            caption: (L("Cancel selection"), count), grayCell: true)
        return [.item(cancel), .divider("cancel")]
    }

    /// Contextual selection rail rows ordered by `SelectionToolRules`.
    private var selectionRailEntries: [PaletteEntry] {
        SelectionToolRules.tools(for: viewModel.selectionToolContext).map { kind in
            var item = selectionRailItem(for: kind)
            // The armed tool may have taken the selection these rows check;
            // it is put back before another one starts.
            if viewModel.selectionRailHold != nil { item.enabled = true }
            if item.active {
                item.run = { viewModel.putAwaySelectionTool(kind) }
            } else if item.menu == nil {
                let begin = item.run
                item.run = { viewModel.startSelectionTool(kind, begin: begin) }
            }
            return .item(item)
        }
    }

    private func selectionRailItem(for kind: SelectionToolKind) -> ToolItem {
        switch kind {
        case .sketch: sketchItem
        case .text:
            ToolItem(id: "Text", label: L("Text"), icon: "textformat",
                     accessibilityID: "Text",
                     run: { viewModel.startSketch(tool: .text) })
        case .project:
            ToolItem(id: "Project", label: L("Project"), icon: "square.on.square.dashed",
                     accessibilityID: "ProjectButton",
                     run: { viewModel.startSketch(tool: .project) }, iconKind: .project)
        case .offsetEdge:
            ToolItem(id: "OffsetEdge", label: L("Offset Edge"), icon: "square.on.square.dashed",
                     accessibilityID: "OffsetEdgeButton",
                     run: { viewModel.startSketch(tool: .offset) }, iconKind: .offsetEdge)
        case .moveRotate:
            ToolItem(id: "MoveRotate", label: L("Move/Rotate"), icon: "move.3d",
                     active: viewModel.selectionToolContext.activeTool == .moveRotate,
                     accessibilityID: "MoveRotateButton",
                     run: { viewModel.cancelActiveTransformToolWithoutDeselecting() },
                     modifyIcon: .moveRotate)
        case .extrude:
            modifyItem(L("Extrude"), ToolGlyphs.extrude, .extrude, "ExtrudeButton", glyph: .extrude)
        case .offsetFace:
            ToolItem(id: "OffsetFace", label: L("Offset Face"), icon: ToolGlyphs.offsetFaceSymbol,
                     enabled: false, accessibilityID: "OffsetFaceButton", modifyIcon: .offsetFace)
        case .revolve:
            modifyItem(L("Revolve"), ToolGlyphs.revolve, .revolve, "RevolveButton", glyph: .revolve)
        case .sweep:
            modifyItem(L("Sweep"), ToolGlyphs.sweep, .sweep, "SweepButton", glyph: .sweep)
        case .loft:
            modifyItem(L("Loft"), ToolGlyphs.loft, .loft, "LoftButton", glyph: .loft)
        case .move:
            toggleItem(L("Translate"), ToolGlyphs.move, "TranslateButton", glyph: .translate,
                       active: viewModel.isMoveToolActive && !viewModel.modelSketchMoveToolArmed,
                       enabled: !viewModel.selection.isEmpty || viewModel.canTransformModelSketches
                           || viewModel.selectedPlane != nil,
                       begin: { viewModel.beginMoveTool() }, cancel: { viewModel.cancelMoveTool() })
        case .scale:
            toggleItem(L("Scale"), ToolGlyphs.scale, "ScaleButton", glyph: .scale,
                       active: viewModel.isScaleToolActive,
                       enabled: !viewModel.selection.isEmpty || viewModel.selectedPlane != nil,
                       begin: { viewModel.beginScaleTool() }, cancel: { viewModel.cancelScaleTool() })
        case .rotate:
            toggleItem(L("Rotate"), ToolGlyphs.rotate, "RotateAxisButton", glyph: .rotate,
                       active: viewModel.isRotateToolActive,
                       enabled: !viewModel.selection.isEmpty || viewModel.canTransformModelSketches
                           || viewModel.selectedPlane != nil,
                       begin: { viewModel.beginRotateTool() }, cancel: { viewModel.cancelRotateTool() })
        case .mirror:
            toggleItem(L("Mirror"), ToolGlyphs.mirror, "MirrorButton", glyph: .mirror,
                       active: viewModel.isMirrorPickActive, enabled: true,
                       begin: { viewModel.beginMirror() },
                       cancel: { viewModel.cancelMirrorTool() })
        case .align: alignItem
        case .split:
            toggleItem(L("Split"), "square.split.1x2", "SplitButton", glyph: .split,
                       active: isMode { if case .pickingSplitCutter = $0 { return true }; return false },
                       enabled: viewModel.selection.count == 1
                           || (viewModel.selection.isEmpty && viewModel.selectedPlane != nil),
                       begin: { viewModel.beginSplitCutterPick() }, cancel: { viewModel.cancelSplitCutterPick() })
        case .patternLinear: patternItem(.linear)
        case .patternCircular: patternItem(.circular)
        case .patternAlongPath: patternItem(.alongPath)
        case .fillet: filletItem
        case .chamfer: chamferItem
        case .shell: shellItem
        case .replaceFace: replaceFaceItem
        case .deleteFace: deleteFaceItem
        case .imprintEdge: imprintItem
        case .union: booleanItem(L("Union"), ToolGlyphs.union, .union)
        case .subtract: booleanItem(L("Subtract"), ToolGlyphs.subtract, .subtract)
        case .intersect: booleanItem(L("Intersect"), ToolGlyphs.intersect, .intersect)
        case .axisPerpToFace: axisConstructionItem(.perpendicularToFaceAtPoint, qualified: true)
        case .axisTwoPlanes: axisConstructionItem(.twoPlanes, qualified: true)
        case .axisAlongEdge: axisConstructionItem(.alongEdge, qualified: true)
        case .planeOffset: planeConstructionItem(.offset, qualified: true)
        case .planeParallelToFace: planeConstructionItem(.parallelToFaceAtPoint, qualified: true)
        case .planeMidplane: planeConstructionItem(.midplane, qualified: true)
        case .planePerpToEdge: planeConstructionItem(.perpendicularToEdgeAtPoint, qualified: true)
        case .planeThroughEdgeAtAngle: planeConstructionItem(.throughEdgeAtAngle, qualified: true)
        case .planeOnCurve: planeConstructionItem(.onCurveAtPoint, qualified: true)
        case .visualize:
            ToolItem(id: "Visualize", label: L("Visualize"), icon: "paintpalette",
                     accessibilityID: "VisualizeButton",
                     run: { viewModel.enterVisualize() })
        case .newDrawing:
            ToolItem(id: "NewDrawing", label: L("New Drawing"), icon: "doc.richtext",
                     accessibilityID: "NewDrawingButton",
                     run: { viewModel.newDrawing(designName: viewModel.session.project.name) })
        }
    }

    /// While a tool is armed on a pick, the rail is the ordered face / profile
    /// submenu, led by Cancel selection (`submenuPinned`): Offset Face is lit
    /// by default on a body face, Extrude on a sketch profile.
    private var submenuEntries: [PaletteEntry] {
        guard let outline = viewModel.toolOutline else { return bodyToolSubmenuEntries }
        let picking = isPickingRevolveAxis || isPickingSweepPath || isPickingLoftProfiles
        // Revolve, Sweep and Loft start from a plain profile extrude;
        // a built Revolve / Sweep / Loft first returns to it.
        // A step edited from History stays the tool it was recorded with.
        let canSwitch = ToolRailRules.canSwitchProfileTool(
            hasSketch: outline.hasSketch, extruding: viewModel.mode == .extruding, picking: picking) && !outline.editsStep
        let back = { viewModel.returnToProfileExtrude() }
        // Profiles of several sketches only loft; Revolve and Sweep take one.
        let canSwitchOne = canSwitch && !outline.spansSketches
        let loftFromFace = viewModel.canStartLoftFromFace
        let revolveActive = outline.kind == .revolve || isPickingRevolveAxis
        let sweepActive = outline.kind == .sweep || isPickingSweepPath
        let loftActive = outline.kind == .loft || isPickingLoftProfiles
        let isPlanarFace = outline.hasSourceBody && !outline.curvedRegion
        let faceTransformActive = viewModel.faceMoveActive || viewModel.faceScaleActive || viewModel.faceRotateActive
        let clearFaceTransforms = {
            viewModel.faceMoveActive = false
            viewModel.faceScaleActive = false
            viewModel.faceRotateActive = false
        }

        let context = FaceSubmenuContext(
            hasSourceBody: outline.hasSourceBody,
            hasSketch: outline.hasSketch,
            isPlanarFace: isPlanarFace,
            editsStep: outline.editsStep,
            canOffsetFace: ToolRailRules.offsetFaceEnabled(offsetFace: outline.offsetFace,
                                                           canOffsetFace: outline.canOffsetFace),
            canSwitchOne: canSwitchOne,
            canLoft: canSwitch || loftActive || loftFromFace,
            revolveActive: revolveActive,
            sweepActive: sweepActive,
            totalBodyCount: viewModel.session.document.bodies.count,
            selectionCount: viewModel.selection.count,
            canMirror: viewModel.canMirrorFromModelView,
            canPatternLinear: viewModel.canBeginPattern(.linear),
            canPatternCircular: viewModel.canBeginPattern(.circular),
            canPatternAlongPath: viewModel.canBeginPattern(.alongPath)
        )

        func afterCancelTool(_ item: ToolItem) -> ToolItem {
            var item = item
            let begin = item.run
            item.run = { viewModel.cancelTool(); begin() }
            return item
        }

        return SelectionToolRules.faceSubmenuTools(for: context).map { kind in
            let item: ToolItem = switch kind {
            case .sketch: sketchItem
            case .moveRotate:
                toggleItem(L("Move/Rotate"), "move.3d", "MoveRotateButton", glyph: .moveRotate,
                           active: viewModel.faceMoveActive, enabled: true,
                           begin: { viewModel.beginMoveTool() }, cancel: { viewModel.cancelMoveTool() })
            case .scale:
                toggleItem(L("Scale"), ToolGlyphs.scale, "ScaleButton", glyph: .scale,
                           active: viewModel.faceScaleActive, enabled: true,
                           begin: { viewModel.beginScaleTool() }, cancel: { viewModel.cancelScaleTool() })
            case .align: afterCancelTool(alignItem)
            case .offsetFace:
                ToolItem(
                    id: "OffsetFace", label: L("Offset Face"), icon: ToolGlyphs.offsetFaceSymbol,
                    enabled: context.canOffsetFace,
                    active: outline.offsetFace && !picking && !faceTransformActive,
                    accessibilityID: "OffsetFaceButton",
                    run: {
                        clearFaceTransforms()
                        if !outline.offsetFace { viewModel.setFaceExtrudes(false) }
                    }, modifyIcon: .offsetFace)
            case .fillet: afterCancelTool(filletItem)
            case .chamfer: afterCancelTool(chamferItem)
            case .extrude:
                ToolItem(
                    id: "Extrude", label: L("Extrude"), icon: ToolGlyphs.extrude,
                    enabled: !outline.editsStep,
                    active: ToolRailRules.extrudeActive(
                        isExtrudeKind: outline.kind == .extrude, offsetFace: outline.offsetFace, picking: picking)
                        && !faceTransformActive,
                    accessibilityID: "ExtrudeButton",
                    run: {
                        clearFaceTransforms()
                        if outline.offsetFace { viewModel.setFaceExtrudes(true) } else { back() }
                    }, modifyIcon: .extrude)
            case .shell: shellItem
            case .axisPerpToFace: axisConstructionItem(.perpendicularToFaceAtPoint, qualified: true)
            case .planeOffset: planeConstructionItem(.offset, qualified: true)
            case .visualize:
                ToolItem(id: "Visualize", label: L("Visualize"), icon: "paintpalette",
                         accessibilityID: "VisualizeButton",
                         run: { viewModel.enterVisualize() })
            case .patternLinear: patternItem(.linear)
            case .patternCircular: patternItem(.circular)
            case .patternAlongPath: patternItem(.alongPath)
            case .move:
                toggleItem(L("Translate"), ToolGlyphs.move, "TranslateButton", glyph: .translate,
                           active: viewModel.faceMoveActive, enabled: true,
                           begin: { viewModel.beginMoveTool() }, cancel: { viewModel.cancelMoveTool() })
            case .rotate:
                toggleItem(L("Rotate"), ToolGlyphs.rotate, "RotateAxisButton", glyph: .rotate,
                           active: viewModel.faceRotateActive, enabled: true,
                           begin: { viewModel.beginRotateTool() }, cancel: { viewModel.cancelRotateTool() })
            case .mirror:
                toggleItem(L("Mirror"), ToolGlyphs.mirror, "MirrorButton", glyph: .mirror,
                           active: viewModel.isMirrorPickActive, enabled: true,
                           begin: { viewModel.beginMirror() },
                           cancel: { viewModel.cancelMirrorTool() })
            case .loft:
                ToolItem(
                    id: "Loft", label: L("Loft"), icon: ToolGlyphs.loft,
                    enabled: canSwitch || loftActive || loftFromFace, active: loftActive,
                    accessibilityID: "LoftButton",
                    run: {
                        if loftActive { back() }
                        else if canSwitch { back(); viewModel.beginLoftProfilePick() }
                        else if loftFromFace { viewModel.beginLoftProfilePick() }
                    }, modifyIcon: .loft)
            case .split: afterCancelTool(splitItem)
            case .revolve:
                ToolItem(
                    id: "Revolve", label: L("Revolve"), icon: ToolGlyphs.revolve,
                    enabled: canSwitchOne || revolveActive, active: revolveActive,
                    accessibilityID: "RevolveButton",
                    run: {
                        if revolveActive { back() }
                        else if canSwitchOne { back(); viewModel.beginRevolveAxisPick() }
                    }, modifyIcon: .revolve)
            case .sweep:
                ToolItem(
                    id: "Sweep", label: L("Sweep"), icon: ToolGlyphs.sweep,
                    enabled: canSwitchOne || sweepActive, active: sweepActive,
                    accessibilityID: "SweepButton",
                    run: {
                        if sweepActive { back() }
                        else if canSwitchOne { back(); viewModel.beginSweepPathPick() }
                    }, modifyIcon: .sweep)
            case .deleteFace: afterCancelTool(deleteFaceItem)
            case .replaceFace: afterCancelTool(replaceFaceItem)
            case .offsetEdge:
                ToolItem(id: "OffsetEdge", label: L("Offset Edge"), icon: "square.on.square.dashed",
                         accessibilityID: "OffsetEdgeButton",
                         run: { viewModel.startSketch(tool: .offset) }, iconKind: .offsetEdge)
            case .project:
                ToolItem(id: "Project", label: L("Project"), icon: "square.on.square.dashed",
                         accessibilityID: "ProjectButton",
                         run: { viewModel.startSketch(tool: .project) }, iconKind: .project)
            case .imprintEdge: afterCancelTool(imprintItem)
            case .text:
                ToolItem(id: "Text", label: L("Text"), icon: "textformat",
                         accessibilityID: "Text",
                         run: { viewModel.startSketch(tool: .text) })
            case .axisTwoPlanes: axisConstructionItem(.twoPlanes, qualified: true)
            case .axisAlongEdge: axisConstructionItem(.alongEdge, qualified: true)
            case .planeParallelToFace: planeConstructionItem(.parallelToFaceAtPoint, qualified: true)
            case .planeMidplane: planeConstructionItem(.midplane, qualified: true)
            case .planePerpToEdge: planeConstructionItem(.perpendicularToEdgeAtPoint, qualified: true)
            case .planeThroughEdgeAtAngle: planeConstructionItem(.throughEdgeAtAngle, qualified: true)
            case .planeOnCurve: planeConstructionItem(.onCurveAtPoint, qualified: true)
            case .union: afterCancelTool(booleanItem(L("Union"), ToolGlyphs.union, .union))
            case .subtract: afterCancelTool(booleanItem(L("Subtract"), ToolGlyphs.subtract, .subtract))
            case .intersect: afterCancelTool(booleanItem(L("Intersect"), ToolGlyphs.intersect, .intersect))
            case .newDrawing:
                ToolItem(id: "NewDrawing", label: L("New Drawing"), icon: "doc.richtext",
                         accessibilityID: "NewDrawingButton",
                         run: { viewModel.newDrawing(designName: viewModel.session.project.name) })
            }
            return .item(item)
        }
    }

    /// The submenu while a Modify-group body tool (Chamfer … Imprint Edge)
    /// is picking: the profile tools as the main flyout has them, then the
    /// edit tools with the armed one lit (tapping it cancels it).
    private var bodyToolSubmenuEntries: [PaletteEntry] {
        let profileTools = [
            modifyItem(L("Extrude"), ToolGlyphs.extrude, .extrude, "ExtrudeButton", glyph: .extrude),
            modifyItem(L("Revolve"), ToolGlyphs.revolve, .revolve, "RevolveButton", glyph: .revolve),
            modifyItem(L("Sweep"), ToolGlyphs.sweep, .sweep, "SweepButton", glyph: .sweep),
            modifyItem(L("Loft"), ToolGlyphs.loft, .loft, "LoftButton", glyph: .loft),
        ]
        let offsetFace = ToolItem(
            id: "OffsetFace", label: L("Offset Face"), icon: ToolGlyphs.offsetFaceSymbol,
            enabled: false, accessibilityID: "OffsetFaceButton", modifyIcon: .offsetFace)
        // Leave the armed tool before beginning another one.
        // One boolean to another keeps the picks (`armBoolean` reads them).
        let booleanIDs: Set<String> = viewModel.mode.booleanToolKind == nil
            ? [] : Set([BooleanKind.union, .subtract, .intersect].map(BooleanToolText.title))
        let switched = (profileTools + modifyEditItems).map { item -> ToolItem in
            guard !item.active, !booleanIDs.contains(item.id) else { return item }
            var item = item
            let begin = item.run
            item.run = { viewModel.cancelBodyTool(); begin() }
            return item
        }
        return [.item(switched[0]), .item(offsetFace)]
            + switched.dropFirst().map(PaletteEntry.item)
    }

    /// The lit row the options button sits beside: the tool's own, or its
    /// group's on the main rail. None while a flyout covers the labels.
    private var optionsRow: PaletteEntry? {
        guard AppSettings.shared.modifyToolOptionsLocation == .railLabel,
              !viewModel.mode.isSketching, viewModel.toolHasOptions,
              expandedGroupID == nil, !columnIsShowing, !referenceOnRail else { return nil }
        return entries.first { Self.isActive($0) && rowFrames[$0.id] != nil }
    }

    /// The options button beside the lit row's label (Settings: Beside the
    /// Tool Label). Its own hit-testable overlay: the labels' overlay has
    /// hit testing off.
    @ViewBuilder
    private var optionsButtonOverlay: some View {
        if viewModel.toolOptionsLocation == .railLabel, let row = optionsRow, let frame = rowFrames[row.id] {
            let label = rowLabel(row)
            // The label's own size, kept invisible, so the button follows it.
            let ghost = RailLabel(title: label.title, mode: label.mode, trailing: paletteOnRight)
                .fixedSize().hidden().accessibilityHidden(true)
            HStack(spacing: 6) {
                if paletteOnRight {
                    ToolOptionsButton(viewModel: viewModel)
                    ghost
                } else {
                    ghost
                    ToolOptionsButton(viewModel: viewModel)
                }
            }
            .fixedSize()
            .frame(height: frame.height)
            // Something drawn behind it, however faint: without it a tap on
            // the button goes through to the canvas, which closes the tool.
            .background(Color.black.opacity(0.01))
            .offset(x: paletteOnRight ? -(paletteSize.width + 8) : paletteSize.width + 8, y: frame.minY)
        }
    }

    /// Tools that always live in the More column (in this order) unless one
    /// is active and swaps onto the rail. Trim sits beside Delete instead.
    private var sketchMoreRows: [PaletteEntry] {
        // Offset Edge is sketch-only: there is nothing to offset from outside a
        // sketch, so it is absent from the body-mode group.
        [.item(sketchTool(L("Polygon"), "hexagon", .polygon)),
         .item(textItem),
         .item(sketchTool(L("Offset Edge"), "square.on.square.dashed", .offset)),
         .item(sketchTool(L("Project"), "square.on.square.dashed", .project)),
         .item(sketchMirrorItem),
         .group(symbolGroup)]
    }

    private static func isActive(_ entry: PaletteEntry) -> Bool {
        switch entry {
        case .item(let i): i.active
        case .group(let g): g.items.contains { $0.active }
        case .divider: false
        }
    }

    /// Exit, the Sketch button, divider, the draw tools that fit (the last
    /// slot shows an active More tool instead), More, divider, then Construct;
    /// the rest go in the More column.
    private var sketchLayout: (shown: [PaletteEntry], hidden: [PaletteEntry]) {
        let draw = drawItems.map(PaletteEntry.item)
        let more = sketchMoreRows
        let all = draw + more
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let visible = SketchRailLayout.visibleDrawCount(
            drawCount: draw.count, available: availableHeight,
            rowPitch: Self.rowPitch, fixedHeight: Self.sketchFixedHeight)
        // An armed sketch tool decides the swap: arming a main tool restores
        // the rail even while a Symbol insert or Mirror pick is still pending.
        // Only with no tool armed does such a pending More tool take the slot.
        let toolRows = draw + more.prefix(4) // Polygon, Text, Offset Edge, Project
        let active = viewModel.mode.sketchTool != nil
            ? toolRows.first(where: Self.isActive)?.id
            : all.first(where: Self.isActive)?.id
        let split = SketchRailLayout.split(draw: draw.map(\.id), more: more.map(\.id),
                                           visibleDraw: visible, active: active)
        let hidden = split.more.compactMap { byID[$0] }
        let shown: [PaletteEntry] = [.item(exitItem), .item(sketchMenuItem), .divider("top")]
            + split.rail.compactMap { byID[$0] } + [.item(moreItem), .divider("bottom"), .item(constructItem)]
        return (shown, hidden)
    }

    private func flattenedItems(_ rows: [PaletteEntry]) -> [ToolItem] {
        rows.flatMap { entry -> [ToolItem] in
            switch entry {
            case .item(let i): return [i]
            case .group(let g): return g.items
            case .divider: return []
            }
        }
    }

    /// Lit only while its column is open: an active More tool shows on the rail.
    private var moreItem: ToolItem {
        ToolItem(id: "More", label: L("More"), icon: "ellipsis",
                 active: openColumn == .more,
                 accessibilityID: "RailMoreButton",
                 run: { toggleColumn(.more) }, iconKind: .more, keepsColumn: true)
    }

    private var exitItem: ToolItem {
        ToolItem(id: "ExitSketch", label: L("Exit Sketching"), icon: "xmark",
                 accessibilityID: "ExitSketchButton",
                 run: { viewModel.exitSketch() }, iconKind: .exitSketch)
    }

    /// The Sketch button: the active sketch's name, its plane and shape
    /// count, and a badge when other visible sketches share the plane. Opens
    /// the Sketch menu column.
    private var sketchMenuItem: ToolItem {
        let sketch = viewModel.activeSketch
        let others = viewModel.otherSketchesOnActivePlane.count
        let subtitle: String? = sketch.map { sketch in
            let plane = EditorViewModel.planeName(of: sketch.plane,
                                                  constructionPlanes: viewModel.session.document.planes)
            let n = EditorViewModel.shapeCount(of: sketch)
            return plane + " · " + (n == 1 ? L("1 shape") : L("\(n) shapes"))
        }
        return ToolItem(id: "SketchMenu", label: sketch?.name ?? L("Sketch"), icon: "square.dashed",
                        active: openColumn == .sketchMenu,
                        accessibilityID: "SketchMenuButton",
                        run: { toggleColumn(.sketchMenu) }, iconKind: .sketchMenu, keepsColumn: true,
                        caption: (sketch?.name ?? L("Sketch"), subtitle),
                        badge: others > 0 ? others : nil)
    }

    /// The Sketch menu's rows, in order; Merge only when there is something
    /// on this plane to merge.
    private var sketchMenuRows: [ToolItem] {
        let projecting = viewModel.mode.sketchTool == .project
        var rows = [
            ToolItem(id: "RenameSketch", label: L("Rename"), icon: "pencil",
                     accessibilityID: "RenameSketchButton",
                     run: { viewModel.showRenameSketchPrompt = true }, iconKind: .renameSketch),
            ToolItem(id: "MoveSketchToPlane", label: L("Move to Plane"), icon: "hand.tap",
                     active: viewModel.isPickingSketchHostPlane,
                     accessibilityID: "MoveSketchToPlaneButton",
                     run: {
                         if viewModel.isPickingSketchHostPlane {
                             viewModel.cancelMoveSketchToPlane()
                         } else {
                             viewModel.beginMoveSketchToPlane()
                         }
                     }, iconKind: .moveSketchToPlane),
            ToolItem(id: "SketchMenuProject", label: L("Project Edges"), icon: "square.on.square.dashed",
                     active: projecting, accessibilityID: "SketchMenuProjectButton",
                     run: { projecting ? viewModel.deselectSketchTool() : viewModel.startSketch(tool: .project) },
                     iconKind: .project, caption: (L("Project Edges"), nil)),
        ]
        if !viewModel.otherSketchesOnActivePlane.isEmpty {
            rows.append(ToolItem(id: "MergeSketches", label: L("Merge Sketches"), icon: "arrow.triangle.merge",
                                 accessibilityID: "MergeSketchesButton",
                                 run: { viewModel.mergeSketchesOnActivePlane() }, iconKind: .mergeSketches))
        }
        rows.append(ToolItem(id: "NewSketchHere", label: L("New Sketch on Same Plane"), icon: "plus.square.dashed",
                             accessibilityID: "NewSketchHereButton",
                             run: { viewModel.newSketchHere() }, iconKind: .newSketchHere))
        return rows
    }

    private func toggleColumn(_ kind: ColumnKind) {
        withAnimation(.snappy(duration: 0.18)) {
            referenceMenu = nil
            openColumn = openColumn == kind ? nil : kind
        }
    }

    private var currentGroups: [ToolGroup] {
        entries.compactMap { if case .group(let g) = $0 { return g }; return nil }
    }

    // MARK: - Groups

    /// Body mode's Sketch: one button that enters a sketch at once (on the
    /// selected plane/face, else the work or grid plane) with Line/Arc armed;
    /// the rail then switches to the sketch tools. The id keeps "SketchGroup"
    /// for the UI tests that look for it.
    private var sketchItem: ToolItem {
        ToolItem(id: "Sketch", label: L("Sketch"), icon: "pencil.line",
                 accessibilityID: "SketchGroup",
                 run: { viewModel.startSketch(tool: nil) }, iconKind: .railSketch)
    }

    private var modifyGroup: ToolGroup {
        ToolGroup(id: "Modify", label: L("Modify"), icon: "cube", items: [
            modifyItem(L("Extrude"), ToolGlyphs.extrude, .extrude, "ExtrudeButton", glyph: .extrude),
            // Offset Face lives in the Modify submenu only: it needs a face
            // already picked, which this flyout never has.
            modifyItem(L("Revolve"), ToolGlyphs.revolve, .revolve, "RevolveButton", glyph: .revolve),
            modifyItem(L("Sweep"), ToolGlyphs.sweep, .sweep, "SweepButton", glyph: .sweep),
            modifyItem(L("Loft"), ToolGlyphs.loft, .loft, "LoftButton", glyph: .loft),
        ] + modifyEditItems, iconKind: .railModify)
    }

    private var chamferItem: ToolItem {
        toggleItem(L("Chamfer"), ToolGlyphs.chamfer, "ChamferButton", glyph: .chamfer,
                   active: isMode { if case .pickingBlendEdges(.chamfer) = $0 { return true }; return false },
                   enabled: !viewModel.session.document.bodies.isEmpty,
                   begin: { viewModel.beginBlend(.chamfer) }, cancel: { viewModel.cancelBlend() })
    }

    private var filletItem: ToolItem {
        toggleItem(L("Fillet"), ToolGlyphs.fillet, "FilletButton", glyph: .fillet,
                   active: isMode { if case .pickingBlendEdges(.fillet) = $0 { return true }; return false },
                   enabled: !viewModel.session.document.bodies.isEmpty,
                   begin: { viewModel.beginBlend(.fillet) }, cancel: { viewModel.cancelBlend() })
    }

    private var shellItem: ToolItem {
        toggleItem(L("Shell"), ToolGlyphs.shell, "ShellButton", glyph: .shell,
                   active: isMode { if case .pickingShellFaces = $0 { return true }; return false },
                   enabled: !viewModel.session.document.bodies.isEmpty,
                   begin: { viewModel.beginShell() }, cancel: { viewModel.cancelShell() })
    }

    private var replaceFaceItem: ToolItem {
        toggleItem(L("Replace Face"), ToolGlyphs.replaceFace, "ReplaceFaceButton", glyph: .replaceFace,
                   active: isMode { if case .pickingReplaceFace = $0 { return true }; return false },
                   enabled: !viewModel.session.document.bodies.isEmpty,
                   begin: { viewModel.beginReplaceFace() },
                   cancel: { viewModel.cancelReplaceFace() })
    }

    private var deleteFaceItem: ToolItem {
        toggleItem(L("Delete Face"), ToolGlyphs.deleteFace, "DeleteFaceButton", glyph: .deleteFace,
                   active: isMode { if case .pickingDeleteFaces = $0 { return true }; return false },
                   enabled: !viewModel.session.document.bodies.isEmpty,
                   begin: { viewModel.beginDeleteFace() },
                   cancel: { viewModel.cancelDeleteFace() })
    }

    private var imprintItem: ToolItem {
        toggleItem(L("Imprint Edge"), ToolGlyphs.imprint, "ImprintButton", glyph: .imprintEdge,
                   active: isMode { if case .pickingImprintSketch = $0 { return true }; return false },
                   enabled: viewModel.selection.count == 1,
                   begin: { viewModel.beginImprint() },
                   cancel: { viewModel.cancelImprint() })
    }

    private var scaleItem: ToolItem {
        toggleItem(L("Scale"), ToolGlyphs.scale, "ScaleButton", glyph: .scale,
                   active: viewModel.isScaleToolActive,
                   enabled: !viewModel.selection.isEmpty,
                   begin: { viewModel.beginScaleTool() }, cancel: { viewModel.cancelScaleTool() })
    }

    private var moveItem: ToolItem {
        toggleItem(L("Move"), ToolGlyphs.move, "TranslateButton", glyph: .translate,
                   active: viewModel.isMoveToolActive,
                   enabled: !viewModel.selection.isEmpty || viewModel.canTransformModelSketches,
                   begin: { viewModel.beginMoveTool() }, cancel: { viewModel.cancelMoveTool() })
    }

    private var rotateItem: ToolItem {
        toggleItem(L("Rotate"), ToolGlyphs.rotate, "RotateAxisButton", glyph: .rotate,
                   active: viewModel.isRotateToolActive,
                   enabled: !viewModel.selection.isEmpty || viewModel.canTransformModelSketches,
                   begin: { viewModel.beginRotateTool() }, cancel: { viewModel.cancelRotateTool() })
    }

    private var alignItem: ToolItem {
        toggleItem(L("Align"), "point.3.connected.trianglepath.dotted", "AlignButton", glyph: .align,
                   active: isMode { if case .aligning = $0 { return true }; return false },
                   enabled: viewModel.session.document.bodies.count >= 2,
                   begin: { viewModel.beginAlignPick() }, cancel: { viewModel.cancelAlign() })
    }

    private var splitItem: ToolItem {
        toggleItem(L("Split"), "square.split.1x2", "SplitButton", glyph: .split,
                   active: isMode { if case .pickingSplitCutter = $0 { return true }; return false },
                   enabled: viewModel.selection.count == 1,
                   begin: { viewModel.beginSplitCutterPick() }, cancel: { viewModel.cancelSplitCutterPick() })
    }

    /// Chamfer through Intersect: the Modify tools that work on bodies. They
    /// sit in the main flyout and, after a cancel, in the submenu.
    private var modifyEditItems: [ToolItem] {
        [
            chamferItem,
            filletItem,
            shellItem,
            replaceFaceItem,
            deleteFaceItem,
            imprintItem,
            booleanItem(L("Union"), ToolGlyphs.union, .union),
            booleanItem(L("Subtract"), ToolGlyphs.subtract, .subtract),
            booleanItem(L("Intersect"), ToolGlyphs.intersect, .intersect),
        ]
    }

    private var transformGroup: ToolGroup {
        ToolGroup(id: "Transform", label: L("Transform"), icon: "move.3d", items: [
            scaleItem,
            // Bodies, or sketch shapes picked in the model view: the same
            // face / plane menu either way.
            // Nothing selected: Mirror asks what to mirror, then the plane.
            toggleItem(L("Mirror"), ToolGlyphs.mirror, "MirrorButton", glyph: .mirror,
                       active: viewModel.isMirrorPickActive, enabled: true,
                       begin: { viewModel.beginMirror() },
                       cancel: { viewModel.cancelMirrorTool() }),
            moveItem,
            rotateItem,
            alignItem,
            splitItem,
            patternItem(.linear),
            patternItem(.circular),
            patternItem(.alongPath),
        ], iconKind: .railTransform)
    }

    private var symbolGroup: ToolGroup {
        ToolGroup(id: "Symbol", label: L("Symbol"), icon: "rectangle.stack", items: [
            ToolItem(id: "Symbol", label: L("Symbol"), icon: "rectangle.stack.badge.plus",
                     enabled: viewModel.canMakeSymbol, accessibilityID: "MakeSymbolButton",
                     run: { viewModel.showMakeSymbolPrompt = true }, iconKind: .symbol),
            ToolItem(id: "Insert", label: L("Insert"), icon: "rectangle.stack",
                     enabled: viewModel.mode.isSketching && !viewModel.session.document.symbols.isEmpty,
                     active: viewModel.pendingSymbolID != nil,
                     accessibilityID: "InsertSymbolMenu", menu: .insert),
        ], iconKind: .symbol)
    }

    // MARK: - Standalone items

    private var drawItems: [ToolItem] {
        [sketchTool(L("Line"), "line.diagonal", .line),
         sketchTool(L("Spline"), "point.bottomleft.forward.to.point.topright.scurvepath", .spline),
         sketchTool(L("Rectangle"), "rectangle", .rect),
         sketchTool(L("Circle"), "circle", .circle),
         sketchTool(L("Ellipse"), "oval", .ellipse)]
    }

    private var textItem: ToolItem { sketchTool(L("Text"), "textformat", .text) }

    /// Reference (spec §6.1–6.2): Plane and Axis, and under a divider the
    /// constructions of whichever of them is open (`referenceOverlay` lists
    /// them instead when the centred column does not fit). Construction geometry,
    /// so it sits apart from Modify — nothing it makes is a body. The id stays
    /// "Construct" for the UI tests; the label is Reference so it never reads
    /// like sketch mode's Construct toggle.
    private var constructGroup: ToolGroup {
        var constructions = referenceMenu.map { constructionItems($0.family) } ?? []
        if !constructions.isEmpty { constructions[0].dividerBefore = true }
        return ToolGroup(id: "Construct", label: L("Reference"), icon: "square.3.layers.3d",
                         items: referenceRows + constructions, iconKind: .railReference)
    }

    private func constructionItems(_ family: ReferenceFamily) -> [ToolItem] {
        family == .plane ? planeConstructionItems : axisConstructionItems
    }

    /// Plane and Axis themselves.
    private var referenceRows: [ToolItem] {
        let document = viewModel.session.document
        let plane = referenceItem(
            .plane, id: "Plane", label: L("Plane"), icon: "square.3.layers.3d.top.filled", glyph: .plane,
            armed: isMode { if case .pickingPlaneReferences = $0 { return true }; return false })
        var axis = referenceItem(
            .axis, id: "Axis", label: L("Axis"), icon: "line.diagonal.arrow", glyph: .axis,
            armed: isMode { if case .pickingAxisReferences = $0 { return true }; return false })
        axis.enabled = !(document.bodies.isEmpty && document.planes.isEmpty && document.sketches.isEmpty)
        return [plane, axis]
    }

    /// Plane and Axis have taken the main rail's place.
    private var referenceOnRail: Bool {
        referenceMenu != nil && !viewModel.mode.isSketching && !constructionsFitUnderReference
    }

    /// The constructions fit under Plane and Axis in the Reference column,
    /// centred in the rail's region. Never when Reference itself has moved
    /// into the rail's More column.
    private var constructionsFitUnderReference: Bool {
        guard bodyLayout.shown.contains(where: { $0.id == "g_Construct" }) else { return false }
        return ReferenceMenuLayout.fits(
            available: availableHeight, rowPitch: Self.rowPitch, dividerPitch: Self.columnDividerPitch)
    }

    /// Plane or Axis: a tap lists its constructions below, or folds them.
    private func referenceItem(_ family: ReferenceFamily, id: String, label: String, icon: String,
                               glyph: ReferenceToolIconKind, armed: Bool) -> ToolItem {
        let expanded = referenceMenu?.family == family
        return ToolItem(id: id, label: label, icon: icon, active: armed,
                        accessibilityID: id + "Button",
                        run: {
                            withAnimation(.snappy(duration: 0.18)) {
                                referenceMenu = expanded ? nil : ReferenceMenu(family: family)
                            }
                        }, referenceIcon: glyph, keepsColumn: true, expanded: expanded)
    }

    private func planeConstructionItem(_ construction: PlaneConstruction, qualified: Bool = false) -> ToolItem {
        let armed = viewModel.planeConstruction == construction
            && isMode { if case .pickingPlaneReferences = $0 { return true }; return false }
        return ToolItem(id: "Plane-" + construction.rawValue, label: construction.title,
                        icon: construction.symbol, active: armed,
                        accessibilityID: "PlaneConstruction-" + construction.rawValue,
                        run: { viewModel.beginPlaneTool(construction) },
                        referenceIcon: .planeConstruction(construction),
                        caption: qualified ? construction.selectionRailLabel : construction.railLabel)
    }

    private var planeConstructionItems: [ToolItem] {
        PlaneConstruction.allCases.map { planeConstructionItem($0) }
    }

    private func axisConstructionItem(_ construction: AxisConstruction, qualified: Bool = false) -> ToolItem {
        let armed = viewModel.axisConstruction == construction
            && isMode { if case .pickingAxisReferences = $0 { return true }; return false }
        return ToolItem(id: "Axis-" + construction.rawValue, label: construction.menuTitle,
                        icon: construction.symbol, active: armed,
                        accessibilityID: "AxisConstruction-" + construction.rawValue,
                        run: { viewModel.beginAxisTool(construction) },
                        referenceIcon: .axisConstruction(construction),
                        caption: qualified ? construction.selectionRailLabel : construction.railLabel)
    }

    private var axisConstructionItems: [ToolItem] {
        AxisConstruction.allCases.map { axisConstructionItem($0) }
    }

    private var measureItem: ToolItem {
        ToolItem(id: "Measure", label: L("Measure"), icon: "ruler",
                 active: isMode { if case .measuring = $0 { return true }; return false },
                 accessibilityID: "MeasureButton", run: { viewModel.toggleMeasure() },
                 iconKind: .railMeasure)
    }

    /// Sketch ▸ Mirror: select shapes, tap Mirror, then tap the line to
    /// mirror them across (tap again to cancel the pick).
    private var sketchMirrorItem: ToolItem {
        ToolItem(id: "SketchMirror", label: L("Mirror"), icon: ToolGlyphs.mirror,
                 enabled: viewModel.isPickingSketchMirrorAxis || !viewModel.sketchMirrorSourceIDs.isEmpty,
                 active: viewModel.isPickingSketchMirrorAxis, accessibilityID: "SketchMirrorButton",
                 run: {
                     if viewModel.isPickingSketchMirrorAxis {
                         viewModel.cancelSketchMirrorPick()
                     } else {
                         viewModel.beginSketchMirror()
                     }
                 }, iconKind: .mirror)
    }

    private var constructItem: ToolItem {
        ToolItem(id: "Construct", label: L("Construct"), icon: "square.dashed",
                 enabled: viewModel.mode.isSketching,
                 active: viewModel.sketchConstructionMode, accessibilityID: "ConstructionButton",
                 run: { viewModel.toggleSketchConstructionMode() },
                 iconKind: .construct,
                 caption: (SketchToolIconKind.construct.railTitle,
                           viewModel.sketchConstructionMode ? L("On") : nil))
    }

    // MARK: - Item builders

    private func sketchTool(_ label: String, _ icon: String, _ tool: SketchTool) -> ToolItem {
        let active: Bool = {
            guard case .sketching(_, let current) = viewModel.mode else { return false }
            // Line and Arc share one rail button: the Arc tool is Line in Arc mode.
            if tool == .line { return current == .line || current == .arc }
            return current == tool
        }()
        // Line, Spline and Rectangle own a mode column.
        let column: ColumnKind? = tool == .line ? .lineArc : tool == .spline ? .spline : tool == .rect ? .rectangle : nil
        let kind: SketchToolIconKind? = switch tool {
        case .line: .lineArc(viewModel.lineArcMode)
        case .spline: .spline(viewModel.splineType)
        case .rect: .rectangle(viewModel.rectangleType)
        case .circle: .circle
        case .ellipse: .ellipse
        case .polygon: .polygon
        case .offset: .offsetEdge
        case .project: .project
        default: nil
        }
        return ToolItem(id: label, label: label, icon: icon, active: active,
                        // Line keeps a fixed id: its caption follows the mode (Auto/Line/Arc).
                        accessibilityID: tool == .rect ? L("Rect") : tool == .line ? "Line"
                            // Offset's caption reads "Offset Edge"; UI tests find it as "Offset".
                            : tool == .offset ? "Offset" : nil,
                        run: {
                            if let column {
                                // Mode tools never deselect: an inactive tap arms it
                                // and opens the column; an active tap toggles it.
                                if !active { viewModel.startSketch(tool: tool) }
                                withAnimation(.snappy(duration: 0.18)) {
                                    openColumn = active && openColumn == column ? nil : column
                                }
                            } else if active {
                                // Other tools: tapping the active tool deselects it (same toggle as
                                // CreateTool): with no tool armed, empty-space drags orbit the sketch view.
                                viewModel.deselectSketchTool()
                            } else {
                                viewModel.startSketch(tool: tool)
                            }
                        }, iconKind: kind, keepsColumn: column != nil)
    }

    private func modifyItem(_ label: String, _ icon: String, _ tool: CreateTool, _ axid: String,
                            glyph: ModifyToolIconKind) -> ToolItem {
        // Faces picked on several bodies loft at once.
        let fromFaces = tool == .loft && viewModel.canStartLoftFromPickedFaces
        let active = viewModel.pendingCreateTool == tool
        return ToolItem(id: label, label: label, icon: icon,
                        enabled: viewModel.hasExtrudableProfile || fromFaces, active: active,
                        accessibilityID: axid,
                        run: {
                            if fromFaces { viewModel.beginLoftProfilePick() }
                            else if active { viewModel.cancelCreate() }
                            else { viewModel.beginCreate(tool) }
                        }, modifyIcon: glyph)
    }

    private func booleanItem(_ label: String, _ icon: String, _ kind: BooleanKind) -> ToolItem {
        let isArming = viewModel.mode.booleanToolKind == kind
        return ToolItem(id: label, label: label, icon: icon,
                        enabled: viewModel.visibleBodyCount >= 2 || isArming,
                        active: isArming,
                        run: { isArming ? viewModel.cancelBooleanPicking() : viewModel.armBoolean(kind) },
                        modifyIcon: ModifyToolIconKind(kind))
    }

    #if DEBUG
    /// Invokes the real face-submenu Shell row (used by unit tests to cover
    /// the palette's `run` closure rather than calling `beginShell()` alone).
    @discardableResult
    func runFaceSubmenuShell() -> Bool {
        for entry in submenuEntries {
            if case .item(let item) = entry, item.accessibilityID == "ShellButton" {
                item.run()
                return true
            }
        }
        return false
    }
    #endif

    private func toggleItem(_ label: String, _ icon: String, _ axid: String, glyph: ModifyToolIconKind? = nil,
                            active: Bool, enabled: Bool,
                            begin: @escaping () -> Void, cancel: @escaping () -> Void) -> ToolItem {
        ToolItem(id: label, label: label, icon: icon,
                 enabled: enabled || active, active: active,
                 accessibilityID: axid, run: { active ? cancel() : begin() }, modifyIcon: glyph)
    }

    private func isMode(_ predicate: (EditorMode) -> Bool) -> Bool { predicate(viewModel.mode) }

    /// Pattern – Linear, Pattern – Circular, or Pattern – Along Path, each its
    /// own tool. Lit only while its own kind is open.
    private func patternItem(_ kind: EditorViewModel.PatternState.Kind) -> ToolItem {
        let title: String
        let axid: String
        let glyph: ModifyToolIconKind
        let subtitle: String
        switch kind {
        case .linear:
            title = L("Pattern – Linear")
            axid = "PatternLinearButton"
            glyph = .patternLinear
            subtitle = L("Linear")
        case .circular:
            title = L("Pattern – Circular")
            axid = "PatternCircularButton"
            glyph = .patternCircular
            subtitle = L("Circular")
        case .alongPath:
            title = L("Pattern – Along Path")
            axid = "PatternAlongPathButton"
            glyph = .patternAlongPath
            subtitle = L("Along Path")
        }
        let active = isMode { if case .patterning = $0 { return true }; return false }
            && viewModel.openPatternKind == kind
        var item = toggleItem(title, ToolGlyphs.pattern, axid, glyph: glyph,
                              active: active, enabled: viewModel.canBeginPattern(kind),
                              begin: { viewModel.beginPattern(kind) }, cancel: { viewModel.cancelPattern() })
        item.caption = (L("Pattern"), subtitle)
        return item
    }

    // MARK: - Second column

    private func cellButton(id: String, kind: SketchToolIconKind, title: String,
                            selected: Bool, action: @escaping () -> Void) -> ColumnCell {
        ColumnCell(id: id, title: title, mode: nil, content: AnyView(
            Button(action: action) {
                SketchToolIcon(kind: kind, selected: selected,
                               color: SelectedToolStyle.ink(active: selected, colorScheme))
                    .frame(width: 30, height: 30)
                    .frame(width: 44, height: 40)
                    .contentShape(Rectangle())
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(title)
                    .modifier(SelectedToolBackground(active: selected))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(id)
        ))
    }

    private func columnCells(_ kind: ColumnKind) -> [ColumnCell] {
        switch kind {
        case .lineArc:
            return LineArcMode.allCases.map { mode in
                cellButton(id: "LineArcMode-" + mode.rawValue, kind: .lineArc(mode), title: mode.title,
                           selected: viewModel.lineArcMode == mode) {
                    viewModel.setLineArcMode(mode); openColumn = nil
                }
            }
        case .spline:
            return SplineType.allCases.map { type in
                cellButton(id: "SplineType-" + type.rawValue, kind: .spline(type), title: type.title,
                           selected: viewModel.splineType == type) {
                    viewModel.setSplineType(type); openColumn = nil
                }
            }
        case .rectangle:
            return RectangleType.allCases.map { type in
                cellButton(id: "RectangleType-" + type.rawValue, kind: .rectangle(type), title: type.title,
                           selected: viewModel.rectangleType == type) {
                    viewModel.setRectangleType(type); openColumn = nil
                }
            }
        case .sketchMenu:
            return columnCells(sketchMenuRows)
        case .more:
            let hidden = viewModel.mode.isSketching ? sketchLayout.hidden : bodyLayout.hidden
            return columnCells(flattenedItems(hidden))
        }
    }

    private func columnAnchorID(_ kind: ColumnKind) -> String {
        switch kind {
        case .lineArc: "i_" + L("Line")
        case .spline: "i_" + L("Spline")
        case .rectangle: "i_" + L("Rectangle")
        case .more: "i_More"
        case .sketchMenu: "i_SketchMenu"
        }
    }

    /// The open column: a second bar beside the rail, same formatting, with
    /// its labels on the outer side. Shifted up so it stays above the rail's
    /// available bottom; More grows upward from its own row.
    @ViewBuilder
    private var columnOverlay: some View {
        if let kind = openColumn, let anchor = rowFrames[columnAnchorID(kind)] {
            columnView(columnCells(kind), anchor: anchor, placement: kind == .more ? .growsUp : .level)
        }
    }

    /// The constructions beside Plane and Axis while those two are the rail:
    /// level with the one that is open, and folded into a More column of
    /// their own when they do not fit.
    @ViewBuilder
    private var referenceOverlay: some View {
        if referenceOnRail, let menu = referenceMenu,
           let anchor = rowFrames[menu.family == .plane ? "i_Plane" : "i_Axis"] {
            let items = constructionItems(menu.family)
            let split = ReferenceMenuLayout.split(
                rows: items.map(\.id), available: availableHeight,
                active: items.first(where: \.active)?.id, rowPitch: Self.rowPitch)
            let more = ToolItem(id: "ReferenceMore", label: L("More"), icon: "ellipsis",
                                active: menu.showsMore, accessibilityID: "ReferenceMoreButton",
                                run: {
                                    withAnimation(.snappy(duration: 0.18)) { referenceMenu?.showsMore.toggle() }
                                }, iconKind: .more, keepsColumn: true)
            let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
            let listed = split.rail.compactMap { byID[$0] } + (split.showsMore ? [more] : [])
            let showsMore = menu.showsMore && split.showsMore
            // Both columns are placed from the palette's own corner.
            ZStack(alignment: paletteOnRight ? .topTrailing : .topLeading) {
                columnView(columnCells(listed), anchor: anchor, placement: .level, showsLabels: !showsMore)
                if showsMore {
                    // More is the last row of the first column.
                    let top = columnPlace(rows: listed.count, dividers: 0, anchor: anchor, placement: .level).top
                    let row = CGRect(x: 0, y: top + 6 + CGFloat(split.rail.count) * Self.rowPitch,
                                     width: 0, height: Self.cellHeight)
                    columnView(columnCells(split.more.compactMap { byID[$0] }), anchor: row, placement: .growsUp, level: 1)
                }
            }
        }
    }

    /// Tools as the labelled cells of a column.
    private func columnCells(_ items: [ToolItem]) -> [ColumnCell] {
        items.map { item in
            let label = rowLabel(.item(item))
            return ColumnCell(id: item.id, title: label.title, mode: label.mode,
                              dividerBefore: item.dividerBefore,
                              content: AnyView(toolView(item, inFlyout: true)))
        }
    }

    /// How a column stands: against its anchor row, or centred on the rail.
    private enum ColumnPlacement { case level, growsUp, centred }

    /// Where a column of `rows` sits, from the palette's top, and its height
    /// (`height` is cut to the region; `fullHeight` is not).
    private func columnPlace(rows n: Int, dividers: Int, anchor: CGRect, placement: ColumnPlacement)
        -> (top: CGFloat, height: CGFloat, fullHeight: CGFloat) {
        let fullHeight = CGFloat(n) * Self.cellHeight + CGFloat(max(n - 1, 0)) * 10 + 12
            + CGFloat(dividers) * Self.columnDividerPitch
        // The palette is centred in a region `availableHeight` tall, so its
        // top sits `slack` below that region's top. Offsets are relative to
        // the palette's top; keep the column inside the region, and scroll
        // it when it is taller than the region (short split-view windows).
        let region = availableHeight > 0 ? availableHeight : paletteSize.height
        let slack = max((region - paletteSize.height) / 2, 0)
        let height = min(fullHeight, region)
        let wanted = switch placement {
        case .level: anchor.minY - 6
        case .growsUp: anchor.maxY + 6 - height
        case .centred: ReferenceMenuLayout.centredTop(height: height, paletteHeight: paletteSize.height)
        }
        return (min(max(wanted, -slack), region - slack - height), height, fullHeight)
    }

    /// A column of labelled cells beside the rail, placed against `anchor`.
    /// `level` 1 stands beside another column, whose labels are then off.
    private func columnView(_ cells: [ColumnCell], anchor: CGRect, placement: ColumnPlacement,
                            level: Int = 0, showsLabels: Bool = true) -> some View {
        let place = columnPlace(rows: cells.count, dividers: cells.filter(\.dividerBefore).count,
                                anchor: anchor, placement: placement)
        let x = paletteSize.width + 8 + CGFloat(level) * (Self.columnWidth + 8)
        let bar = VStack(spacing: 10) {
            ForEach(cells) { cell in
                if cell.dividerBefore { Self.divider }
                cell.content
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 4)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .shadow(color: .black.opacity(0.15), radius: 10, y: 3)
        let labels = VStack(alignment: paletteOnRight ? .trailing : .leading, spacing: 10) {
            ForEach(cells) { cell in
                if cell.dividerBefore { Self.divider.hidden() }
                RailLabel(title: cell.title, mode: cell.mode, trailing: paletteOnRight)
                    .fixedSize()
                    .frame(height: Self.cellHeight)
            }
        }
        .padding(.vertical, 6)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        let column = HStack(alignment: .top, spacing: 8) {
            if showsLabels, paletteOnRight { labels }
            bar
            if showsLabels, !paletteOnRight { labels }
        }
        .fixedSize()
        return Group {
            if place.fullHeight > place.height {
                ScrollView(.vertical, showsIndicators: false) { column }
                    .frame(height: place.height)
                    .fixedSize(horizontal: true, vertical: false)
            } else {
                column
            }
        }
        .offset(x: paletteOnRight ? -x : x, y: place.top)
        .transition(.opacity)
    }

    // MARK: - Group button + flyout

    private func groupButton(_ group: ToolGroup) -> some View {
        let anyActive = group.items.contains { $0.active }
        let expanded = expandedGroupID == group.id
        return Button {
            openColumn = nil
            withAnimation(.snappy(duration: 0.18)) {
                referenceMenu = nil
                expandedGroupID = expanded ? nil : group.id
            }
            // "Select Sketch": the three rectangles appear at once (or the
            // sketch opens on the selected plane); the flyout beside them
            // picks a tool first instead. Any other group drops that pick.
            if group.id == "Sketch", !expanded {
                viewModel.startSketch(tool: nil)
            } else {
                viewModel.cancelPlanePicking()
            }
        } label: {
            if let kind = group.iconKind {
                SketchToolIcon(kind: kind, selected: anyActive,
                               color: anyActive ? SelectedToolStyle.amber : Color.primary)
                    .frame(width: 30, height: 30)
                    .frame(width: 44, height: 40)
                    .contentShape(Rectangle())
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(group.label)
            } else {
                paletteIcon(group.icon, label: group.label)
                    .foregroundStyle(anyActive ? SelectedToolStyle.amber : Color.primary)
            }
        }
        .buttonStyle(.plain)
        .modifier(SelectedToolBackground(active: expanded || anyActive))
        .background(GeometryReader { geo in
            Color.clear.preference(
                key: GroupFrameKey.self,
                value: [group.id: geo.frame(in: .named("palette"))]
            )
        })
        .accessibilityIdentifier(group.id + "Group")
    }

    /// A group's menu: a vertical, labelled column (the sketch rail's look)
    /// beside the group's row, one row per tool. Reference's is centred in
    /// the rail's region instead, and re-centres as it grows.
    @ViewBuilder
    private var flyoutOverlay: some View {
        if let id = expandedGroupID,
           let group = currentGroups.first(where: { $0.id == id }),
           let frame = groupFrames[id] {
            columnView(columnCells(group.items), anchor: frame,
                       placement: group.id == "Construct" ? .centred : .level)
        }
    }

    // MARK: - Rendering

    @ViewBuilder
    private func toolView(_ item: ToolItem, inFlyout: Bool = false) -> some View {
        switch item.menu {
        case .insert: insertSymbolMenu
        case nil: actionButton(item, inFlyout: inFlyout)
        }
    }

    @ViewBuilder
    private func actionButton(_ item: ToolItem, inFlyout: Bool) -> some View {
        let button = Button {
            if !item.keepsColumn { openColumn = nil }
            item.run()
            if inFlyout, !item.keepsColumn { dismissFlyouts() }
        } label: {
            itemIcon(item, active: item.active || item.expanded)
        }
        .buttonStyle(.plain)
        .disabled(!item.enabled)
        if let axid = item.accessibilityID {
            button.accessibilityIdentifier(axid)
        } else {
            button
        }
    }

    // MARK: - Menu-backed tools (kept bespoke)

    private var insertSymbolMenu: some View {
        let armed = viewModel.pendingSymbolID != nil
        return Menu {
            ForEach(viewModel.session.document.symbols) { symbol in
                Button(symbol.name) {
                    viewModel.beginInsertSymbol(symbol.id)
                    dismissFlyouts()
                }
            }
        } label: {
            paletteIcon("rectangle.stack", label: L("Insert"))
                .modifier(SelectedToolStyle(active: armed))
        }
        .disabled(!viewModel.mode.isSketching || viewModel.session.document.symbols.isEmpty)
        .accessibilityIdentifier("InsertSymbolMenu")
    }

    // MARK: - Shared icon renderer

    /// Icon only: the caption is drawn outside the bar (`labelsOverlay`);
    /// the label stays as the accessibility label so tools are found by name.
    private func paletteIcon(_ systemImage: String, label: String) -> some View {
        Image(systemName: systemImage)
            .font(.system(size: 20))
            .frame(width: 44, height: 40)
            .contentShape(Rectangle())
            .accessibilityLabel(label)
    }

    /// A drawn glyph as a rail cell, amber behind it while its tool is active.
    private func glyphCell(_ glyph: some View, label: String, active: Bool) -> some View {
        glyph
            .frame(width: 30, height: 30)
            .frame(width: 44, height: 40)
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .modifier(SelectedToolBackground(active: active))
    }

    /// A tool's icon with selected styling: the custom sketch glyph for its
    /// current submode when it has one, else its SF Symbol.
    @ViewBuilder
    private func itemIcon(_ item: ToolItem, active: Bool) -> some View {
        if item.grayCell {
            // Cancel selection: an xmark in a gray tinted cell that follows
            // light and dark.
            Image(systemName: item.icon)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Color.primary)
                .frame(width: 38, height: 34)
                .background(Color(uiColor: .tertiarySystemFill),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .frame(width: 44, height: 40)
                .contentShape(Rectangle())
                .accessibilityLabel(item.label)
        } else if let kind = item.iconKind {
            glyphCell(SketchToolIcon(kind: kind, selected: active,
                                     color: SelectedToolStyle.ink(active: active, colorScheme)),
                      label: item.label, active: active)
        } else if let kind = item.referenceIcon {
            glyphCell(ReferenceToolIcon(kind: kind), label: item.label, active: active)
        } else if let kind = item.modifyIcon {
            glyphCell(ModifyToolIcon(kind: kind), label: item.label, active: active)
        } else {
            paletteIcon(item.icon, label: item.label)
                .modifier(SelectedToolStyle(active: active))
        }
    }
}
