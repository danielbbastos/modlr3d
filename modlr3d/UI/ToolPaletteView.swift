//
//  ToolPaletteView.swift
//  modlr3d
//
//  Floating left tool palette, the reference app style. Context-sensitive: sketch tools
//  show only while sketching, body/3D tools only otherwise. Tools are described
//  as `ToolItem`s; related ones collapse into `ToolGroup`s that expand into a
//  floating flyout row of icon buttons beside the palette.
//

import SwiftUI

// MARK: - Palette model (view-layer only; values captured at build time)

private enum ToolMenu { case insert, mirror, plane, axis, lineArc, spline, rectangle }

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
    var id: String {
        switch self {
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
    @Environment(\.colorScheme) private var colorScheme

    private var paletteOnRight: Bool { AppSettings.shared.paletteOnRight }

    @State private var expandedGroupID: String?
    @State private var groupFrames: [String: CGRect] = [:]
    @State private var rowFrames: [String: CGRect] = [:]

    var body: some View {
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
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .shadow(color: .black.opacity(0.15), radius: 10, y: 3)
        .coordinateSpace(name: "palette")
        .onPreferenceChange(GroupFrameKey.self) { groupFrames = $0 }
        .onPreferenceChange(RowFrameKey.self) { rowFrames = $0 }
        .overlay(alignment: .topLeading) { labelsOverlay }
        .overlay(alignment: paletteOnRight ? .topTrailing : .topLeading) { flyoutOverlay }
        // A context flip (enter/leave sketch) closes any open flyout.
        .onChange(of: viewModel.mode.isSketching) { _, _ in expandedGroupID = nil }
        .onChange(of: viewModel.isPickingSketchPlane) { _, picking in
            if !picking, expandedGroupID == "Sketch" { expandedGroupID = nil }
        }
    }

    private func paletteColumn(spacing: CGFloat, verticalPadding: CGFloat) -> some View {
        VStack(spacing: spacing) {
            ForEach(entries) { entry in
                Group {
                    switch entry {
                    case .item(let item): toolView(item)
                    case .group(let group): groupButton(group)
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
        case .group(let g): return (g.label, nil)
        case .item(let i):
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
                    if let frame = rowFrames[entry.id] {
                        let label = rowLabel(entry)
                        RailLabel(title: label.title, mode: label.mode, trailing: paletteOnRight)
                            .fixedSize()
                            .frame(width: 0, height: frame.height,
                                   alignment: paletteOnRight ? .trailing : .leading)
                            .offset(x: paletteOnRight ? -8 : geo.size.width + 8, y: frame.minY)
                    }
                }
            }
        }
        .opacity(expandedGroupID == nil ? 1 : 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // MARK: - Entries by context

    private var entries: [PaletteEntry] {
        viewModel.mode.isSketching ? sketchEntries : bodyEntries
    }

    private var bodyEntries: [PaletteEntry] {
        [.group(sketchGroup), .group(modifyGroup), .group(transformGroup), .group(combineGroup),
         .group(constructGroup), .item(measureItem), .item(materialItem),
         .item(deleteItem)]
    }

    private var sketchEntries: [PaletteEntry] {
        drawItems.map(PaletteEntry.item)
        // Offset Edge sits with the sketch tools, matching the manual's order
        // (…Polygon, Offset Edge, …). Sketch-only: there is nothing to offset
        // from outside a sketch, so it is absent from the body-mode group.
        + [.item(sketchTool(L("Offset Edge"), "square.on.square.dashed", .offset)),
           .item(sketchTool(L("Trim"), "scissors", .trim)),
           .item(sketchTool(L("Project"), "square.on.square.dashed", .project)),
           .item(sketchMirrorItem),
           .group(symbolGroup),
           .item(constructItem),
           .item(sketchDeleteItem)]
    }

    private var currentGroups: [ToolGroup] {
        entries.compactMap { if case .group(let g) = $0 { return g }; return nil }
    }

    // MARK: - Groups

    private var sketchGroup: ToolGroup {
        ToolGroup(id: "Sketch", label: L("Sketch"), icon: "pencil.line", items: drawItems + [
            sketchTool(L("Project"), "square.on.square.dashed", .project),
        ])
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
                       enabled: !viewModel.selection.isEmpty,
                       begin: { viewModel.beginMoveTool() }, cancel: { viewModel.cancelMoveTool() }),
            toggleItem(L("Rotate"), "arrow.clockwise", "RotateAxisButton",
                       active: viewModel.isRotateToolActive,
                       enabled: !viewModel.selection.isEmpty,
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
                     run: { viewModel.showMakeSymbolPrompt = true }),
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
         sketchTool(L("Ellipse"), "oval", .ellipse),
         sketchTool(L("Polygon"), "hexagon", .polygon),
         sketchTool(L("Text"), "textformat", .text)]
    }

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
                 enabled: viewModel.mode.isSketching && !viewModel.selectedSketchEntityIDs.isEmpty,
                 active: viewModel.selectionIsConstruction, accessibilityID: "ConstructionButton",
                 run: { viewModel.toggleConstructionOnSelection() })
    }

    private var deleteItem: ToolItem {
        ToolItem(id: "Delete", label: L("Delete"), icon: "trash",
                 enabled: viewModel.mode.isSketching
                    ? (!viewModel.selectedSketchEntityIDs.isEmpty || viewModel.hasSketchGlyphSelection)
                    : (!viewModel.selection.isEmpty || viewModel.selectedImage != nil
                       || !viewModel.selectedSketchEntityIDs.isEmpty),
                 accessibilityID: "DeleteButton", run: { viewModel.deleteSelection() })
    }

    /// The sketch rail's Delete: same action, custom glyph.
    private var sketchDeleteItem: ToolItem {
        var item = deleteItem
        item.iconKind = .delete
        return item
    }

    // MARK: - Item builders

    private func sketchTool(_ label: String, _ icon: String, _ tool: SketchTool) -> ToolItem {
        let active: Bool = {
            guard case .sketching(_, let current) = viewModel.mode else { return false }
            // Line and Arc share one rail button: the Arc tool is Line in Arc mode.
            if tool == .line { return current == .line || current == .arc }
            return current == tool
        }()
        // Line, Spline and Rectangle: tapping the active tool opens its mode menu.
        let menu: ToolMenu? = active
            ? (tool == .line ? .lineArc : tool == .spline ? .spline : tool == .rect ? .rectangle : nil)
            : nil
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
        // Other tools: tapping the active tool deselects it (same toggle as
        // CreateTool): with no tool armed, empty-space drags orbit the sketch view.
        return ToolItem(id: label, label: label, icon: icon, active: active,
                        // Line keeps a fixed id: its caption follows the mode (Auto/Line/Arc).
                        accessibilityID: tool == .rect ? L("Rect") : tool == .line ? "Line"
                            // Offset's caption reads "Offset Edge"; UI tests find it as "Offset".
                            : tool == .offset ? "Offset" : nil,
                        run: {
                            if active {
                                viewModel.deselectSketchTool()
                            } else {
                                viewModel.startSketch(tool: tool)
                            }
                        }, menu: menu, iconKind: kind)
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

    // MARK: - Group button + flyout

    private func groupButton(_ group: ToolGroup) -> some View {
        let anyActive = group.items.contains { $0.active }
        let expanded = expandedGroupID == group.id
        return Button {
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

    @ViewBuilder
    private var flyoutOverlay: some View {
        if let id = expandedGroupID,
           let group = currentGroups.first(where: { $0.id == id }),
           let frame = groupFrames[id] {
            HStack(spacing: 4) {
                ForEach(group.items) { item in
                    toolView(item, inFlyout: true)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
            .fixedSize()
            .offset(x: paletteOnRight ? -(frame.width + 10) : frame.maxX + 10, y: frame.minY)
            .transition(.move(edge: .leading).combined(with: .opacity))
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
        case .lineArc: lineArcMenu(item)
        case .spline: splineMenu(item)
        case .rectangle: rectangleMenu(item)
        case nil: actionButton(item, inFlyout: inFlyout)
        }
    }

    @ViewBuilder
    private func actionButton(_ item: ToolItem, inFlyout: Bool) -> some View {
        let button = Button {
            item.run()
            if inFlyout { expandedGroupID = nil }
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
                    expandedGroupID = nil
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

    /// Active Line tool: choose Automatic / Line / Arc. `setLineArcMode`
    /// re-arms the matching tool (.arc for Arc, .line otherwise).
    private func lineArcMenu(_ item: ToolItem) -> some View {
        Menu {
            ForEach(LineArcMode.allCases, id: \.self) { mode in
                Button {
                    viewModel.setLineArcMode(mode)
                    expandedGroupID = nil
                } label: {
                    if viewModel.lineArcMode == mode {
                        Label(mode.title, systemImage: "checkmark")
                    } else {
                        Text(mode.title)
                    }
                }
                .accessibilityIdentifier("LineArcMode-" + mode.rawValue)
            }
        } label: {
            itemIcon(item, active: true)
        }
        .accessibilityIdentifier("LineArcModeMenu")
    }

    /// Active Spline tool: choose Fit / Control point construction.
    private func splineMenu(_ item: ToolItem) -> some View {
        Menu {
            ForEach(SplineType.allCases, id: \.self) { type in
                Button {
                    viewModel.setSplineType(type)
                    expandedGroupID = nil
                } label: {
                    if viewModel.splineType == type {
                        Label(type.title, systemImage: "checkmark")
                    } else {
                        Text(type.title)
                    }
                }
                .accessibilityIdentifier("SplineType-" + type.rawValue)
            }
        } label: {
            itemIcon(item, active: true)
        }
        .accessibilityIdentifier("SplineTypeMenu")
    }

    /// Active Rectangle tool: choose Diagonal / Center / Three-Point.
    private func rectangleMenu(_ item: ToolItem) -> some View {
        Menu {
            ForEach(RectangleType.allCases, id: \.self) { type in
                Button {
                    viewModel.setRectangleType(type)
                    expandedGroupID = nil
                } label: {
                    if viewModel.rectangleType == type {
                        Label(type.title, systemImage: "checkmark")
                    } else {
                        Text(type.title)
                    }
                }
                .accessibilityIdentifier("RectangleType-" + type.rawValue)
            }
        } label: {
            itemIcon(item, active: true)
        }
        // Same identifier as the idle button: UI tests find the tool by "Rect".
        .accessibilityIdentifier(L("Rect"))
    }

    private func axisMenu(_ item: ToolItem) -> some View {
        Menu {
            ForEach(AxisConstruction.allCases, id: \.self) { construction in
                Button {
                    viewModel.beginAxisTool(construction)
                    expandedGroupID = nil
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
                expandedGroupID = nil
            } label: {
                Label("Pick a Face or Plane…", systemImage: "hand.tap")
            }
            .accessibilityIdentifier("MirrorPickPlane")
            Section("Mirror Across") {
                ForEach(Array(viewModel.mirrorPlaneOptions.enumerated()), id: \.offset) { _, option in
                    Button(option.label) {
                        viewModel.mirrorSelection(across: option.plane)
                        expandedGroupID = nil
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
                    expandedGroupID = nil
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

/// A rail row's caption beside the bar: the tool name, plus its current
/// submode in a smaller secondary line, on a small material tile so it reads
/// over the viewport.
private struct RailLabel: View {
    let title: String
    let mode: String?
    let trailing: Bool

    var body: some View {
        VStack(alignment: trailing ? .trailing : .leading, spacing: 0) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.primary)
            if let mode {
                Text(mode)
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
    }
}
