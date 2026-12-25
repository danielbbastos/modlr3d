//
//  RingHandleOverlay.swift
//  modlr3d
//
//  A single angle handle: a curved double arrow on a dashed ring about an
//  axis, drawn as Revolve's ring arrow is (`RevolveGizmoOverlay.ringArrowSlab`).
//  Its value pill reads the angle, opens typed entry and carries the options
//  button. Red while the value can't be built. Sweep's twist and Plane Through
//  Edge at Angle use it.
//
//  The viewport grabs it at `RevolveGizmoOverlay.handleScreenPoint`, the
//  point drawn.
//

import SwiftUI
import simd

struct RingHandleOverlay: View {
    @Bindable var viewModel: EditorViewModel
    /// Nil draws nothing.
    let state: RevolveHandleState?
    /// The value as the pill shows it.
    let label: String?
    let name: String
    /// Identifiers are this plus Handle, Value and ArrowField.
    let identifier: String
    @Binding var isEditing: Bool
    var isDisabled = false
    /// Whether this ring's pill is the one the options button asks about.
    let ownsValuePill: Bool
    let commit: (String) -> Void
    /// This ring said its pill is up.
    @State private var reported = false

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
        guard let state, let cam = viewModel.cameraControl,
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
        let editing = isEditing
        let pillDrawn = current != nil && !editing
        GeometryReader { geo in
            ZStack {
                if let d = current {
                    let color = RevolveGizmoOverlay.color(for: .angle, in: d.state)
                    guides(d, color: color)
                    if !editing { arrow(d) }
                    if let label {
                        let anchor = pillAnchor(d)
                        pill(label, color: color)
                            .position(editing ? Self.fieldPosition(anchor, in: geo.size) : anchor)
                    }
                }
            }
        }
        // Full-screen: `worldToScreenPoint` is in the Metal view's space.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        .onChange(of: pillDrawn, initial: true) { _, isDrawn in
            guard Self.reportsPill(isDrawn: isDrawn, owns: ownsValuePill, reported: reported,
                                   toolOpen: viewModel.toolOutline != nil) else { return }
            reported = isDrawn
            if viewModel.valuePillOnScreen != isDrawn { viewModel.valuePillOnScreen = isDrawn }
        }
    }

    /// Whether this ring says if a value pill is up. Once it no longer owns
    /// the pill it only takes back what it said, and not while another tool
    /// is open: the flag is that tool's by then, in the same update.
    static func reportsPill(isDrawn: Bool, owns: Bool, reported: Bool, toolOpen: Bool) -> Bool {
        owns || (reported && !isDrawn && !toolOpen)
    }

    /// Where the pill goes as a field: clear of the keyboard, and far enough
    /// from either side that the number pad under it misses the palette.
    static func fieldPosition(_ anchor: CGPoint, in size: CGSize) -> CGPoint {
        let p = MoveDistanceOverlay.clearOfKeyboard(anchor, in: size)
        let inset = min(numberPadInset, size.width / 2)
        return CGPoint(x: min(max(p.x, inset), size.width - inset), y: p.y)
    }

    /// The palette with its labels, and half the number pad.
    private static let numberPadInset: CGFloat = 320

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
                .accessibilityIdentifier(identifier + "Handle")
                .accessibilityValue(d.state.isValid ? "valid" : "invalid")
        }
    }

    @ViewBuilder
    private func pill(_ text: String, color: Color) -> some View {
        if isEditing {
            ArrowValueField(
                placeholder: "°", identifier: identifier + "ArrowField",
                initial: text.replacingOccurrences(of: "°", with: ""),
                commit: commit)
        } else {
            Button {
                isEditing = true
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
            .disabled(isDisabled)
            .accessibilityLabel(name)
            .accessibilityValue(text)
            .accessibilityIdentifier(identifier + "Value")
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
