//
//  ScaleGizmoOverlay.swift
//  modlr3d
//
//  Interactive 3D Scale gizmo: one vertical arrow in Uniform mode, three X/Y/Z
//  arrows in Non-uniform mode, a draggable center pivot dot, and upright
//  factor/Copy/options pills riding the active arrow.
//

import SwiftUI
import simd

struct ScaleGizmoOverlay: View {
    @Bindable var viewModel: EditorViewModel
    @State private var factorText = ""
    @FocusState private var fieldFocused: Bool

    struct ScreenArrow {
        var arrow: EditorViewModel.ScaleArrow
        var point: CGPoint
        var direction: CGVector
        var faces: [MoveGizmoOverlay.ProjectedFace]?
        var eye: SIMD3<Float>?
    }

    @MainActor
    static func pivotScreenPoint(
        _ viewModel: EditorViewModel,
        control: any ViewportCameraControl
    ) -> CGPoint? {
        guard viewModel.scaleEntryActive, let pivot = viewModel.scaleToolPivot else { return nil }
        return control.worldToScreenPoint(pivot)
    }

    @MainActor
    static func arrowScreenPoints(
        _ viewModel: EditorViewModel,
        control: any ViewportCameraControl
    ) -> [(index: Int, point: CGPoint)] {
        screenArrows(viewModel, control: control, withFaces: false).map { ($0.arrow.index, $0.point) }
    }

    @MainActor
    static func screenArrows(
        _ viewModel: EditorViewModel,
        control: any ViewportCameraControl,
        withFaces: Bool = true
    ) -> [ScreenArrow] {
        guard viewModel.scaleEntryActive, viewModel.scaleTool != nil, let pivot = viewModel.scaleToolPivot else { return [] }
        let unit = control.gizmoWorldScale(at: SIMD3<Float>(pivot))
        let eye = control.cameraEyePosition.map { SIMD3<Float>($0) }
        return viewModel.scaleToolArrows(unit: Double(unit)).compactMap { arrow in
            guard let p = control.worldToScreenPoint(arrow.centre),
                  let q = control.worldToScreenPoint(arrow.centre + arrow.direction * Double(unit) * 0.1)
            else { return nil }
            let dx = q.x - p.x, dy = q.y - p.y, len = hypot(dx, dy)
            let direction = len > 1e-6 ? CGVector(dx: dx / len, dy: dy / len) : CGVector(dx: 0, dy: -1)
            var faces: [MoveGizmoOverlay.ProjectedFace]?
            if withFaces, let eye,
               let slab = GizmoSlab.patternArrow(
                   centre: SIMD3<Float>(arrow.centre),
                   axis: SIMD3<Float>(arrow.direction),
                   eye: eye,
                   unit: unit
               ) {
                var out: [MoveGizmoOverlay.ProjectedFace] = []
                for face in slab.visibleFaces(eye: eye) {
                    let pts = face.points.compactMap { control.worldToScreenPoint(SIMD3<Double>($0)) }
                    guard pts.count == face.points.count else { out = []; break }
                    out.append(MoveGizmoOverlay.ProjectedFace(
                        path: Path { $0.addLines(pts); $0.closeSubpath() }, face: face))
                }
                faces = out.isEmpty ? nil : out
            }
            return ScreenArrow(arrow: arrow, point: p, direction: direction, faces: faces, eye: eye)
        }
    }

    var body: some View {
        let _ = viewModel.cameraEpoch
        if viewModel.scaleEntryActive,
           let state = viewModel.scaleTool,
           let cam = viewModel.cameraControl,
           let pivot = viewModel.scaleToolPivot,
           let origin = cam.worldToScreenPoint(pivot) {
            let arrows = Self.screenArrows(viewModel, control: cam)
            ZStack {
                ForEach(arrows, id: \.arrow.index) { item in
                    guide(from: origin, to: item.point)
                    slab(item)
                }
                pivotDot(at: origin, isOffset: state.isPivotOffset)
                if state.isPivotOffset {
                    Button {
                        viewModel.resetScaleToolPivot()
                    } label: {
                        Text(L("Reset"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(.regularMaterial, in: Capsule())
                            .shadow(color: .black.opacity(0.2), radius: 3, y: 1)
                            .frame(minHeight: 36)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .position(x: origin.x, y: origin.y + 24)
                    .accessibilityIdentifier("ScalePivotResetPill")
                }
                ForEach(arrows, id: \.arrow.index) { item in
                    if item.arrow.isActive || state.mode == .nonUniform {
                        badges(item, state: state)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea()
        }
    }

    private func guide(from origin: CGPoint, to end: CGPoint) -> some View {
        let color = PatternGizmoOverlay.guideLineColor(darkCanvas: viewModel.darkCanvas)
        return Path { p in
            p.move(to: origin)
            p.addLine(to: end)
        }
        .stroke(color, style: StrokeStyle(lineWidth: 1.5, dash: [4, 4]))
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func slab(_ item: ScreenArrow) -> some View {
        if let faces = item.faces, let eye = item.eye {
            MoveGizmoOverlay.slabView(faces, lit: item.arrow.isActive, eye: eye, up: SIMD3(0, 1, 0))
                .allowsHitTesting(false)
        }
    }

    private func pivotDot(at origin: CGPoint, isOffset: Bool) -> some View {
        Circle()
            .fill(isOffset ? Color.orange : Color.cyan)
            .frame(width: 11, height: 11)
            .overlay(Circle().stroke(.white, lineWidth: 2))
            .shadow(color: .black.opacity(0.35), radius: 2)
            .position(origin)
            .allowsHitTesting(false)
    }

    private func badges(_ item: ScreenArrow, state: ScaleToolState) -> some View {
        let offsetDist: CGFloat = item.arrow.isActive ? 42 : 28
        let pos = CGPoint(
            x: item.point.x + item.direction.dx * offsetDist,
            y: item.point.y + item.direction.dy * offsetDist
        )
        let isEditing = state.editingAxis == item.arrow.index
        return HStack(spacing: 4) {
            if isEditing {
                HStack(spacing: 2) {
                    TextField("1.0", text: $factorText)
                        .keyboardType(.decimalPad)
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .frame(width: 52)
                        .focused($fieldFocused)
                        .onSubmit { commitInlineFactor(axis: item.arrow.index) }
                    Button {
                        commitInlineFactor(axis: item.arrow.index)
                    } label: {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.blue)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(.regularMaterial, in: Capsule())
            } else {
                Button {
                    var next = state
                    next.activeAxis = item.arrow.index
                    next.editingAxis = item.arrow.index
                    viewModel.scaleTool = next
                    factorText = String(format: "%.2f", item.arrow.factor)
                    fieldFocused = true
                } label: {
                    Text(ScaleToolText.arrowBadgeLabel(
                        axisName: item.arrow.axisName,
                        factor: item.arrow.factor,
                        mode: state.mode
                    ))
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(item.arrow.isActive ? .white : .primary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(item.arrow.isActive ? AnyShapeStyle(Color.blue) : AnyShapeStyle(.regularMaterial),
                                    in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("ScaleFactorPill-\(item.arrow.axisName)")
            }
            if item.arrow.isActive {
                if state.supportsNonUniform {
                    Menu {
                        ForEach(ScaleToolState.ScaleMode.allCases, id: \.self) { mode in
                            Button {
                                viewModel.setScaleToolMode(mode)
                            } label: {
                                if state.mode == mode {
                                    Label(mode.title, systemImage: "checkmark")
                                } else {
                                    Text(mode.title)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(state.mode.title)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(.regularMaterial, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("ScaleArrowModePill")
                }
                Button {
                    viewModel.toggleScaleToolCopy()
                } label: {
                    Text(L("Copy"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(state.copy ? .white : .primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(state.copy ? AnyShapeStyle(Color.blue) : AnyShapeStyle(.regularMaterial),
                                    in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("ScaleArrowCopyPill")
            }
        }
        .shadow(color: .black.opacity(0.2), radius: 3, y: 1)
        .position(pos)
    }

    private func commitInlineFactor(axis: Int) {
        let cleaned = factorText.replacingOccurrences(of: ",", with: ".")
        if let value = Double(cleaned) {
            viewModel.setScaleToolFactor(value, axis: axis)
        }
        viewModel.scaleTool?.editingAxis = nil
        fieldFocused = false
    }
}
