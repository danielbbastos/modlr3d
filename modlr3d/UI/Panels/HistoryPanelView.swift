//
//  HistoryPanelView.swift
//  modlr3d
//
//  The History panel: one compact line per action, oldest at the top. A row
//  shows the icon of the tool that made the step, its name, what it worked
//  on and its main value. Tapping a row opens the step in its tool (or
//  selects its bodies) and keeps the row selected, expanded to Roll Back to
//  Here, Skip and a ⋯ menu. The "Built to here" marker sits after the last
//  active step; drag the line onto a row to roll back there. Drag a row onto
//  another to reorder.
//

import SwiftUI

struct HistoryPanelView: View {
    @Bindable var viewModel: EditorViewModel

    /// `AppDragPayload.kind` of a dragged row and of the rollback marker.
    static let featureDragKind = "feature"
    static let rollbackDragKind = "historyRollback"

    var body: some View {
        let rows = viewModel.historyRows
        let cut = viewModel.rollbackIndex ?? rows.count
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    sectionHeader(L("History"))
                    Spacer()
                    Menu {
                        Section("Filter by") {
                            ForEach(EditorViewModel.HistoryFilter.allCases, id: \.self) { filter in
                                Toggle(filter.title, isOn: Binding(
                                    get: { viewModel.historyFilters.contains(filter) },
                                    set: { _ in viewModel.toggleHistoryFilter(filter) }))
                                .disabled(!viewModel.historyFilterAvailable(filter))
                            }
                        }
                    } label: {
                        Image(systemName: viewModel.historyFilters.isEmpty
                              ? "line.3.horizontal.decrease.circle"
                              : "line.3.horizontal.decrease.circle.fill")
                    }
                    .accessibilityIdentifier("HistoryFilterMenu")
                }
                if rows.isEmpty {
                    emptyRow(L("No features yet"))
                }
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    // `rollbackToFeature` keeps its row active, so the marker
                    // sits right after the last active row.
                    if index == cut { rollbackMarker }
                    if row.matchesFilter {
                        rowView(row, index: index)
                    }
                }
                if !rows.isEmpty, cut >= rows.count { rollbackMarker }
                // Dropping the marker past the last row returns to the latest.
                Color.clear
                    .frame(maxWidth: .infinity, minHeight: 28)
                    .contentShape(Rectangle())
                    .dropDestination(for: AppDragPayload.self) { items, _ in
                        guard items.contains(where: { $0.kind == Self.rollbackDragKind }) else { return false }
                        viewModel.clearRollback()
                        return true
                    }
                    .accessibilityHidden(true)
            }
            .padding(12)
        }
        // Width and height come from `ResizableSidePanel`: full height,
        // drag-resizable; the list scrolls inside.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .shadow(color: .black.opacity(0.15), radius: 10, y: 3)
        .accessibilityIdentifier("HistoryPanel")
    }

    @ViewBuilder
    private func rowView(_ row: EditorViewModel.FeatureRow, index: Int) -> some View {
        let isSelected = viewModel.historySelection == row.id
        HistoryRowView(
            row: row,
            isSelected: isSelected,
            onSelect: { viewModel.selectHistoryRow(row.id) },
            onRename: { viewModel.renameFeature(row.id, to: $0) },
            onToggleSuppressed: { viewModel.setFeatureSuppressed(row.id, !row.suppressed) },
            onZoom: { viewModel.zoomToFeature(row.id) },
            onDelete: { viewModel.deleteFeature(row.id) },
            onRollbackHere: { viewModel.rollbackToFeature(row.id) },
            // Read only when the row is expanded: it is not free per row.
            onEditReferences: isSelected
                ? viewModel.referenceEditLabel(row.id).map { label in
                    (label: label, action: { viewModel.beginReferenceEdit(row.id) })
                }
                : nil,
            onEditScalar: { viewModel.editFeatureScalar(row.id, key: $0, value: $1) },
            onSetOptionToggle: { viewModel.setFeatureOption(row.id, key: $0, toggle: $1) },
            onSetOptionChoice: { viewModel.setFeatureOption(row.id, key: $0, choice: $1) },
            onEditPatternCount: { viewModel.editPatternCount(row.id, $0) },
            onEditPatternSpacing: { viewModel.editPatternSpacing(row.id, $0) },
            onEditPatternAngle: { viewModel.editPatternAngle(row.id, $0) }
        )
        // The whole row drags to reorder (there is no long-press menu to
        // beat it: its items are in ⋯). Typed payloads: a String would be
        // pasted into a field by the text field's own drop handling.
        .draggable(AppDragPayload(kind: Self.featureDragKind, id: row.id.raw.uuidString)) {
            Label(row.name, systemImage: "line.3.horizontal")
                .font(.caption).padding(6)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        }
        .dropDestination(for: AppDragPayload.self) { items, _ in
            drop(items, onto: row, index: index)
        }
    }

    /// A row dropped here moves to this row's place; the marker dropped here
    /// rolls back to just after this row.
    private func drop(_ items: [AppDragPayload], onto row: EditorViewModel.FeatureRow, index: Int) -> Bool {
        if items.contains(where: { $0.kind == Self.rollbackDragKind }) {
            viewModel.rollbackToFeature(row.id)
            return true
        }
        guard let str = items.first(where: { $0.kind == Self.featureDragKind })?.id,
              let uuid = UUID(uuidString: str) else { return false }
        viewModel.moveFeature(FeatureID(raw: uuid), to: index)
        return true
    }

    private func sectionHeader(_ title: String) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.barLabel)
            Spacer(minLength: 4)
            // When the timeline is rolled back, offer a one-tap return to the
            // full (latest) history. Hidden when rollbackIndex is nil.
            if viewModel.rollbackIndex != nil {
                Button {
                    viewModel.clearRollback()
                } label: {
                    Label("Return to Latest", systemImage: "arrow.uturn.forward")
                        .font(.caption2.weight(.semibold))
                        .labelStyle(.titleAndIcon)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tint)
                .accessibilityIdentifier("ReturnToLatest")
            }
        }
        .padding(.top, 10)
        .padding(.bottom, 2)
    }

    /// "Built to here": a thin accent line after the last active step. The
    /// whole line drags onto another row; the grip says so.
    private var rollbackMarker: some View {
        HStack(spacing: 6) {
            Image(systemName: "line.3.horizontal")
                .font(.caption2.weight(.bold))
                .frame(width: 24, height: 20)
                .accessibilityLabel(L("Built to here"))
                .accessibilityHint(L("Drag onto a step to roll back to it"))
                .accessibilityIdentifier("RollbackMarkerGrip")
            Text("Built to here")
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
                .accessibilityHidden(true)
            Capsule()
                .frame(height: 2)
        }
        .foregroundStyle(.tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .draggable(AppDragPayload(kind: Self.rollbackDragKind, id: "marker")) {
            Label(L("Built to here"), systemImage: "line.3.horizontal")
                .font(.caption).padding(6)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("RollbackMarker")
    }

    private func emptyRow(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.barLabelDim)
            .padding(.vertical, 4)
            .padding(.horizontal, 8)
    }
}

/// One history action. Collapsed: one line, tappable everywhere. Selected:
/// highlighted, with the error or warning text, the step's own fields when
/// no tool opens for it, and Roll Back to Here, Skip and ⋯.
private struct HistoryRowView: View {
    let row: EditorViewModel.FeatureRow
    let isSelected: Bool
    let onSelect: () -> Void
    let onRename: (String) -> Void
    let onToggleSuppressed: () -> Void
    let onZoom: () -> Void
    let onDelete: () -> Void
    let onRollbackHere: () -> Void
    /// Non-nil when the kind re-picks references ("Edit Edges", "Edit
    /// Faces", "Edit Tool"…), with the action.
    let onEditReferences: (label: String, action: () -> Void)?
    let onEditScalar: (EditorViewModel.FeatureScalarKey, Double) -> Void
    let onSetOptionToggle: (EditorViewModel.FeatureOptionKey, Bool) -> Void
    let onSetOptionChoice: (EditorViewModel.FeatureOptionKey, String) -> Void
    let onEditPatternCount: (Int) -> Void
    let onEditPatternSpacing: (Double) -> Void
    let onEditPatternAngle: (Double) -> Void

    @State private var draft = ""
    @State private var isRenaming = false
    @FocusState private var nameFocused: Bool
    @ScaledMetric(relativeTo: .body) private var iconSize: CGFloat = 22
    @Environment(\.colorScheme) private var colorScheme

    /// Skipped, or past the rollback marker: its bodies are absent.
    private var dimmed: Bool { row.suppressed || row.isRolledBack }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            line
            if isSelected { expanded }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(colorScheme == .dark ? 0.28 : 0.16) : .clear))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("HistoryRow-\(row.name)")
        .onChange(of: row.name) { _, updated in if !isRenaming { draft = updated } }
    }

    // MARK: Collapsed line

    private var line: some View {
        HStack(spacing: 8) {
            glyph
                .frame(width: iconSize, height: iconSize)
                .foregroundStyle(dimmed ? Color.barLabelDim : Color.barLabel)
            if isRenaming {
                TextField("Name", text: $draft)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    .focused($nameFocused)
                    .onSubmit {
                        onRename(draft)
                        isRenaming = false
                    }
                    .onChange(of: nameFocused) { _, focused in if !focused { isRenaming = false } }
                    .accessibilityIdentifier("HistoryName-\(row.name)")
            } else {
                Text(row.name)
                    .strikethrough(row.suppressed)
                    .foregroundStyle(dimmed ? Color.barLabelDim : Color.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)
            }
            if let detail = row.detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(dimmed ? Color.barLabelDim : Color.barLabel)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 4)
            if row.hasError {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .help(row.errorText ?? L("Error"))
                    .accessibilityLabel(L("Error"))
                    .accessibilityIdentifier("HistoryError-\(row.name)")
            } else if let warning = row.warningText {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(.orange)
                    .help(warning)
                    .accessibilityLabel(L("Warning"))
                    .accessibilityIdentifier("HistoryWarning-\(row.name)")
            }
            if let value = row.valueText {
                Text(value)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(dimmed ? Color.barLabelDim : Color.barLabel)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .font(.body)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
        // One button to VoiceOver, except while its name field must be reached.
        .accessibilityElement(children: isRenaming ? .contain : .ignore)
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(isRenaming ? [] : isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, select)
        .accessibilityIdentifier("HistoryLine-\(row.name)")
    }

    private func select() {
        if !isRenaming { onSelect() }
    }

    @ViewBuilder
    private var glyph: some View {
        switch row.glyph {
        case let .system(name):
            Image(systemName: name)
                .resizable()
                .scaledToFit()
                .padding(2)
        case .offsetFace:
            SketchToolIcon(kind: .offsetFace, selected: false,
                           color: dimmed ? Color.barLabelDim : Color.barLabel)
        }
    }

    private var accessibilityText: String {
        var parts = [row.name]
        if let detail = row.detail { parts.append(detail) }
        if let value = row.valueText { parts.append(value) }
        if row.suppressed { parts.append(L("Skipped")) }
        if row.isRolledBack { parts.append(L("Rolled back")) }
        if row.hasError { parts.append(L("Error")) } else if row.warningText != nil { parts.append(L("Warning")) }
        return parts.joined(separator: ", ")
    }

    // MARK: Expanded

    @ViewBuilder
    private var expanded: some View {
        VStack(alignment: .leading, spacing: 6) {
            details
                .padding(.leading, iconSize + 8)
            actions
        }
        .padding(.bottom, 6)
    }

    /// The error or warning in words, and the fields of a step a tap does not
    /// open in a tool.
    @ViewBuilder
    private var details: some View {
        if row.hasError, let text = row.errorText {
            Text(text)
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            // The repair, right where the failure is reported (spec §18):
            // a stale reference is fixed by re-picking it.
            if let onEditReferences {
                Button {
                    onEditReferences.action()
                } label: {
                    Label(onEditReferences.label, systemImage: "wrench.and.screwdriver")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(.orange)
                .accessibilityIdentifier("HistoryRepair-\(row.name)")
            }
        } else if let warning = row.warningText {
            Text(warning)
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("HistoryWarningText-\(row.name)")
        }
        if !row.opensInTool {
            HistoryRowFields(
                row: row,
                onEditScalar: onEditScalar,
                onSetOptionToggle: onSetOptionToggle,
                onSetOptionChoice: onSetOptionChoice,
                onEditPatternCount: onEditPatternCount,
                onEditPatternSpacing: onEditPatternSpacing,
                onEditPatternAngle: onEditPatternAngle)
        }
    }

    /// The height inside each button's border: the ⋯ glyph alone is lower
    /// than the words, and all three match.
    private static let actionHeight: CGFloat = 28

    /// Text only, over the row's full width: all three fit the narrowest panel.
    private var actions: some View {
        HStack(spacing: 6) {
            Button(action: onRollbackHere) {
                Text("Roll Back to Here")
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: Self.actionHeight)
            }
            .accessibilityIdentifier("RollbackHere-\(row.name)")
            Button(action: onToggleSuppressed) {
                Text(row.suppressed ? L("Unskip") : L("Skip"))
                    .lineLimit(1)
                    .fixedSize()
                    .frame(minHeight: Self.actionHeight)
            }
            .disabled(row.isRolledBack)
            .accessibilityIdentifier("HistorySuppress-\(row.name)")
            Menu {
                Button {
                    draft = row.name
                    isRenaming = true
                    // The field exists from the next update on.
                    DispatchQueue.main.async { nameFocused = true }
                } label: {
                    Label("Rename", systemImage: "pencil")
                }
                .accessibilityIdentifier("HistoryRename-\(row.name)")
                Button(action: onZoom) {
                    Label("Zoom to", systemImage: "arrow.up.left.and.arrow.down.right")
                }
                if row.menuEditsReferences, let onEditReferences {
                    Button(action: onEditReferences.action) {
                        Label(onEditReferences.label, systemImage: "scribble")
                    }
                    // "EditProfile-…", "EditBody-…".
                    .accessibilityIdentifier(
                        "\(onEditReferences.label.replacingOccurrences(of: " ", with: ""))-\(row.name)")
                }
                Divider()
                Button(role: .destructive, action: onDelete) {
                    Label("Delete", systemImage: "trash")
                }
                .accessibilityIdentifier("HistoryDelete-\(row.name)")
            } label: {
                Image(systemName: "ellipsis")
                    .frame(minWidth: Self.actionHeight, minHeight: Self.actionHeight)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(L("More"))
            .accessibilityIdentifier("HistoryMore-\(row.name)")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .font(.caption.weight(.semibold))
    }
}
