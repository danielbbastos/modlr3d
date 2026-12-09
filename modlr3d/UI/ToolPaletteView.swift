//
//  ToolPaletteView.swift
//  modlr3d
//
//  Floating left tool palette, the reference app style. Context-sensitive: sketch tools
//  show only while sketching, body/3D tools only otherwise. Tools are described
//  as `ToolItem`s; related ones collapse into `ToolGroup`s that expand into a
//  vertical labelled column beside the palette.
//

import SwiftUI

// MARK: - Palette model (view-layer only; values captured at build time)

private enum ToolMenu { case insert, mirror, plane, axis }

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
    /// Opens (or toggles) a column itself, so a tap must not close it first.
    var keepsColumn = false
    /// Overrides the rail label (title and second line) — the Sketch button
    /// shows the sketch's name and plane, Construct its On state.
    var caption: (title: String, mode: String?)? = nil
    /// A small amber count beside the label (other sketches on this plane).
    var badge: Int? = nil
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
    @State private var groupFrames: [String: CGRect] = [:]
    @State private var rowFrames: [String: CGRect] = [:]
    @State private var paletteSize: CGSize = .zero

    private static let rowPitch: CGFloat = 50
    private static let cellHeight: CGFloat = 40
    /// Rail padding (12) plus the two dividers (under the Sketch button and
    /// above Construct, 9 + 10pt of spacing each), less the spacing a column
    /// of rows never has after its last row.
    private static let sketchFixedHeight: CGFloat = 40

    var body: some View {
        Group {
            if viewModel.mode.isSketching {
                paletteColumn(spacing: 10, verticalPadding: 6)
            } else {
                ViewThatFits(in: .vertical) {
                    paletteColumn(spacing: 10, verticalPadding: 6)
                    // Compact height (an iPhone in portrait under the extrude bar):
                    // a tighter column keeps every entry on screen — with the wide
                    // spacing the last one, Delete, scrolled off and was untappable.
                    paletteColumn(spacing: 4, verticalPadding: 4)
                    // The identifier lives on the scroll view only: on the plain
                    // column it would make the VStack one accessibility element and
                    // hide every tool button from the UI tests.
                    ScrollView(.vertical, showsIndicators: false) {
                        paletteColumn(spacing: 10, verticalPadding: 6)
                    }
                    .accessibilityIdentifier("ToolPalette")
                }
            }
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .shadow(color: .black.opacity(0.15), radius: 10, y: 3)
        .coordinateSpace(name: "palette")
        .onGeometryChange(for: CGSize.self) { $0.size } action: { paletteSize = $0 }
        .onPreferenceChange(GroupFrameKey.self) { groupFrames = $0 }
        .onPreferenceChange(RowFrameKey.self) { rowFrames = $0 }
        .overlay(alignment: .topLeading) { labelsOverlay }
        .overlay(alignment: paletteOnRight ? .topTrailing : .topLeading) { flyoutOverlay }
        .overlay(alignment: paletteOnRight ? .topTrailing : .topLeading) { columnOverlay }
        // A context flip (enter/leave sketch) closes any open flyout.
        .onChange(of: viewModel.mode.isSketching) { _, _ in
            // Exit Sketch may ask for a group to open in the same pass.
            if viewModel.openPaletteGroupRequest == nil { dismissFlyouts() }
        }
        .onChange(of: viewModel.openPaletteGroupRequest) { _, request in openRequestedGroup(request) }
        // A tap on empty canvas closes any open group or column.
        .onChange(of: viewModel.emptyCanvasTapCount) { _, _ in
            withAnimation(.snappy(duration: 0.18)) { dismissFlyouts() }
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
        guard !viewModel.mode.isSketching else { return }
        openColumn = nil
        withAnimation(.snappy(duration: 0.18)) { expandedGroupID = request }
    }

    private func dismissFlyouts() {
        expandedGroupID = nil
        openColumn = nil
    }

    private func paletteColumn(spacing: CGFloat, verticalPadding: CGFloat) -> some View {
        VStack(spacing: spacing) {
            ForEach(entries) { entry in
                Group {
                    switch entry {
                    case .item(let item): toolView(item)
                    case .group(let group): groupButton(group)
                    case .divider:
                        // Fixed width: a bare Rectangle is greedy and would
                        // stretch the rail across the viewport.
                        Rectangle().fill(Color(uiColor: .separator))
                            .frame(width: 32, height: 1)
                            .padding(.vertical, 4)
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
                    } else if let frame = rowFrames[entry.id] {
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
        .opacity(expandedGroupID == nil && !columnIsShowing ? 1 : 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // MARK: - Entries by context

    private var entries: [PaletteEntry] {
        viewModel.mode.isSketching ? sketchLayout.shown : bodyEntries
    }

    private var bodyEntries: [PaletteEntry] {
        [.item(sketchItem), .group(modifyGroup), .group(transformGroup), .group(combineGroup),
         .group(constructGroup), .item(measureItem), .item(materialItem),
         .item(deleteItem)]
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
                 run: { viewModel.startSketch(tool: nil) })
    }

    private var modifyGroup: ToolGroup {
        ToolGroup(id: "Modify", label: L("Modify"), icon: "cube", items: [
            modifyItem(L("Extrude"), "arrow.up.to.line", .extrude, "ExtrudeButton"),
            modifyItem(L("Revolve"), "arrow.trianglehead.2.clockwise.rotate.90", .revolve, "RevolveButton"),
            modifyItem(L("Sweep"), "scribble.variable", .sweep, "SweepButton"),
            modifyItem(L("Loft"), "square.stack.3d.up", .loft, "LoftButton"),
            modifyItem(L("Helix"), "tornado", .helix, "HelixButton"),
            toggleItem(L("Chamfer"), "square.on.circle", "ChamferButton",
                       active: isMode { if case .pickingBlendEdges(.chamfer) = $0 { return true }; return false },
                       enabled: !viewModel.session.document.bodies.isEmpty,
                       begin: { viewModel.beginBlend(.chamfer) }, cancel: { viewModel.cancelBlend() }),
            toggleItem(L("Fillet"), "circle.circle", "FilletButton",
                       active: isMode { if case .pickingBlendEdges(.fillet) = $0 { return true }; return false },
                       enabled: !viewModel.session.document.bodies.isEmpty,
                       begin: { viewModel.beginBlend(.fillet) }, cancel: { viewModel.cancelBlend() }),
            toggleItem(L("Shell"), "cube.transparent", "ShellButton",
                       active: isMode { if case .pickingShellFaces = $0 { return true }; return false },
                       enabled: !viewModel.session.document.bodies.isEmpty,
                       begin: { viewModel.beginShell() }, cancel: { viewModel.cancelShell() }),
            toggleItem(L("Replace Face"), "arrow.up.and.down.square", "ReplaceFaceButton",
                       active: isMode { if case .pickingReplaceFace = $0 { return true }; return false },
                       enabled: !viewModel.session.document.bodies.isEmpty,
                       begin: { viewModel.beginReplaceFace() },
                       cancel: { viewModel.cancelReplaceFace() }),
            toggleItem(L("Imprint Edge"), "square.dashed.inset.filled", "ImprintButton",
                       active: isMode { if case .pickingImprintSketch = $0 { return true }; return false },
                       enabled: viewModel.selection.count == 1,
                       begin: { viewModel.beginImprint() },
                       cancel: { viewModel.cancelImprint() }),
            toggleItem(L("Delete Face"), "square.slash", "DeleteFaceButton",
                       active: isMode { if case .pickingDeleteFaces = $0 { return true }; return false },
                       enabled: !viewModel.session.document.bodies.isEmpty,
                       begin: { viewModel.beginDeleteFace() },
                       cancel: { viewModel.cancelDeleteFace() }),
        ])
    }

    private var transformGroup: ToolGroup {
        ToolGroup(id: "Transform", label: L("Transform"), icon: "move.3d", items: [
            toggleItem(L("Scale"), "arrow.down.left.and.arrow.up.right", "ScaleButton",
                       active: viewModel.isScaleToolActive,
                       enabled: !viewModel.selection.isEmpty,
                       begin: { viewModel.beginScaleTool() }, cancel: { viewModel.cancelScaleTool() }),
            // Bodies, or sketch shapes picked in the model view: the same
            // face / plane menu either way.
            // Nothing selected: Mirror asks what to mirror, then the plane.
            viewModel.canMirrorFromModelView
                ? ToolItem(id: "Mirror", label: L("Mirror"), icon: "rectangle.on.rectangle", menu: .mirror)
                : toggleItem(L("Mirror"), "rectangle.on.rectangle", "MirrorButton",
                             active: viewModel.isMirrorPickActive, enabled: true,
                             begin: { viewModel.beginMirror() },
                             cancel: { viewModel.cancelPlanePickPrompt() }),
            toggleItem(L("Move"), "arrow.up.and.down.and.arrow.left.and.right", "TranslateButton",
                       active: viewModel.isMoveToolActive,
                       enabled: !viewModel.selection.isEmpty || viewModel.canTransformModelSketches,
                       begin: { viewModel.beginMoveTool() }, cancel: { viewModel.cancelMoveTool() }),
            toggleItem(L("Rotate"), "arrow.clockwise", "RotateAxisButton",
                       active: viewModel.isRotateToolActive,
                       enabled: !viewModel.selection.isEmpty || viewModel.canTransformModelSketches,
                       begin: { viewModel.beginRotateTool() }, cancel: { viewModel.cancelRotateTool() }),
            toggleItem(L("Align"), "point.3.connected.trianglepath.dotted", "AlignButton",
                       active: isMode { if case .aligning = $0 { return true }; return false },
                       enabled: viewModel.session.document.bodies.count >= 2,
                       begin: { viewModel.beginAlignPick() }, cancel: { viewModel.cancelAlign() }),
            toggleItem(L("Split"), "square.split.1x2", "SplitButton",
                       active: isMode { if case .pickingSplitCutter = $0 { return true }; return false },
                       enabled: viewModel.selection.count == 1,
                       begin: { viewModel.beginSplitCutterPick() }, cancel: { viewModel.cancelSplitCutterPick() }),
            toggleItem(L("Pattern"), "square.grid.3x3", "PatternButton",
                       active: isMode { if case .patterning = $0 { return true }; return false },
                       enabled: viewModel.canBeginPattern,
                       begin: { viewModel.beginPattern() }, cancel: { viewModel.cancelPattern() }),
        ])
    }

    private var combineGroup: ToolGroup {
        ToolGroup(id: "Combine", label: L("Combine"), icon: "square.on.square.dashed", items: [
            booleanItem(L("Union"), "plus.square.on.square", .union),
            booleanItem(L("Subtract"), "minus.square", .subtract),
            booleanItem(L("Intersect"), "square.on.square.intersection.dashed", .intersect),
        ])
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

    /// Construct (spec §6.1–6.2): Plane and Axis, each a menu of the
    /// constructions it offers. Construction geometry, so it sits with the
    /// reference tools rather than inside Modify — nothing it makes is a body.
    private var constructGroup: ToolGroup {
        ToolGroup(id: "Construct", label: L("Construct"), icon: "square.3.layers.3d", items: [
            ToolItem(id: "Plane", label: L("Plane"), icon: "square.3.layers.3d.top.filled",
                     active: isMode { if case .pickingPlaneReferences = $0 { return true }; return false },
                     accessibilityID: "PlaneButton", menu: .plane),
            ToolItem(id: "Axis", label: L("Axis"), icon: "line.diagonal.arrow",
                     active: isMode { if case .pickingAxisReferences = $0 { return true }; return false },
                     accessibilityID: "AxisButton", menu: .axis),
        ])
    }

    private var measureItem: ToolItem {
        ToolItem(id: "Measure", label: L("Measure"), icon: "ruler",
                 active: isMode { if case .measuring = $0 { return true }; return false },
                 accessibilityID: "MeasureButton", run: { viewModel.toggleMeasure() })
    }

    private var materialItem: ToolItem {
        ToolItem(id: "Material", label: L("Material"), icon: "paintpalette",
                 enabled: !viewModel.selection.isEmpty, accessibilityID: "MaterialButton",
                 run: { viewModel.showMaterialSheet = true })
    }

    /// Sketch ▸ Mirror: select shapes, tap Mirror, then tap the line to
    /// mirror them across (tap again to cancel the pick).
    private var sketchMirrorItem: ToolItem {
        ToolItem(id: "SketchMirror", label: L("Mirror"), icon: "rectangle.on.rectangle",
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

    private var deleteItem: ToolItem {
        ToolItem(id: "Delete", label: L("Delete"), icon: "trash",
                 enabled: viewModel.mode.isSketching
                    ? (!viewModel.selectedSketchEntityIDs.isEmpty || viewModel.hasSketchGlyphSelection)
                    : (!viewModel.selection.isEmpty || viewModel.selectedImage != nil
                       || !viewModel.selectedSketchEntityIDs.isEmpty),
                 accessibilityID: "DeleteButton", run: { viewModel.deleteSelection() })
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

    private func modifyItem(_ label: String, _ icon: String, _ tool: CreateTool, _ axid: String) -> ToolItem {
        ToolItem(id: label, label: label, icon: icon,
                 enabled: viewModel.hasExtrudableProfile,
                 active: viewModel.pendingCreateTool == tool,
                 accessibilityID: axid,
                 run: { viewModel.pendingCreateTool == tool ? viewModel.cancelCreate() : viewModel.beginCreate(tool) })
    }

    private func booleanItem(_ label: String, _ icon: String, _ kind: BooleanKind) -> ToolItem {
        let isArming: Bool = {
            if case .pickingBooleanTool(let current, _) = viewModel.mode { return current == kind }
            return false
        }()
        return ToolItem(id: label, label: label, icon: icon,
                        enabled: viewModel.selection.count == 1 || isArming,
                        active: isArming,
                        run: { isArming ? viewModel.cancelBooleanPicking() : viewModel.armBoolean(kind) })
    }

    private func toggleItem(_ label: String, _ icon: String, _ axid: String,
                            active: Bool, enabled: Bool,
                            begin: @escaping () -> Void, cancel: @escaping () -> Void) -> ToolItem {
        ToolItem(id: label, label: label, icon: icon,
                 enabled: enabled || active, active: active,
                 accessibilityID: axid, run: { active ? cancel() : begin() })
    }

    private func isMode(_ predicate: (EditorMode) -> Bool) -> Bool { predicate(viewModel.mode) }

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
            return sketchMenuRows.map { item in
                let label = rowLabel(.item(item))
                return ColumnCell(id: item.id, title: label.title, mode: label.mode,
                                  content: AnyView(toolView(item, inFlyout: true)))
            }
        case .more:
            return flattenedItems(sketchLayout.hidden).map { item in
                let label = rowLabel(.item(item))
                return ColumnCell(id: item.id, title: label.title, mode: label.mode,
                                  content: AnyView(toolView(item, inFlyout: true)))
            }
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
            columnView(columnCells(kind), anchor: anchor, growsUp: kind == .more)
        }
    }

    /// A column of labelled cells beside the rail, level with `anchor`.
    private func columnView(_ cells: [ColumnCell], anchor: CGRect, growsUp: Bool) -> some View {
        let n = cells.count
        let fullHeight = CGFloat(n) * Self.cellHeight + CGFloat(max(n - 1, 0)) * 10 + 12
        // The palette is centred in a region `availableHeight` tall, so its
        // top sits `slack` below that region's top. Offsets are relative to
        // the palette's top; keep the column inside the region, and scroll
        // it when it is taller than the region (short split-view windows).
        let region = availableHeight > 0 ? availableHeight : paletteSize.height
        let slack = max((region - paletteSize.height) / 2, 0)
        let height = min(fullHeight, region)
        let wanted = growsUp ? anchor.maxY + 6 - height : anchor.minY - 6
        let top = min(max(wanted, -slack), region - slack - height)
        let bar = VStack(spacing: 10) {
            ForEach(cells) { $0.content }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 4)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .shadow(color: .black.opacity(0.15), radius: 10, y: 3)
        let labels = VStack(alignment: paletteOnRight ? .trailing : .leading, spacing: 10) {
            ForEach(cells) { cell in
                RailLabel(title: cell.title, mode: cell.mode, trailing: paletteOnRight)
                    .fixedSize()
                    .frame(height: Self.cellHeight)
            }
        }
        .padding(.vertical, 6)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        let column = HStack(alignment: .top, spacing: 8) {
            if paletteOnRight { labels; bar } else { bar; labels }
        }
        .fixedSize()
        return Group {
            if fullHeight > region {
                ScrollView(.vertical, showsIndicators: false) { column }
                    .frame(height: height)
                    .fixedSize(horizontal: true, vertical: false)
            } else {
                column
            }
        }
        .offset(x: paletteOnRight ? -(paletteSize.width + 8) : paletteSize.width + 8, y: top)
        .transition(.opacity)
    }

    // MARK: - Group button + flyout

    private func groupButton(_ group: ToolGroup) -> some View {
        let anyActive = group.items.contains { $0.active }
        let expanded = expandedGroupID == group.id
        return Button {
            openColumn = nil
            withAnimation(.snappy(duration: 0.18)) {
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
    /// beside the group's row, one row per tool.
    @ViewBuilder
    private var flyoutOverlay: some View {
        if let id = expandedGroupID,
           let group = currentGroups.first(where: { $0.id == id }),
           let frame = groupFrames[id] {
            let cells = group.items.map { item -> ColumnCell in
                let label = rowLabel(.item(item))
                return ColumnCell(id: item.id, title: label.title, mode: label.mode,
                                  content: AnyView(toolView(item, inFlyout: true)))
            }
            columnView(cells, anchor: frame, growsUp: false)
        }
    }

    // MARK: - Rendering

    @ViewBuilder
    private func toolView(_ item: ToolItem, inFlyout: Bool = false) -> some View {
        switch item.menu {
        case .insert: insertSymbolMenu
        case .mirror: mirrorMenu
        case .plane: planeMenu(item)
        case .axis: axisMenu(item)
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
            itemIcon(item, active: item.active)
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

    private func planeMenu(_ item: ToolItem) -> some View {
        Menu {
            ForEach(PlaneConstruction.allCases, id: \.self) { construction in
                Button {
                    viewModel.beginPlaneTool(construction)
                    dismissFlyouts()
                } label: {
                    Label(construction.title, systemImage: construction.symbol)
                }
                .accessibilityIdentifier("PlaneConstruction-" + construction.rawValue)
            }
        } label: {
            paletteIcon(item.icon, label: item.label)
                .modifier(SelectedToolStyle(active: item.active))
        }
        .accessibilityIdentifier("PlaneButton")
    }

    private func axisMenu(_ item: ToolItem) -> some View {
        Menu {
            ForEach(AxisConstruction.allCases, id: \.self) { construction in
                Button {
                    viewModel.beginAxisTool(construction)
                    dismissFlyouts()
                } label: {
                    Label(construction.menuTitle, systemImage: construction.symbol)
                }
                .accessibilityIdentifier("AxisConstruction-" + construction.rawValue)
            }
        } label: {
            paletteIcon(item.icon, label: item.label)
                .modifier(SelectedToolStyle(active: item.active))
        }
        .disabled(viewModel.session.document.bodies.isEmpty && viewModel.session.document.planes.isEmpty
                  && viewModel.session.document.sketches.isEmpty)
        .accessibilityIdentifier("AxisButton")
    }

    private var mirrorMenu: some View {
        Menu {
            // Any planar face or plane on screen — the common case: mirror a
            // half across its own cut face, or a part across a side face.
            Button {
                viewModel.beginMirrorPlanePick()
                dismissFlyouts()
            } label: {
                Label("Pick a Face or Plane…", systemImage: "hand.tap")
            }
            .accessibilityIdentifier("MirrorPickPlane")
            Section("Mirror Across") {
                ForEach(Array(viewModel.mirrorPlaneOptions.enumerated()), id: \.offset) { _, option in
                    Button(option.label) {
                        viewModel.mirrorSelection(across: option.plane)
                        dismissFlyouts()
                    }
                }
            }
            Toggle("Keep Originals", isOn: $viewModel.mirrorKeepsOriginals)
                .accessibilityIdentifier("MirrorKeepOriginals")
        } label: {
            paletteIcon("rectangle.on.rectangle", label: L("Mirror"))
                .foregroundStyle(Color.primary)
        }
        .disabled(!viewModel.canMirrorFromModelView)
    }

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

    /// A tool's icon with selected styling: the custom sketch glyph for its
    /// current submode when it has one, else its SF Symbol.
    @ViewBuilder
    private func itemIcon(_ item: ToolItem, active: Bool) -> some View {
        if let kind = item.iconKind {
            SketchToolIcon(kind: kind, selected: active,
                           color: SelectedToolStyle.ink(active: active, colorScheme))
                .frame(width: 30, height: 30)
                .frame(width: 44, height: 40)
                .contentShape(Rectangle())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(item.label)
                .modifier(SelectedToolBackground(active: active))
        } else {
            paletteIcon(item.icon, label: item.label)
                .modifier(SelectedToolStyle(active: active))
        }
    }
}
