//
//  PathPatternGizmoOverlay.swift
//  modlr3d
//
//  Pattern – Along Path's on-canvas gizmo and badges. In Spacing mode, draws
//  an origin dot, dashed initial-tangent guide, blue-lit 3D drag arrow slab,
//  and three upright badges (Distance Type, Distance, Quantity). In Total mode,
//  hides the drag arrow and displays two upright badges (Distance Type,
//  Quantity) beside the path start.
//

import SwiftUI
import simd

struct PathPatternGizmoOverlay: View {
    @Bindable var viewModel: EditorViewModel
    @State private var reportedValuePill = false

    struct ScreenArrow {
        var arrow: EditorViewModel.PathPatternArrow
        var origin: CGPoint
        var guideEnd: CGPoint?
        var point: CGPoint
        /// Unit screen direction the arrow points.
        var direction: CGVector
        var faces: [MoveGizmoOverlay.ProjectedFace]?
        var eye: SIMD3<Float>?
    }

    /// Where the Spacing drag arrow is drawn and grabbed on screen, or nil
    /// when not in Spacing mode or when the path is not yet valid.
    @MainActor
    static func arrowScreenPoint(_ viewModel: EditorViewModel,
                                 control: any ViewportCameraControl) -> CGPoint? {
        screenArrow(viewModel, control: control, withFaces: false)?.point
    }

    @MainActor
    static func screenArrow(_ viewModel: EditorViewModel, control: any ViewportCameraControl,
                            withFaces: Bool = true) -> ScreenArrow? {
        guard viewModel.isPathPatternOpen,
              let origin = viewModel.pathPattern?.pathStartPoint else { return nil }
        let unit = control.gizmoWorldScale(at: SIMD3<Float>(origin))
        guard unit > 0, let arrow = viewModel.pathPatternArrow(unit: Double(unit)),
              let originPt = control.worldToScreenPoint(arrow.origin),
              let p = control.worldToScreenPoint(arrow.centre),
              let q = control.worldToScreenPoint(arrow.centre + arrow.direction * Double(unit) * 0.1)
        else { return nil }
        let dx = q.x - p.x, dy = q.y - p.y, len = hypot(dx, dy)
        let direction = len > 1e-6 ? CGVector(dx: dx / len, dy: dy / len) : CGVector(dx: 0, dy: -1)
        let shaftBack = Double(GizmoSlab.arrowLength) * 0.68 * Double(unit)
        let centreDist = simd_distance(arrow.origin, arrow.centre)
        let guideEndWorld = centreDist > shaftBack + 1e-6
            ? arrow.centre - arrow.direction * shaftBack
            : nil
        let guideEnd = guideEndWorld.flatMap { control.worldToScreenPoint($0) }
        let eye = control.cameraEyePosition.map { SIMD3<Float>($0) }
        let planeNormal = arrow.planeNormal.map { SIMD3<Float>($0) }
        var faces: [MoveGizmoOverlay.ProjectedFace]?
        if withFaces, let eye,
           let slab = GizmoSlab.patternArrow(centre: SIMD3<Float>(arrow.centre),
                                             axis: SIMD3<Float>(arrow.direction), eye: eye, unit: unit,
                                             planeNormal: planeNormal) {
            var out: [MoveGizmoOverlay.ProjectedFace] = []
            for face in slab.visibleFaces(eye: eye) {
                let pts = face.points.compactMap { control.worldToScreenPoint(SIMD3<Double>($0)) }
                guard pts.count == face.points.count else { out = []; break }
                out.append(MoveGizmoOverlay.ProjectedFace(
                    path: Path { $0.addLines(pts); $0.closeSubpath() }, face: face))
            }
            faces = out.isEmpty ? nil : out
        }
        return ScreenArrow(arrow: arrow, origin: originPt, guideEnd: guideEnd, point: p,
                           direction: direction, faces: faces, eye: eye)
    }

    struct TotalBadgeAnchor {
        var point: CGPoint
        var direction: CGVector
    }

    @MainActor
    static func totalBadgeAnchor(_ viewModel: EditorViewModel, state: PathPatternState,
                                 control: any ViewportCameraControl) -> TotalBadgeAnchor? {
        guard state.distanceType == .total,
              let origin = state.pathStartPoint else { return nil }
        let unit = Double(control.gizmoWorldScale(at: SIMD3<Float>(origin)))
        guard unit > 0,
              let anchor = viewModel.pathPatternTotalBadgeAnchor(unit: unit),
              let pt = control.worldToScreenPoint(anchor.point),
              let q = control.worldToScreenPoint(anchor.point + anchor.direction * unit * 0.1)
        else { return nil }
        let dx = q.x - pt.x, dy = q.y - pt.y, len = hypot(dx, dy)
        let dir = len > 1e-6 ? CGVector(dx: dx / len, dy: dy / len) : CGVector(dx: 1, dy: 0)
        return TotalBadgeAnchor(point: pt, direction: dir)
    }

    var body: some View {
        let _ = viewModel.cameraEpoch
        let owns = viewModel.isPathPatternOpen
        let state = owns ? viewModel.pathPattern : nil
        let validState = state?.hasValidPath == true ? state : nil
        let cam = validState != nil ? viewModel.cameraControl : nil
        // Project BEFORE `GeometryReader` so the closure captures fresh
        // screen coordinates on every `cameraEpoch` tick (otherwise SwiftUI
        // sees unchanged closure captures and freezes the overlay on orbit).
        let arrow: ScreenArrow? = if let s = validState, s.distanceType == .spacing, let cam {
            Self.screenArrow(viewModel, control: cam)
        } else {
            nil
        }
        let totalAnchor: TotalBadgeAnchor? = if let s = validState, s.distanceType == .total, let cam {
            Self.totalBadgeAnchor(viewModel, state: s, control: cam)
        } else {
            nil
        }
        let editing = owns ? viewModel.patternState?.pathEditing : nil
        let pillDrawn = validState != nil && editing == nil && (arrow != nil || totalAnchor != nil)
        Group {
            if let state = validState {
                GeometryReader { geo in
                    ZStack {
                        if let arrow {
                            guide(from: arrow.origin, to: arrow)
                            slab(arrow)
                            originDot(at: arrow.origin)
                            badges(state, anchor: arrow.point, direction: arrow.direction,
                                   editing: editing, size: geo.size)
                        } else if let totalAnchor {
                            badges(state, anchor: totalAnchor.point, direction: totalAnchor.direction,
                                   editing: editing, size: geo.size)
                        }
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

    // MARK: Guide & Arrow

    @ViewBuilder
    private func guide(from origin: CGPoint, to a: ScreenArrow) -> some View {
        if let tail = a.guideEnd {
            let gx = tail.x - origin.x, gy = tail.y - origin.y, gLen = hypot(gx, gy)
            if gLen > 8 {
                let ux = gx / gLen, uy = gy / gLen
                let head = Path { p in
                    p.move(to: CGPoint(x: tail.x + ux * 6, y: tail.y + uy * 6))
                    p.addLine(to: CGPoint(x: tail.x - ux * 2 - uy * 4, y: tail.y - uy * 2 + ux * 4))
                    p.addLine(to: CGPoint(x: tail.x - ux * 2 + uy * 4, y: tail.y - uy * 2 - ux * 4))
                    p.closeSubpath()
                }
                let color = PatternGizmoOverlay.guideLineColor(darkCanvas: viewModel.darkCanvas)
                ZStack {
                    Path { p in
                        p.move(to: origin)
                        p.addLine(to: tail)
                    }
                    .stroke(color, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [4, 4]))
                    head.fill(color)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
    }

    private func originDot(at origin: CGPoint) -> some View {
        Circle()
            .fill(Color.white)
            .overlay(Circle().stroke(PatternGizmoOverlay.guideLineColor(darkCanvas: viewModel.darkCanvas), lineWidth: 1.5))
            .frame(width: 8, height: 8)
            .position(origin)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private func slab(_ a: ScreenArrow) -> some View {
        ZStack {
            if let faces = a.faces, let eye = a.eye {
                MoveGizmoOverlay.slabView(faces, lit: true, eye: eye, up: SIMD3(0, 1, 0))
                    .allowsHitTesting(false)
            }
            Color.clear
                .frame(width: 52, height: 52)
                .position(a.point)
                .allowsHitTesting(false)
                .accessibilityElement()
                .accessibilityIdentifier("PathPatternArrow")
                .accessibilityValue(a.arrow.isUsed ? "active" : "")
        }
    }

    // MARK: Badges

    private static let badgeGap: CGFloat = 30
    private static let fieldGap: CGFloat = 92

    @ViewBuilder
    private func badges(_ state: PathPatternState, anchor: CGPoint, direction: CGVector,
                        editing: PathPatternField?, size: CGSize) -> some View {
        if let editing {
            let spot = CGPoint(x: anchor.x + direction.dx * Self.fieldGap,
                               y: anchor.y + direction.dy * Self.fieldGap)
            ArrowValueField(
                placeholder: editing == .quantity ? "×" : AppSettings.shared.unit.symbol,
                identifier: editing == .quantity
                    ? "PathPatternQuantityArrowField" : "PathPatternDistanceArrowField",
                initial: initialText(state, field: editing),
                commit: { viewModel.commitPathPatternField($0) })
                .position(MoveDistanceOverlay.clearOfKeyboard(spot, in: size))
        } else {
            let angle = PatternGizmoOverlay.uprightAngle(direction)
            let along = cos(angle) * Double(direction.dx) + sin(angle) * Double(direction.dy)
            let outward = along > 0
            let gap: CGFloat = state.distanceType == .spacing ? Self.badgeGap : 10
            badgeRow(state, outward: outward, angle: angle)
                .fixedSize()
                .frame(width: 0, alignment: outward ? .leading : .trailing)
                .offset(x: outward ? gap : -gap)
                .rotationEffect(.radians(angle))
                .position(anchor)
        }
    }

    private func badgeRow(_ state: PathPatternState, outward: Bool, angle: Double) -> some View {
        let showOptions = viewModel.toolOptionsLocation == .valuePill && viewModel.toolHasOptions
        return HStack(spacing: 6) {
            if showOptions, !outward {
                ToolOptionsButton(viewModel: viewModel)
                    .rotationEffect(.radians(-angle))
            }
            Menu {
                Picker(L("Distance Type"), selection: Binding(
                    get: { state.distanceType },
                    set: { viewModel.setPathPatternDistanceType($0) })) {
                    ForEach([PatternDirection.DistanceType.total, .spacing], id: \.self) {
                        Text(BodyToolOptionsForm.distanceTypeName($0)).tag($0)
                    }
                }
            } label: {
                badge(BodyToolOptionsForm.distanceTypeName(state.distanceType), menu: true)
            }
            .accessibilityIdentifier("PathPatternDistanceTypeBadge")

            if state.distanceType == .spacing {
                Button { viewModel.beginPathPatternFieldEdit(.spacing) } label: {
                    badge(AppSettings.shared.unit.compactLengthString(fromMM: state.spacing))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("PathPatternDistanceBadge")
            }

            Button { viewModel.beginPathPatternFieldEdit(.quantity) } label: {
                badge("\(state.count)×")
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("PathPatternQuantityBadge")

            if showOptions, outward {
                ToolOptionsButton(viewModel: viewModel)
                    .rotationEffect(.radians(-angle))
            }
        }
    }

    private func initialText(_ state: PathPatternState, field: PathPatternField) -> String {
        switch field {
        case .quantity: return "\(state.count)"
        case .spacing:
            let unit = AppSettings.shared.unit
            return String(format: "%.\(unit.lengthDecimals)f", unit.display(fromMM: state.spacing))
        }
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
