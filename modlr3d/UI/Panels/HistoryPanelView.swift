//
//  HistoryPanelView.swift
//  modlr3d
//
//  The History panel: one compact line per action, oldest at the top. A row
//  shows the icon of the tool that made the step, its name, what it worked
//  on and its main value. Tapping a row opens the step in its tool (or
//  selects its bodies) and keeps the row selected, expanded to Roll Back to
//  Here, Skip and a ⋯ menu. The "Built to here" marker sits after the last
//  active step; it slides up and down the list, and the rows make room for it
//  (`HistoryMarkerDrag`). Drag a row onto another to reorder.
//

import SwiftUI

struct HistoryPanelView: View {
    @Bindable var viewModel: EditorViewModel

    /// `AppDragPayload.kind` of a dragged row.
    static let featureDragKind = "feature"

    private static let rowSpacing: CGFloat = 2
    private static let viewportSpace = "HistoryViewport"
    private static let listSpace = "HistoryList"

    @State private var markerDrag: HistoryMarkerDrag?
    /// False again when the drag ends or the system takes the touch away.
    @GestureState private var markerTouched = false
    @State private var layout = HistoryListLayout()
    /// -1 while the bar is held at the list's top edge, 1 at its bottom one.
    @State private var autoScroll: CGFloat = 0

    /// The drag, unless the history changed since it began: the rebuild it
    /// asked for landed, or something else edited the steps.
    private func liveDrag(cut: Int, count: Int) -> HistoryMarkerDrag? {
        guard let markerDrag, markerDrag.startCut == cut, markerDrag.stepCount == count else { return nil }
        return markerDrag
    }

    var body: some View {
        ScrollViewReader { proxy in
            list
                .task(id: autoScroll) { await scrollWhileHeld(proxy) }
        }
        // Width and height come from `ResizableSidePanel`: full height,
        // drag-resizable; the list scrolls inside.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .shadow(color: .black.opacity(0.15), radius: 10, y: 3)
        .accessibilityIdentifier("HistoryPanel")
    }

    private var list: some View {
        let rows = viewModel.historyRows
        let cut = viewModel.rollbackIndex ?? rows.count
        let drag = liveDrag(cut: cut, count: rows.count)
        return ScrollView {
            VStack(alignment: .leading, spacing: Self.rowSpacing) {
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
                    if index == cut { rollbackMarker(rows, cut: cut, drag: drag) }
                    if row.matchesFilter {
                        rowView(row, index: index, isPastMarker: index >= (drag?.cut ?? cut))
                            .onGeometryChange(for: CGRect.self) {
                                $0.frame(in: .named(Self.listSpace))
                            } action: { layout.rows[row.id] = $0 }
                            // One piece while it moves, its text included.
                            .geometryGroup()
                            .offset(y: drag?.rowOffset(index: index) ?? 0)
                    }
                }
                if !rows.isEmpty, cut >= rows.count { rollbackMarker(rows, cut: cut, drag: drag) }
            }
            .padding(12)
            .coordinateSpace(name: Self.listSpace)
            .onGeometryChange(for: CGRect.self) {
                $0.frame(in: .named(Self.viewportSpace))
            } action: { frame in
                layout.content = frame
                followFinger()
            }
            .id(Self.listSpace)
        }
        .scrollDisabled(drag != nil)
        .coordinateSpace(name: Self.viewportSpace)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { layout.viewportHeight = $0 }
        .onChange(of: markerTouched) { _, touched in
            // The system took the touch: the bar goes back.
            guard !touched, let markerDrag, !markerDrag.isSettling else { return }
            autoScroll = 0
            withAnimation(.snappy(duration: 0.2)) { self.markerDrag = nil }
        }
        .onChange(of: viewModel.session.isRebuildPending) { _, pending in
            // Also when the rebuild was cancelled: the bar goes back.
            if !pending, markerDrag?.isSettling == true { markerDrag = nil }
        }
    }

    // MARK: Dragging the bar

    private func markerGesture(_ rows: [EditorViewModel.FeatureRow], cut: Int) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.viewportSpace))
            .updating($markerTouched) { _, touched, _ in touched = true }
            .onChanged { value in
                if markerDrag?.isSettling != false {
                    layout.startY = value.startLocation.y - layout.content.minY
                    markerDrag = HistoryMarkerDrag(
                        startCut: cut, stepCount: rows.count,
                        rows: rows.enumerated().compactMap { index, row in
                            guard row.matchesFilter, let frame = layout.rows[row.id] else { return nil }
                            return .init(index: index, minY: frame.minY, maxY: frame.maxY)
                        },
                        markerMinY: layout.marker.minY, markerMaxY: layout.marker.maxY,
                        spacing: Self.rowSpacing)
                }
                layout.fingerY = value.location.y
                followFinger()
                let edge = min(40, layout.viewportHeight / 4)
                autoScroll = value.location.y < edge ? -1
                    : value.location.y > layout.viewportHeight - edge ? 1 : 0
            }
            .onEnded { _ in dropMarker() }
    }

    /// Moves the bar to the finger, over a list that may itself be scrolling.
    private func followFinger() {
        guard let drag = markerDrag, !drag.isSettling else { return }
        var next = drag
        next.travel = layout.fingerY - layout.content.minY - layout.startY
        guard next != drag else { return }
        if next.slot == drag.slot {
            markerDrag = next
        } else {
            withAnimation(.snappy(duration: 0.2)) { markerDrag = next }
        }
    }

    /// The bar slides into its gap, then the history rolls to it. It is shown
    /// there until the rebuild lands and the list has it in that place.
    private func dropMarker() {
        autoScroll = 0
        guard var drag = markerDrag else { return }
        let count = viewModel.historyRows.count
        guard liveDrag(cut: viewModel.rollbackIndex ?? count, count: count) != nil else {
            markerDrag = nil
            return
        }
        drag.isSettling = true
        withAnimation(.snappy(duration: 0.2)) {
            markerDrag = drag
        } completion: {
            guard drag.cut != drag.startCut, viewModel.historyRows.count == drag.stepCount else {
                markerDrag = nil
                return
            }
            viewModel.rollBack(toCut: drag.cut) { markerDrag = nil }
        }
    }

    /// Scrolls while the bar is held at an edge of the list.
    private func scrollWhileHeld(_ proxy: ScrollViewProxy) async {
        guard autoScroll != 0 else { return }
        while !Task.isCancelled {
            let room = layout.content.height - layout.viewportHeight
            guard room > 0 else { return }
            let offset = min(max(-layout.content.minY + autoScroll * 5, 0), room)
            // The whole list is the target, so the anchor is the offset.
            proxy.scrollTo(Self.listSpace, anchor: UnitPoint(x: 0, y: offset / room))
            try? await Task.sleep(for: .milliseconds(16))
        }
    }

    @ViewBuilder
    private func rowView(_ row: EditorViewModel.FeatureRow, index: Int, isPastMarker: Bool) -> some View {
        let isSelected = viewModel.historySelection == row.id
        HistoryRowView(
            row: row,
            isPastMarker: isPastMarker,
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

    /// A row dropped here moves to this row's place.
    private func drop(_ items: [AppDragPayload], onto row: EditorViewModel.FeatureRow, index: Int) -> Bool {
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

    /// "Built to here": a thin accent line after the last active step. All of
    /// it slides up and down the list; the grip says so.
    private func rollbackMarker(_ rows: [EditorViewModel.FeatureRow], cut: Int,
                                drag: HistoryMarkerDrag?) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "line.3.horizontal")
                .font(.caption2.weight(.bold))
                .frame(width: 24, height: 20)
                .accessibilityLabel(L("Built to here"))
                .accessibilityValue(cut > 0 && cut <= rows.count ? rows[cut - 1].name : "")
                .accessibilityHint(L("Moves through the steps to roll the design back"))
                .accessibilityAdjustableAction { direction in
                    let next = direction == .increment ? cut + 1 : cut - 1
                    if (0...rows.count).contains(next) { viewModel.rollBack(toCut: next) }
                }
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
        // Readable over the row it is crossing.
        .background {
            if drag != nil {
                RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.thickMaterial)
            }
        }
        // Taller than it looks: a finger rarely lands on a thin line.
        .contentShape(Rectangle().inset(by: -8))
        .onGeometryChange(for: CGRect.self) {
            $0.frame(in: .named(Self.listSpace))
        } action: { layout.marker = $0 }
        .offset(y: drag?.markerOffset ?? 0)
        // Under the finger it follows at once; only the rows are animated.
        .transaction { if let drag, !drag.isSettling { $0.animation = nil } }
        // Before the list's own scrolling, which wants the same movement.
        .highPriorityGesture(markerGesture(rows, cut: cut))
        .allowsHitTesting(drag?.isSettling != true)
        .zIndex(1)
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

/// Where the list's parts were last laid out. A class, so that writing it does
/// not redraw the list.
private final class HistoryListLayout {
    /// In the list's own space, without the offsets of a drag at its start.
    var rows: [FeatureID: CGRect] = [:]
    var marker: CGRect = .zero
    /// The whole list, in the visible part's space: `minY` is how far it has
    /// scrolled.
    var content: CGRect = .zero
    var viewportHeight: CGFloat = 0
    /// Where the bar was taken, in the list's space, and the finger now, in
    /// the visible part's.
    var startY: CGFloat = 0
    var fingerY: CGFloat = 0
}

/// One history action. Collapsed: one line, tappable everywhere. Selected:
/// highlighted, with the error or warning text, the step's own fields when
/// no tool opens for it, and Roll Back to Here, Skip and ⋯.
private struct HistoryRowView: View {
    let row: EditorViewModel.FeatureRow
    /// Below the "Built to here" bar, also while it is being dragged.
    let isPastMarker: Bool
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
    private var dimmed: Bool { row.suppressed || isPastMarker }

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

    /// The error or warning in words, and the step's own fields.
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
        if row.showsFields {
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
