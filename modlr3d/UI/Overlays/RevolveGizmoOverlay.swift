//
//  RevolveGizmoOverlay.swift
//  modlr3d
//
//  Revolve's ring handle: a dashed ring about the axis through the
//  profile's centroid, dashed radii to the start and (short of a full turn)
//  to the current end, a line along the picked axis, and a curved double
//  arrow lying on the ring at the current end, drawn as the same lit slab
//  as the extrude handle and at a constant screen size. A value pill just
//  outside it reads the angle and opens typed entry. Blue; red while the
//  angle can't be built.
//
//  Projected through the shared camera control like `RotationOrbitOverlay`;
//  the viewport grabs the arrow at `handleScreenPoint`, the point drawn.
//

import SwiftUI
import simd

struct RevolveGizmoOverlay: View {
    @Bindable var viewModel: EditorViewModel

    static let validColor = Color(red: 0.20, green: 0.52, blue: 1.0)
    static let invalidColor = Color(red: 0.92, green: 0.26, blue: 0.26)
    /// Points the pill floats outward from the arrow, away from the centre.
    private static let pillFloat: CGFloat = 46

    /// Where the arrow is drawn and grabbed on screen.
    static func handleScreenPoint(_ state: RevolveHandleState,
                                  control: any ViewportCameraControl) -> CGPoint? {
        control.worldToScreenPoint(state.handlePoint)
    }

    /// The curved double arrow on the ring at the current angle, lying in
    /// the ring's plane, world space; `unit` is world units per gizmo unit
    /// at the handle (constant screen size).
    static func ringArrowSlab(_ state: RevolveHandleState, unit: Float) -> GizmoSlab? {
        let r = state.radius
        guard r > 1e-9, unit > 0 else { return nil }
        let u = Double(unit)
        let halfLength = Double(GizmoSlab.pullArrowLength) / 2 * u
        // Half the arc, radians; never more than a third of a turn.
        let span = min(halfLength / r, .pi / 3)
        let head = min(Double(GizmoSlab.pullArrowHeadLength) * u / r, span * 0.45)
        let shaft = min(Double(GizmoSlab.pullArrowShaftHalf) * u, r * 0.45)
        let headHalf = min(Double(GizmoSlab.pullArrowHeadHalf) * u, r * 0.9)
        let a = state.angle * .pi / 180
        let e2 = simd_cross(state.axis, state.radial)
        func at(_ angle: Double, _ radius: Double) -> SIMD3<Float> {
            let p = state.center + radius * (cos(angle) * state.radial + sin(angle) * e2)
            return SIMD3<Float>(Float(p.x), Float(p.y), Float(p.z))
        }
        let a0 = a - span, a1 = a + span
        let steps = 10
        var outline: [SIMD3<Float>] = []
        for i in 0...steps {
            let t = Double(i) / Double(steps)
            outline.append(at(a0 + head + (a1 - a0 - 2 * head) * t, r + shaft))
        }
        outline += [at(a1 - head, r + headHalf), at(a1, r), at(a1 - head, r - headHalf)]
        for i in stride(from: steps, through: 0, by: -1) {
            let t = Double(i) / Double(steps)
            outline.append(at(a0 + head + (a1 - a0 - 2 * head) * t, r - shaft))
        }
        outline += [at(a0 + head, r - headHalf), at(a0, r), at(a0 + head, r + headHalf)]
        let n = SIMD3<Float>(Float(state.axis.x), Float(state.axis.y), Float(state.axis.z))
        return GizmoSlab(outline: GizmoSlab.rounded(outline, radius: GizmoSlab.pullArrowCornerRadius * unit,
                                                    normal: n),
                         normal: n, thickness: GizmoSlab.defaultThickness * unit)
    }

    private struct Drawn {
        var state: RevolveHandleState
        var ring: [CGPoint]
        var center: CGPoint
        var start: CGPoint?
        var end: CGPoint?
        var axis: (CGPoint, CGPoint)?
        var handle: CGPoint
        var faces: [MoveGizmoOverlay.ProjectedFace]?
        var eye: SIMD3<Float>?
    }

    private func project(_ p: SIMD3<Double>) -> CGPoint? {
        viewModel.cameraControl?.worldToScreenPoint(p)
    }

    private var drawn: Drawn? {
        guard let state = viewModel.revolveHandleState, let cam = viewModel.cameraControl,
              let handle = Self.handleScreenPoint(state, control: cam),
              let center = project(state.center) else { return nil }
        var ring: [CGPoint] = []
        let steps = 96
        for i in 0...steps {
            if let p = project(state.point(atDegrees: Double(i) / Double(steps) * 360)) { ring.append(p) }
        }
        var faces: [MoveGizmoOverlay.ProjectedFace]?
        var eye: SIMD3<Float>?
        let h = state.handlePoint
        let hf = SIMD3<Float>(Float(h.x), Float(h.y), Float(h.z))
        if let e = cam.cameraEyePosition,
           let slab = Self.ringArrowSlab(state, unit: cam.gizmoWorldScale(at: hf)) {
            let eyeF = SIMD3<Float>(Float(e.x), Float(e.y), Float(e.z))
            eye = eyeF
            var out: [MoveGizmoOverlay.ProjectedFace] = []
            for face in slab.visibleFaces(eye: eyeF) {
                let pts = face.points.compactMap {
                    cam.worldToScreenPoint(SIMD3<Double>(Double($0.x), Double($0.y), Double($0.z)))
                }
                guard pts.count == face.points.count else { out = []; break }
                out.append(MoveGizmoOverlay.ProjectedFace(
                    path: Path { $0.addLines(pts); $0.closeSubpath() }, face: face))
            }
            faces = out.isEmpty ? nil : out
        }
        var axis: (CGPoint, CGPoint)?
        if let a = project(state.axisStart), let b = project(state.axisEnd) { axis = (a, b) }
        return Drawn(state: state, ring: ring, center: center,
                     start: project(state.point(atDegrees: 0)),
                     end: state.isFullTurn ? nil : handle,
                     axis: axis, handle: handle, faces: faces, eye: eye)
    }

    var body: some View {
        let _ = viewModel.cameraEpoch
        let current = drawn
        let pillDrawn = current != nil && !viewModel.editingRevolveAngle
        GeometryReader { geo in
            ZStack {
                if let d = current {
                    let color = d.state.isValid ? Self.validColor : Self.invalidColor
                    guides(d, color: color)
                    arrow(d)
                    if let label = viewModel.revolveAngleLabel {
                        pill(label, color: color)
                            .position(viewModel.editingRevolveAngle
                                      ? MoveDistanceOverlay.clearOfKeyboard(pillAnchor(d), in: geo.size)
                                      : pillAnchor(d))
                    }
                }
            }
        }
        // Full-screen: `worldToScreenPoint` is in the Metal view's space.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        .onChange(of: pillDrawn, initial: true) { _, isDrawn in syncValuePill(isDrawn) }
        .onChange(of: viewModel.showToolOptions) { _, _ in syncValuePill(pillDrawn) }
    }

    /// Tells the options button whether this pill is up (only while a
    /// revolve is armed; `ExtrudeGizmoOverlay` reports for the others).
    private func syncValuePill(_ isDrawn: Bool) {
        guard viewModel.toolOutline?.kind == .revolve, !viewModel.showToolOptions,
              viewModel.valuePillOnScreen != isDrawn else { return }
        viewModel.valuePillOnScreen = isDrawn
    }

    private func pillAnchor(_ d: Drawn) -> CGPoint {
        let dx = d.handle.x - d.center.x, dy = d.handle.y - d.center.y
        let len = hypot(dx, dy)
        guard len > 1 else { return CGPoint(x: d.handle.x, y: d.handle.y - Self.pillFloat) }
        return CGPoint(x: d.handle.x + dx / len * Self.pillFloat, y: d.handle.y + dy / len * Self.pillFloat)
    }

    @ViewBuilder
    private func guides(_ d: Drawn, color: Color) -> some View {
        let dash = StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [6, 5])
        if d.ring.count > 8 {
            Path { $0.addLines(d.ring) }
                .stroke(color.opacity(0.8), style: dash)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        if let start = d.start {
            Path { $0.move(to: d.center); $0.addLine(to: start) }
                .stroke(color.opacity(0.8), style: dash)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        if let end = d.end {
            Path { $0.move(to: d.center); $0.addLine(to: end) }
                .stroke(color.opacity(0.8), style: dash)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        if let axis = d.axis {
            Path { $0.move(to: axis.0); $0.addLine(to: axis.1) }
                .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func arrow(_ d: Drawn) -> some View {
        ZStack {
            if !viewModel.editingRevolveAngle, let faces = d.faces, let eye = d.eye {
                ZStack(alignment: .topLeading) {
                    ForEach(faces.indices, id: \.self) { i in
                        let fill = ExtrudeGizmoOverlay.handleColor(faces[i].face, valid: d.state.isValid, eye: eye)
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
                .accessibilityIdentifier("RevolveRingHandle")
                .accessibilityValue(d.state.isValid ? "valid" : "invalid")
        }
    }

    @ViewBuilder
    private func pill(_ text: String, color: Color) -> some View {
        if viewModel.editingRevolveAngle {
            RevolveAngleArrowField(viewModel: viewModel)
        } else {
            Button {
                viewModel.beginRevolveAngleEdit()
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
            .disabled(viewModel.isComputingRevolveCommit)
            .accessibilityIdentifier("RevolveAngleValue")
            // Options beside the value, as Extrude's pill has them.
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

/// The pill as a field: the app's keypad (or the system keyboard), the
/// typed value evaluated like Extrude's pill, then Done.
private struct RevolveAngleArrowField: View {
    @Bindable var viewModel: EditorViewModel
    @State private var text = ""
    @State private var padOpen = false
    @State private var usingSystemKeyboard = AppSettings.prefersSystemKeyboard
    /// The seeded angle starts selected: the first digit replaces it.
    @State private var initialValueSelected = true
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 6) {
            field
            if padOpen && !usingSystemKeyboard {
                NumericKeypad(
                    text: $text,
                    isLocked: nil,
                    initialValueSelected: $initialValueSelected,
                    onCommit: {
                        padOpen = false
                        viewModel.commitRevolveAngleEdit(text)
                    },
                    onSwitchToSystemKeyboard: {
                        padOpen = false
                        usingSystemKeyboard = true
                        focused = true
                    }
                )
            }
        }
    }

    private var field: some View {
        TextField("°", text: $text)
            .keyboardType(.numbersAndPunctuation)
            .autocorrectionDisabled()
            .multilineTextAlignment(.trailing)
            .font(.caption.weight(.semibold))
            .monospacedDigit()
            .frame(width: 84)
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(RevolveGizmoOverlay.validColor, lineWidth: 1.5))
            .focused($focused)
            .allowsHitTesting(usingSystemKeyboard)
            .submitLabel(.done)
            .onSubmit { viewModel.commitRevolveAngleEdit(text) }
            .accessibilityIdentifier("RevolveAngleArrowField")
            .contentShape(Rectangle())
            .onTapGesture {
                if !usingSystemKeyboard {
                    initialValueSelected = true
                    padOpen = true
                }
            }
            .onAppear {
                text = (viewModel.revolveAngleLabel ?? "").replacingOccurrences(of: "°", with: "")
                if usingSystemKeyboard { focused = true } else { padOpen = true }
            }
    }
}
