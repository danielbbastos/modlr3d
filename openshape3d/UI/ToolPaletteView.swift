//
//  ToolPaletteView.swift
//  openshape3d
//
//  Floating left tool palette, the reference app style. Sections grow as features land.
//

import SwiftUI

struct ToolPaletteView: View {
    @Bindable var viewModel: EditorViewModel

    var body: some View {
        VStack(spacing: 14) {
            section("Sketch") {
                sketchButton("line.diagonal", label: "Line", tool: .line)
                sketchButton("rectangle", label: "Rect", tool: .rect)
                sketchButton("circle", label: "Circle", tool: .circle)
                sketchButton("point.topleft.down.to.point.bottomright.curvepath", label: "Arc", tool: .arc)
                sketchButton("oval", label: "Ellipse", tool: .ellipse)
                sketchButton("hexagon", label: "Polygon", tool: .polygon)
                sketchButton("scissors", label: "Trim", tool: .trim)
            }
            Divider().frame(width: 40)
            section("Combine") {
                booleanButton("plus.square.on.square", label: "Union", kind: .union)
                booleanButton("minus.square", label: "Subtract", kind: .subtract)
                booleanButton("square.on.square.intersection.dashed", label: "Intersect", kind: .intersect)
            }
            Divider().frame(width: 40)
            section("Transform") {
                Button {
                    viewModel.beginScaleEntry()
                } label: {
                    paletteIcon("arrow.down.left.and.arrow.up.right", label: "Scale")
                        .foregroundStyle(viewModel.scaleEntryActive ? Color.blue : Color.primary)
                }
                .disabled(viewModel.selection.isEmpty)

                Menu {
                    ForEach(
                        Array(viewModel.mirrorPlaneOptions.enumerated()), id: \.offset
                    ) { _, option in
                        Button(option.label) {
                            viewModel.mirrorSelection(across: option.plane)
                        }
                    }
                } label: {
                    paletteIcon("rectangle.on.rectangle", label: "Mirror")
                        .foregroundStyle(Color.primary)
                }
                .disabled(viewModel.selection.count != 1)
            }
            Divider().frame(width: 40)
            section("Edit") {
                measureButton
                Button {
                    viewModel.deleteSelection()
                } label: {
                    paletteIcon("trash", label: "Delete")
                }
                .disabled(
                    viewModel.mode.isSketching
                        ? viewModel.selectedSketchEntityIDs.isEmpty
                        : viewModel.selection.isEmpty
                )
            }
        }
        .padding(.vertical, 16)
        .padding(.horizontal, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .shadow(color: .black.opacity(0.15), radius: 10, y: 3)
    }

    @ViewBuilder
    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(spacing: 10) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            content()
        }
    }

    private func booleanButton(_ systemImage: String, label: String, kind: BooleanKind) -> some View {
        let isArming: Bool = {
            if case .pickingBooleanTool(let current, _) = viewModel.mode {
                return current == kind
            }
            return false
        }()
        return Button {
            if isArming {
                viewModel.cancelBooleanPicking()
            } else {
                viewModel.armBoolean(kind)
            }
        } label: {
            paletteIcon(systemImage, label: label)
                .foregroundStyle(isArming ? Color.purple : Color.primary)
        }
        .disabled(viewModel.selection.count != 1 && !isArming)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(isArming ? Color.purple.opacity(0.15) : Color.clear)
        )
    }

    /// Point-to-point Measure tool (spec §16.3): toggles measuring mode.
    private var measureButton: some View {
        let isMeasuring: Bool = {
            if case .measuring = viewModel.mode { return true }
            return false
        }()
        return Button {
            viewModel.toggleMeasure()
        } label: {
            paletteIcon("ruler", label: "Measure")
                .foregroundStyle(isMeasuring ? Color.blue : Color.primary)
        }
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(isMeasuring ? Color.blue.opacity(0.15) : Color.clear)
        )
        .accessibilityIdentifier("MeasureButton")
    }

    private func sketchButton(_ systemImage: String, label: String, tool: SketchTool) -> some View {
        let isActive: Bool = {
            if case .sketching(_, let current) = viewModel.mode {
                return current == tool
            }
            return false
        }()
        return Button {
            viewModel.startSketch(tool: tool)
        } label: {
            paletteIcon(systemImage, label: label)
                .foregroundStyle(isActive ? Color.blue : Color.primary)
        }
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(isActive ? Color.blue.opacity(0.15) : Color.clear)
        )
    }

    private func paletteIcon(_ systemImage: String, label: String) -> some View {
        VStack(spacing: 3) {
            Image(systemName: systemImage)
                .font(.system(size: 20))
                .frame(width: 44, height: 30)
            Text(label)
                .font(.system(size: 9))
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}
