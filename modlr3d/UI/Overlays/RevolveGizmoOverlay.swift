//
//  RevolveGizmoOverlay.swift
//  modlr3d
//
//  Revolve's two handles. The ring: a dashed ring about the axis through
//  the profile's centroid, dashed radii to the start and (short of a full
//  turn) to the current end, a line along the picked axis, and a curved
//  double arrow lying on the ring at the current end, drawn as the same lit
//  slab as the extrude handle and at a constant screen size. The elevation:
//  Extrude's straight double arrow lying on the axis, raised from the ring
//  centre by the elevation (a dashed line between them once it is off 0).
//  Each has a value pill that reads its value and opens typed entry; the
//  elevation's sits sideways from the axis, away from the ring's.
//  The handle last used is blue, the other light; both red while the value
//  can't be built.
//
//  Projected through the shared camera control like `RotationOrbitOverlay`;
//  the viewport grabs the arrows at `handleScreenPoint` / `liftScreenPoint`,
//  the points drawn.
//

import SwiftUI
import simd

struct RevolveGizmoOverlay: View {
    @Bindable var viewModel: EditorViewModel

    static let validColor = Color(red: 0.20, green: 0.52, blue: 1.0)
    static let invalidColor = Color(red: 0.92, green: 0.26, blue: 0.26)
    /// The handle not in use: light, yet still readable on a light background.
    static let idleColor = Color(white: 0.55)
    /// Points the pill floats outward from the arrow, away from the centre.
    private static let pillFloat: CGFloat = 46

    /// Where the arrow is drawn and grabbed on screen.
    static func handleScreenPoint(_ state: RevolveHandleState,
                                  control: any ViewportCameraControl) -> CGPoint? {
        control.worldToScreenPoint(state.handlePoint)
    }

    /// Where the elevation arrow is drawn and grabbed on screen.
    static func liftScreenPoint(_ state: RevolveHandleState,
                                control: any ViewportCameraControl) -> CGPoint? {
        control.worldToScreenPoint(state.liftPoint)
    }

    /// The straight double arrow on the axis at the elevation, world space;
    /// nil when the axis points at the viewer (a dot is drawn instead).
    static func liftArrowSlab(_ state: RevolveHandleState, eye: SIMD3<Float>, unit: Float) -> GizmoSlab? {
        let p = state.liftPoint
        return GizmoSlab.pullArrow(centre: SIMD3<Float>(Float(p.x), Float(p.y), Float(p.z)),
                                   axis: SIMD3<Float>(Float(state.axis.x), Float(state.axis.y),
                                                      Float(state.axis.z)),
                                   eye: eye, unit: unit)
    }

    /// The colour of a handle's guides and pill.
    static func color(for handle: RevolveHandle, in state: RevolveHandleState) -> Color {
        if !state.isValid { return invalidColor }
        return state.activeHandle == handle ? validColor : idleColor
    }

    /// One slab face: lit blue when active, light grey when idle, red when invalid.
    static func faceColor(_ face: GizmoSlab.Face, handle: RevolveHandle,
                          state: RevolveHandleState, eye: SIMD3<Float>) -> Color {
        if state.isValid && state.activeHandle != handle {
            return MoveGizmoOverlay.faceColor(face, lit: false, eye: eye, up: SIMD3<Float>(0, 1, 0))
        }
        return ExtrudeGizmoOverlay.handleColor(face, valid: state.isValid, eye: eye)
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
        /// The elevation arrow's point, its slab faces (nil end-on: a dot),
        /// and the axis' direction on screen there (unit, or nil end-on).
        var lift: CGPoint?
        var liftFaces: [MoveGizmoOverlay.ProjectedFace]?
        var liftDirection: CGVector?
    }

    private func projectFaces(_ slab: GizmoSlab, eye: SIMD3<Float>,
                              cam: any ViewportCameraControl) -> [MoveGizmoOverlay.ProjectedFace]? {
        var out: [MoveGizmoOverlay.ProjectedFace] = []
        for face in slab.visibleFaces(eye: eye) {
            let pts = face.points.compactMap {
                cam.worldToScreenPoint(SIMD3<Double>(Double($0.x), Double($0.y), Double($0.z)))
            }
            guard pts.count == face.points.count else { return nil }
            out.append(MoveGizmoOverlay.ProjectedFace(
                path: Path { $0.addLines(pts); $0.closeSubpath() }, face: face))
        }
        return out.isEmpty ? nil : out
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
            faces = projectFaces(slab, eye: eyeF, cam: cam)
        }
        let lift = Self.liftScreenPoint(state, control: cam)
        var liftFaces: [MoveGizmoOverlay.ProjectedFace]?
        let l = state.liftPoint
        let lf = SIMD3<Float>(Float(l.x), Float(l.y), Float(l.z))
        if let e = cam.cameraEyePosition {
            let eyeF = SIMD3<Float>(Float(e.x), Float(e.y), Float(e.z))
            eye = eyeF
            if let slab = Self.liftArrowSlab(state, eye: eyeF, unit: cam.gizmoWorldScale(at: lf)) {
                liftFaces = projectFaces(slab, eye: eyeF, cam: cam)
            }
        }
        var liftDirection: CGVector?
        if let lift, let tip = project(l + state.axis * max(state.radius * 0.05, 1e-3)) {
            let dx = tip.x - lift.x, dy = tip.y - lift.y
            let len = hypot(dx, dy)
            if len > 1e-3 { liftDirection = CGVector(dx: dx / len, dy: dy / len) }
        }
        var axis: (CGPoint, CGPoint)?
        if let a = project(state.axisStart), let b = project(state.axisEnd) { axis = (a, b) }
        return Drawn(state: state, ring: ring, center: center,
                     start: project(state.point(atDegrees: 0)),
                     end: state.isFullTurn ? nil : handle,
                     axis: axis, handle: handle, faces: faces, eye: eye,
                     lift: lift, liftFaces: liftFaces, liftDirection: liftDirection)
    }

    var body: some View {
        let _ = viewModel.cameraEpoch
        let current = drawn
        let pillDrawn = current != nil && !viewModel.editingRevolveAngle
        GeometryReader { geo in
            ZStack {
                if let d = current {
                    let ringColor = Self.color(for: .angle, in: d.state)
                    let liftColor = Self.color(for: .elevation, in: d.state)
                    guides(d, color: ringColor, liftColor: liftColor)
                    arrow(d)
                    liftArrow(d, color: liftColor)
                    if let label = viewModel.revolveAngleLabel {
                        pill(label, color: ringColor)
                            .position(viewModel.editingRevolveAngle
                                      ? MoveDistanceOverlay.clearOfKeyboard(pillAnchor(d), in: geo.size)
                                      : pillAnchor(d))
                    }
                    if let label = viewModel.revolveElevationLabel, let anchor = liftPillAnchor(d) {
                        elevationPill(label, color: liftColor)
                            .position(viewModel.editingRevolveElevation
                                      ? MoveDistanceOverlay.clearOfKeyboard(anchor, in: geo.size)
                                      : anchor)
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

    /// Beside the elevation arrow, square to the axis on screen and on the
    /// side away from the ring's arrow, so the two pills keep apart.
    private func liftPillAnchor(_ d: Drawn) -> CGPoint? {
        guard let lift = d.lift else { return nil }
        guard let u = d.liftDirection else {
            // End-on: below the dot.
            return CGPoint(x: lift.x, y: lift.y + Self.pillFloat)
        }
        var side = CGVector(dx: -u.dy, dy: u.dx)
        let toRing = CGVector(dx: d.handle.x - d.center.x, dy: d.handle.y - d.center.y)
        if side.dx * toRing.dx + side.dy * toRing.dy > 0 { side = CGVector(dx: -side.dx, dy: -side.dy) }
        return CGPoint(x: lift.x + side.dx * Self.pillFloat * 1.4, y: lift.y + side.dy * Self.pillFloat * 1.4)
    }

    @ViewBuilder
    private func guides(_ d: Drawn, color: Color, liftColor: Color) -> some View {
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
        if d.state.elevation != 0, let lift = d.lift {
            Path { $0.move(to: d.center); $0.addLine(to: lift) }
                .stroke(liftColor.opacity(0.9), style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [6, 5]))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    /// The elevation arrow (or, end-on, a dot) and its grab point.
    private func liftArrow(_ d: Drawn, color: Color) -> some View {
        ZStack {
            if let lift = d.lift, !viewModel.editingRevolveElevation {
                if let faces = d.liftFaces, let eye = d.eye {
                    ZStack(alignment: .topLeading) {
                        ForEach(faces.indices, id: \.self) { i in
                            let fill = Self.faceColor(faces[i].face, handle: .elevation, state: d.state, eye: eye)
                            ZStack {
                                faces[i].path.fill(fill)
                                faces[i].path.stroke(fill, lineWidth: 0.6)
                            }
                        }
                    }
                    .allowsHitTesting(false)
                } else {
                    Circle()
                        .fill(color)
                        .overlay(Circle().stroke(Color.white, lineWidth: 2))
                        .frame(width: 18, height: 18)
                        .position(lift)
                        .allowsHitTesting(false)
                }
            }
            if let lift = d.lift {
                // The grab point, for UI tests (drags reach the viewport).
                Color.clear
                    .frame(width: 52, height: 52)
                    .contentShape(Rectangle())
                    .position(lift)
                    .allowsHitTesting(false)
                    .accessibilityElement()
                    .accessibilityIdentifier("RevolveElevationHandle")
                    .accessibilityValue(d.state.isValid ? "valid" : "invalid")
            }
        }
    }

    private func arrow(_ d: Drawn) -> some View {
        ZStack {
            if !viewModel.editingRevolveAngle, let faces = d.faces, let eye = d.eye {
                ZStack(alignment: .topLeading) {
                    ForEach(faces.indices, id: \.self) { i in
                        let fill = Self.faceColor(faces[i].face, handle: .angle, state: d.state, eye: eye)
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
            RevolveValueArrowField(viewModel: viewModel, handle: .angle)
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

    @ViewBuilder
    private func elevationPill(_ text: String, color: Color) -> some View {
        if viewModel.editingRevolveElevation {
            RevolveValueArrowField(viewModel: viewModel, handle: .elevation)
        } else {
            Button {
                viewModel.beginRevolveElevationEdit()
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
            .accessibilityIdentifier("RevolveElevationValue")
        }
    }
}

/// A pill as a field: the app's keypad (or the system keyboard), the
/// typed value evaluated like Extrude's pill, then Done. The angle in
/// degrees, or the elevation in display units.
private struct RevolveValueArrowField: View {
    @Bindable var viewModel: EditorViewModel
    let handle: RevolveHandle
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
                        commit()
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
        TextField(handle == .angle ? "°" : AppSettings.shared.unit.symbol, text: $text)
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
            .onSubmit { commit() }
            .accessibilityIdentifier(handle == .angle ? "RevolveAngleArrowField" : "RevolveElevationArrowField")
            .contentShape(Rectangle())
            .onTapGesture {
                if !usingSystemKeyboard {
                    initialValueSelected = true
                    padOpen = true
                }
            }
            .onAppear {
                text = initialText
                if usingSystemKeyboard { focused = true } else { padOpen = true }
            }
    }

    /// The value as a bare number in the field's unit.
    private var initialText: String {
        switch handle {
        case .angle:
            return (viewModel.revolveAngleLabel ?? "").replacingOccurrences(of: "°", with: "")
        case .elevation:
            let unit = AppSettings.shared.unit
            let value = unit.display(fromMM: viewModel.toolContext?.elevation ?? 0)
            return String(format: "%.\(unit.lengthDecimals)f", value)
        }
    }

    private func commit() {
        switch handle {
        case .angle: viewModel.commitRevolveAngleEdit(text)
        case .elevation: viewModel.commitRevolveElevationEdit(text)
        }
    }
}
