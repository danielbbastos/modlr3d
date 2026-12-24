import SwiftUI

/// Common sketch relationships stay visible independently of drawing tools.
/// Compact windows retain the same actions in a single reachable menu.
struct SketchConstraintRail: View {
    @Bindable var viewModel: EditorViewModel
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var moreOpen = false
    /// Height the rail may occupy; <= 0 = unknown, so every row shows.
    var availableHeight: CGFloat = 0

    private struct Action: Identifiable {
        var title: String
        var kind: SketchConstraintKind
        var prerequisite: String
        var isOrientationToggle = false
        /// The H/V toggle keeps `horizontal` as its id: Vertical no longer has
        /// its own row, and the rail's accessibility identifier stays stable.
        var id: String { kind.rawValue }
    }
    private let common: [Action] = [
        .init(title: L("Coincident"), kind: .coincident, prerequisite: L("Select two points, a point and line, or meeting lines")),
        .init(title: L("Horizontal / Vertical"), kind: .horizontal, prerequisite: L("Select lines or two points"), isOrientationToggle: true),
        .init(title: L("Parallel"), kind: .parallel, prerequisite: L("Select two or more lines")),
        .init(title: L("Perpendicular"), kind: .perpendicular, prerequisite: L("Select two lines")),
        .init(title: L("Tangent"), kind: .tangent, prerequisite: L("Select a line and circle/arc, or two circles")),
        .init(title: L("Lock"), kind: .fixed, prerequisite: L("Select geometry or a point"))
    ]
    private let more: [Action] = [
        .init(title: L("Equal Length"), kind: .equalLength, prerequisite: L("Select two lines")),
        .init(title: L("Equal Radius"), kind: .equalRadius, prerequisite: L("Select two circular entities")),
        .init(title: L("Concentric"), kind: .concentric, prerequisite: L("Select two circular entities")),
        .init(title: L("Midpoint"), kind: .midpoint, prerequisite: L("Select one point and one line")),
        .init(title: L("Symmetric"), kind: .symmetric, prerequisite: L("Select two lines or circles, or two points and an axis line")),
        .init(title: L("Collinear"), kind: .colinear, prerequisite: L("Select two lines"))
    ]

    var body: some View {
        Group {
            if sizeClass == .compact { compactMenu } else { expandedRail }
        }
        // A tap on empty canvas closes the More column, like the left rail's.
        .onChange(of: viewModel.emptyCanvasTapCount) { _, _ in
            withAnimation(.snappy(duration: 0.18)) { moreOpen = false }
        }
    }

    private enum Row: Identifiable {
        case constraint(Action), disconnect, dimension, deleteConstraint
        var id: String {
            switch self {
            case .constraint(let a): "c_" + a.id
            case .disconnect: "disconnect"
            case .dimension: "dimension"
            case .deleteConstraint: "deleteConstraint"
            }
        }
    }

    /// Priority order; the overflow goes to the top of the More column.
    /// Delete Constraint is pinned at the very top of the rail/menu when a
    /// constraint is selected (rather than trailing at the bottom).
    private var rows: [Row] {
        common.map(Row.constraint) + [.disconnect, .dimension]
    }

    private var split: ConstraintRailLayout.Split {
        let extra = viewModel.selectedConstraintID != nil
            ? (ConstraintRailLayout.rowPitch + ConstraintRailLayout.middleDivider)
            : 0
        let remaining = availableHeight > 0 ? max(availableHeight - extra, 1) : availableHeight
        return ConstraintRailLayout.split(rowCount: rows.count, available: remaining)
    }

    /// The rail sits on the right unless the palette does (then it mirrors).
    private var railOnRight: Bool { !AppSettings.shared.paletteOnRight }
    private static let barWidth: CGFloat = ConstraintRailLayout.cellWidth + 8
    private static let labelGap: CGFloat = 8

    /// A compact glyph cell (`ConstraintRailLayout` sizes) with its label drawn outside the bar, on the inner side.
    /// Its buttons set `contentShape(.accessibility, …)`: without it the label
    /// counts as part of the button, whose middle is then bare canvas, so an
    /// assistive tap there cleared the selection instead of pressing the row.
    private func railCell(_ glyph: some View, title: String, secondary: String? = nil,
                          dimmed: Bool = false, inColumn: Bool = false) -> some View {
        glyph
            .frame(width: ConstraintRailLayout.cellWidth, height: ConstraintRailLayout.cellHeight)
            .contentShape(Rectangle())
            .overlay(alignment: railOnRight ? .leading : .trailing) {
                RailLabel(title: title, mode: secondary, trailing: railOnRight, dimmed: dimmed, compact: true)
                    .fixedSize()
                    .frame(width: 0, alignment: railOnRight ? .trailing : .leading)
                    .offset(x: railOnRight ? -(4 + Self.labelGap) : 4 + Self.labelGap)
                    .opacity(moreOpen && !inColumn ? 0 : 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }

    private func glyphCell(_ kind: SketchToolIconKind, dimmed: Bool = false) -> some View {
        SketchToolIcon(kind: kind, selected: false, color: Color.primary)
            .frame(width: ConstraintRailLayout.glyphSize, height: ConstraintRailLayout.glyphSize)
            .opacity(dimmed ? 0.35 : 1)
    }

    private var railDivider: some View {
        Rectangle().fill(Color(uiColor: .separator))
            // Fixed width: a bare Rectangle is greedy and would stretch the rail.
            .frame(width: 26, height: 1).padding(.vertical, 4)
    }

    @ViewBuilder
    private func rowView(_ row: Row, inColumn: Bool) -> some View {
        switch row {
        case .constraint(let action):
            let kind = resolvedKind(action)
            let enabled = viewModel.canApplyConstraint(kind)
            let name = title(action)
            Button {
                perform(action)
                moreOpen = false
            } label: {
                railCell(glyphCell(.constraint(kind), dimmed: !enabled),
                         title: name, secondary: enabled ? nil : action.prerequisite,
                         dimmed: !enabled, inColumn: inColumn)
            }
            .buttonStyle(.plain)
            .contentShape(.accessibility, Rectangle())
            .disabled(!enabled)
            // No `accessibilityElement(children: .ignore)` here: it replaces the
            // button, so the row loses its button trait and its disabled state.
            .accessibilityLabel(name)
            .accessibilityHint(action.prerequisite)
            .accessibilityIdentifier("ConstraintRail-" + action.id)
            .help(action.prerequisite)
        case .disconnect:
            Button {
                viewModel.disconnectSketchSelection()
                moreOpen = false
            } label: {
                railCell(glyphCell(.disconnect, dimmed: !viewModel.canDisconnectSketchSelection),
                         title: L("Disconnect"), inColumn: inColumn)
            }
            .buttonStyle(.plain)
            .contentShape(.accessibility, Rectangle())
            .disabled(!viewModel.canDisconnectSketchSelection)
            .accessibilityLabel("Disconnect")
            .accessibilityIdentifier("ConstraintRailDisconnect")
        case .dimension:
            dimensionControl(label: railCell(glyphCell(.dimension, dimmed: !viewModel.canDimensionSelection),
                                             title: L("Dimension"), inColumn: inColumn),
                             onDone: { moreOpen = false })
        case .deleteConstraint:
            Button {
                viewModel.deleteSelectedConstraint()
                moreOpen = false
            } label: {
                railCell(
                    SketchToolIcon(kind: .delete, selected: false, color: Color.red)
                        .frame(width: ConstraintRailLayout.glyphSize, height: ConstraintRailLayout.glyphSize),
                    title: L("Delete Constraint"),
                    inColumn: inColumn
                )
            }
            .buttonStyle(.plain)
            .contentShape(.accessibility, Rectangle())
            .accessibilityLabel("Delete Constraint")
            .accessibilityIdentifier("DeleteConstraintItem")
        }
    }

    private var expandedRail: some View {
        let layout = split
        let shown = Array(rows.prefix(layout.visible))
        return VStack(spacing: ConstraintRailLayout.spacing) {
            if viewModel.selectedConstraintID != nil {
                rowView(.deleteConstraint, inColumn: false)
                railDivider
            }
            ForEach(shown.prefix(ConstraintRailLayout.commonCount)) { rowView($0, inColumn: false) }
            if layout.showsMiddleDivider { railDivider }
            ForEach(shown.dropFirst(ConstraintRailLayout.commonCount)) { rowView($0, inColumn: false) }
            railDivider
            Button {
                withAnimation(.snappy(duration: 0.18)) { moreOpen.toggle() }
            } label: {
                railCell(glyphCell(.more), title: L("More"))
                    .modifier(SelectedToolBackground(active: moreOpen))
            }
            .buttonStyle(.plain)
            .contentShape(.accessibility, Rectangle())
            .accessibilityLabel("More")
            .accessibilityIdentifier("ConstraintRailMore")
            Button { viewModel.showConstraintSettings = true } label: {
                railCell(Image(systemName: "gearshape").font(.system(size: 16)),
                         title: L("Settings"))
            }
            .buttonStyle(.plain)
            .contentShape(.accessibility, Rectangle())
            .accessibilityLabel("Constraint Settings")
            .accessibilityIdentifier("ConstraintRailSettings")
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 4)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .shadow(color: .black.opacity(0.15), radius: 10, y: 3)
        .overlay(alignment: railOnRight ? .bottomLeading : .bottomTrailing) { moreColumn }
    }

    /// Overflowed rows, then the six `more` actions, as a second bar beside
    /// the rail (toward the viewport centre), labels on its outer side.
    @ViewBuilder
    private var moreColumn: some View {
        if moreOpen {
            let side: CGFloat = railOnRight ? -1 : 1
            let overflow = Array(rows.dropFirst(split.visible))
            let count = overflow.count + more.count
            let cell = ConstraintRailLayout.cellHeight, gap = ConstraintRailLayout.spacing
            let height = CGFloat(count) * cell + CGFloat(count - 1) * gap + 12
            // Level with the More row (one pitch above the rail bottom), kept inside
            // the region the rail is centred in (`availableHeight`): shifted
            // down when its top would leave it, up when its bottom would, and
            // scrolling when it is taller than the whole region.
            let railHeight = ConstraintRailLayout.railHeight(visible: split.visible)
            let region = availableHeight > 0 ? availableHeight : max(railHeight, height)
            let slack = max((region - railHeight) / 2, 0)
            let shown = min(height, region)
            let dy = min(max(-ConstraintRailLayout.rowPitch, shown - railHeight - slack), slack)
            let cells = VStack(spacing: gap) {
                ForEach(overflow) { rowView($0, inColumn: true) }
                ForEach(more) { action in
                    let enabled = viewModel.canApplyConstraint(action.kind)
                    Button {
                        perform(action)
                        moreOpen = false
                    } label: {
                        railCell(glyphCell(.constraint(action.kind), dimmed: !enabled),
                                 title: title(action), secondary: enabled ? nil : action.prerequisite,
                                 dimmed: !enabled, inColumn: true)
                    }
                    .buttonStyle(.plain)
                    .contentShape(.accessibility, Rectangle())
                    .disabled(!enabled)
                    .accessibilityLabel(title(action))
                    .accessibilityHint(action.prerequisite)
                    .accessibilityIdentifier(menuIdentifier(action))
                }
            }
            .padding(.vertical, 6)
            Group {
                if height > region {
                    // Labels hang outside the cells: clip only vertically.
                    ScrollView(.vertical, showsIndicators: false) { cells }
                        .scrollClipDisabled()
                        .frame(height: shown)
                        .fixedSize(horizontal: true, vertical: false)
                        .mask { Rectangle().padding(.horizontal, -1000) }
                } else {
                    cells
                }
            }
            .padding(.horizontal, 4)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
            .shadow(color: .black.opacity(0.15), radius: 10, y: 3)
            .offset(x: side * (Self.barWidth + Self.labelGap), y: dy)
            .transition(.opacity)
        }
    }

    private var compactMenu: some View {
        Menu {
            if viewModel.selectedConstraintID != nil {
                deleteConstraintButton
                Divider()
            }
            ForEach(common + more) { menuAction($0) }
            Button("Disconnect") { viewModel.disconnectSketchSelection() }
                .disabled(!viewModel.canDisconnectSketchSelection)
                .accessibilityIdentifier("ConstraintRailDisconnect")
            dimensionControl
            Divider()
            Button("Constraint Settings") { viewModel.showConstraintSettings = true }
        } label: {
            Label("Constraints", systemImage: "link")
                .labelStyle(.iconOnly).frame(width: 44, height: 44)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        }
        .accessibilityIdentifier("ConstraintRailMenu")
    }

    private func resolvedKind(_ action: Action) -> SketchConstraintKind {
        if action.isOrientationToggle {
            return viewModel.preferredOrientationConstraint ?? .horizontal
        }
        return action.kind
    }

    private func title(_ action: Action) -> String {
        if action.isOrientationToggle {
            return action.title
        }
        return action.kind == .fixed && viewModel.canUnlockSketchSelection ? L("Unlock") : action.title
    }

    /// `Constraint_<Title>` from the fixed title (so Lock keeps its id while
    /// it reads Unlock); the H/V row uses the axis it applies, keeping the
    /// `Constraint_Horizontal` / `Constraint_Vertical` ids of the old rows.
    private func menuIdentifier(_ action: Action) -> String {
        let name = action.isOrientationToggle
            ? (resolvedKind(action) == .vertical ? "Vertical" : "Horizontal")
            : action.title.replacingOccurrences(of: " ", with: "")
        return "Constraint_" + name
    }

    private func perform(_ action: Action) {
        let kind = resolvedKind(action)
        if kind == .fixed { viewModel.toggleSketchSelectionLock() }
        else { viewModel.applyConstraint(kind) }
    }

    private func menuAction(_ action: Action) -> some View {
        Button(title(action)) { perform(action) }
            .disabled(!viewModel.canApplyConstraint(resolvedKind(action)))
            .accessibilityHint(action.prerequisite)
            .accessibilityIdentifier(menuIdentifier(action))
    }

    private var deleteConstraintButton: some View {
        Button("Delete Constraint", role: .destructive) { viewModel.deleteSelectedConstraint() }
            .disabled(viewModel.selectedConstraintID == nil)
            .accessibilityIdentifier("DeleteConstraintItem")
    }

    /// Dimension the selection; a kind menu when the selection admits several.
    private var dimensionControl: some View {
        dimensionControl(label: Label("Dimension", systemImage: "ruler"))
    }

    @ViewBuilder
    private func dimensionControl(label: some View, onDone: @escaping () -> Void = {}) -> some View {
        if viewModel.dimensionKindChoices.count > 1 {
            Menu {
                ForEach(viewModel.dimensionKindChoices, id: \.rawValue) { kind in
                    Button(Self.dimensionKindTitle(kind)) {
                        viewModel.beginDimensionForSelection(kind: kind)
                        onDone()
                    }
                    .accessibilityIdentifier("DimensionKind-" + kind.rawValue)
                }
            } label: {
                label
            }
            .contentShape(.accessibility, Rectangle())
            .disabled(!viewModel.canDimensionSelection)
            .accessibilityLabel("Dimension")
            .accessibilityIdentifier("DimensionButton")
        } else {
            Button { viewModel.beginDimensionForSelection(); onDone() } label: {
                label
            }
            .buttonStyle(.plain)
            .contentShape(.accessibility, Rectangle())
            .disabled(!viewModel.canDimensionSelection)
            .accessibilityLabel("Dimension")
            .accessibilityIdentifier("DimensionButton")
        }
    }

    static func dimensionKindTitle(_ kind: DimensionKind) -> String {
        switch kind {
        case .distance: L("Absolute")
        case .horizontal: L("Horizontal")
        case .vertical: L("Vertical")
        default: EditorViewModel.dimensionTitle(.init(kind: kind, refs: [], value: 0))
        }
    }
}
