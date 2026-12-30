//
//  GridSizeButton.swift
//  modlr3d
//
//  The grid size, always on screen beside the viewport: tool drags — extrude, fillet, chamfer, section, move — snap in
//  steps of exactly this size, so the person has to be able to read it at a
//  glance. Its menu picks the length unit and locks the grid (View ▸ Grid ▸
//  Lock Grid Size, which used to be the only way in).
//

import SwiftUI

struct GridSizeButton: View {
    @Bindable var viewModel: EditorViewModel
    @Bindable private var settings = AppSettings.shared
    var isPresented = false
    var onToggle: () -> Void = {}

    var body: some View {
        // The size follows the zoom: re-read on every camera move.
        let _ = viewModel.cameraEpoch
        let spacing = viewModel.gridSpacingMM
        let locked = viewModel.lockedGridSpacing != nil
        Button(action: onToggle) {
            HStack(spacing: 5) {
                Image(systemName: locked ? "lock.fill" : "grid")
                    .font(.footnote)
                Text(Self.label(spacing, unit: settings.unit))
                    .font(.footnote.weight(.semibold))
                    .monospacedDigit()
            }
            .foregroundStyle(isPresented || locked ? Color.blue : Color.primary)
            // As tall as the editor's other corner chips (44pt), so the
            // History and Items chips above them line up.
            .padding(.horizontal, 14)
            .frame(height: 44)
            .chromeChip(selected: isPresented)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Grid size")
        .accessibilityValue(Self.label(spacing, unit: settings.unit) + (locked ? ", locked" : ""))
        .accessibilityAddTraits(isPresented ? .isSelected : [])
        .accessibilityIdentifier("GridSizeButton")
    }

    /// "5 mm", "0.5 cm", "1\"" — the grid size in the person's unit. An
    /// imperial grid counts in inches, so feet show inches until a whole
    /// ten-foot step reads better as feet.
    static func label(_ spacingMM: Double, unit: DisplayUnit) -> String {
        if unit == .feet, spacingMM < 304.8 * 10 {
            return DisplayUnit.inches.compactLengthString(fromMM: spacingMM)
        }
        return unit.compactLengthString(fromMM: spacingMM)
    }

    static func unitName(_ unit: DisplayUnit) -> String {
        switch unit {
        case .millimeters: return L("Millimeter")
        case .centimeters: return L("Centimeter")
        case .meters: return L("Meter")
        case .inches: return L("Inch")
        case .feet: return L("Foot")
        }
    }

    /// Round sizes around the current one (two finer, two coarser), mm.
    static func nearbySizes(_ spacingMM: Double, imperial: Bool) -> [Double] {
        let base = GridScale.baseMM(imperial: imperial)
        let current = spacingMM / base
        // The 1-5 series, walked from a decade below the smallest we need.
        var series: [Double] = []
        let first = Int(floor(log10(max(current, 1e-12)))) - 2
        for exponent in first...(first + 5) {
            let decade = pow(10, Double(exponent))
            for m in [1.0, 5.0] {
                let v = m * decade
                if v >= GridScale.minimumSteps * (1 - 1e-9), v <= GridScale.maximumSteps * (1 + 1e-9) {
                    series.append(v)
                }
            }
        }
        let index = series.firstIndex { abs($0 - current) / current < 1e-6 }
            ?? series.lastIndex { $0 <= current } ?? 0
        let lo = max(0, index - 2), hi = min(series.count - 1, index + 2)
        return series[lo...hi].map { $0 * base }
    }
}

/// Floating settings panel opened from `GridSizeButton`, styled like the
/// View & Appearance panel (`EditorView.viewPanel`).
struct GridSettingsPanel: View {
    @Bindable var viewModel: EditorViewModel
    @Bindable private var settings = AppSettings.shared

    var body: some View {
        let _ = viewModel.cameraEpoch
        let spacing = viewModel.gridSpacingMM
        let locked = viewModel.lockedGridSpacing != nil
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                panelHeader("Units")
                    .padding(.leading, 12)
                HStack {
                    Text("Units")
                        .lineLimit(1)
                    Spacer(minLength: 12)
                    Picker("Units", selection: $settings.unit) {
                        ForEach(DisplayUnit.allCases, id: \.self) { unit in
                            Text(GridSizeButton.unitName(unit)).tag(unit)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .tint(.primary)
                    .fixedSize()
                    .accessibilityIdentifier("GridUnitPicker")
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .background(Color(uiColor: .secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 20))
            }

            VStack(alignment: .leading, spacing: 6) {
                panelHeader("Grid")
                    .padding(.leading, 12)
                VStack(spacing: 0) {
                    HStack {
                        Text("Position")
                            .lineLimit(1)
                        Spacer(minLength: 12)
                        Picker("Position", selection: Binding(
                            get: { viewModel.gridPosition },
                            set: { viewModel.gridPosition = $0 }
                        )) {
                            ForEach(EditorViewModel.GridPosition.allCases, id: \.self) { position in
                                Text(position.title).tag(position)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .tint(.primary)
                        .fixedSize()
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)

                    Divider()
                        .padding(.leading, 16)

                    Toggle(L("Lock Grid Size (\(GridSizeButton.label(spacing, unit: settings.unit)))"),
                           isOn: Binding(
                               get: { locked },
                               set: { $0 ? viewModel.lockGridSize(spacing) : viewModel.unlockGridSize() }
                           ))
                    .tint(.green)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("GridLockToggle")

                    Divider()
                        .padding(.leading, 16)

                    Menu {
                        ForEach(GridSizeButton.nearbySizes(spacing, imperial: settings.unit.isImperial), id: \.self) { size in
                            Button {
                                viewModel.lockGridSize(size)
                            } label: {
                                if locked && abs(size - spacing) < 1e-9 {
                                    Label(GridSizeButton.label(size, unit: settings.unit), systemImage: "checkmark")
                                } else {
                                    Text(GridSizeButton.label(size, unit: settings.unit))
                                }
                            }
                        }
                    } label: {
                        HStack {
                            Text("Lock At")
                            Spacer()
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .tint(.primary)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("GridLockAtMenu")
                }
                .background(Color(uiColor: .secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 20))
            }
        }
        .padding(16)
        .font(EditorView.panelFont)
        .frame(width: 300)
    }

    private func panelHeader(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(EditorView.panelFont.weight(.semibold))
            .foregroundStyle(.secondary)
            .textCase(nil)
    }
}
