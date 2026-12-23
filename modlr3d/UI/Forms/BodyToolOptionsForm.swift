//
//  BodyToolOptionsForm.swift
//  modlr3d
//
//  The options window's content for the body tools (`BodyTool`): the
//  parameters their bottom bars used to carry — a blend's size, Shell's
//  thickness, Axis and Plane's construction and values, Scale's factor,
//  Rotate's angle, Pattern's layout and the primitive edit's dimensions.
//  The fields keep their accessibility identifiers. Cancel and Apply live in
//  the top tool pill.
//

import SwiftUI

struct BodyToolOptionsForm: View {
    @Bindable var viewModel: EditorViewModel
    let tool: BodyTool

    private var unit: DisplayUnit { AppSettings.shared.unit }

    var body: some View {
        switch tool {
        case .chamfer, .fillet: blendOptions(tool == .chamfer ? .chamfer : .fillet)
        case .shell: shellOptions
        case .axis: axisOptions
        case .plane: planeOptions
        case .scale: scaleOptions
        case .rotate: rotateOptions
        case .pattern: patternOptions
        case .primitive: primitiveOptions
        case .replaceFace, .deleteFace, .imprint: EmptyView()
        }
    }

    // MARK: Chamfer, Fillet, Shell

    private func blendOptions(_ kind: BlendKind) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            OptionGroup {
                OptionRow(kind.valueLabel) {
                    // Text, applied live, arithmetic allowed.
                    ExpressionValueField(placeholder: unit.symbol, value: Binding(
                        get: { viewModel.blendValue },
                        set: { viewModel.blendValue = max(0, $0) }),
                                         clamp: nil, width: 90, identifier: "BlendValueField",
                                         onSubmit: { viewModel.applyBodyTool() })
                        .disabled(viewModel.isComputingBlendCommit)
                }
            }
            // (The drag's ceiling, "max N", shows in the tool pill, which is
            // there whether or not this window is open.)
        }
    }

    private var shellOptions: some View {
        OptionGroup {
            OptionRow(L("Open Faces")) {
                let count = viewModel.shellSelectedFaces.count
                if count == 0 {
                    Text(L("None"))
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("ShellOpenFacesChip")
                } else {
                    HStack(spacing: 4) {
                        Text(LCount(count, one: "\(count) face", other: "\(count) faces"))
                        Button {
                            viewModel.clearShellFaces()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(L("Clear open faces"))
                        .accessibilityIdentifier("ShellClearFaces")
                    }
                    .font(.callout)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.secondary.opacity(0.15)))
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("ShellOpenFacesChip")
                }
            }
            OptionRow(L("Thickness")) {
                HStack(spacing: 2) {
                    Button {
                        viewModel.stepShellThickness(by: -1)
                    } label: {
                        Image(systemName: "minus")
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(L("Decrease thickness"))
                    .accessibilityIdentifier("ShellThicknessMinus")
                    // Signed: positive hollows inward, negative grows outward.
                    ExpressionValueField(placeholder: unit.symbol, value: Binding(
                        get: { viewModel.shellThickness },
                        set: { viewModel.shellThickness = $0 }),
                                         clamp: nil, width: 70, identifier: "ShellThicknessField",
                                         onSubmit: { viewModel.applyBodyTool() })
                    Button {
                        viewModel.stepShellThickness(by: 1)
                    } label: {
                        Image(systemName: "plus")
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(L("Increase thickness"))
                    .accessibilityIdentifier("ShellThicknessPlus")
                }
            }
            OptionRow(L("Corners")) {
                Menu {
                    ForEach(ShellCorner.allCases, id: \.self) { corner in
                        Button {
                            viewModel.shellCorner = corner
                        } label: {
                            Label(corner.title,
                                  systemImage: viewModel.shellCorner == corner ? "checkmark" : "")
                        }
                    }
                } label: {
                    Text(viewModel.shellCorner.title)
                }
                .accessibilityIdentifier("ShellCornerMenu")
            }
        }
        .disabled(viewModel.isComputingShellCommit)
    }

    // MARK: Reference ▸ Axis, Plane

    private var axisOptions: some View {
        OptionGroup {
            OptionRow(L("Construction")) {
                Menu {
                    ForEach(AxisConstruction.allCases, id: \.self) { construction in
                        Button {
                            viewModel.axisConstruction = construction
                        } label: {
                            Label(construction.menuTitle, systemImage: construction.symbol)
                        }
                    }
                } label: {
                    Label(viewModel.axisConstruction.menuTitle, systemImage: viewModel.axisConstruction.symbol)
                }
                .accessibilityIdentifier("AxisConstructionMenu")
            }
            OptionRow(L("Length")) {
                HStack(spacing: 4) {
                    TextField(unit.symbol, value: unit.binding(Binding(
                        get: { viewModel.axisLength },
                        set: { viewModel.axisLength = max(0.001, $0) })),
                              format: .number.precision(.fractionLength(0...3)))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 72)
                        .multilineTextAlignment(.trailing)
                        .keyboardType(.decimalPad)
                        .accessibilityIdentifier("AxisLengthField")
                        .reportsNumberEntry()
                    Text(unit.symbol).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var planeOptions: some View {
        let construction = viewModel.planeConstruction
        return OptionGroup {
            OptionRow(L("Construction")) {
                Menu {
                    ForEach(PlaneConstruction.allCases, id: \.self) { option in
                        Button {
                            viewModel.planeConstruction = option
                        } label: {
                            Label(option.title, systemImage: option.symbol)
                        }
                    }
                } label: {
                    Label(construction.title, systemImage: construction.symbol)
                }
                .accessibilityIdentifier("PlaneConstructionMenu")
            }
            if construction.usesOffset {
                OptionRow(L("Offset")) {
                    HStack(spacing: 4) {
                        TextField(unit.symbol, value: unit.binding(Binding(
                            get: { viewModel.planeOffsetDistance },
                            set: { viewModel.planeOffsetDistance = $0 })),
                                  format: .number.precision(.fractionLength(0...3)))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 72)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numbersAndPunctuation)
                            .accessibilityIdentifier("PlaneOffsetField")
                            .reportsNumberEntry()
                        Text(unit.symbol).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if construction.usesAngle {
                OptionRow(L("Angle")) {
                    HStack(spacing: 4) {
                        TextField("°", value: Binding(
                            get: { viewModel.planeAngleDegrees },
                            set: { viewModel.planeAngleDegrees = $0 }),
                                  format: .number.precision(.fractionLength(0...2)))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 64)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numbersAndPunctuation)
                            .accessibilityIdentifier("PlaneAngleField")
                            .reportsNumberEntry()
                        Text("°").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if construction.usesCurvePosition {
                OptionRow(L("Position")) {
                    HStack(spacing: 4) {
                        TextField("%", value: Binding(
                            get: { viewModel.planeCurveFraction * 100 },
                            set: { viewModel.planeCurveFraction = min(max($0, 0), 100) / 100 }),
                                  format: .number.precision(.fractionLength(0...1)))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 64)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.decimalPad)
                            .accessibilityIdentifier("PlaneCurvePositionField")
                            .reportsNumberEntry()
                        Text("%").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    // MARK: Transform ▸ Scale, Rotate

    /// Uniform scale about the body pivot (spec §5.4): the factor, and Copy
    /// (scales a duplicate).
    private var scaleOptions: some View {
        OptionGroup {
            OptionRow(L("Factor")) {
                // A multiplier, not a length — `.plain` so the display unit
                // never scales it.
                ExpressionValueField(
                    placeholder: L("Factor"),
                    value: Binding(get: { viewModel.scalePendingFactor },
                                   set: { viewModel.scalePendingFactor = $0 }),
                    kind: .plain, clamp: nil, width: 90, identifier: "ScaleFactorField",
                    onSubmit: { viewModel.applyBodyTool() })
            }
            OptionRow(L("Copy")) {
                Toggle("Copy", isOn: Binding(get: { viewModel.scaleCopyOnCommit },
                                             set: { viewModel.scaleCopyOnCommit = $0 }))
                    .labelsHidden()
                    .accessibilityIdentifier("ScaleCopyBadge")
            }
        }
    }

    /// Rotate Around Axis (spec §5.3): the angle once the axis is set; drags
    /// scrub in 5° steps, typed values are exact.
    private var rotateOptions: some View {
        OptionGroup {
            OptionRow(L("Angle")) {
                ExpressionValueField(
                    placeholder: L("Angle"),
                    value: Binding(get: { viewModel.rotateAxisState?.angleDegrees ?? 0 },
                                   set: { viewModel.setRotateAngle($0) }),
                    kind: .plain, clamp: nil, width: 90, identifier: "RotateAxisAngle",
                    onSubmit: { viewModel.applyBodyTool() })
            }
        }
    }

    // MARK: Pattern

    /// Pattern (plan §B5): Linear / Circular, axis, count, spacing or angle;
    /// instances preview live as ghosts in the viewport.
    @ViewBuilder
    private var patternOptions: some View {
        if let state = viewModel.patternState {
            let axisChoices: [EditorViewModel.PatternState.Axis] = {
                guard state.isSketchPattern else { return [.x, .y, .z] }
                // Sketch patterns are in-plane: X/Y only; circular needs no axis.
                return state.kind == .linear ? [.x, .y] : []
            }()
            VStack(alignment: .leading, spacing: 12) {
                Picker("Type", selection: Binding(
                    get: { viewModel.patternState?.kind ?? .linear },
                    set: { viewModel.patternState?.kind = $0 }
                )) {
                    ForEach(EditorViewModel.PatternState.Kind.allCases, id: \.self) { kind in
                        Text(LKey(kind.rawValue)).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
                OptionGroup {
                    if !viewModel.session.document.axes.isEmpty || !axisChoices.isEmpty {
                        OptionRow(L("Axis")) { patternAxisPicker(axisChoices) }
                    }
                    OptionRow(L("Count")) {
                        // `count` is an Int; the field speaks Double.
                        ExpressionValueField(
                            placeholder: L("Count"),
                            value: Binding(get: { Double(viewModel.patternState?.count ?? 3) },
                                           set: { viewModel.patternState?.count = Int($0.rounded()) }),
                            kind: .plain, clamp: 1...64, width: 70, identifier: "PatternCount")
                    }
                    if state.kind == .linear {
                        OptionRow(L("Spacing")) {
                            // RAW millimetres: `.length` converts for display.
                            ExpressionValueField(
                                placeholder: L("Spacing"),
                                value: Binding(get: { viewModel.patternState?.spacing ?? 6 },
                                               set: { viewModel.patternState?.spacing = $0 }),
                                kind: .length, clamp: nil, width: 90, identifier: "PatternSpacing")
                        }
                    } else {
                        OptionRow(L("Angle")) {
                            ExpressionValueField(
                                placeholder: L("Angle"),
                                value: Binding(get: { viewModel.patternState?.totalAngle ?? 360 },
                                               set: { viewModel.patternState?.totalAngle = $0 }),
                                kind: .plain, clamp: nil, width: 90, identifier: "PatternAngle")
                        }
                    }
                }
            }
        }
    }

    /// World axes, plus any construction axes in a menu (a segmented control
    /// carrying named axes would blow the width apart, gotcha 11).
    @ViewBuilder
    private func patternAxisPicker(_ axisChoices: [EditorViewModel.PatternState.Axis]) -> some View {
        let constructionAxes = viewModel.session.document.axes
        if !constructionAxes.isEmpty {
            Menu {
                Picker("Axis", selection: axisSelection) {
                    ForEach(axisChoices, id: \.self) { axis in
                        Text(axis.rawValue).tag(PatternAxisChoice.world(axis))
                    }
                    ForEach(constructionAxes) { axis in
                        Text(axis.name).tag(PatternAxisChoice.construction(axis.id))
                    }
                }
            } label: {
                Label(currentAxisLabel(), systemImage: "line.diagonal.arrow")
                    .font(.callout)
                    .fixedSize()
            }
            .accessibilityIdentifier("PatternAxisMenu")
        } else {
            Picker("Axis", selection: Binding(
                get: { viewModel.patternState?.axis ?? .x },
                set: { viewModel.patternState?.axis = $0 }
            )) {
                ForEach(axisChoices, id: \.self) { axis in
                    Text(axis.rawValue).tag(axis)
                }
            }
            .pickerStyle(.segmented)
            .fixedSize()
        }
    }

    /// A world axis or a construction axis, as one selectable value.
    private enum PatternAxisChoice: Hashable {
        case world(EditorViewModel.PatternState.Axis)
        case construction(ConstructionAxisID)
    }

    private var axisSelection: Binding<PatternAxisChoice> {
        Binding(
            get: {
                if let id = viewModel.patternState?.constructionAxisID { return .construction(id) }
                return .world(viewModel.patternState?.axis ?? .x)
            },
            set: { choice in
                switch choice {
                case .world(let axis):
                    viewModel.patternState?.axis = axis
                    viewModel.patternState?.constructionAxisID = nil
                case .construction(let id):
                    viewModel.patternState?.constructionAxisID = id
                }
            }
        )
    }

    private func currentAxisLabel() -> String {
        if let id = viewModel.patternState?.constructionAxisID,
           let axis = viewModel.session.document.axes.first(where: { $0.id == id }) {
            return axis.name
        }
        return (viewModel.patternState?.axis ?? .x).rawValue
    }

    // MARK: Primitive edit

    /// The primitive's dimensions. Typed values sit in
    /// `EditorViewModel.primitiveDraft`; Return, closing the window or the
    /// pill's Done pushes them as one resize.
    @ViewBuilder
    private var primitiveOptions: some View {
        if let spec = viewModel.editingPrimitiveBody?.primitive {
            OptionGroup {
                ForEach(Array(PrimitiveFields.labels(for: spec).enumerated()), id: \.offset) { index, label in
                    OptionRow(label) {
                        // Raw millimetres: `.length` converts for display.
                        ExpressionValueField(
                            placeholder: label,
                            value: Binding(
                                get: { index < viewModel.primitiveDraft.count ? viewModel.primitiveDraft[index] : 0 },
                                set: { if index < viewModel.primitiveDraft.count { viewModel.primitiveDraft[index] = $0 } }),
                            kind: .length, clamp: nil, width: 90,
                            identifier: "PrimitiveField-\(index)",
                            onSubmit: { viewModel.commitPrimitiveDraft() })
                    }
                }
            }
            .onDisappear { viewModel.commitPrimitiveDraft() }
        }
    }
}

extension ShellCorner {
    /// The options menu's word for the corner.
    var title: String {
        switch self {
        case .sharp: L("Sharp")
        case .round: L("Round")
        }
    }
}
