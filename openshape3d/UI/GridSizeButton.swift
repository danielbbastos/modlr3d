//
//  GridSizeButton.swift
//  openshape3d
//
//  The grid size, always on screen beside the viewport (the reference app shows it the
//  same way): tool drags — extrude, fillet, chamfer, section, move — snap in
//  steps of exactly this size, so the person has to be able to read it at a
//  glance. Its menu picks the length unit and locks the grid (View ▸ Grid ▸
//  Lock Grid Size, which used to be the only way in).
//

import SwiftUI

struct GridSizeButton: View {
    @Bindable var viewModel: EditorViewModel
    @Bindable private var settings = AppSettings.shared

    var body: some View {
        // The size follows the zoom: re-read on every camera move.
        let _ = viewModel.cameraEpoch
        let spacing = viewModel.gridSpacingMM
        let locked = viewModel.lockedGridSpacing != nil
        Menu {
            Section("Units") {
                Picker("Units", selection: $settings.unit) {
                    ForEach(DisplayUnit.allCases, id: \.self) { unit in
                        Text(Self.unitName(unit)).tag(unit)
                    }
                }
                .accessibilityIdentifier("GridUnitPicker")
            }
            Section {
                Toggle(isOn: Binding(
                    get: { locked },
                    set: { $0 ? viewModel.lockGridSize(spacing) : viewModel.unlockGridSize() })) {
                    Label(L("Lock Grid Size (\(Self.label(spacing, unit: settings.unit)))"),
                          systemImage: "lock")
                }
                .accessibilityIdentifier("GridLockToggle")
                Menu("Lock At") {
                    ForEach(Self.nearbySizes(spacing, imperial: settings.unit.isImperial), id: \.self) { size in
                        Button {
                            viewModel.lockGridSize(size)
                        } label: {
                            if locked && abs(size - spacing) < 1e-9 {
                                Label(Self.label(size, unit: settings.unit), systemImage: "checkmark")
                            } else {
                                Text(Self.label(size, unit: settings.unit))
                            }
                        }
                    }
                }
                .accessibilityIdentifier("GridLockAtMenu")
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: locked ? "lock.fill" : "grid")
                    .font(.caption)
                Text(Self.label(spacing, unit: settings.unit))
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
            }
            .foregroundStyle(locked ? Color.blue : Color.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().stroke(.quaternary, lineWidth: 0.5))
            .contentShape(Capsule())
        }
        .accessibilityLabel("Grid size")
        .accessibilityValue(Self.label(spacing, unit: settings.unit) + (locked ? ", locked" : ""))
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
