//
//  ToolOptionsForm.swift
//  modlr3d
//
//  The Extrude-family tools' controls as a vertical, grouped form (an inset
//  list) in a popover, instead of a wide bar along the bottom: Extrude,
//  Offset Face, Diameter, Revolve, Offset Plane, Sweep and Loft. The fields
//  are the bar's own (`ExtrudeDistanceField`, `ToolNumberField`) and keep
//  their accessibility identifiers.
//
//  Tool switches (Revolve, Sweep, Loft, Helix, Offset Face, Extrude) live on
//  the rail's Modify submenu now; Cancel and Apply live in the top tool pill.
//

import SwiftUI

/// The small sliders button that opens the options popover. Shown in exactly
/// one place (`EditorViewModel.toolOptionsLocation`); the popover hangs off
/// whichever instance is on screen.
struct ToolOptionsButton: View {
    @Bindable var viewModel: EditorViewModel
    var diameter: CGFloat = 28

    var body: some View {
        let open = viewModel.showToolOptions
        Button {
            viewModel.showToolOptions.toggle()
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(open ? Color.white : Color.accentColor)
                .frame(width: diameter, height: diameter)
                // Closed: the value pill's material, so it reads on the
                // canvas as well as inside the pill and beside a label.
                .background {
                    if open {
                        Circle().fill(Color.accentColor)
                    } else {
                        Circle().fill(.regularMaterial)
                            .overlay(Circle().stroke(Color.accentColor.opacity(0.5), lineWidth: 1))
                    }
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Tool Options")
        .accessibilityAddTraits(open ? .isSelected : [])
        .accessibilityIdentifier("ToolOptionsButton")
        .popover(isPresented: $viewModel.showToolOptions) {
            ToolOptionsForm(viewModel: viewModel)
                .presentationCompactAdaptation(.popover)
        }
    }
}

struct ToolOptionsForm: View {
    @Bindable var viewModel: EditorViewModel

    /// The End menu's last pick (the distance it resolved to sits in the
    /// field, where it can still be changed).
    @State private var lastEnd: ExtrudeEnd = .blind

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let outline = viewModel.toolOutline {
                content(outline)
            } else if let tool = viewModel.activeBodyTool {
                BodyToolOptionsForm(viewModel: viewModel, tool: tool)
            }
        }
        .padding(16)
        .frame(width: 300)
        .onDisappear {
            // A field closed with its keyboard up keeps no claim on Apply.
            viewModel.extrudeEntry.isFocused = false
            viewModel.extrudeEntry.padOpen = false
        }
    }

    // MARK: - Content by tool

    @ViewBuilder
    private func content(_ outline: EditorViewModel.ToolOutline) -> some View {
        if viewModel.mode == .pickingRevolveAxis {
            note(L("Tap a line, edge or axis to revolve around"))
        } else {
            switch outline.kind {
            case .extrude:
                if viewModel.mode == .pickingSweepPath {
                    sweepOptions(outline)
                } else if outline.offsetFace {
                    offsetFaceOptions(outline)
                } else if let radius = outline.cylinderRadius {
                    diameterOptions(radius: radius)
                } else {
                    extrudeOptions(outline)
                }
            case .revolve: revolveOptions
            case .offsetPlane: offsetPlaneOptions
            case .sweep: sweepOptions(outline)
            case .loft: loftOptions(outline)
            }
        }
    }

    private func submitExtrudeDistance() {
        let entry = viewModel.extrudeEntry
        if let typed = ExpressionEvaluator.evaluate(entry.text) {
            viewModel.setExtrudeDistance(AppSettings.shared.unit.mm(fromDisplay: typed))
            viewModel.commitTool()
        } else {
            viewModel.errorMessage = L("Couldn't read \"\(entry.text)\" as a distance.")
        }
    }

    // MARK: Extrude

    private func extrudeOptions(_ outline: EditorViewModel.ToolOutline) -> some View {
        let entry = viewModel.extrudeEntry
        return VStack(alignment: .leading, spacing: 12) {
            OptionGroup {
                OptionRow(L("Distance")) {
                    ExtrudeDistanceField(viewModel: viewModel, entry: entry) { submitExtrudeDistance() }
                }
                OptionRow(L("Symmetric")) {
                    Toggle("Symmetric", isOn: Binding(
                        get: { viewModel.toolOutline?.symmetric ?? false },
                        set: { viewModel.setExtrudeSymmetric($0) }))
                        .labelsHidden()
                        .accessibilityIdentifier("ExtrudeSymmetricToggle")
                        .disabled(viewModel.isComputingFaceCommit)
                }
                // Through All / Up To Next resolve to a distance from the
                // bodies in the document and land in the Distance field,
                // where the person can still change it.
                OptionRow(L("End")) {
                    Menu {
                        ForEach(ExtrudeEnd.allCases, id: \.self) { end in
                            Button(end.title) { chooseEnd(end) }
                                // Nothing ahead: Up To Next / Through All
                                // would have nothing to reach.
                                .disabled(!viewModel.extrudeEndAvailable(end))
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(lastEnd.title)
                            Image(systemName: "chevron.up.chevron.down").font(.caption2)
                        }
                    }
                    .accessibilityIdentifier("ExtrudeEndMenu")
                }
            }
            // The result's Boolean: a manual override (spec §4.1).
            VStack(alignment: .leading, spacing: 6) {
                Text("Result")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 4)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 6)], spacing: 6) {
                    ForEach(BooleanOverride.allCases, id: \.self) { kind in
                        resultChip(kind, selected: outline.booleanOverride == kind)
                    }
                }
            }
            if outline.hasSourceBody {
                OptionGroup {
                    Button {
                        viewModel.beginOffsetPlane()
                    } label: {
                        OptionRow(L("Make Offset Plane")) {
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("MakeOffsetPlaneButton")
                    .disabled(viewModel.isComputingFaceCommit)
                }
            }
        }
    }

    private func resultChip(_ kind: BooleanOverride, selected: Bool) -> some View {
        Button {
            viewModel.setBooleanOverride(kind)
        } label: {
            Text(LKey(kind.rawValue))
                .font(.footnote.weight(selected ? .semibold : .regular))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, minHeight: 32)
                .foregroundStyle(selected ? Color.white : Color.primary)
                .background(selected ? Color.accentColor : Color(uiColor: .tertiarySystemFill),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("ExtrudeResult-" + kind.rawValue)
    }

    private func chooseEnd(_ end: ExtrudeEnd) {
        lastEnd = end
        if end == .blind { return }
        let entry = viewModel.extrudeEntry
        let shown = NumericInputBar.extrudeDistanceDisplay(viewModel.toolContext?.distance)
        entry.settle(shown)
        // Text typed but not yet submitted still decides the direction (its
        // sign), so apply it first.
        if entry.text != shown, let typed = ExpressionEvaluator.evaluate(entry.text) {
            viewModel.setExtrudeDistance(AppSettings.shared.unit.mm(fromDisplay: typed))
        }
        if let mm = viewModel.resolveExtrudeEnd(end) {
            entry.text = NumericInputBar.extrudeDistanceDisplay(mm)
        }
    }

    // MARK: Offset Face

    /// Offset Face (spec §4.2): the arrow, or the number here, moves the
    /// face; the neighbours extend or trim and there is no Boolean. The
    /// measure picks how the number reads (an offset, the total thickness, a
    /// radius or a diameter).
    private func offsetFaceOptions(_ outline: EditorViewModel.ToolOutline) -> some View {
        let type = outline.offsetDistanceType
        return VStack(alignment: .leading, spacing: 12) {
            OptionGroup {
                if outline.offsetDistanceTypes.count > 1 {
                    OptionRow(L("Measure as")) {
                        Picker("Measure as", selection: Binding(
                            get: { viewModel.toolOutline?.offsetDistanceType ?? .offset },
                            set: { viewModel.setOffsetDistanceType($0) }
                        )) {
                            ForEach(outline.offsetDistanceTypes, id: \.self) { kind in
                                Text(LKey(kind.rawValue)).tag(kind)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .accessibilityIdentifier("OffsetFaceTypePicker")
                        .disabled(viewModel.isComputingFaceCommit)
                    }
                }
                OptionRow(type == .offset ? L("Distance") : LKey(type.rawValue)) {
                    ToolNumberField(
                        placeholder: L("Distance"), kind: .length, width: 90,
                        identifier: "OffsetFaceDistanceField",
                        get: { viewModel.offsetFaceDisplayValue ?? 0 },
                        set: {
                            if !viewModel.setOffsetFaceDisplayValue($0) {
                                viewModel.showNotice(L("That value can't be reached by offsetting this face."))
                            }
                        },
                        onSubmit: { viewModel.commitTool() }
                    )
                    .disabled(viewModel.isComputingFaceCommit)
                }
            }
            if let refusal = viewModel.offsetFaceRefusal {
                Text(refusal)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 4)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("OffsetFaceRefusal")
            }
            // The fillet or chamfer that made this face, reopened whole.
            if let blend = outline.blendFeatureKind {
                OptionGroup {
                    Button {
                        viewModel.editPickedFaceBlend()
                    } label: {
                        OptionRow(blend == .fillet ? L("Edit Fillet") : L("Edit Chamfer")) {
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("OffsetFaceEditBlend")
                    .disabled(viewModel.isComputingFaceCommit)
                }
            }
        }
    }

    // MARK: Diameter, Revolve, Offset Plane

    private func diameterOptions(radius: Double) -> some View {
        OptionGroup {
            OptionRow("⌀ " + L("Diameter")) {
                ToolNumberField(
                    placeholder: L("Diameter"), kind: .length, width: 100, identifier: "RadialDiameterField",
                    get: { 2 * (radius + (viewModel.toolContext?.distance ?? 0)) },
                    set: { viewModel.setExtrudeDistance($0 / 2 - radius) },
                    onSubmit: { viewModel.commitTool() }
                )
            }
        }
    }

    /// Revolve: the axis (its chip's x picks it again), the signed angle
    /// with 5° steps, the signed elevation with the drag step, and the same
    /// Result chips as Extrude.
    private var revolveOptions: some View {
        VStack(alignment: .leading, spacing: 12) {
            OptionGroup {
                OptionRow(L("Axis")) {
                    HStack(spacing: 4) {
                        Text(viewModel.revolveAxisLabel ?? L("Axis"))
                        Button {
                            viewModel.reopenRevolveAxisPick()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(L("Pick another axis"))
                        .accessibilityIdentifier("RevolveClearAxis")
                    }
                    .font(.callout)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.secondary.opacity(0.15)))
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("RevolveAxisChip")
                }
                OptionRow(L("Angle")) {
                    revolveStepper(
                        prefix: "RevolveAngle", placeholder: L("Angle"), kind: .plain,
                        decrease: L("Decrease angle"), increase: L("Increase angle"),
                        get: { viewModel.toolContext?.angle ?? 360 },
                        set: { viewModel.setRevolveAngle($0) },
                        step: { viewModel.stepRevolveAngle(up: $0) })
                }
                OptionRow(L("Elevation")) {
                    revolveStepper(
                        prefix: "RevolveElevation", placeholder: L("Elevation"), kind: .length,
                        decrease: L("Decrease elevation"), increase: L("Increase elevation"),
                        get: { viewModel.toolContext?.elevation ?? 0 },
                        set: { viewModel.setRevolveElevation($0) },
                        step: { viewModel.stepRevolveElevation(up: $0) })
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Result")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 4)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 6)], spacing: 6) {
                    ForEach(BooleanOverride.allCases, id: \.self) { kind in
                        resultChip(kind, selected: viewModel.toolOutline?.booleanOverride == kind)
                    }
                }
            }
            // The reason takes the hint's place, at a fixed height: a value
            // passes through invalid ones while it is typed, and a popover
            // that resizes moves the keypad from under the next tap.
            let reason = viewModel.revolveInvalidReason
            Text(reason ?? L("Drag the ring to turn, or the arrow to raise"))
                .font(.footnote)
                .foregroundStyle(reason == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                .lineLimit(3, reservesSpace: true)
                .padding(.horizontal, 4)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(reason == nil ? "RevolveHint" : "RevolveRefusal")
        }
        .disabled(viewModel.isComputingRevolveCommit)
    }

    /// One of Revolve's − / field / + rows; identifiers are `prefix` plus
    /// Minus, Field and Plus.
    private func revolveStepper(
        prefix: String, placeholder: String, kind: ExpressionValueField.Kind,
        decrease: String, increase: String,
        get: @escaping () -> Double, set: @escaping (Double) -> Void,
        step: @escaping (_ up: Bool) -> Void
    ) -> some View {
        HStack(spacing: 2) {
            Button {
                step(false)
            } label: {
                Image(systemName: "minus")
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(decrease)
            .accessibilityIdentifier(prefix + "Minus")
            ToolNumberField(
                placeholder: placeholder, kind: kind, width: 70, identifier: prefix + "Field",
                get: get, set: set,
                onSubmit: { viewModel.commitTool() }
            )
            Button {
                step(true)
            } label: {
                Image(systemName: "plus")
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(increase)
            .accessibilityIdentifier(prefix + "Plus")
        }
    }

    private var offsetPlaneOptions: some View {
        VStack(alignment: .leading, spacing: 8) {
            OptionGroup {
                OptionRow(L("Distance")) {
                    ToolNumberField(
                        placeholder: L("Distance"), kind: .length, width: 90, identifier: "OffsetPlaneDistanceField",
                        get: { viewModel.toolContext?.distance ?? 0 },
                        set: { viewModel.setOffsetPlaneDistance($0) },
                        onSubmit: { viewModel.commitTool() }
                    )
                }
            }
            note(L("Drag the arrow, or type a distance"))
        }
    }

    // MARK: Sweep, Loft

    private func sweepOptions(_ outline: EditorViewModel.ToolOutline) -> some View {
        let count = outline.sweepPathCount
        return note(count == 0
            ? L("Tap sketch lines or arcs to build the path")
            : LCount(count, one: "\(count) path segment", other: "\(count) path segments"))
    }

    private func loftOptions(_ outline: EditorViewModel.ToolOutline) -> some View {
        let count = outline.loftProfileCount
        return note(LCount(count, one: "\(count) section — tap more profile fills",
                           other: "\(count) sections — tap more profile fills"))
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Inset-list pieces

/// Rows on one rounded background, a hairline between them.
struct OptionGroup<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        rows
            .background(Color(uiColor: .secondarySystemFill),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // Group(subviews:) is iOS 18+; the app supports iOS 17, where rows stack without the hairlines.
    @ViewBuilder private var rows: some View {
        if #available(iOS 18.0, *) {
            Group(subviews: content) { subviews in
                VStack(spacing: 0) {
                    ForEach(subviews.indices, id: \.self) { index in
                        if index > 0 { Divider().padding(.leading, 14) }
                        subviews[index]
                    }
                }
            }
        } else {
            VStack(spacing: 0) { content }
        }
    }
}

/// A title on the left, its control on the right.
struct OptionRow<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing

    init(_ title: String, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(title).font(.body)
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
    }
}
