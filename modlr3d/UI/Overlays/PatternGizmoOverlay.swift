//
//  PatternGizmoOverlay.swift
//  modlr3d
//
//  Pattern – Linear's three arrows and their badges. Each arrow is the move
//  gizmo's single-headed 3D arrow, lit blue when active, with a dashed line
//  back to the sources' centre. Beside a used (or the active) arrow, laid
//  along it and never upside down: the distance type menu, the distance
//  and the quantity. The viewport grabs the arrows at `arrowScreenPoints`,
//  the same projected points drawn here.
//

import SwiftUI
import simd

struct PatternGizmoOverlay: View {
    @Bindable var viewModel: EditorViewModel
    @State private var reportedValuePill = false

    /// One arrow, projected.
    struct ScreenArrow {
        var arrow: EditorViewModel.LinearPatternArrow
        var point: CGPoint
        /// Unit screen direction the arrow points.
        var direction: CGVector
        var faces: [MoveGizmoOverlay.ProjectedFace]?
        var eye: SIMD3<Float>?
    }

    /// Where each arrow is drawn and grabbed on screen.
    @MainActor
    static func arrowScreenPoints(_ viewModel: EditorViewModel,
                                  control: any ViewportCameraControl) -> [(index: Int, point: CGPoint)] {
        screenArrows(viewModel, control: control, withFaces: false).map { ($0.arrow.index, $0.point) }
    }

    @MainActor
    static func screenArrows(_ viewModel: EditorViewModel, control: any ViewportCameraControl,
                             withFaces: Bool = true) -> [ScreenArrow] {
        guard viewModel.isLinearPatternOpen, let centre = viewModel.linearPatternCentre else { return [] }
        let unit = control.gizmoWorldScale(at: SIMD3<Float>(centre))
        let eye = control.cameraEyePosition.map { SIMD3<Float>($0) }
        return viewModel.linearPatternArrows(unit: Double(unit)).compactMap { arrow in
            guard let p = control.worldToScreenPoint(arrow.centre),
                  let q = control.worldToScreenPoint(arrow.centre + arrow.direction * Double(unit) * 0.1)
            else { return nil }
            let dx = q.x - p.x, dy = q.y - p.y, len = hypot(dx, dy)
            let direction = len > 1e-6 ? CGVector(dx: dx / len, dy: dy / len) : CGVector(dx: 0, dy: -1)
            var faces: [MoveGizmoOverlay.ProjectedFace]?
            if withFaces, let eye,
               let slab = GizmoSlab.patternArrow(centre: SIMD3<Float>(arrow.centre),
                                                 axis: SIMD3<Float>(arrow.direction), eye: eye, unit: unit) {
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
        let owns = viewModel.isLinearPatternOpen
        let cam = owns ? viewModel.cameraControl : nil
        let origin: CGPoint? = if let cam, let centre = viewModel.linearPatternCentre {
            cam.worldToScreenPoint(centre)
        } else {
            nil
        }
        let arrows: [ScreenArrow] = if origin != nil, let cam {
            Self.screenArrows(viewModel, control: cam)
        } else {
            []
        }
        let editing = owns ? viewModel.patternState?.linearEditing : nil
        let dragging = owns ? viewModel.linearPatternDragIndex : nil
        let busy = editing?.index ?? dragging
        let activeBadgeShown = editing == nil && arrows.contains { a in
            a.arrow.isActive && (busy == nil || busy == a.arrow.index)
        }
        let pillDrawn = origin != nil && activeBadgeShown
        Group {
            if let origin {
                GeometryReader { geo in
                    ZStack {
                        ForEach(arrows, id: \.arrow.index) { a in
                            guide(from: origin, to: a)
                            slab(a)
                        }
                        originDot(at: origin)
                        ForEach(arrows, id: \.arrow.index) { a in
                            if a.arrow.isUsed || a.arrow.isActive, busy == nil || busy == a.arrow.index {
                                badges(a, editing: editing, size: geo.size)
                            }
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

    // MARK: Arrow

    /// The dashed line from the centre, ending in a small arrowhead.
    private func guide(from origin: CGPoint, to a: ScreenArrow) -> some View {
        let tail = CGPoint(x: a.point.x - a.direction.dx * 18, y: a.point.y - a.direction.dy * 18)
        let ux = a.direction.dx, uy = a.direction.dy
        let head = Path { p in
            p.move(to: CGPoint(x: tail.x + ux * 6, y: tail.y + uy * 6))
            p.addLine(to: CGPoint(x: tail.x - ux * 2 - uy * 4, y: tail.y - uy * 2 + ux * 4))
            p.addLine(to: CGPoint(x: tail.x - ux * 2 + uy * 4, y: tail.y - uy * 2 - ux * 4))
            p.closeSubpath()
        }
        let color = Self.guideLineColor(darkCanvas: viewModel.darkCanvas)
        return ZStack {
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

    /// The centre dot where all three pattern axis guides originate.
    private func originDot(at origin: CGPoint) -> some View {
        Circle()
            .fill(Color.white)
            .overlay(Circle().stroke(Self.guideLineColor(darkCanvas: viewModel.darkCanvas), lineWidth: 1.5))
            .frame(width: 8, height: 8)
            .position(origin)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    /// Axis guide colour: near-white on dark canvas, medium grey on light canvas.
    nonisolated static func guideLineColor(darkCanvas: Bool) -> Color {
        darkCanvas ? Color(white: 0.96, opacity: 0.9) : Color(white: 0.45, opacity: 0.85)
    }

    @ViewBuilder
    private func slab(_ a: ScreenArrow) -> some View {
        ZStack {
            if let faces = a.faces, let eye = a.eye {
                MoveGizmoOverlay.slabView(faces, lit: a.arrow.isActive, eye: eye, up: SIMD3(0, 1, 0))
                    .allowsHitTesting(false)
            }
            // Un-rotated marker at the grab point, for UI tests.
            Color.clear
                .frame(width: 52, height: 52)
                .position(a.point)
                .allowsHitTesting(false)
                .accessibilityElement()
                .accessibilityIdentifier("PatternArrow\(a.arrow.index + 1)")
                .accessibilityValue(a.arrow.isActive ? "active" : "")
        }
    }

    // MARK: Badges

    /// Screen gap from the arrow's middle to the nearest badge, clear of
    /// the arrow so it can still be grabbed.
    private static let badgeGap: CGFloat = 30
    /// From the arrow's middle to the typing field's centre.
    private static let fieldGap: CGFloat = 92

    @ViewBuilder
    private func badges(_ a: ScreenArrow, editing: LinearPatternField?, size: CGSize) -> some View {
        let i = a.arrow.index
        if let editing, editing.index == i {
            let spot = CGPoint(x: a.point.x + a.direction.dx * Self.fieldGap,
                               y: a.point.y + a.direction.dy * Self.fieldGap)
            ArrowValueField(
                placeholder: editing.isQuantity ? "×" : AppSettings.shared.unit.symbol,
                identifier: editing.isQuantity ? "PatternQuantityArrowField\(i + 1)" : "PatternDistanceArrowField\(i + 1)",
                initial: initialText(i, quantity: editing.isQuantity),
                commit: { viewModel.commitLinearPatternField($0) })
                .position(MoveDistanceOverlay.clearOfKeyboard(spot, in: size))
        } else if let d = viewModel.linearPattern?.directions[i] {
            let angle: Double = Self.uprightAngle(a.direction)
            let along: Double = cos(angle) * Double(a.direction.dx) + sin(angle) * Double(a.direction.dy)
            let outward = along > 0
            badgeRow(i, d, active: a.arrow.isActive, outward: outward, angle: angle)
                .fixedSize()
                // Grown outwards from the arrow whatever the text's width, then
                // turned about the arrow's middle.
                .frame(width: 0, alignment: outward ? .leading : .trailing)
                .offset(x: outward ? Self.badgeGap : -Self.badgeGap)
                .rotationEffect(.radians(angle))
                .position(a.point)
        }
    }

    private func badgeRow(_ i: Int, _ d: LinearPatternState.Direction, active: Bool,
                          outward: Bool, angle: Double) -> some View {
        let showOptions = active && viewModel.toolOptionsLocation == .valuePill && viewModel.toolHasOptions
        return HStack(spacing: 6) {
            if showOptions, !outward {
                ToolOptionsButton(viewModel: viewModel)
                    .rotationEffect(.radians(-angle))
            }
            Menu {
                Picker(L("Distance Type"), selection: Binding(
                    get: { d.distanceType },
                    set: { viewModel.setLinearPatternDistanceType(i, $0) })) {
                    ForEach([PatternDirection.DistanceType.spacing, .total], id: \.self) {
                        Text(BodyToolOptionsForm.distanceTypeName($0)).tag($0)
                    }
                }
            } label: {
                badge(BodyToolOptionsForm.distanceTypeName(d.distanceType), menu: true, active: active)
            }
            .accessibilityIdentifier("PatternDistanceTypeBadge\(i + 1)")
            Button { viewModel.beginLinearPatternFieldEdit(i, quantity: false) } label: {
                badge(AppSettings.shared.unit.compactLengthString(fromMM: d.distance), active: active)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("PatternDistanceBadge\(i + 1)")
            Button { viewModel.beginLinearPatternFieldEdit(i, quantity: true) } label: {
                badge("\(d.count)×", active: active)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("PatternQuantityBadge\(i + 1)")
            if showOptions, outward {
                ToolOptionsButton(viewModel: viewModel)
                    .rotationEffect(.radians(-angle))
            }
        }
    }

    /// The arrow's screen angle, folded so text never reads upside down.
    /// It folds 10° past upright, so an arrow near vertical (Y in most
    /// views) does not flip its text as the camera moves.
    nonisolated static func uprightAngle(_ direction: CGVector) -> Double {
        var angle = atan2(Double(direction.dy), Double(direction.dx))
        let limit = 80 * Double.pi / 180
        if angle > limit { angle -= .pi }
        if angle <= limit - .pi { angle += .pi }
        return angle
    }

    private func initialText(_ i: Int, quantity: Bool) -> String {
        guard let d = viewModel.linearPattern?.directions[i] else { return "" }
        if quantity { return "\(d.count)" }
        let unit = AppSettings.shared.unit
        return String(format: "%.\(unit.lengthDecimals)f", unit.display(fromMM: d.distance))
    }

    struct BadgeStyle: Equatable {
        var foreground: Color
        var border: Color
        var borderWidth: CGFloat
    }

    /// Active direction's badges highlight in blue; inactive directions stay
    /// neutral so the active axis reads at a glance.
    nonisolated static func badgeStyle(active: Bool) -> BadgeStyle {
        if active {
            return BadgeStyle(foreground: .blue, border: .blue, borderWidth: 1.5)
        }
        return BadgeStyle(foreground: .primary, border: Color.primary.opacity(0.22), borderWidth: 1)
    }

    private func badge(_ text: String, menu: Bool = false, active: Bool) -> some View {
        let style = Self.badgeStyle(active: active)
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

extension GizmoSlab {
    /// The move gizmo's single-headed arrow, centred on `centre` and
    /// pointing along `axis`, `unit` world units per gizmo unit. When
    /// `planeNormal` is supplied (unit normal of a planar path), the slab lies
    /// strictly flat in that plane and never tilts toward the camera as the
    /// view orbits. Otherwise it lies in the plane through its axis that faces
    /// `eye` most squarely (nil when the eye looks straight down the axis).
    static func patternArrow(centre: SIMD3<Float>, axis rawAxis: SIMD3<Float>, eye: SIMD3<Float>,
                             unit: Float, thickness: Float = defaultThickness,
                             planeNormal rawPlaneNormal: SIMD3<Float>? = nil) -> GizmoSlab? {
        guard simd_length_squared(rawAxis) > 1e-12, unit > 0 else { return nil }
        let a = simd_normalize(rawAxis)
        let toEye = eye - centre
        let toEyeLen = simd_length(toEye)
        let normal: SIMD3<Float>
        if let rawPlaneNormal {
            let ortho = rawPlaneNormal - a * simd_dot(rawPlaneNormal, a)
            if simd_length_squared(ortho) > 1e-8 {
                var n = simd_normalize(ortho)
                if simd_dot(n, toEye) < 0 { n = -n }
                normal = n
            } else {
                let facing = toEye - a * simd_dot(toEye, a)
                guard simd_length(facing) > 1e-6 * max(toEyeLen, 1) else { return nil }
                normal = simd_normalize(facing)
            }
        } else {
            let facing = toEye - a * simd_dot(toEye, a)
            guard simd_length(facing) > 1e-6 * max(toEyeLen, 1) else { return nil }
            normal = simd_normalize(facing)
        }
        let across = simd_cross(normal, a)
        let tip = centre + a * (arrowLength / 2 * unit)
        func pt(_ along: Float, _ side: Float) -> SIMD3<Float> { tip + (a * along + across * side) * unit }
        let corners = [
            pt(0, 0), pt(-arrowHeadLength, arrowHeadHalf), pt(-arrowHeadLength, arrowShaftHalf),
            pt(-arrowLength, arrowShaftHalf), pt(-arrowLength, -arrowShaftHalf),
            pt(-arrowHeadLength, -arrowShaftHalf), pt(-arrowHeadLength, -arrowHeadHalf),
        ]
        return GizmoSlab(outline: rounded(corners, radius: 0.018 * unit, normal: normal),
                         normal: normal, thickness: thickness * unit)
    }
}
