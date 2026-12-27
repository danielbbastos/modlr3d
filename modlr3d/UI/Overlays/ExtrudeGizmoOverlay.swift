//
//  ExtrudeGizmoOverlay.swift
//  modlr3d
//
//  The pull handle (a 3D double arrow on the drag axis, with a dotted line
//  back to the face or edge) and the on-arrow value pill for
//  extrude / face push-pull / cylinder
//  diameter. Rides the pull arrow tip (projected from world each camera move
//  via `cameraEpoch`); tap the pill to type a value inline (Enter commits, like
//  the bottom bar), with a "One-sided / Symmetric" extent menu for axial
//  extrudes and, for Offset Face, a menu of how its value reads (Offset /
//  Total, or Offset / Radius / Diameter).
//

import SwiftUI
import simd

struct ExtrudeGizmoOverlay: View {
    @Bindable var viewModel: EditorViewModel

    /// The arrow handle's screen anchor: where the handle is drawn (and
    /// grabbed), with its 3D slab and the dotted axis line behind it.
    private struct ArrowAnchor {
        var point: CGPoint
        var isValid: Bool
        /// The handle's faces, projected, in paint order (nil when the
        /// camera looks straight down the axis).
        var faces: [MoveGizmoOverlay.ProjectedFace]?
        var eye: SIMD3<Float>?
        /// How long the arrow is on screen, to fade it as the axis turns
        /// toward the eye (as the gizmo's arrows do).
        var screenLength: CGFloat
        /// The face or edge the drag started from, on screen.
        var base: CGPoint?
    }

    /// Where the pull handle is drawn and grabbed on screen: its centre on
    /// the axis (`PullArrowState.handleCentre`), projected. The viewport's
    /// grab test calls this too, so the touch lands on what is drawn.
    static func handleScreenPoint(_ arrow: PullArrowState, control: any ViewportCameraControl) -> CGPoint? {
        let unit = control.gizmoWorldScale(at: arrow.origin)
        return control.worldToScreenPoint(dbl(arrow.handleCentre(unit: unit)))
    }

    private static func dbl(_ v: SIMD3<Float>) -> SIMD3<Double> {
        SIMD3(Double(v.x), Double(v.y), Double(v.z))
    }

    private var arrowAnchor: ArrowAnchor? {
        // `pullArrowState`, NOT `scene.pullArrow`: reading `scene` here made
        // every camera tick re-assemble the whole viewport scene (review S2).
        guard let arrow = viewModel.pullArrowState,
              let cam = viewModel.cameraControl,
              let point = Self.handleScreenPoint(arrow, control: cam) else { return nil }
        let unit = cam.gizmoWorldScale(at: arrow.origin)
        let centre = arrow.handleCentre(unit: unit)
        let half = arrow.direction * (GizmoSlab.pullArrowLength / 2 * unit)
        var length: CGFloat = 0
        if let a = cam.worldToScreenPoint(Self.dbl(centre - half)),
           let b = cam.worldToScreenPoint(Self.dbl(centre + half)) {
            length = hypot(b.x - a.x, b.y - a.y)
        }
        var faces: [MoveGizmoOverlay.ProjectedFace]?
        var eye: SIMD3<Float>?
        if let e = cam.cameraEyePosition {
            let eyeF = SIMD3<Float>(Float(e.x), Float(e.y), Float(e.z))
            eye = eyeF
            if let slab = GizmoSlab.pullArrow(centre: centre, axis: arrow.direction, eye: eyeF, unit: unit) {
                var out: [MoveGizmoOverlay.ProjectedFace] = []
                for face in slab.visibleFaces(eye: eyeF) {
                    let pts = face.points.compactMap { cam.worldToScreenPoint(Self.dbl($0)) }
                    guard pts.count == face.points.count else { out = []; break }
                    out.append(MoveGizmoOverlay.ProjectedFace(
                        path: Path { $0.addLines(pts); $0.closeSubpath() }, face: face))
                }
                faces = out.isEmpty ? nil : out
            }
        }
        return ArrowAnchor(
            point: point, isValid: arrow.isValid, faces: faces, eye: eye,
            screenLength: length,
            base: arrow.base.flatMap { cam.worldToScreenPoint(Self.dbl($0)) }
        )
    }

    /// Offset Face on a round: its centre line, run a little past each end
    /// (violet line through the round's axis). Drawn on top, like
    /// the handle, since the axis lies inside the solid.
    @ViewBuilder
    private var roundAxisLine: some View {
        if let line = viewModel.offsetRoundAxisLine, let cam = viewModel.cameraControl {
            let overrun = (line.end - line.start) * 0.08
            if let a = cam.worldToScreenPoint(line.start - overrun),
               let b = cam.worldToScreenPoint(line.end + overrun) {
                Path { path in
                    path.move(to: a)
                    path.addLine(to: b)
                }
                .stroke(Self.roundAxisColor, lineWidth: 1.5)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
    }

    static let roundAxisColor = Color(red: 0.55, green: 0.24, blue: 0.95)

    /// Screen gap the pill sits below the arrow handle — clears the symbol so
    /// the measurement pill never hides the arrow (any face orientation).
    private static let pillDropBelowArrow: CGFloat = 60

    var body: some View {
        let _ = viewModel.cameraEpoch
        // Projected once per pass: it is read for drawing and for
        // `valuePillDrawn` below.
        let currentAnchor = arrowAnchor
        let valuePillDrawn = currentAnchor != nil && viewModel.extrudeArrowLabel != nil
            && !viewModel.editingExtrudeArrow
        GeometryReader { geo in
        ZStack {
            roundAxisLine
            if let anchor = currentAnchor {
                axisLine(anchor)
                if !viewModel.editingExtrudeArrow {
                    pullSymbol(anchor)
                }
                if let label = viewModel.extrudeArrowLabel {
                    // Anchor the pill BELOW the arrow (screen-down) so it never
                    // overlaps the handle, whichever way the face points. While
                    // it is a text field, keep it clear of the on-screen
                    // keyboard (bug report 8c98bd3b).
                    let below = CGPoint(x: anchor.point.x,
                                        y: anchor.point.y + Self.pillDropBelowArrow)
                    pill(label)
                        .position(viewModel.editingExtrudeArrow
                                  ? MoveDistanceOverlay.clearOfKeyboard(below, in: geo.size)
                                  : below)
                }
            }
        }
        }
        // `worldToScreenPoint` returns full-screen (MTKView) coordinates, so the
        // overlay must span the full screen too — otherwise the safe-area inset
        // shifts every `.position` down and the handle/pill miss the geometry.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        // Tells the options button whether the value pill is really up (it
        // is not without an arrow, nor while the arrow's field is open).
        // A Bool, so a drag writes nothing.
        .onChange(of: valuePillDrawn, initial: true) { _, drawn in
            syncValuePill(drawn)
        }
        // Make Offset Plane goes from the face's pill straight to the plane's:
        // closing the face tool cleared the flag with a pill still drawn.
        .onChange(of: viewModel.planeOffsetReference != nil) { _, _ in
            syncValuePill(valuePillDrawn)
        }
        // A ring going away (Plane Through Edge at Angle to Offset Plane)
        // clears the flag in the same update that draws this pill.
        .onChange(of: viewModel.valuePillOnScreen) { _, onScreen in
            if !onScreen { syncValuePill(valuePillDrawn) }
        }
        .onDisappear { if viewModel.valuePillOnScreen { viewModel.valuePillOnScreen = false } }
    }

    private func syncValuePill(_ drawn: Bool) {
        // Revolve's, Sweep's, and Pattern's pills are their own overlays' to report.
        let kind = viewModel.toolOutline?.kind
        guard kind != .revolve, kind != .sweep, viewModel.activeBodyTool != .pattern,
              viewModel.valuePillOnScreen != drawn else { return }
        viewModel.valuePillOnScreen = drawn
    }

    /// The faint dotted line along the drag's axis, from the face or edge
    /// being modified to the handle: it grows behind the arrow as
    /// the drag carries it away.
    @ViewBuilder
    private func axisLine(_ anchor: ArrowAnchor) -> some View {
        if let base = anchor.base, hypot(anchor.point.x - base.x, anchor.point.y - base.y) > 2 {
            Path { path in
                path.move(to: base)
                path.addLine(to: anchor.point)
            }
            .stroke(Self.axisLineColor(darkCanvas: viewModel.darkCanvas),
                    style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [0, 5]))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    /// The dotted axis line's colour: the secondary guide grey spline
    /// control lines use too.
    static func axisLineColor(darkCanvas: Bool) -> Color {
        let c = EditorViewModel.secondaryLineColor(darkCanvas: darkCanvas)
        return Color(red: Double(c.x), green: Double(c.y), blue: Double(c.z), opacity: Double(c.w))
    }

    /// The grab handle: a double-headed arrow drawn as a small 3D slab, the
    /// way the move gizmo's arrows are — a lit top and two-tone walls. It
    /// lies along the drag's axis and only turns about that axis as the
    /// view orbits. Drawn on top so it stays visible when the moving cap
    /// dips below or behind a surface. Hit-testing is disabled so drags
    /// fall through to the viewport, which grabs it at the same point.
    private func pullSymbol(_ anchor: ArrowAnchor) -> some View {
        ZStack {
            if let faces = anchor.faces, let eye = anchor.eye {
                ZStack(alignment: .topLeading) {
                    if outlinesHandle {
                        ForEach(faces.indices, id: \.self) { i in
                            faces[i].path.stroke(.white, style: StrokeStyle(lineWidth: 3, lineJoin: .round))
                        }
                    }
                    ForEach(faces.indices, id: \.self) { i in
                        let color = Self.handleColor(faces[i].face, valid: anchor.isValid, eye: eye)
                        ZStack {
                            faces[i].path.fill(color)
                            faces[i].path.stroke(color, lineWidth: 0.6)
                        }
                    }
                }
                .opacity(min(1, Double(anchor.screenLength) / 24))
                .allowsHitTesting(false)
            }
            // A separate, un-rotated invisible marker at the exact grab point —
            // its accessibility frame is what UI tests target.
            Color.clear
                .frame(width: 52, height: 52)
                .contentShape(Rectangle())
                .position(anchor.point)
                .allowsHitTesting(false)
                .accessibilityElement()
                .accessibilityIdentifier("PullArrowHandle")
                .accessibilityValue(anchor.isValid ? "valid" : "invalid")
        }
    }

    /// Shell's arrow lies flat on the open face, whose selection tint is the
    /// handle's own blue: a white rim keeps it visible there. No other
    /// tool's arrow has one.
    private var outlinesHandle: Bool {
        if case .pickingShellFaces = viewModel.mode { return true }
        return false
    }

    /// The handle's colours: the move gizmo's lit blue (a bright top, walls
    /// shaded by the camera's light); red while the result can't be built.
    static func handleColor(_ face: GizmoSlab.Face, valid: Bool, eye: SIMD3<Float>) -> Color {
        let up = SIMD3<Float>(0, 1, 0)
        if valid { return MoveGizmoOverlay.faceColor(face, lit: true, eye: eye, up: up) }
        let k = Double(MoveGizmoOverlay.wallLight(normal: face.normal, eye: eye, at: face.centre, up: up))
        if face.isCap { return Color(red: 0.95, green: 0.30, blue: 0.30) }
        return Color(red: 0.62 + 0.20 * k, green: 0.12 + 0.10 * k, blue: 0.12 + 0.10 * k)
    }

    @ViewBuilder
    private func pill(_ label: EditorViewModel.ExtrudeArrowLabel) -> some View {
        if viewModel.editingExtrudeArrow {
            ExtrudeArrowField(viewModel: viewModel)
        } else {
            // Extent menu stacked above the value pill, centred on the arrow.
            VStack(spacing: 5) {
                if !label.isDiameter && label.hasExtent {
                    Menu {
                        Button { viewModel.setExtrudeSymmetric(false) } label: {
                            Label(L("One-sided"), systemImage: label.symmetric ? "" : "checkmark")
                        }
                        Button { viewModel.setExtrudeSymmetric(true) } label: {
                            Label(L("Symmetric"), systemImage: label.symmetric ? "checkmark" : "")
                        }
                    } label: {
                        capsuleMenuLabel(label.symmetric ? L("Symmetric") : L("One-sided"))
                    }
                    .accessibilityIdentifier("ExtrudeExtentMenu")
                } else if label.offsetTypes.count > 1 {
                    Menu {
                        ForEach(label.offsetTypes, id: \.self) { kind in
                            Button { viewModel.setOffsetDistanceType(kind) } label: {
                                Label(LKey(kind.rawValue),
                                      systemImage: kind == label.offsetType ? "checkmark" : "")
                            }
                        }
                    } label: {
                        capsuleMenuLabel(LKey(label.offsetType.rawValue))
                    }
                    .disabled(viewModel.isComputingFaceCommit)
                    .accessibilityIdentifier("OffsetFaceTypeMenu")
                }

                Button {
                    viewModel.beginExtrudeArrowEdit()
                } label: {
                    Text(label.text)
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
                        .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.blue, lineWidth: 1.5))
                        .foregroundStyle(Color.blue)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("ExtrudeArrowValue")
                // Opens the options window (Distance, End, Result…), when the
                // setting puts the button beside the value. An overlay past
                // the trailing edge, so the value stays centred on the arrow.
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
}

/// The small capsule label of a menu stacked above the value pill.
private func capsuleMenuLabel(_ title: String) -> some View {
    HStack(spacing: 2) {
        Text(title).font(.caption2)
        Image(systemName: "chevron.down").font(.system(size: 8))
    }
    .padding(.horizontal, 7)
    .padding(.vertical, 3)
    .background(.regularMaterial, in: Capsule())
}

private struct ExtrudeArrowField: View {
    @Bindable var viewModel: EditorViewModel
    @State private var text = ""
    @State private var padOpen = false
    @State private var usingSystemKeyboard = AppSettings.prefersSystemKeyboard
    /// The seeded distance starts selected: the first digit replaces it.
    @State private var initialValueSelected = true
    @FocusState private var focused: Bool

    var body: some View {
        // An INLINE card, like the sketch dimension field. A `.popover` works
        // from a bar or a panel but does not reliably present from these
        // canvas-floating overlays, so the pad is stacked under the pill.
        VStack(spacing: 6) {
            pill
            if padOpen && !usingSystemKeyboard {
                NumericKeypad(
                    text: $text,
                    isLocked: nil,
                    initialValueSelected: $initialValueSelected,
                    onCommit: {
                        padOpen = false
                        viewModel.commitExtrudeArrowEdit(text)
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

    private var pill: some View {
        TextField("", text: $text)
            .keyboardType(.numbersAndPunctuation)
            .autocorrectionDisabled()
            .multilineTextAlignment(.trailing)
            .font(.caption.weight(.semibold))
            .monospacedDigit()
            .frame(width: 84)
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.blue, lineWidth: 1.5))
            .focused($focused)
            .allowsHitTesting(usingSystemKeyboard)
            .submitLabel(.done)
            .onSubmit { viewModel.commitExtrudeArrowEdit(text) }
            .accessibilityIdentifier("ExtrudeArrowField")
            .contentShape(Rectangle())
            .onTapGesture {
                if !usingSystemKeyboard {
                    initialValueSelected = true
                    padOpen = true
                }
            }
            .onAppear {
                // Seed with the numeric part of the current label.
                text = (viewModel.extrudeArrowLabel?.text ?? "")
                    .replacingOccurrences(of: "⌀ ", with: "")
                    .replacingOccurrences(of: "R ", with: "")
                    .replacingOccurrences(
                        of: " " + AppSettings.shared.unit.symbol, with: "")
                if usingSystemKeyboard { focused = true } else { padOpen = true }
            }
    }
}
