//
//  HistoryRowFields.swift
//  modlr3d
//
//  The settings of a History step a tap does not open in a tool
//  (`FeatureRow.opensInTool` is false): its scalars, options and pattern
//  count / spacing / angle, shown in the selected row above its buttons so
//  no setting is out of reach. Return, or the number pad's commit key,
//  applies a typed value.
//

import SwiftUI

struct HistoryRowFields: View {
    let row: EditorViewModel.FeatureRow
    let onEditScalar: (EditorViewModel.FeatureScalarKey, Double) -> Void
    let onSetOptionToggle: (EditorViewModel.FeatureOptionKey, Bool) -> Void
    let onSetOptionChoice: (EditorViewModel.FeatureOptionKey, String) -> Void
    let onEditPatternCount: (Int) -> Void
    let onEditPatternSpacing: (Double) -> Void
    let onEditPatternAngle: (Double) -> Void

    @State private var scalarTexts: [EditorViewModel.FeatureScalarKey: String] = [:]
    @State private var countText = ""
    @State private var spacingText = ""
    @State private var angleText = ""
    /// Which scalar's number pad is open, if any (the scalars are a ForEach,
    /// so a single flag would open every pad at once).
    @State private var padScalarKey: EditorViewModel.FeatureScalarKey?
    @State private var padCount = false
    @State private var padAngle = false
    @State private var padSpacing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !row.scalars.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(row.scalars) { scalar in
                        // The primary field keeps the identifier the History
                        // UI tests address; secondary scalars are keyed.
                        let primary = scalar.key == .primary
                        HStack(spacing: 4) {
                            Text(scalar.label)
                                .font(.caption2)
                                .foregroundStyle(.barLabel)
                            TextField("", text: scalarBinding(scalar.key))
                                .textFieldStyle(.plain)
                                .keyboardType(.numbersAndPunctuation)
                                .autocorrectionDisabled()
                                .submitLabel(.done)
                                .frame(width: 64)
                                .multilineTextAlignment(.trailing)
                                .onSubmit { commitScalar(scalar.key) }
                                .accessibilityIdentifier(
                                    primary ? "HistoryDistanceField"
                                            : "HistoryScalarField-\(scalar.key.rawValue)-\(row.name)")
                                .allowsHitTesting(false)
                                .contentShape(Rectangle())
                                .onTapGesture { padScalarKey = scalar.key }
                                .numericKeypad(
                                    isPresented: Binding(
                                        get: { padScalarKey == scalar.key },
                                        set: { if !$0 { padScalarKey = nil } }),
                                    text: scalarBinding(scalar.key),
                                    onCommit: {
                                        padScalarKey = nil
                                        commitScalar(scalar.key)
                                    })
                            Text(scalar.unit)
                                .font(.caption2)
                                .foregroundStyle(.barLabel)
                        }
                    }
                }
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                // Editing a rolled-back node is a silent no-op; block the fields.
                .disabled(row.isRolledBack)
            }

            if !row.options.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(row.options) { option in
                        switch option.value {
                        case let .toggle(isOn):
                            // A Button-backed checkbox, not `.switch`: the
                            // row's whole-area tap gesture (select) beats a
                            // UISwitch, but Buttons win — as the eye/trash do.
                            Toggle(option.label, isOn: Binding(
                                get: { isOn },
                                set: { onSetOptionToggle(option.key, $0) }))
                            .toggleStyle(HistoryCheckboxToggleStyle())
                            .accessibilityIdentifier("HistoryOption-\(option.key.rawValue)-\(row.name)")
                            .accessibilityValue(isOn ? "on" : "off")
                        case let .choice(selected, choices):
                            // The label over its menu when they don't fit side
                            // by side, never hyphenated.
                            WrappingRow {
                                Text(option.label)
                                    .font(.caption2)
                                    .foregroundStyle(.barLabel)
                                    .fixedSize()
                                Picker(option.label, selection: Binding(
                                    get: { selected },
                                    set: { onSetOptionChoice(option.key, $0) })) {
                                    ForEach(choices, id: \.self) { Text($0).tag($0) }
                                }
                                .pickerStyle(.menu)
                                .labelsHidden()
                                .fixedSize() // one line: "Subtract", never "Sub-/tract"
                                .accessibilityIdentifier("HistoryOption-\(option.key.rawValue)-\(row.name)")
                            }
                        }
                    }
                }
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                .disabled(row.isRolledBack)
            }

            if row.isPattern {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        Text("Count")
                            .font(.caption2)
                            .foregroundStyle(.barLabel)
                        TextField("", text: $countText)
                            .textFieldStyle(.plain)
                            .keyboardType(.numberPad)
                            .autocorrectionDisabled()
                            .submitLabel(.done)
                            .frame(width: 44)
                            .multilineTextAlignment(.trailing)
                            .onSubmit(commitCount)
                            .accessibilityIdentifier("PatternCountField-\(row.name)")
                            .allowsHitTesting(false)
                            .contentShape(Rectangle())
                            .onTapGesture { padCount = true }
                            .numericKeypad(
                                isPresented: $padCount,
                                text: $countText,
                                onCommit: {
                                    padCount = false
                                    commitCount()
                                })
                        Stepper(
                            "",
                            value: Binding(
                                get: { Int(countText) ?? row.patternCount ?? 1 },
                                set: { countText = String($0); onEditPatternCount($0) }
                            ),
                            in: 1...999
                        )
                        .labelsHidden()
                        .accessibilityIdentifier("PatternCountStepper-\(row.name)")
                    }

                    if row.patternIsCircular == true {
                        HStack(spacing: 4) {
                            Text("Angle")
                                .font(.caption2)
                                .foregroundStyle(.barLabel)
                            TextField("", text: $angleText)
                                .textFieldStyle(.plain)
                                .keyboardType(.numbersAndPunctuation)
                                .autocorrectionDisabled()
                                .submitLabel(.done)
                                .frame(width: 60)
                                .multilineTextAlignment(.trailing)
                                .onSubmit(commitAngle)
                                .accessibilityIdentifier("PatternAngleField-\(row.name)")
                                .allowsHitTesting(false)
                                .contentShape(Rectangle())
                                .onTapGesture { padAngle = true }
                                .numericKeypad(
                                    isPresented: $padAngle,
                                    text: $angleText,
                                    onCommit: {
                                        padAngle = false
                                        commitAngle()
                                    })
                            Text("°")
                                .font(.caption2)
                                .foregroundStyle(.barLabel)
                        }
                    } else {
                        HStack(spacing: 4) {
                            Text("Spacing")
                                .font(.caption2)
                                .foregroundStyle(.barLabel)
                            TextField("", text: $spacingText)
                                .textFieldStyle(.plain)
                                .keyboardType(.numbersAndPunctuation)
                                .autocorrectionDisabled()
                                .submitLabel(.done)
                                .frame(width: 60)
                                .multilineTextAlignment(.trailing)
                                .onSubmit(commitSpacing)
                                .accessibilityIdentifier("PatternSpacingField-\(row.name)")
                                .allowsHitTesting(false)
                                .contentShape(Rectangle())
                                .onTapGesture { padSpacing = true }
                                .numericKeypad(
                                    isPresented: $padSpacing,
                                    text: $spacingText,
                                    onCommit: {
                                        padSpacing = false
                                        commitSpacing()
                                    })
                            Text("mm")
                                .font(.caption2)
                                .foregroundStyle(.barLabel)
                        }
                    }
                }
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                // Editing a rolled-back node is a silent no-op; block the fields.
                .disabled(row.isRolledBack)
            }
        }
        .onAppear {
            seedScalarText()
            seedPatternText()
        }
        .onChange(of: row.scalars) { _, _ in seedScalarText() }
        .onChange(of: row.patternCount) { _, updated in
            countText = updated.map { String($0) } ?? ""
        }
        .onChange(of: row.patternSpacing) { _, updated in
            spacingText = updated.map(Self.fmt) ?? ""
        }
        .onChange(of: row.patternAngleDegrees) { _, updated in
            angleText = updated.map(Self.fmt) ?? ""
        }
    }

    private func seedPatternText() {
        countText = row.patternCount.map { String($0) } ?? ""
        spacingText = row.patternSpacing.map(Self.fmt) ?? ""
        angleText = row.patternAngleDegrees.map(Self.fmt) ?? ""
    }

    private func seedScalarText() {
        var texts: [EditorViewModel.FeatureScalarKey: String] = [:]
        for scalar in row.scalars { texts[scalar.key] = Self.fmt(scalar.value) }
        scalarTexts = texts
    }

    private func scalarBinding(_ key: EditorViewModel.FeatureScalarKey) -> Binding<String> {
        Binding(
            get: { scalarTexts[key] ?? "" },
            set: { scalarTexts[key] = $0 }
        )
    }

    private func commitScalar(_ key: EditorViewModel.FeatureScalarKey) {
        // Accept plain numbers and simple arithmetic ("25.4/2").
        guard let value = ExpressionEvaluator.evaluate(scalarTexts[key] ?? "") else { return }
        onEditScalar(key, value)
    }

    private func commitCount() {
        // Accept plain integers and simple arithmetic; round to nearest int.
        guard let value = ExpressionEvaluator.evaluate(countText) else { return }
        onEditPatternCount(Int(value.rounded()))
    }

    private func commitSpacing() {
        guard let value = ExpressionEvaluator.evaluate(spacingText) else { return }
        onEditPatternSpacing(value)
    }

    private func commitAngle() {
        guard let value = ExpressionEvaluator.evaluate(angleText) else { return }
        onEditPatternAngle(value)
    }

    private nonisolated static func fmt(_ v: Double) -> String {
        String(format: "%g", (v * 1000).rounded() / 1000)
    }
}

/// A checkbox drawn as a plain Button, compact enough for a History row.
private struct HistoryCheckboxToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            HStack(spacing: 6) {
                configuration.label
                    .font(.caption2)
                    .foregroundStyle(.barLabel)
                Spacer(minLength: 4)
                Image(systemName: configuration.isOn ? "checkmark.square.fill" : "square")
                    .font(.system(size: 15))
                    .foregroundStyle(configuration.isOn ? Color.accentColor : Color.barLabel)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Its two views side by side, or stacked when the row is too narrow. A
/// layout, so the menu in it exists once.
private struct WrappingRow: Layout {
    private let spacing: CGFloat = 4

    private func stacks(_ sizes: [CGSize], width: CGFloat?) -> Bool {
        guard let width else { return false }
        return sizes.reduce(0) { $0 + $1.width } + spacing * CGFloat(max(sizes.count - 1, 0)) > width
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        if stacks(sizes, width: proposal.width) {
            return CGSize(width: sizes.map(\.width).max() ?? 0, height: sizes.reduce(0) { $0 + $1.height })
        }
        return CGSize(width: sizes.reduce(0) { $0 + $1.width } + spacing * CGFloat(max(sizes.count - 1, 0)),
                      height: sizes.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let stacked = stacks(sizes, width: proposal.width)
        var x = bounds.minX, y = bounds.minY
        for (view, size) in zip(subviews, sizes) {
            view.place(at: CGPoint(x: x, y: stacked ? y : bounds.midY - size.height / 2), proposal: .unspecified)
            if stacked { y += size.height } else { x += size.width + spacing }
        }
    }
}
