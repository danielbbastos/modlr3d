//
//  CircularPatternGizmoOverlay.swift
//  modlr3d
//
//  Pattern – Circular's 3-ring pivot gizmo and radial badges. Before a ring is
//  activated (or when returned to 0°), three camera-facing orthogonal curved
//  double-headed arrows surround the draggable Center dot (shared with the
//  Move gizmo). Once a ring is dragged or configured, the dashed orbit circle,
//  radial guide, blue-lit curved arrow, Center dot, and three radial badges
//  (Angle Type, Angle, Quantity) appear.
//

import SwiftUI
import simd

struct CircularPatternGizmoOverlay: View {
    @Bindable var viewModel: EditorViewModel
    @State private var reportedValuePill = false

    struct ScreenRing {
        var ringIndex: Int?
        var handle: RevolveHandleState
        var point: CGPoint
        var faces: [MoveGizmoOverlay.ProjectedFace]?
        var eye: SIMD3<Float>?
    }

    /// Where the draggable Center dot is drawn and grabbed on screen.
    @MainActor
    static func centerScreenPoint(_ viewModel: EditorViewModel,
                                  control: any ViewportCameraControl) -> CGPoint? {
        guard viewModel.isCircularPatternOpen, let center = viewModel.circularPattern?.center else { return nil }
        return control.worldToScreenPoint(center)
    }

    /// Where each curved ring arrow is drawn and grabbed on screen.
    @MainActor
    static func ringScreenPoints(_ viewModel: EditorViewModel,
                                 control: any ViewportCameraControl) -> [(ringIndex: Int?, handle: RevolveHandleState, point: CGPoint)] {
        screenRings(viewModel, control: control, withFaces: false).map { ($0.ringIndex, $0.handle, $0.point) }
    }

    @MainActor
    static func screenRings(_ viewModel: EditorViewModel, control: any ViewportCameraControl,
                            withFaces: Bool = true) -> [ScreenRing] {
        guard viewModel.isCircularPatternOpen, let state = viewModel.circularPattern else { return [] }
        let unit = Double(control.gizmoWorldScale(at: SIMD3<Float>(state.center)))
        guard unit > 0 else { return [] }
        let eyeDouble = control.cameraEyePosition
        let eye = eyeDouble.map { SIMD3<Float>($0) }

        func project(_ handle: RevolveHandleState, ringIndex: Int?) -> ScreenRing? {
            guard let pt = RevolveGizmoOverlay.handleScreenPoint(handle, control: control) else { return nil }
            var faces: [MoveGizmoOverlay.ProjectedFace]?
            if withFaces, let eye {
                let h = handle.handlePoint
                let handleUnit = control.gizmoWorldScale(at: SIMD3<Float>(h))
                if let slab = RevolveGizmoOverlay.ringArrowSlab(handle, unit: handleUnit) {
                    faces = RevolveGizmoOverlay.projectFaces(slab, eye: eye, cam: control)
                }
            }
            return ScreenRing(ringIndex: ringIndex, handle: handle, point: pt, faces: faces, eye: eye)
        }

        if state.showsActiveRing || viewModel.patternState?.circularRingDrag != nil {
            guard let active = viewModel.circularPatternActiveRing(unit: unit, eye: eyeDouble),
                  let ring = project(active, ringIndex: nil) else { return [] }
            return [ring]
        }
        return viewModel.circularPatternIdleRings(unit: unit, eye: eyeDouble).compactMap {
            project($0.handle, ringIndex: $0.index)
        }
    }

    var body: some View {
        let _ = viewModel.cameraEpoch
        let owns = viewModel.isCircularPatternOpen
        let state = owns ? viewModel.circularPattern : nil
        let cam = state != nil ? viewModel.cameraControl : nil
        let centerPt: CGPoint? = if let state, let cam {
            cam.worldToScreenPoint(state.center)
        } else {
            nil
        }
        let rings: [ScreenRing] = if centerPt != nil, let cam {
            Self.screenRings(viewModel, control: cam)
        } else {
            []
        }
        let editing = owns ? viewModel.patternState?.circularEditing : nil
        let showActive = (state?.showsActiveRing ?? false) || viewModel.patternState?.circularRingDrag != nil
        let pillDrawn = state != nil && centerPt != nil && showActive && rings.first != nil && editing == nil
        Group {
            if let state, let cam, let centerPt {
                GeometryReader { geo in
                    ZStack {
                        if showActive, let active = rings.first {
                            orbitRing(active.handle, cam: cam)
                            radialGuide(from: centerPt, to: active.point)
                            ringSlab(active, lit: true, identifier: "CircularPatternRingHandle")
                            badges(state, center: centerPt, handle: active.point, editing: editing, size: geo.size)
                        } else {
                            ForEach(rings, id: \.ringIndex) { ring in
                                ringSlab(ring, lit: false,
                                         identifier: "CircularPatternIdleRing\((ring.ringIndex ?? 0) + 1)")
                            }
                        }
                        centerDot(at: centerPt, active: state.pickingCenter)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
            }
        }
        .onChange(of: pillDrawn, initial: true) { _, isDrawn in
            syncValuePill(isDrawn, owns: owns)
        }
        .onChange(of: owns) { _, nowOwns in
            syncValuePill(pillDrawn, owns: nowOwns)
        }
        .onChange(of: viewModel.valuePillOnScreen) { _, onScreen in
            if owns, !onScreen, pillDrawn { syncValuePill(true, owns: true) }
        }
        .onDisappear {
            if reportedValuePill {
                reportedValuePill = false
                if viewModel.toolOutline == nil, viewModel.activeBodyTool != .pattern,
                   viewModel.valuePillOnScreen {
                    viewModel.valuePillOnScreen = false
                }
            }
        }
    }

    private func syncValuePill(_ isDrawn: Bool, owns: Bool) {
        let otherToolOpen = viewModel.toolOutline != nil
            || (viewModel.activeBodyTool != nil && viewModel.activeBodyTool != .pattern)
        guard RingHandleOverlay.reportsPill(
            isDrawn: isDrawn, owns: owns, reported: reportedValuePill, toolOpen: otherToolOpen) else {
            if !owns, !isDrawn { reportedValuePill = false }
            return
        }
        reportedValuePill = isDrawn
        if viewModel.valuePillOnScreen != isDrawn { viewModel.valuePillOnScreen = isDrawn }
    }

    // MARK: Guides & Handles

    private func orbitRing(_ handle: RevolveHandleState, cam: any ViewportCameraControl) -> some View {
        let steps = 72
        let pts = (0...steps).compactMap {
            cam.worldToScreenPoint(handle.point(atDegrees: Double($0) / Double(steps) * 360))
        }
        let color = PatternGizmoOverlay.guideLineColor(darkCanvas: viewModel.darkCanvas)
        return Group {
            if pts.count > 8 {
                Path { $0.addLines(pts) }
                    .stroke(color.opacity(0.85), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [5, 4]))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func radialGuide(from center: CGPoint, to handle: CGPoint) -> some View {
        let color = PatternGizmoOverlay.guideLineColor(darkCanvas: viewModel.darkCanvas)
        return Path { p in
            p.move(to: center)
            p.addLine(to: handle)
        }
        .stroke(color.opacity(0.85), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [4, 4]))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func centerDot(at pt: CGPoint, active: Bool) -> some View {
        ZStack {
            MoveGizmoOverlay.pivotDotGraphic
                .overlay {
                    if active {
                        Circle()
                            .stroke(Color.blue, lineWidth: 2)
                            .frame(width: MoveGizmoOverlay.pivotRadius * 2 + 4,
                                   height: MoveGizmoOverlay.pivotRadius * 2 + 4)
                    }
                }
            Color.clear
                .frame(width: 44, height: 44)
                .accessibilityElement()
                .accessibilityIdentifier("CircularPatternCenterDot")
        }
        .position(pt)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func ringSlab(_ ring: ScreenRing, lit: Bool, identifier: String) -> some View {
        ZStack {
            if let faces = ring.faces, let eye = ring.eye {
                MoveGizmoOverlay.slabView(faces, lit: lit, eye: eye, up: SIMD3(0, 1, 0))
                    .allowsHitTesting(false)
            }
            Color.clear
                .frame(width: 52, height: 52)
                .position(ring.point)
                .allowsHitTesting(false)
                .accessibilityElement()
                .accessibilityIdentifier(identifier)
                .accessibilityValue(lit ? "active" : "")
        }
    }

    // MARK: Radial Badges

    private static let badgeGap: CGFloat = 28
    private static let fieldGap: CGFloat = 92

    @ViewBuilder
    private func badges(_ state: CircularPatternState, center: CGPoint, handle: CGPoint,
                        editing: CircularPatternField?, size: CGSize) -> some View {
        let dx = handle.x - center.x, dy = handle.y - center.y
        let len = hypot(dx, dy)
        let direction = len > 1e-3 ? CGVector(dx: dx / len, dy: dy / len) : CGVector(dx: 1, dy: 0)

        if let editing {
            let spot = CGPoint(x: handle.x + direction.dx * Self.fieldGap,
                               y: handle.y + direction.dy * Self.fieldGap)
            ArrowValueField(
                placeholder: editing == .quantity ? "×" : "°",
                identifier: editing == .quantity
                    ? "CircularPatternQuantityArrowField" : "CircularPatternAngleArrowField",
                initial: initialText(state, field: editing),
                commit: { viewModel.commitCircularPatternField($0) })
                .position(MoveDistanceOverlay.clearOfKeyboard(spot, in: size))
        } else {
            let angle = PatternGizmoOverlay.uprightAngle(direction)
            let along = cos(angle) * Double(direction.dx) + sin(angle) * Double(direction.dy)
            let outward = along > 0
            badgeRow(state, outward: outward, angle: angle)
                .fixedSize()
                .frame(width: 0, alignment: outward ? .leading : .trailing)
                .offset(x: outward ? Self.badgeGap : -Self.badgeGap)
                .rotationEffect(.radians(angle))
                .position(handle)
        }
    }

    private func badgeRow(_ state: CircularPatternState, outward: Bool, angle: Double) -> some View {
        let showOptions = viewModel.toolOptionsLocation == .valuePill && viewModel.toolHasOptions
        return HStack(spacing: 6) {
            if showOptions, !outward {
                ToolOptionsButton(viewModel: viewModel)
                    .rotationEffect(.radians(-angle))
            }
            Menu {
                Picker(L("Angle Type"), selection: Binding(
                    get: { state.angleType },
                    set: { viewModel.setCircularPatternAngleType($0) })) {
                    ForEach([PatternDirection.DistanceType.total, .spacing], id: \.self) {
                        Text(BodyToolOptionsForm.distanceTypeName($0)).tag($0)
                    }
                }
            } label: {
                badge(BodyToolOptionsForm.distanceTypeName(state.angleType), menu: true)
            }
            .accessibilityIdentifier("CircularPatternAngleTypeBadge")

            Button { viewModel.beginCircularPatternFieldEdit(.angle) } label: {
                badge(Self.formattedDegrees(state.angleDegrees))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("CircularPatternAngleBadge")

            Button { viewModel.beginCircularPatternFieldEdit(.quantity) } label: {
                badge("\(state.count)×")
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("CircularPatternQuantityBadge")

            if showOptions, outward {
                ToolOptionsButton(viewModel: viewModel)
                    .rotationEffect(.radians(-angle))
            }
        }
    }

    private func initialText(_ state: CircularPatternState, field: CircularPatternField) -> String {
        switch field {
        case .quantity: return "\(state.count)"
        case .angle:
            let rounded = (state.angleDegrees * 10).rounded() / 10
            return rounded.truncatingRemainder(dividingBy: 1) == 0
                ? String(format: "%.0f", rounded)
                : String(format: "%.1f", rounded)
        }
    }

    nonisolated static func formattedDegrees(_ degrees: Double) -> String {
        let rounded = (degrees * 10).rounded() / 10
        let clean = abs(rounded) < 1e-9 ? 0 : rounded
        if clean.truncatingRemainder(dividingBy: 1) == 0 {
            return String(format: "%.0f°", clean)
        }
        return String(format: "%.1f°", clean)
    }

    private func badge(_ text: String, menu: Bool = false) -> some View {
        let style = PatternGizmoOverlay.badgeStyle(active: true)
        return HStack(spacing: 3) {
            Text(text)
                .font(.caption.weight(.semibold))
                .monospacedDigit()
            if menu { Image(systemName: "chevron.down").font(.system(size: 8)) }
        }
        .padding(.horizontal, 9)
        .frame(minWidth: 44, minHeight: 32)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(style.border, lineWidth: style.borderWidth))
        .foregroundStyle(style.foreground)
        .contentShape(Rectangle())
    }
}
