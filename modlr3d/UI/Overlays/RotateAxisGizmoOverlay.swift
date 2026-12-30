//
//  RotateAxisGizmoOverlay.swift
//  modlr3d
//
//  On-canvas rotation gizmo for Rotate Around Axis: dashed radial guide from
//  the axis projection to the curved double-headed arrow handle, dashed orbit
//  circle and start marker when turned off 0°, and rotated Angle + Copy pills
//  beyond the handle.
//

import SwiftUI
import simd

struct RotateAxisGizmoOverlay: View {
    @Bindable var viewModel: EditorViewModel

    struct ScreenGizmo {
        var state: RotateAroundAxisState
        var handle: RevolveHandleState
        var centerPt: CGPoint
        var handlePt: CGPoint
        var startPt: CGPoint?
        var orbitPts: [CGPoint]
        var faces: [MoveGizmoOverlay.ProjectedFace]?
        var eye: SIMD3<Float>?
    }

    /// Screen hit target for the curved double-headed arrow handle.
    @MainActor
    static func handleScreenPoint(
        _ viewModel: EditorViewModel,
        control: any ViewportCameraControl
    ) -> (handle: RevolveHandleState, point: CGPoint)? {
        guard viewModel.isRotateAroundAxisOpen,
              let state = viewModel.rotateAroundAxisState,
              state.axis != nil,
              !state.items.isEmpty,
              let center = viewModel.rotateAroundAxisCenter() else {
            return nil
        }
        let unit = Double(control.gizmoWorldScale(at: SIMD3<Float>(center)))
        guard unit > 0,
              let handle = viewModel.rotateAroundAxisHandle(unit: unit, eye: control.cameraEyePosition),
              let point = RevolveGizmoOverlay.handleScreenPoint(handle, control: control) else {
            return nil
        }
        return (handle, point)
    }

    private func projectGizmo() -> ScreenGizmo? {
        guard viewModel.isRotateAroundAxisOpen,
              let state = viewModel.rotateAroundAxisState,
              state.axis != nil,
              !state.items.isEmpty,
              let cam = viewModel.cameraControl,
              let hit = Self.handleScreenPoint(viewModel, control: cam),
              let centerPt = cam.worldToScreenPoint(hit.handle.center) else {
            return nil
        }
        let handle = hit.handle
        var orbitPts: [CGPoint] = []
        if !state.isNoChangeAngle {
            let steps = 72
            orbitPts = (0...steps).compactMap {
                cam.worldToScreenPoint(handle.point(atDegrees: Double($0) / Double(steps) * 360))
            }
        }
        let startPt = state.isNoChangeAngle ? nil : cam.worldToScreenPoint(handle.point(atDegrees: 0))

        var faces: [MoveGizmoOverlay.ProjectedFace]?
        var eye: SIMD3<Float>?
        let h = handle.handlePoint
        let handleUnit = cam.gizmoWorldScale(at: SIMD3<Float>(h))
        if let eyeDouble = cam.cameraEyePosition,
           let slab = RevolveGizmoOverlay.ringArrowSlab(handle, unit: handleUnit) {
            let eyeF = SIMD3<Float>(eyeDouble)
            eye = eyeF
            faces = RevolveGizmoOverlay.projectFaces(slab, eye: eyeF, cam: cam)
        }

        return ScreenGizmo(
            state: state,
            handle: handle,
            centerPt: centerPt,
            handlePt: hit.point,
            startPt: startPt,
            orbitPts: orbitPts,
            faces: faces,
            eye: eye
        )
    }

    var body: some View {
        let _ = viewModel.cameraEpoch
        let _ = viewModel.session.changeCount
        let gizmo = projectGizmo()
        Group {
            if let gizmo {
                let isFailed = gizmo.state.failureMessage != nil
                let guideColor = isFailed
                    ? RevolveGizmoOverlay.invalidColor
                    : PatternGizmoOverlay.guideLineColor(darkCanvas: viewModel.darkCanvas)
                GeometryReader { geo in
                    ZStack {
                        if !gizmo.state.isNoChangeAngle {
                            orbitCircle(gizmo.orbitPts, color: guideColor)
                            if let startPt = gizmo.startPt {
                                radialGuide(from: gizmo.centerPt, to: startPt, color: guideColor)
                                startMarker(at: startPt, color: guideColor)
                            }
                        }
                        radialGuide(from: gizmo.centerPt, to: gizmo.handlePt, color: guideColor)
                        ringHandle(gizmo, isFailed: isFailed)
                        pills(gizmo, size: geo.size)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
            }
        }
    }

    // MARK: - Guides & Handle

    @ViewBuilder
    private func orbitCircle(_ pts: [CGPoint], color: Color) -> some View {
        if pts.count > 8 {
            Path { $0.addLines(pts) }
                .stroke(color.opacity(0.85), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [5, 4]))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func radialGuide(from center: CGPoint, to end: CGPoint, color: Color) -> some View {
        Path { p in
            p.move(to: center)
            p.addLine(to: end)
        }
        .stroke(color.opacity(0.85), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [4, 4]))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func startMarker(at pt: CGPoint, color: Color) -> some View {
        Circle()
            .fill(Color.white)
            .overlay(Circle().stroke(color, lineWidth: 1.5))
            .frame(width: 7, height: 7)
            .position(pt)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private func ringHandle(_ gizmo: ScreenGizmo, isFailed: Bool) -> some View {
        ZStack {
            if let faces = gizmo.faces, let eye = gizmo.eye {
                ZStack(alignment: .topLeading) {
                    ForEach(faces.indices, id: \.self) { i in
                        let fill = ExtrudeGizmoOverlay.handleColor(faces[i].face, valid: !isFailed, eye: eye)
                        ZStack {
                            faces[i].path.fill(fill)
                            faces[i].path.stroke(fill, lineWidth: 0.6)
                        }
                    }
                }
                .allowsHitTesting(false)
            } else {
                fallbackHandle(gizmo, isFailed: isFailed)
            }

            Color.clear
                .frame(width: 52, height: 52)
                .contentShape(Rectangle())
                .position(gizmo.handlePt)
                .allowsHitTesting(false)
                .accessibilityElement()
                .accessibilityIdentifier("RotateAxisHandle")
                .accessibilityValue(isFailed ? "invalid" : "valid")
        }
    }

    private func fallbackHandle(_ gizmo: ScreenGizmo, isFailed: Bool) -> some View {
        let color = isFailed ? RevolveGizmoOverlay.invalidColor : RevolveGizmoOverlay.validColor
        return Circle()
            .fill(color)
            .overlay(Circle().stroke(.white, lineWidth: 2))
            .frame(width: 18, height: 18)
            .position(gizmo.handlePt)
            .allowsHitTesting(false)
    }

    // MARK: - Angle & Copy Pills

    private static let fieldGap: CGFloat = 78

    @ViewBuilder
    private func pills(_ gizmo: ScreenGizmo, size: CGSize) -> some View {
        let dx = gizmo.handlePt.x - gizmo.centerPt.x
        let dy = gizmo.handlePt.y - gizmo.centerPt.y
        let len = hypot(dx, dy)
        let direction = len > 1e-3 ? CGVector(dx: dx / len, dy: dy / len) : CGVector(dx: 1, dy: 0)

        if viewModel.rotateAroundAxisEditingAngle {
            let spot = CGPoint(
                x: gizmo.handlePt.x + direction.dx * Self.fieldGap,
                y: gizmo.handlePt.y + direction.dy * Self.fieldGap
            )
            ArrowValueField(
                placeholder: "°",
                identifier: "RotateAxisAngle",
                initial: initialAngleText(gizmo.state),
                commit: { text in
                    viewModel.rotateAroundAxisEditingAngle = false
                    if let value = ExpressionEvaluator.evaluate(text), value.isFinite {
                        viewModel.setRotateAroundAxisAngle(value)
                    }
                }
            )
            .position(RingHandleOverlay.fieldPosition(spot, in: size))
        } else {
            let rawAngle = atan2(direction.dy, direction.dx)
            let readableAngle = (rawAngle > .pi / 2 || rawAngle < -.pi / 2) ? rawAngle + .pi : rawAngle
            RadialPillPlacement(anchor: gizmo.handlePt, direction: direction) {
                HStack(spacing: 4) {
                    Button {
                        viewModel.rotateAroundAxisEditingAngle.toggle()
                    } label: {
                        GizmoPillLabel(
                            text: CircularPatternGizmoOverlay.formattedDegrees(gizmo.state.angleDegrees),
                            tone: gizmo.state.failureMessage != nil ? .failed : .active
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(gizmo.state.isComputing)
                    .accessibilityIdentifier("RotateAxisAngle")

                    if gizmo.state.canCopy {
                        Button {
                            viewModel.toggleRotateAroundAxisCopy()
                        } label: {
                            GizmoPillLabel(
                                text: L("Copy"),
                                tone: gizmo.state.copy ? .active : .neutral
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(gizmo.state.isComputing)
                        .accessibilityIdentifier("RotateAxisCopy")
                    }
                }
                .rotationEffect(.radians(readableAngle))
            }
        }
    }

    private func initialAngleText(_ state: RotateAroundAxisState) -> String {
        let rounded = (state.angleDegrees * 10).rounded() / 10
        let clean = abs(rounded) < 1e-9 ? 0 : rounded
        if clean.truncatingRemainder(dividingBy: 1) == 0 {
            return String(format: "%.0f", clean)
        }
        return String(format: "%.1f", clean)
    }
}

/// Places a rotated pill row along `direction` clear of `anchor` by `gap`.
private struct RadialPillPlacement: Layout {
    var anchor: CGPoint
    var direction: CGVector
    var gap: CGFloat = GizmoPillPlacement.arrowGap

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            let reach = size.width / 2 + gap
            let centre = CGPoint(x: anchor.x + direction.dx * reach, y: anchor.y + direction.dy * reach)
            subview.place(
                at: CGPoint(x: bounds.minX + centre.x, y: bounds.minY + centre.y),
                anchor: .center,
                proposal: .unspecified
            )
        }
    }
}
