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
import simd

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
        case .move: moveStepOptions
        case .mirror: mirrorStepOptions
        case .translate: translateOptions
        case .primitive: primitiveOptions
        case .union, .subtract, .intersect: booleanOptions(tool.booleanKind ?? .union)
        case .replaceFace, .deleteFace, .imprint: EmptyView()
        }
    }

    // MARK: Union, Subtract, Intersect

    /// The sets as removable chips named after the bodies, and whether each
    /// set is kept. No count: the chips are the count.
    private func booleanOptions(_ kind: BooleanKind) -> some View {
        let state = viewModel.armedBooleanTool
        return OptionSection(title: L("Shape")) {
            OptionGroup {
                booleanList(kind, primary: true, ids: state?.primary ?? [])
                if kind != .union {
                    booleanList(kind, primary: false, ids: state?.secondary ?? [])
                }
                booleanKeep(kind, primary: true, isOn: state?.keepPrimary ?? false)
                if kind != .union {
                    booleanKeep(kind, primary: false, isOn: state?.keepSecondary ?? false)
                }
            }
        }
        .disabled(viewModel.isComputingBoolean)
    }

    private func booleanList(_ kind: BooleanKind, primary: Bool, ids: [BodyID]) -> some View {
        let prefix = primary ? "BooleanPrimary" : "BooleanSecondary"
        return VStack(alignment: .leading, spacing: 0) {
            OptionRow(BooleanToolText.listTitle(kind, primary: primary)) {
                if ids.isEmpty {
                    Text(BooleanToolText.emptyList(kind, primary: primary))
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier(prefix + "Empty")
                }
            }
            if !ids.isEmpty {
                OptionChipList(names: viewModel.booleanBodyNames(ids), clear: L("Remove body"),
                               identifier: prefix + "Chip") { index in
                    guard ids.indices.contains(index) else { return }
                    viewModel.removeBooleanBody(ids[index])
                }
            }
        }
    }

    private func booleanKeep(_ kind: BooleanKind, primary: Bool, isOn: Bool) -> some View {
        let title = BooleanToolText.keepTitle(kind, primary: primary)
        return OptionRow(title) {
            Toggle(title, isOn: Binding(get: { isOn }, set: { viewModel.setBooleanKeep(primary: primary, $0) }))
                .labelsHidden()
                .accessibilityIdentifier(primary ? "BooleanKeepPrimary" : "BooleanKeepSecondary")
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
                        .accessibilityIdentifier("ShellOpenFacesCount")
                } else {
                    OptionCount(LCount(count, one: "\(count) face", other: "\(count) faces"),
                                identifier: "ShellOpenFacesCount")
                    Button(L("Clear")) { viewModel.clearShellFaces() }
                        .accessibilityHint(L("Clear open faces"))
                        .accessibilityIdentifier("ShellClearFaces")
                }
            }
            OptionRow(L("Thickness")) {
                // Signed: positive hollows inward, negative grows outward.
                OptionStepper(prefix: "ShellThickness", decrease: L("Decrease thickness"),
                              increase: L("Increase thickness"),
                              step: { viewModel.stepShellThickness(by: $0 ? 1 : -1) }) {
                    ExpressionValueField(placeholder: unit.symbol, value: Binding(
                        get: { viewModel.shellThickness },
                        set: { viewModel.shellThickness = $0 }),
                                         clamp: nil, width: 64, identifier: "ShellThicknessField",
                                         onSubmit: { viewModel.applyBodyTool() })
                }
            }
            OptionPickerRow(L("Corners"), "ShellCornerMenu", selection: $viewModel.shellCorner,
                            choices: Array(ShellCorner.allCases)) { $0.title }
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
                    OptionMenuLabel(title: viewModel.axisConstruction.menuTitle, symbol: viewModel.axisConstruction.symbol)
                }
                .accessibilityIdentifier("AxisConstructionMenu")
            }
            ForEach(viewModel.axisSlotRows) { row in
                OptionRow(row.title) {
                    if let index = row.pickIndex {
                        OptionChip(text: row.picked, clear: L("Remove"), identifier: "AxisPick-\(row.id)") {
                            viewModel.removeAxisPicks(at: [index])
                        }
                    } else {
                        Text(L("Not picked")).foregroundStyle(.secondary)
                            .accessibilityIdentifier("AxisPickEmpty-\(row.id)")
                    }
                }
            }
            if !viewModel.axisUsesOwnLength {
                OptionRow(L("Length")) {
                    OptionStepper(prefix: "AxisLength", decrease: L("Decrease length"),
                                  increase: L("Increase length"),
                                  step: { viewModel.stepAxisLength(up: $0) }) {
                        ExpressionValueField(placeholder: unit.symbol, value: Binding(
                            get: { viewModel.axisLength },
                            set: { viewModel.setAxisLength($0) }),
                                             clamp: nil, width: 64, identifier: "AxisLengthField")
                    }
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
                    OptionMenuLabel(title: construction.title, symbol: construction.symbol)
                }
                .accessibilityIdentifier("PlaneConstructionMenu")
            }
            ForEach(viewModel.planeSlotRows) { row in
                OptionRow(row.title) {
                    if let index = row.pickIndex {
                        OptionChip(text: row.picked, clear: L("Remove"), identifier: "PlanePick-\(row.id)") {
                            viewModel.removePlanePicks(at: [index])
                        }
                    } else {
                        Text(L("Not picked")).foregroundStyle(.secondary)
                            .accessibilityIdentifier("PlanePickEmpty-\(row.id)")
                    }
                }
            }
            if construction.usesOffset {
                OptionRow(L("Offset")) {
                    OptionUnitWell(unit: unit.symbol) {
                        TextField(unit.symbol, value: unit.binding(Binding(
                            get: { viewModel.planeOffsetDistance },
                            set: { viewModel.planeOffsetDistance = $0 })),
                                  format: .number.precision(.fractionLength(0...3)))
                            .keyboardType(.numbersAndPunctuation)
                            .accessibilityIdentifier("PlaneOffsetField")
                            .reportsNumberEntry()
                    }
                }
            }
            if construction.usesAngle {
                OptionRow(L("Angle")) {
                    OptionStepper(prefix: "PlaneAngle", decrease: L("Decrease angle"),
                                  increase: L("Increase angle"),
                                  step: { viewModel.stepPlaneAngle(up: $0) }) {
                        ExpressionValueField(placeholder: "°", value: Binding(
                            get: { viewModel.planeAngleDegrees },
                            set: { viewModel.setPlaneAngle($0) }),
                                             kind: .plain, clamp: nil, width: 64, identifier: "PlaneAngleField",
                                             onSubmit: { viewModel.applyBodyTool() })
                    }
                }
            }
            if construction.usesCurvePosition {
                OptionRow(L("Position")) {
                    OptionUnitWell(unit: "%") {
                        TextField("%", value: Binding(
                            get: { viewModel.planeCurveFraction * 100 },
                            set: { viewModel.planeCurveFraction = min(max($0, 0), 100) / 100 }),
                                  format: .number.precision(.fractionLength(0...1)))
                            .keyboardType(.decimalPad)
                            .accessibilityIdentifier("PlaneCurvePositionField")
                            .reportsNumberEntry()
                    }
                }
            }
            OptionRow(L("Size")) {
                OptionStepper(prefix: "PlaneSize", decrease: L("Decrease size"), increase: L("Increase size"),
                              step: { viewModel.stepPlaneSize(up: $0) }) {
                    ExpressionValueField(placeholder: unit.symbol, value: Binding(
                        get: { viewModel.planeSize },
                        set: { viewModel.setPlaneSize($0) }),
                                         clamp: nil, width: 64, identifier: "PlaneSizeField")
                }
            }
        }
    }

    // MARK: Transform ▸ Scale, Rotate

    /// Interactive Scale tool: Uniform or Non-uniform mode, factor field(s),
    /// Copy toggle, and Reset Pivot when offset.
    @ViewBuilder
    private var scaleOptions: some View {
        if let state = viewModel.scaleTool {
            OptionGroup {
                if state.supportsNonUniform {
                    OptionPickerRow(
                        L("Mode"),
                        "ScaleModePicker",
                        selection: Binding(
                            get: { state.mode },
                            set: { viewModel.setScaleToolMode($0) }
                        ),
                        choices: Array(ScaleToolState.ScaleMode.allCases)
                    ) { $0.title }
                }
                if state.mode == .uniform || !state.supportsNonUniform {
                    OptionRow(L("Factor")) {
                        ExpressionValueField(
                            placeholder: L("Factor"),
                            value: Binding(
                                get: { state.uniformFactor },
                                set: { viewModel.setScaleToolFactor($0, axis: 1) }
                            ),
                            kind: .plain, clamp: nil, width: 90, identifier: "ScaleFactorField",
                            onSubmit: { viewModel.applyBodyTool() }
                        )
                    }
                } else {
                    ForEach([(0, "X"), (1, "Y"), (2, "Z")], id: \.0) { axis, name in
                        OptionRow(name) {
                            ExpressionValueField(
                                placeholder: name,
                                value: Binding(
                                    get: { viewModel.scaleTool?.factors[axis] ?? 1 },
                                    set: { viewModel.setScaleToolFactor($0, axis: axis) }
                                ),
                                kind: .plain, clamp: nil, width: 90, identifier: "ScaleFactor\(name)Field",
                                onSubmit: { viewModel.applyBodyTool() }
                            )
                        }
                    }
                }
                OptionRow(L("Copy")) {
                    Toggle("Copy", isOn: Binding(
                        get: { state.copy },
                        set: { viewModel.setScaleToolCopy($0) }
                    ))
                    .labelsHidden()
                    .accessibilityIdentifier("ScaleCopyBadge")
                }
                if state.isPivotOffset {
                    OptionRow(L("Pivot")) {
                        Button(L("Reset Pivot")) {
                            viewModel.resetScaleToolPivot()
                        }
                        .accessibilityIdentifier("ScaleResetPivot")
                    }
                }
            }
        } else {
            OptionGroup {
                OptionRow(L("Factor")) {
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
    }

    /// Rotate Around Axis: picked items (bodies, faces, edges), axis picker,
    /// angle with steppers, Copy toggle, and legacy fallback for sketches/planes.
    @ViewBuilder
    private var rotateOptions: some View {
        if let state = viewModel.rotateAroundAxisState {
            VStack(alignment: .leading, spacing: 8) {
                OptionGroup {
                    VStack(alignment: .leading, spacing: 0) {
                        OptionRow(L("To Rotate")) {
                            if state.items.isEmpty {
                                Text(L("Tap bodies, faces or edges"))
                                    .foregroundStyle(.secondary)
                                    .accessibilityIdentifier("RotateAxisItemsEmpty")
                            }
                        }

                        let chips = rotateItemChips(state)
                        if !chips.isEmpty {
                            OptionChipList(
                                names: chips.map(\.label),
                                clear: L("Remove"),
                                identifier: "RotateAxisItemChip"
                            ) { index in
                                guard chips.indices.contains(index) else { return }
                                chips[index].remove()
                            }
                        }
                    }

                    OptionRow(L("Axis")) {
                        HStack(spacing: 6) {
                            if let axis = state.axis {
                                OptionChip(
                                    text: axis.label ?? (axis.edge != nil ? L("Edge") : L("Axis")),
                                    clear: L("Clear axis"),
                                    identifier: "RotateAxisClear"
                                ) {
                                    viewModel.clearRotateAroundAxis()
                                }
                            }
                            Menu {
                                Button(L("X axis")) { viewModel.setRotateAroundAxisWorld(.x) }
                                    .accessibilityIdentifier("RotateAxisX")
                                Button(L("Y axis")) { viewModel.setRotateAroundAxisWorld(.y) }
                                    .accessibilityIdentifier("RotateAxisY")
                                Button(L("Z axis")) { viewModel.setRotateAroundAxisWorld(.z) }
                                    .accessibilityIdentifier("RotateAxisZ")
                                let docAxes = viewModel.session.document.axes.filter { !$0.isHidden }
                                if !docAxes.isEmpty {
                                    Divider()
                                    ForEach(docAxes) { docAxis in
                                        Button(docAxis.name) {
                                            viewModel.setRotateAroundAxisConstruction(docAxis.id)
                                        }
                                        .accessibilityIdentifier("RotateAxisConstruction-\(docAxis.name)")
                                    }
                                }
                            } label: {
                                OptionMenuLabel(
                                    title: state.axis == nil ? L("Select axis") : L("Change"),
                                    symbol: ToolGlyphs.rotate
                                )
                            }
                            .accessibilityIdentifier("RotateAxisMenu")
                        }
                    }

                    OptionRow(L("Angle")) {
                        OptionStepper(
                            prefix: "RotateAxisAngle",
                            decrease: L("Decrease angle"),
                            increase: L("Increase angle"),
                            step: { up in
                                let current = viewModel.rotateAroundAxisState?.angleDegrees ?? 0
                                viewModel.setRotateAroundAxisAngle(
                                    EditorViewModel.steppedRevolveElevation(
                                        current, up: up, step: GridScale.rotationStepDegrees
                                    )
                                )
                            }
                        ) {
                            ExpressionValueField(
                                placeholder: "°",
                                value: Binding(
                                    get: { viewModel.rotateAroundAxisState?.angleDegrees ?? 0 },
                                    set: { viewModel.setRotateAroundAxisAngle($0) }
                                ),
                                kind: .plain,
                                clamp: -360...360,
                                width: 64,
                                identifier: "RotateAxisAngle",
                                onSubmit: { viewModel.applyBodyTool() }
                            )
                        }
                    }

                    OptionRow(L("Copy")) {
                        Toggle(L("Copy"), isOn: Binding(
                            get: { state.canCopy ? state.copy : false },
                            set: { viewModel.setRotateAroundAxisCopy($0) }
                        ))
                        .labelsHidden()
                        .disabled(!state.canCopy)
                        .accessibilityIdentifier("RotateAxisCopy")
                    }
                }
                .disabled(state.isComputing)

                if let failure = state.failureMessage {
                    Text(failure)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .padding(.horizontal, 4)
                        .accessibilityIdentifier("RotateAxisFailure")
                }
            }
        } else if viewModel.rotateAxisState != nil {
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
    }

    private func rotateItemChips(_ state: RotateAroundAxisState) -> [(label: String, remove: () -> Void)] {
        var chips: [(label: String, remove: () -> Void)] = []
        if state.bodyCount > 0 {
            let n = state.bodyCount
            chips.append((
                LCount(n, one: "\(n) body", other: "\(n) bodies"),
                { viewModel.rotateAroundAxisState?.removeBodies() }
            ))
        }
        if state.faceCount > 0 {
            let n = state.faceCount
            chips.append((
                LCount(n, one: "\(n) face", other: "\(n) faces"),
                { viewModel.rotateAroundAxisState?.removeFaces() }
            ))
        }
        if state.edgeCount > 0 {
            let n = state.edgeCount
            chips.append((
                LCount(n, one: "\(n) edge", other: "\(n) edges"),
                { viewModel.rotateAroundAxisState?.removeEdges() }
            ))
        }
        return chips
    }

    // MARK: Move step

    /// A reopened Move / Rotate / Scale step: how far its body's centre
    /// moves, the turn about its own axis, and its scale.
    @ViewBuilder
    private var moveStepOptions: some View {
        if let move = viewModel.moveStep {
            OptionGroup {
                ForEach(0..<3, id: \.self) { index in
                    let name = ["X", "Y", "Z"][index]
                    OptionRow(name) {
                        // Raw millimetres: `.length` converts for display.
                        ExpressionValueField(
                            placeholder: name,
                            value: Binding(get: { viewModel.moveStep?.displacement[index] ?? 0 },
                                           set: { viewModel.setMoveStepDisplacement(index, $0) }),
                            kind: .length, clamp: nil, width: 90, identifier: "MoveStep\(name)",
                            onSubmit: { viewModel.applyBodyTool() })
                    }
                }
                if move.angleDegrees != nil {
                    OptionRow(L("Angle")) {
                        ExpressionValueField(
                            placeholder: L("Angle"),
                            value: Binding(get: { viewModel.moveStep?.angleDegrees ?? 0 },
                                           set: { viewModel.setMoveStepAngle($0) }),
                            kind: .plain, clamp: nil, width: 90, identifier: "MoveStepAngle",
                            onSubmit: { viewModel.applyBodyTool() })
                    }
                }
                if viewModel.moveStepShowsFactor {
                    OptionRow(L("Factor")) {
                        ExpressionValueField(
                            placeholder: L("Factor"),
                            value: Binding(get: { viewModel.moveStep?.factor ?? 1 },
                                           set: { viewModel.setMoveStepFactor($0) }),
                            kind: .plain, clamp: 0.001...1000, width: 90, identifier: "MoveStepFactor",
                            onSubmit: { viewModel.applyBodyTool() })
                    }
                }
            }
        }
    }

    // MARK: Mirror

    /// Interactive Mirror tool (or a reopened Mirror step): targets, mirror
    /// plane, and whether the original stays.
    @ViewBuilder
    private var mirrorStepOptions: some View {
        if let state = viewModel.armedMirrorTool {
            OptionSection(title: L("Mirror")) {
                OptionGroup {
                    VStack(alignment: .leading, spacing: 0) {
                        Button {
                            viewModel.setMirrorToolPickMode(.targets)
                        } label: {
                            OptionRow(L("To Mirror")) {
                                if state.bodies.isEmpty && state.sketchTarget == nil && state.planeTargets.isEmpty {
                                    Text(L("Select bodies"))
                                        .foregroundStyle(state.pickMode == .targets ? Color.accentColor : .secondary)
                                        .accessibilityIdentifier("MirrorTargetsEmpty")
                                } else if state.sketchTarget != nil {
                                    OptionCount(L("Sketch shapes"), identifier: "MirrorSketchTarget")
                                } else if let status = MirrorToolText.status(state: state), !status.isFailure {
                                    OptionCount(
                                        status.text,
                                        identifier: state.bodies.isEmpty ? "MirrorPlaneTarget" : "MirrorTargetsCount"
                                    )
                                } else {
                                    OptionCount(
                                        LCount(state.bodies.count, one: "\(state.bodies.count) body",
                                               other: "\(state.bodies.count) bodies"),
                                        identifier: "MirrorTargetsCount"
                                    )
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("MirrorTargetsRow")

                        if !state.bodies.isEmpty {
                            OptionChipList(
                                names: viewModel.mirrorToolBodyNames(state.bodies),
                                clear: L("Remove body"),
                                identifier: "MirrorTargetChip"
                            ) { index in
                                guard state.bodies.indices.contains(index) else { return }
                                viewModel.removeMirrorToolBody(state.bodies[index])
                            }
                        }

                        if !state.planeTargets.isEmpty {
                            OptionChipList(
                                names: viewModel.mirrorToolPlaneNames(state.planeTargets),
                                clear: L("Remove plane"),
                                identifier: "MirrorPlaneTargetChip"
                            ) { index in
                                guard state.planeTargets.indices.contains(index) else { return }
                                viewModel.removeMirrorToolPlaneTarget(state.planeTargets[index])
                            }
                        }
                    }

                    OptionRow(L("Mirror Plane")) {
                        HStack(spacing: 6) {
                            Menu {
                                Button {
                                    viewModel.setMirrorToolPickMode(.plane)
                                } label: {
                                    Label(L("Pick in viewport"), systemImage: "hand.tap")
                                }
                                Divider()
                                ForEach(Array(viewModel.mirrorPlaneOptions.enumerated()), id: \.offset) { _, option in
                                    Button(option.label) {
                                        viewModel.setMirrorToolPlane(
                                            option.plane,
                                            label: option.label,
                                            source: viewModel.mirrorPlaneSource(for: option.plane)
                                        )
                                    }
                                }
                            } label: {
                                OptionMenuLabel(
                                    title: state.mirrorPlaneLabel ?? L("Select plane"),
                                    symbol: ToolGlyphs.mirror
                                )
                            }
                            .accessibilityIdentifier("MirrorPlaneMenu")

                            if state.mirrorPlane != nil {
                                Button {
                                    viewModel.clearMirrorToolPlane()
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(L("Clear mirror plane"))
                                .accessibilityIdentifier("MirrorClearPlane")
                            }
                        }
                    }

                    OptionRow(L("Keep Original")) {
                        Toggle(L("Keep Original"), isOn: Binding(
                            get: { state.keepOriginal },
                            set: { viewModel.setMirrorToolKeepsOriginal($0) }
                        ))
                        .labelsHidden()
                        .accessibilityIdentifier("MirrorKeepOriginals")
                    }
                }
            }
        } else if let state = viewModel.mirrorStep {
            OptionGroup {
                OptionRow(L("Plane")) {
                    Menu {
                        ForEach(Array(viewModel.mirrorPlaneOptions.enumerated()), id: \.offset) { _, option in
                            Button(option.label) { viewModel.setMirrorStepPlane(option.plane) }
                        }
                    } label: {
                        OptionMenuLabel(title: viewModel.mirrorStepPlaneLabel, symbol: ToolGlyphs.mirror)
                    }
                    .accessibilityIdentifier("MirrorStepPlaneMenu")
                }
                OptionRow(L("Keep Originals")) {
                    Toggle(L("Keep Originals"), isOn: Binding(
                        get: { state.keepOriginal }, set: { viewModel.setMirrorStepKeepsOriginal($0) }))
                    .labelsHidden()
                    .accessibilityIdentifier("MirrorStepKeepOriginals")
                }
            }
        }
    }

    // MARK: Translate

    /// Interactive Translate tool: targets (bodies or a construction plane),
    /// start and end points, and Copy toggle.
    @ViewBuilder
    private var translateOptions: some View {
        if let state = viewModel.translateTool {
            OptionSection(title: L("Translate")) {
                OptionGroup {
                    if state.planeID != nil {
                        OptionRow(L("Bodies")) {
                            OptionCount(L("1 plane"), identifier: "TranslatePlaneTarget")
                        }
                    } else if state.isFaceTarget {
                        OptionRow(L("Face")) {
                            OptionCount(L("1 face"), identifier: "TranslateFaceTarget")
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 0) {
                            Button {
                                viewModel.setTranslateActiveSlot(.bodies)
                            } label: {
                                OptionRow(L("Bodies")) {
                                    if state.bodies.isEmpty {
                                        Text(L("Select bodies"))
                                            .foregroundStyle(state.active == .bodies ? Color.accentColor : .secondary)
                                            .accessibilityIdentifier("TranslateBodiesEmpty")
                                    } else {
                                        let count = state.bodies.count
                                        OptionCount(
                                            LCount(count, one: "\(count) body", other: "\(count) bodies"),
                                            identifier: "TranslateBodiesCount"
                                        )
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("TranslateBodiesRow")

                            if !state.bodies.isEmpty {
                                OptionChipList(
                                    names: viewModel.translateToolBodyNames(state.bodies),
                                    clear: L("Remove body"),
                                    identifier: "TranslateBodyChip"
                                ) { index in
                                    guard state.bodies.indices.contains(index) else { return }
                                    viewModel.removeTranslateBody(state.bodies[index])
                                }
                            }
                        }
                    }

                    if state.start == nil {
                        Button {
                            viewModel.setTranslateActiveSlot(.start)
                        } label: {
                            OptionRow(L("Start Point")) {
                                Text(L("Select point"))
                                    .foregroundStyle(state.active == .start ? Color.accentColor : .secondary)
                                    .accessibilityIdentifier("TranslateStartEmpty")
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    } else {
                        OptionRow(L("Start Point")) {
                            OptionChip(
                                text: L("1 point"),
                                clear: L("Clear start point"),
                                identifier: "TranslateStartChip"
                            ) {
                                viewModel.clearTranslatePoint(.start)
                            }
                        }
                    }

                    if state.end == nil {
                        Button {
                            viewModel.setTranslateActiveSlot(.end)
                        } label: {
                            OptionRow(L("End Point")) {
                                Text(L("Select point"))
                                    .foregroundStyle(state.active == .end ? Color.accentColor : .secondary)
                                    .accessibilityIdentifier("TranslateEndEmpty")
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    } else {
                        OptionRow(L("End Point")) {
                            OptionChip(
                                text: L("1 point"),
                                clear: L("Clear end point"),
                                identifier: "TranslateEndChip"
                            ) {
                                viewModel.clearTranslatePoint(.end)
                            }
                        }
                    }

                    if state.canCopy {
                        OptionRow(L("Copy")) {
                            Toggle(L("Copy"), isOn: Binding(
                                get: { state.copy },
                                set: { viewModel.setTranslateCopy($0) }
                            ))
                            .labelsHidden()
                            .accessibilityIdentifier("TranslateCopyToggle")
                        }
                    }
                }
            }
        }
    }

    // MARK: Pattern

    /// Pattern (plan §B5): Linear / Circular, axis, count, spacing or angle;
    /// instances preview live as ghosts in the viewport.
    @ViewBuilder
    private var patternOptions: some View {
        if let linear = viewModel.linearPattern {
            linearPatternOptions(linear)
        } else if let circular = viewModel.circularPattern {
            circularPatternOptions(circular)
        } else if let path = viewModel.pathPattern {
            pathPatternOptions(path)
        } else if let state = viewModel.patternState {
            let axisChoices: [EditorViewModel.PatternState.Axis] = {
                guard state.isSketchPattern else { return [.x, .y, .z] }
                // Sketch patterns are in-plane: X/Y only; circular needs no axis.
                return state.kind == .linear ? [.x, .y] : []
            }()
            VStack(alignment: .leading, spacing: 12) {
                OptionGroup {
                    if !viewModel.session.document.axes.isEmpty || !axisChoices.isEmpty {
                        OptionRow(L("Axis")) { patternAxisPicker(axisChoices) }
                    }
                    OptionRow(L("Count")) {
                        // `count` is an Int; the field speaks Double.
                        ExpressionValueField(
                            placeholder: L("Count"),
                            value: Binding(get: { Double(viewModel.patternState?.count ?? 3) },
                                           set: { viewModel.patternState?.count = PatternKit.quantity($0) }),
                            // A reopened step allows what its History field does.
                            kind: .plain, clamp: viewModel.bodyStepEdit == nil ? 1...64
                                : 1...Double(viewModel.openPatternStepMaxCount),
                            width: 90, identifier: "PatternCount")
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

    // MARK: Pattern – Along Path

    private func pathPatternOptions(_ state: PathPatternState) -> some View {
        let fillsBodies = state.pickMode == .bodies
        let fillsPath = state.pickMode == .path
        let fillsTargets = state.hasResult && state.pickMode == .targets && !state.sources.isEmpty
        return VStack(alignment: .leading, spacing: 12) {
            OptionGroup {
                VStack(alignment: .leading, spacing: 0) {
                    OptionRow(L("Bodies")) {
                        HStack(spacing: 8) {
                            if state.sources.isEmpty {
                                Text(L("None")).foregroundStyle(.secondary)
                                    .accessibilityIdentifier("PatternBodiesEmpty")
                            }
                            patternListFill(filling: fillsBodies, identifier: "PatternBodiesAdd") {
                                viewModel.setPathPatternPickMode(.bodies)
                            }
                        }
                    }
                    if !state.sources.isEmpty {
                        OptionChipList(names: state.sources.map(viewModel.pathPatternBodyName),
                                       clear: L("Remove body"), identifier: "PatternBodyChip") { index in
                            guard state.sources.indices.contains(index) else { return }
                            viewModel.pathPattern?.toggleSource(state.sources[index])
                            if let centre = viewModel.pathPatternSourcesCentre {
                                viewModel.pathPattern?.sourcesCenter = centre
                            }
                        }
                    }
                }
            }
            OptionGroup {
                VStack(alignment: .leading, spacing: 0) {
                    OptionRow(L("Path")) {
                        HStack(spacing: 8) {
                            if state.pathPieces.isEmpty {
                                Text(L("None")).foregroundStyle(.secondary)
                                    .accessibilityIdentifier("PathPatternPathEmpty")
                            }
                            if fillsPath {
                                Text(L("Tap curves")).font(.footnote).foregroundStyle(.secondary)
                            } else {
                                Button(L("Edit")) { viewModel.setPathPatternPickMode(.path) }
                                    .font(.footnote)
                                    .accessibilityIdentifier("PathPatternEditPath")
                            }
                            if !state.pathPieces.isEmpty {
                                Button(L("Clear")) { viewModel.clearPathPatternPath() }
                                    .font(.footnote)
                                    .accessibilityIdentifier("PathPatternClearPath")
                            }
                        }
                    }
                    if !state.pathPieces.isEmpty {
                        OptionChipList(names: state.pathPieces.map(\.label),
                                       clear: L("Remove segment"), identifier: "PathPatternSegmentChip") { index in
                            viewModel.removePathPatternPiece(at: index)
                        }
                    }
                    if state.pathInvalid {
                        Text(PathPatternText.invalidPathMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .padding(.horizontal, 12)
                            .padding(.bottom, 8)
                            .accessibilityIdentifier("PathPatternInvalidNotice")
                    }
                }
            }
            OptionResultSection(selected: Self.resultChoice(state.op),
                                choices: [.newBody, .union, .subtract, .intersect],
                                identifierPrefix: "PatternResult") { choice in
                viewModel.setPathPatternResult(Self.resultOp(choice))
            }
            if state.hasResult {
                OptionGroup {
                    VStack(alignment: .leading, spacing: 0) {
                        OptionRow(Self.targetsTitle(state.op)) {
                            HStack(spacing: 8) {
                                if state.targets.isEmpty {
                                    Text(L("None")).foregroundStyle(.secondary)
                                        .accessibilityIdentifier("PatternTargetsEmpty")
                                }
                                patternListFill(filling: fillsTargets, identifier: "PatternTargetsAdd") {
                                    viewModel.setPathPatternPickMode(.targets)
                                }
                            }
                        }
                        if !state.targets.isEmpty {
                            OptionChipList(names: state.targets.map(viewModel.pathPatternBodyName),
                                           clear: L("Remove body"), identifier: "PatternTargetChip") { index in
                                guard state.targets.indices.contains(index) else { return }
                                viewModel.removePathPatternTarget(state.targets[index])
                            }
                        }
                    }
                }
            }
            OptionGroup {
                OptionRow(L("Quantity")) {
                    OptionStepper(prefix: "PathPatternQuantity", decrease: L("Decrease quantity"),
                                  increase: L("Increase quantity"),
                                  step: { viewModel.stepPathPatternCount(up: $0) }) {
                        ExpressionValueField(placeholder: L("Quantity"), value: Binding(
                            get: { Double(viewModel.pathPattern?.count ?? 1) },
                            set: { viewModel.setPathPatternCount(PatternKit.quantity($0)) }),
                                             kind: .plain, clamp: 1...Double(state.maxQuantity), width: 60,
                                             identifier: "PathPatternQuantity")
                    }
                }
                OptionPickerRow(L("Distance Type"), "PathPatternDistanceType", selection: Binding(
                    get: { viewModel.pathPattern?.distanceType ?? .spacing },
                    set: { viewModel.setPathPatternDistanceType($0) }),
                                choices: [.total, .spacing], name: Self.distanceTypeName)
                if state.distanceType == .spacing {
                    OptionRow(L("Distance")) {
                        OptionStepper(prefix: "PathPatternDistance", decrease: L("Decrease distance"),
                                      increase: L("Increase distance"),
                                      step: { viewModel.stepPathPatternSpacing(up: $0) }) {
                            ExpressionValueField(placeholder: unit.symbol, value: Binding(
                                get: { viewModel.pathPattern?.spacing ?? 0 },
                                set: { viewModel.setPathPatternSpacing($0) }),
                                                 clamp: 0...1_000_000, width: 80,
                                                 identifier: "PathPatternDistance")
                        }
                    }
                }
                OptionPickerRow(L("Orientation"), "PathPatternOrientation", selection: Binding(
                    get: { viewModel.pathPattern?.rotateInstances ?? false },
                    set: { viewModel.setPathPatternRotateInstances($0) }),
                                choices: [false, true], name: { $0 ? L("Follow Path") : L("Uniform") })
                OptionRow(L("Reverse Direction")) {
                    Toggle(L("Reverse Direction"), isOn: Binding(
                        get: { viewModel.pathPattern?.reverseDirection ?? false },
                        set: { viewModel.setPathPatternReverseDirection($0) }))
                    .labelsHidden()
                    .accessibilityIdentifier("PathPatternReverseDirection")
                }
            }
        }
        .disabled(viewModel.isComputingLinearPattern)
    }

    // MARK: Pattern – Circular

    private func circularPatternOptions(_ state: CircularPatternState) -> some View {
        let fillsTargets = state.hasResult && state.pickingTargets && !state.sources.isEmpty
        return VStack(alignment: .leading, spacing: 12) {
            OptionGroup {
                VStack(alignment: .leading, spacing: 0) {
                    OptionRow(L("Bodies")) {
                        HStack(spacing: 8) {
                            if state.sources.isEmpty {
                                Text(L("None")).foregroundStyle(.secondary)
                                    .accessibilityIdentifier("PatternBodiesEmpty")
                            }
                            if state.hasResult {
                                patternListFill(filling: !fillsTargets, identifier: "PatternBodiesAdd") {
                                    viewModel.setCircularPatternPickingTargets(false)
                                }
                            }
                        }
                    }
                    if !state.sources.isEmpty {
                        OptionChipList(names: state.sources.map(viewModel.circularPatternBodyName),
                                       clear: L("Remove body"), identifier: "PatternBodyChip") { index in
                            guard state.sources.indices.contains(index) else { return }
                            viewModel.circularPattern?.toggleSource(state.sources[index])
                        }
                    }
                }
            }
            OptionResultSection(selected: Self.resultChoice(state.op),
                                choices: [.newBody, .union, .subtract, .intersect],
                                identifierPrefix: "PatternResult") { choice in
                viewModel.setCircularPatternResult(Self.resultOp(choice))
            }
            if state.hasResult {
                OptionGroup {
                    VStack(alignment: .leading, spacing: 0) {
                        OptionRow(Self.targetsTitle(state.op)) {
                            HStack(spacing: 8) {
                                if state.targets.isEmpty {
                                    Text(L("None")).foregroundStyle(.secondary)
                                        .accessibilityIdentifier("PatternTargetsEmpty")
                                }
                                patternListFill(filling: fillsTargets, identifier: "PatternTargetsAdd") {
                                    viewModel.setCircularPatternPickingTargets(true)
                                }
                            }
                        }
                        if !state.targets.isEmpty {
                            OptionChipList(names: state.targets.map(viewModel.circularPatternBodyName),
                                           clear: L("Remove body"), identifier: "PatternTargetChip") { index in
                                guard state.targets.indices.contains(index) else { return }
                                viewModel.removeCircularPatternTarget(state.targets[index])
                            }
                        }
                    }
                }
            }
            OptionGroup {
                OptionRow(L("Center")) {
                    HStack(spacing: 8) {
                        if state.pickingCenter {
                            Button(L("Done")) { viewModel.setCircularPatternPickingCenter(false) }
                                .font(.footnote)
                                .accessibilityIdentifier("CircularPatternPickCenterDone")
                        } else {
                            Button(L("Pick")) { viewModel.setCircularPatternPickingCenter(true) }
                                .font(.footnote)
                                .accessibilityIdentifier("CircularPatternPickCenter")
                        }
                        Button(L("Reset")) { viewModel.resetCircularPatternCenter() }
                            .font(.footnote)
                            .accessibilityIdentifier("CircularPatternResetCenter")
                    }
                }
                OptionRow(L("Axis")) { circularAxisMenu(state) }
                OptionPickerRow(L("Angle Type"), "CircularPatternAngleType", selection: Binding(
                    get: { viewModel.circularPattern?.angleType ?? .total },
                    set: { viewModel.setCircularPatternAngleType($0) }),
                                choices: [.total, .spacing], name: Self.distanceTypeName)
                OptionRow(L("Angle")) {
                    OptionStepper(prefix: "CircularPatternAngle", decrease: L("Decrease angle"),
                                  increase: L("Increase angle"),
                                  step: { viewModel.stepCircularPatternAngle(up: $0) }) {
                        ExpressionValueField(placeholder: "°", value: Binding(
                            get: { viewModel.circularPattern?.angleDegrees ?? 0 },
                            set: { viewModel.setCircularPatternAngle(max(-360, min(360, $0))) }),
                                             kind: .plain, clamp: -360...360, width: 72,
                                             identifier: "CircularPatternAngle")
                    }
                }
                OptionPickerRow(L("Orientation"), "CircularPatternOrientation", selection: Binding(
                    get: { viewModel.circularPattern?.rotateInstances ?? true },
                    set: { viewModel.setCircularPatternRotateInstances($0) }),
                                choices: [true, false], name: { $0 ? L("Rotated") : L("Uniform") })
                OptionRow(L("Quantity")) {
                    OptionStepper(prefix: "CircularPatternQuantity", decrease: L("Decrease quantity"),
                                  increase: L("Increase quantity"),
                                  step: { viewModel.stepCircularPatternCount(up: $0) }) {
                        ExpressionValueField(placeholder: L("Quantity"), value: Binding(
                            get: { Double(viewModel.circularPattern?.count ?? 1) },
                            set: { viewModel.setCircularPatternCount(PatternKit.quantity($0)) }),
                                             kind: .plain, clamp: 1...Double(state.maxQuantity), width: 60,
                                             identifier: "CircularPatternQuantity")
                    }
                }
            }
        }
        .disabled(viewModel.isComputingLinearPattern)
    }

    private func circularAxisMenu(_ state: CircularPatternState) -> some View {
        let names = ["X", "Y", "Z"]
        let world = CircularPatternState.matchingWorldAxis(state.axis)
        let title: String = {
            if let id = state.constructionAxisID,
               let axis = viewModel.session.document.axes.first(where: { $0.id == id }) { return axis.name }
            if let world { return names[world] }
            return L("Recorded")
        }()
        return Menu {
            ForEach(0..<3, id: \.self) { k in
                Button(names[k]) { viewModel.setCircularPatternWorldAxis(k) }
            }
            ForEach(viewModel.session.document.axes) { axis in
                Button(axis.name) { viewModel.setCircularPatternConstructionAxis(axis.id) }
            }
        } label: {
            OptionMenuLabel(title: title, symbol: "line.diagonal.arrow")
        }
        .accessibilityIdentifier("CircularPatternAxisMenu")
    }

    // MARK: Pattern – Linear

    /// The sources as removable chips, then one section per direction.
    private func linearPatternOptions(_ state: LinearPatternState) -> some View {
        let fillsTargets = state.hasResult && state.pickingTargets && !state.sources.isEmpty
        return VStack(alignment: .leading, spacing: 12) {
            OptionGroup {
                VStack(alignment: .leading, spacing: 0) {
                    OptionRow(L("Bodies")) {
                        HStack(spacing: 8) {
                            if state.sources.isEmpty {
                                Text(L("None")).foregroundStyle(.secondary)
                                    .accessibilityIdentifier("PatternBodiesEmpty")
                            }
                            if state.hasResult {
                                patternListFill(filling: !fillsTargets, identifier: "PatternBodiesAdd") {
                                    viewModel.setLinearPatternPickingTargets(false)
                                }
                            }
                        }
                    }
                    if !state.sources.isEmpty {
                        OptionChipList(names: state.sources.map(viewModel.linearPatternBodyName),
                                       clear: L("Remove body"), identifier: "PatternBodyChip") { index in
                            guard state.sources.indices.contains(index) else { return }
                            viewModel.linearPattern?.toggleSource(state.sources[index])
                        }
                    }
                }
            }
            OptionResultSection(selected: Self.resultChoice(state.op),
                                choices: [.newBody, .union, .subtract, .intersect],
                                identifierPrefix: "PatternResult") { choice in
                viewModel.setLinearPatternResult(Self.resultOp(choice))
            }
            if state.hasResult {
                OptionGroup {
                    VStack(alignment: .leading, spacing: 0) {
                        OptionRow(Self.targetsTitle(state.op)) {
                            HStack(spacing: 8) {
                                if state.targets.isEmpty {
                                    Text(L("None")).foregroundStyle(.secondary)
                                        .accessibilityIdentifier("PatternTargetsEmpty")
                                }
                                patternListFill(filling: fillsTargets, identifier: "PatternTargetsAdd") {
                                    viewModel.setLinearPatternPickingTargets(true)
                                }
                            }
                        }
                        if !state.targets.isEmpty {
                            OptionChipList(names: state.targets.map(viewModel.linearPatternBodyName),
                                           clear: L("Remove body"), identifier: "PatternTargetChip") { index in
                                guard state.targets.indices.contains(index) else { return }
                                viewModel.removeLinearPatternTarget(state.targets[index])
                            }
                        }
                    }
                }
            }
            ForEach(0..<3, id: \.self) { i in
                OptionSection(title: L("Direction \(i + 1)")) {
                    OptionGroup { linearDirectionRows(i, state) }
                }
            }
        }
        .disabled(viewModel.isComputingLinearPattern)
    }

    /// The list a tap fills says so; the other offers to be the one.
    @ViewBuilder
    private func patternListFill(filling: Bool, identifier: String, add: @escaping () -> Void) -> some View {
        if filling {
            Text(L("Tap a body")).font(.footnote).foregroundStyle(.secondary)
        } else {
            Button(L("Add"), action: add)
                .font(.footnote)
                .accessibilityIdentifier(identifier)
        }
    }

    nonisolated static func targetsTitle(_ op: BooleanIntent.Op) -> String {
        switch op {
        case .newBody, .union: L("Join With")
        case .subtract: L("Cut From")
        case .intersect: L("Intersect With")
        }
    }

    nonisolated static func resultChoice(_ op: BooleanIntent.Op) -> BooleanOverride {
        switch op {
        case .newBody: .newBody
        case .union: .union
        case .subtract: .subtract
        case .intersect: .intersect
        }
    }

    nonisolated static func resultOp(_ choice: BooleanOverride) -> BooleanIntent.Op {
        switch choice {
        case .auto, .newBody: .newBody
        case .union: .union
        case .subtract: .subtract
        case .intersect: .intersect
        }
    }

    @ViewBuilder
    private func linearDirectionRows(_ i: Int, _ state: LinearPatternState) -> some View {
        let direction = state.directions[i]
        if !viewModel.session.document.axes.isEmpty || !state.hasDefaultAxes {
            OptionRow(L("Axis")) { linearAxisMenu(i, direction) }
        }
        OptionPickerRow(L("Distance Type"), "PatternDistanceType\(i + 1)", selection: Binding(
            get: { viewModel.linearPattern?.directions[i].distanceType ?? .spacing },
            set: { viewModel.setLinearPatternDistanceType(i, $0) }),
                        choices: [.spacing, .total], name: Self.distanceTypeName)
        OptionRow(L("Distance")) {
            OptionStepper(prefix: "PatternDistance\(i + 1)", decrease: L("Decrease distance"),
                          increase: L("Increase distance"),
                          step: { viewModel.stepLinearPatternDistance(i, up: $0) }) {
                ExpressionValueField(placeholder: unit.symbol, value: Binding(
                    get: { viewModel.linearPattern?.directions[i].distance ?? 0 },
                    set: { viewModel.setLinearPatternDistance(i, $0) }),
                                     clamp: nil, width: 80, identifier: "PatternDistance\(i + 1)")
            }
        }
        OptionRow(L("Quantity")) {
            OptionStepper(prefix: "PatternQuantity\(i + 1)", decrease: L("Decrease quantity"),
                          increase: L("Increase quantity"),
                          step: { viewModel.stepLinearPatternCount(i, up: $0) }) {
                ExpressionValueField(placeholder: L("Quantity"), value: Binding(
                    get: { Double(viewModel.linearPattern?.directions[i].count ?? 1) },
                    set: { viewModel.setLinearPatternCount(i, PatternKit.quantity($0)) }),
                                     kind: .plain, clamp: 1...Double(state.maxQuantity(i)), width: 60,
                                     identifier: "PatternQuantity\(i + 1)")
            }
        }
    }

    nonisolated static func distanceTypeName(_ type: PatternDirection.DistanceType) -> String {
        type == .spacing ? L("Spacing") : L("Total")
    }

    /// X, Y, Z and any construction axes; a recorded line shows as such.
    private func linearAxisMenu(_ i: Int, _ direction: LinearPatternState.Direction) -> some View {
        let names = ["X", "Y", "Z"]
        let world = LinearPatternState.worldAxes.firstIndex { simd_distance($0, direction.axis) < 1e-9 }
        let title: String = {
            if let id = direction.constructionAxisID,
               let axis = viewModel.session.document.axes.first(where: { $0.id == id }) { return axis.name }
            if let world { return names[world] }
            return L("Recorded")
        }()
        return Menu {
            ForEach(0..<3, id: \.self) { k in
                Button(names[k]) { viewModel.setLinearPatternAxis(i, world: LinearPatternState.worldAxes[k]) }
            }
            ForEach(viewModel.session.document.axes) { axis in
                Button(axis.name) { viewModel.setLinearPatternAxis(i, construction: axis.id) }
            }
        } label: {
            OptionMenuLabel(title: title, symbol: "line.diagonal.arrow")
        }
        .accessibilityIdentifier("PatternAxisMenu\(i + 1)")
    }

    /// World axes, plus any construction axes in a menu (a segmented control
    /// carrying named axes would blow the width apart, gotcha 11).
    @ViewBuilder
    private func patternAxisPicker(_ axisChoices: [EditorViewModel.PatternState.Axis]) -> some View {
        let constructionAxes = viewModel.session.document.axes
        let recorded = viewModel.patternState?.recordedAxis != nil
        if !constructionAxes.isEmpty || recorded {
            Menu {
                Picker("Axis", selection: axisSelection) {
                    if recorded {
                        Text(L("Recorded")).tag(PatternAxisChoice.recorded)
                    }
                    ForEach(axisChoices, id: \.self) { axis in
                        Text(axis.rawValue).tag(PatternAxisChoice.world(axis))
                    }
                    ForEach(constructionAxes) { axis in
                        Text(axis.name).tag(PatternAxisChoice.construction(axis.id))
                    }
                }
            } label: {
                OptionMenuLabel(title: currentAxisLabel(), symbol: "line.diagonal.arrow")
            }
            .accessibilityIdentifier("PatternAxisMenu")
        } else {
            Picker("Axis", selection: Binding(
                get: { viewModel.patternState?.axis ?? .x },
                set: {
                    viewModel.patternState?.axis = $0
                    viewModel.patternState?.recordedAxis = nil
                }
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
        /// A reopened step's own line, kept until another is picked.
        case recorded
    }

    private var axisSelection: Binding<PatternAxisChoice> {
        Binding(
            get: {
                if let id = viewModel.patternState?.constructionAxisID { return .construction(id) }
                if viewModel.patternState?.recordedAxis != nil { return .recorded }
                return .world(viewModel.patternState?.axis ?? .x)
            },
            set: { choice in
                switch choice {
                case .world(let axis):
                    viewModel.patternState?.axis = axis
                    viewModel.patternState?.constructionAxisID = nil
                    viewModel.patternState?.recordedAxis = nil
                case .construction(let id):
                    viewModel.patternState?.constructionAxisID = id
                    viewModel.patternState?.recordedAxis = nil
                case .recorded:
                    break
                }
            }
        )
    }

    private func currentAxisLabel() -> String {
        if let id = viewModel.patternState?.constructionAxisID,
           let axis = viewModel.session.document.axes.first(where: { $0.id == id }) {
            return axis.name
        }
        if viewModel.patternState?.recordedAxis != nil { return L("Recorded") }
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
