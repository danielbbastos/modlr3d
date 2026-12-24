//
//  ToolOptionsForm.swift
//  modlr3d
//
//  The Extrude-family tools' controls as a vertical, grouped form (an inset
//  list) in a floating window (`ToolOptionsWindow`): Extrude,
//  Offset Face, Diameter, Revolve, Offset Plane, Sweep and Loft. The fields
//  are the bar's own (`ExtrudeDistanceField`, `ToolNumberField`) and keep
//  their accessibility identifiers.
//
//  Tool switches (Revolve, Sweep, Loft, Offset Face, Extrude) live on
//  the rail's Modify submenu now; Cancel and Apply live in the top tool pill.
//

import SwiftUI

/// The small sliders button that opens the options window
/// (`ToolOptionsWindow`). Shown in exactly one place
/// (`EditorViewModel.toolOptionsLocation`).
struct ToolOptionsButton: View {
    @Bindable var viewModel: EditorViewModel
    var diameter: CGFloat = 28
    /// In the top tool pill: the window opens under the whole pill, whose
    /// frame this is, not beside the button.
    var pill: (() -> CGRect)?

    /// Kept outside the view's state proper: the button moves with every
    /// frame of a drag and nothing drawn depends on where it is.
    private final class Place { var frame: CGRect = .zero }
    @State private var place = Place()

    var body: some View {
        let open = viewModel.showToolOptions
        Button {
            // The window opens beside the button and then lets go of it.
            if !open {
                viewModel.toolOptionsAnchor = pill?() ?? place.frame
                viewModel.toolOptionsOpensUnder = pill != nil
            }
            viewModel.showToolOptions = !open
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
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { place.frame = $0 }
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
        // The window's header is the space above.
        .padding([.horizontal, .bottom], 16)
        .padding(.top, 4)
        .frame(width: ToolOptionsWindowLayout.width(for: viewModel))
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
                if outline.offsetFace {
                    offsetFaceOptions(outline)
                } else if let radius = outline.cylinderRadius {
                    diameterOptions(radius: radius)
                } else {
                    extrudeOptions(outline)
                }
            case .revolve: revolveOptions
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
            resultChips(selected: outline.booleanOverride)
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

    private func resultChips(selected: BooleanOverride?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            groupCaption(L("Result"))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 6)], spacing: 6) {
                ForEach(BooleanOverride.allCases, id: \.self) { kind in
                    resultChip(kind, selected: selected == kind)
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

    /// Revolve: the axis (its chip's x picks it again), then the sweep as
    /// the signed angle (5° steps) and elevation (drag step), or as the
    /// pitch (drag step) and signed turns (whole turns). Pitch leads, as more
    /// than one turn needs one; two rows either way, so the form keeps its
    /// height. Then the same Result chips as Extrude.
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
                OptionRow(L("Measure as")) {
                    Picker("Measure as", selection: $viewModel.revolveEntry) {
                        Text(L("Angle")).tag(EditorViewModel.RevolveEntry.angle)
                        Text(L("Turns")).tag(EditorViewModel.RevolveEntry.turns)
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .accessibilityIdentifier("RevolveEntryPicker")
                    .disabled(viewModel.isComputingRevolveCommit)
                }
                switch viewModel.revolveEntry {
                case .angle:
                    OptionRow(L("Angle")) {
                        valueStepper(
                            prefix: "RevolveAngle", placeholder: L("Angle"), kind: .plain,
                            decrease: L("Decrease angle"), increase: L("Increase angle"),
                            get: { viewModel.toolContext?.angle ?? 360 },
                            set: { viewModel.setRevolveAngle($0) },
                            step: { viewModel.stepRevolveAngle(up: $0) })
                    }
                    OptionRow(L("Elevation")) {
                        valueStepper(
                            prefix: "RevolveElevation", placeholder: L("Elevation"), kind: .length,
                            decrease: L("Decrease elevation"), increase: L("Increase elevation"),
                            get: { viewModel.toolContext?.elevation ?? 0 },
                            set: { viewModel.setRevolveElevation($0) },
                            step: { viewModel.stepRevolveElevation(up: $0) })
                    }
                case .turns:
                    OptionRow(L("Pitch")) {
                        valueStepper(
                            prefix: "RevolvePitch", placeholder: L("Pitch"), kind: .length,
                            decrease: L("Decrease pitch"), increase: L("Increase pitch"),
                            get: { viewModel.revolvePitch ?? 0 },
                            set: { viewModel.setRevolvePitch($0) },
                            step: { viewModel.stepRevolvePitch(up: $0) })
                    }
                    OptionRow(L("Turns")) {
                        valueStepper(
                            prefix: "RevolveTurns", placeholder: L("Turns"), kind: .plain,
                            decrease: L("Decrease turns"), increase: L("Increase turns"),
                            get: { viewModel.revolveTurns ?? 1 },
                            set: { viewModel.setRevolveTurns($0) },
                            step: { viewModel.stepRevolveTurns(up: $0) })
                    }
                }
            }
            resultChips(selected: viewModel.toolOutline?.booleanOverride)
            let reason = viewModel.revolveInvalidReason
            hint(reason ?? L("Drag the ring to turn, or the arrow to raise"), isRefusal: reason != nil,
                 identifier: "Revolve")
        }
        .disabled(viewModel.isComputingRevolveCommit)
    }

    /// What to do, or why it can't be built, at a fixed height: a value
    /// passes through invalid ones while it is typed, and a form that
    /// resizes moves the keypad from under the next tap.
    private func hint(_ text: String, isRefusal: Bool, identifier: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(isRefusal ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
            .lineLimit(3, reservesSpace: true)
            .padding(.horizontal, 4)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier(identifier + (isRefusal ? "Refusal" : "Hint"))
    }

    /// A − / field / + row (Revolve, Sweep); identifiers are `prefix` plus
    /// Minus, Field and Plus.
    private func valueStepper(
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

    // MARK: Sweep, Loft

    /// Sweep: what is swept and along what, then how. The numbers are read
    /// from the live context by their own fields, so a drag on the twist
    /// arrow leaves the rest of the form alone.
    private func sweepOptions(_ outline: EditorViewModel.ToolOutline) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            OptionGroup {
                OptionRow(L("Profile")) {
                    optionChip(viewModel.sweepPicksProfile ? L("Tap a profile") : L("1 profile"))
                    Button(viewModel.sweepPicksProfile ? L("Done") : L("Change")) {
                        viewModel.toggleSweepProfilePick()
                    }
                    .font(.callout)
                    .accessibilityIdentifier("SweepProfileEdit")
                }
                VStack(alignment: .leading, spacing: 0) {
                    OptionRow(L("Path")) {
                        if outline.sweepPathCount == 0 {
                            Text(L("Tap lines or arcs")).font(.callout).foregroundStyle(.secondary)
                        } else {
                            Button(L("Clear All")) { viewModel.clearSweepPath() }
                                .font(.callout)
                                .accessibilityIdentifier("SweepClearPath")
                        }
                    }
                    if outline.sweepPathCount > 0 {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 6)],
                                  alignment: .leading, spacing: 6) {
                            ForEach(Array(outline.sweepPathIDs.enumerated()), id: \.element) { index, id in
                                optionChip(viewModel.sweepPathName(id), clear: L("Remove from path"),
                                           identifier: "SweepPathChip-\(index)") {
                                    viewModel.toggleSweepPathEntity(id)
                                }
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.bottom, 10)
                    }
                }
            }
            if let choices = outline.sweepChoices {
                OptionGroup {
                    sweepPicker(L("Profile Position"), "SweepPosition", choices.position, SweepPosition.allCases,
                                title: \.title) { picked in viewModel.updateSweepDesign { $0.position = picked } }
                    sweepPicker(L("Orientation"), "SweepOrientation", choices.orientation,
                                SweepOrientation.allCases, title: \.title) { picked in
                        viewModel.updateSweepDesign { $0.orientation = picked }
                    }
                    OptionRow(L("Twist")) {
                        valueStepper(
                            prefix: "SweepTwist", placeholder: L("Twist"), kind: .plain,
                            decrease: L("Decrease twist"), increase: L("Increase twist"),
                            get: { viewModel.toolContext?.sweepDesign?.twist.value ?? 0 },
                            set: { viewModel.setSweepTwist($0) },
                            step: { viewModel.stepSweepTwist(up: $0) })
                    }
                    OptionRow(L("Scale")) {
                        valueStepper(
                            prefix: "SweepScale", placeholder: L("Scale"), kind: .plain,
                            decrease: L("Decrease scale"), increase: L("Increase scale"),
                            get: { viewModel.toolContext?.sweepDesign?.scale.value ?? 1 },
                            set: { viewModel.setSweepScale($0) },
                            step: { viewModel.stepSweepScale(up: $0) })
                    }
                    // Sections that never turn have no corner to shape.
                    sweepPicker(L("Corner Type"), "SweepCorner", choices.corner, SweepCorner.allCases,
                                title: \.title) { picked in viewModel.updateSweepDesign { $0.corner = picked } }
                        .disabled(choices.orientation == .parallelToProfile)
                }
            }
            resultChips(selected: outline.booleanOverride)
        }
        .disabled(viewModel.isComputingSweepCommit)
    }

    private func sweepPicker<Choice: Hashable>(
        _ label: String, _ identifier: String, _ selected: Choice, _ choices: [Choice],
        title: @escaping (Choice) -> String, pick: @escaping (Choice) -> Void
    ) -> some View {
        OptionRow(label) {
            Picker(label, selection: Binding(get: { selected }, set: pick)) {
                ForEach(choices, id: \.self) { Text(title($0)).tag($0) }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .fixedSize()
            .accessibilityIdentifier(identifier)
        }
    }

    /// A capsule naming one pick, with an x when it can be taken back.
    private func optionChip(_ text: String, clear: String = "", identifier: String = "",
                            action: (() -> Void)? = nil) -> some View {
        HStack(spacing: 4) {
            Text(text).lineLimit(1)
            if let action {
                Button(action: action) { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(clear)
                    .accessibilityIdentifier(identifier + "-Clear")
            }
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Capsule().fill(Color.secondary.opacity(0.15)))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }

    /// Loft: the sections in order, then how the loft closes and leaves its
    /// ends. The magnitudes are read from the live context by their own
    /// fields, so a drag on an end's arrow leaves the rest alone.
    private func loftOptions(_ outline: EditorViewModel.ToolOutline) -> some View {
        let count = outline.loftProfileCount
        return VStack(alignment: .leading, spacing: 12) {
            OptionGroup {
                VStack(alignment: .leading, spacing: 0) {
                    OptionRow(L("Sections")) {
                        if count == 0 {
                            Text(L("Tap profiles or flat faces")).font(.callout).foregroundStyle(.secondary)
                        } else {
                            Button(L("Clear All")) { viewModel.clearLoftSections() }
                                .font(.callout)
                                .accessibilityIdentifier("LoftClearSections")
                        }
                    }
                    if count > 0 {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 6)],
                                  alignment: .leading, spacing: 6) {
                            ForEach(Array(outline.loftSectionNames.enumerated()), id: \.offset) { index, name in
                                optionChip(name, clear: L("Remove section"),
                                           identifier: "LoftSectionChip-\(index)") {
                                    viewModel.removeLoftSection(at: index)
                                }
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.bottom, 10)
                    }
                }
            }
            if let choices = outline.loftChoices {
                OptionGroup {
                    OptionRow(L("Periodic Loft")) {
                        Toggle(L("Periodic Loft"), isOn: Binding(
                            get: { viewModel.toolOutline?.loftChoices?.periodic ?? false },
                            set: { viewModel.setLoftPeriodic($0) }))
                            .labelsHidden()
                            .accessibilityIdentifier("LoftPeriodic")
                    }
                    .disabled(count < 3)
                }
                loftEnd(.start, choices.start)
                loftEnd(.end, choices.end)
            }
            // A loft step being edited keeps its recorded Result.
            if !outline.editsLoft { resultChips(selected: outline.booleanOverride) }
            if let reason = viewModel.loftInvalidReason {
                Text(reason)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .lineLimit(3, reservesSpace: true)
                    .padding(.horizontal, 4)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("LoftError")
            } else if let warning = viewModel.loftWarning {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 4)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("LoftWarning")
            } else {
                hint(viewModel.loftHint,
                     isRefusal: false, identifier: "Loft")
            }
        }
        .disabled(viewModel.isComputingLoftCommit)
    }

    /// One end's continuity and magnitude; the magnitude does nothing at G0,
    /// so it is off there but keeps its value.
    private func loftEnd(_ side: LoftEndSide, _ continuity: LoftContinuity) -> some View {
        let name = side == .start ? "Start" : "End"
        return VStack(alignment: .leading, spacing: 6) {
            groupCaption(side == .start ? L("Start") : L("End"))
            OptionGroup {
                sweepPicker(L("Continuity"), "Loft\(name)Continuity",
                            continuity, LoftContinuity.allCases, title: \.title) { picked in
                    viewModel.setLoftContinuity(side, picked)
                }
                OptionRow(L("Magnitude")) {
                    valueStepper(
                        prefix: "Loft\(name)Magnitude", placeholder: L("Magnitude"), kind: .plain,
                        decrease: L("Decrease magnitude"), increase: L("Increase magnitude"),
                        get: { viewModel.loftMagnitude(side) },
                        set: { viewModel.setLoftMagnitude(side, $0) },
                        step: { viewModel.stepLoftMagnitude(side, up: $0) })
                }
                .disabled(continuity == .positional)
                .opacity(continuity == .positional ? 0.4 : 1)
            }
        }
    }

    private func groupCaption(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding(.leading, 4)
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
