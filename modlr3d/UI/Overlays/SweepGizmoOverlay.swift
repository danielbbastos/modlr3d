//
//  SweepGizmoOverlay.swift
//  modlr3d
//
//  Sweep's one handle: a curved double arrow at the far end of the path that
//  twists the section, on a dashed ring about the direction of travel, drawn
//  as Revolve's ring arrow is (`RevolveGizmoOverlay.ringArrowSlab`). Its
//  value pill reads the twist, opens typed entry and carries the options
//  button. Red while the sweep can't be built.
//
//  The viewport grabs it at `RevolveGizmoOverlay.handleScreenPoint`, the
//  point drawn.
//

import SwiftUI
import simd

struct SweepGizmoOverlay: View {
    @Bindable var viewModel: EditorViewModel

    private static let pillFloat: CGFloat = 46

    private struct Drawn {
        var state: RevolveHandleState
        var ring: [CGPoint]
        var center: CGPoint
        var start: CGPoint?
        var handle: CGPoint
        var faces: [MoveGizmoOverlay.ProjectedFace]?
        var eye: SIMD3<Float>?
    }

    private var drawn: Drawn? {
        guard let state = viewModel.sweepHandleState, let cam = viewModel.cameraControl,
              let handle = RevolveGizmoOverlay.handleScreenPoint(state, control: cam),
              let center = cam.worldToScreenPoint(state.center) else { return nil }
        let steps = 72
        let ring = (0...steps).compactMap {
            cam.worldToScreenPoint(state.point(atDegrees: Double($0) / Double(steps) * 360))
        }
        var faces: [MoveGizmoOverlay.ProjectedFace]?
        var eye: SIMD3<Float>?
        let h = state.handlePoint
        if let e = cam.cameraEyePosition,
           let slab = RevolveGizmoOverlay.ringArrowSlab(state, unit: cam.gizmoWorldScale(
            at: SIMD3<Float>(Float(h.x), Float(h.y), Float(h.z)))) {
            let eyeF = SIMD3<Float>(Float(e.x), Float(e.y), Float(e.z))
            eye = eyeF
            faces = RevolveGizmoOverlay.projectFaces(slab, eye: eyeF, cam: cam)
        }
        return Drawn(state: state, ring: ring, center: center,
                     start: cam.worldToScreenPoint(state.point(atDegrees: 0)),
                     handle: handle, faces: faces, eye: eye)
    }

    var body: some View {
        let _ = viewModel.cameraEpoch
        let current = drawn
        let editing = viewModel.editingSweepTwist
        let pillDrawn = current != nil && !editing
        GeometryReader { geo in
            ZStack {
                if let d = current {
                    let color = RevolveGizmoOverlay.color(for: .angle, in: d.state)
                    guides(d, color: color)
                    if !editing { arrow(d) }
                    if let label = viewModel.sweepTwistLabel {
                        let anchor = pillAnchor(d)
                        pill(label, color: color)
                            .position(editing ? MoveDistanceOverlay.clearOfKeyboard(anchor, in: geo.size) : anchor)
                    }
                }
            }
        }
        // Full-screen: `worldToScreenPoint` is in the Metal view's space.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        .onChange(of: pillDrawn, initial: true) { _, isDrawn in
            guard viewModel.toolOutline?.kind == .sweep, viewModel.valuePillOnScreen != isDrawn else { return }
            viewModel.valuePillOnScreen = isDrawn
        }
    }

    private func pillAnchor(_ d: Drawn) -> CGPoint {
        let dx = d.handle.x - d.center.x, dy = d.handle.y - d.center.y
        let len = hypot(dx, dy)
        guard len > 1 else { return CGPoint(x: d.handle.x, y: d.handle.y - Self.pillFloat) }
        return CGPoint(x: d.handle.x + dx / len * Self.pillFloat, y: d.handle.y + dy / len * Self.pillFloat)
    }

    private func guides(_ d: Drawn, color: Color) -> some View {
        let dash = StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [6, 5])
        return ZStack {
            if d.ring.count > 8 {
                Path { $0.addLines(d.ring) }.stroke(color.opacity(0.8), style: dash)
            }
            // The two radii show the turn; without one there is none to show.
            if d.state.angle != 0 {
                if let start = d.start {
                    Path { $0.move(to: d.center); $0.addLine(to: start) }.stroke(color.opacity(0.8), style: dash)
                }
                Path { $0.move(to: d.center); $0.addLine(to: d.handle) }.stroke(color.opacity(0.8), style: dash)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func arrow(_ d: Drawn) -> some View {
        ZStack {
            if let faces = d.faces, let eye = d.eye {
                ZStack(alignment: .topLeading) {
                    ForEach(faces.indices, id: \.self) { i in
                        let fill = RevolveGizmoOverlay.faceColor(faces[i].face, handle: .angle, state: d.state, eye: eye)
                        ZStack {
                            faces[i].path.fill(fill)
                            faces[i].path.stroke(fill, lineWidth: 0.6)
                        }
                    }
                }
                .allowsHitTesting(false)
            }
            // The grab point, for UI tests (drags reach the viewport).
            Color.clear
                .frame(width: 52, height: 52)
                .contentShape(Rectangle())
                .position(d.handle)
                .allowsHitTesting(false)
                .accessibilityElement()
                .accessibilityIdentifier("SweepTwistHandle")
                .accessibilityValue(d.state.isValid ? "valid" : "invalid")
        }
    }

    @ViewBuilder
    private func pill(_ text: String, color: Color) -> some View {
        if viewModel.editingSweepTwist {
            ArrowValueField(
                placeholder: "°", identifier: "SweepTwistArrowField",
                initial: text.replacingOccurrences(of: "°", with: ""),
                commit: { viewModel.commitSweepTwistEdit($0) })
        } else {
            Button {
                viewModel.beginSweepTwistEdit()
            } label: {
                Text(text)
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(color, lineWidth: 1.5))
                    .foregroundStyle(color)
            }
            .buttonStyle(.plain)
            .disabled(viewModel.isComputingSweepCommit)
            .accessibilityLabel(L("Twist"))
            .accessibilityValue(text)
            .accessibilityIdentifier("SweepTwistValue")
            .overlay(alignment: .trailing) {
                if viewModel.toolOptionsLocation == .valuePill, viewModel.toolHasOptions {
                    ToolOptionsButton(viewModel: viewModel)
                        .fixedSize()
                        .offset(x: 28 + 6)
                }
            }
        }
    }
}
