//
//  LoftGizmoOverlay.swift
//  modlr3d
//
//  Loft's end handles. At each end a badge on the rim of the section's
//  outer loop reads its continuity (G0, G1, Normal) and opens a menu of the
//  three. Off G0 the end also has Extrude's straight double arrow along the
//  wall there, a third of the neighbouring span times the magnitude out from
//  the rim, so pulling it away from the section bulges the loft; its value
//  pill reads the magnitude and opens typed entry. All red while the loft
//  can't be built.
//
//  Badges and pills are nudged apart so they never sit on each other or on
//  an arrow. The viewport grabs an arrow at `arrowScreenPoint`, the point
//  drawn.
//

import SwiftUI
import simd

struct LoftGizmoOverlay: View {
    @Bindable var viewModel: EditorViewModel

    private static let badgeFloat: CGFloat = 30
    private static let pillFloat: CGFloat = 46
    static let badgeSize = CGSize(width: 84, height: 28)
    static let pillSize = CGSize(width: 58, height: 26)
    /// With the options button past its trailing edge (the pill stays centred).
    static let pillWithOptionsSize = CGSize(width: 58 + 2 * 34, height: 28)
    static let arrowSize = CGSize(width: 52, height: 52)

    /// Where an end's arrow is drawn and grabbed on screen.
    static func arrowScreenPoint(_ handle: LoftEndHandle, control: any ViewportCameraControl) -> CGPoint? {
        handle.tip.flatMap { control.worldToScreenPoint($0) }
    }

    private struct Drawn {
        var handle: LoftEndHandle
        var rim: CGPoint
        var badge: CGPoint
        var arrow: CGPoint?
        var faces: [MoveGizmoOverlay.ProjectedFace]?
        var eye: SIMD3<Float>?
        var pill: CGPoint?
    }

    /// Two arrows, one options button: beside the end's pill, else the start's.
    static func optionsSide(_ sides: [LoftEndSide]) -> LoftEndSide? {
        sides.contains(.end) ? .end : sides.first
    }

    private var showsOptions: Bool {
        viewModel.toolOptionsLocation == .valuePill && viewModel.toolHasOptions
    }

    private func drawn(in size: CGSize) -> [Drawn] {
        guard let cam = viewModel.cameraControl else { return [] }
        var out: [Drawn] = []
        for handle in viewModel.loftEndHandles {
            guard let rim = cam.worldToScreenPoint(handle.rim) else { continue }
            var outward = CGVector(dx: 0, dy: -1)
            if let centre = cam.worldToScreenPoint(handle.centre) {
                let dx = rim.x - centre.x, dy = rim.y - centre.y
                let len = hypot(dx, dy)
                if len > 1 { outward = CGVector(dx: dx / len, dy: dy / len) }
            }
            let badge = CGPoint(x: rim.x + outward.dx * Self.badgeFloat, y: rim.y + outward.dy * Self.badgeFloat)
            var item = Drawn(handle: handle, rim: rim, badge: badge)
            if let tip = handle.tip, let direction = handle.direction, let arrow = cam.worldToScreenPoint(tip) {
                item.arrow = arrow
                let tf = SIMD3<Float>(Float(tip.x), Float(tip.y), Float(tip.z))
                if let e = cam.cameraEyePosition {
                    let eye = SIMD3<Float>(Float(e.x), Float(e.y), Float(e.z))
                    item.eye = eye
                    if let slab = GizmoSlab.pullArrow(
                        centre: tf, axis: SIMD3<Float>(Float(direction.x), Float(direction.y), Float(direction.z)),
                        eye: eye, unit: cam.gizmoWorldScale(at: tf)) {
                        item.faces = RevolveGizmoOverlay.projectFaces(slab, eye: eye, cam: cam)
                    }
                }
                // Beside the arrow, square to it on screen, away from the badge.
                var side = CGVector(dx: 0, dy: 1)
                if let b = cam.worldToScreenPoint(tip + direction * max(handle.unit * 0.1, 1e-3)) {
                    let dx = b.x - arrow.x, dy = b.y - arrow.y
                    let len = hypot(dx, dy)
                    if len > 1e-3 { side = CGVector(dx: -dy / len, dy: dx / len) }
                }
                if side.dx * (badge.x - arrow.x) + side.dy * (badge.y - arrow.y) > 0 {
                    side = CGVector(dx: -side.dx, dy: -side.dy)
                }
                item.pill = CGPoint(x: arrow.x + side.dx * Self.pillFloat, y: arrow.y + side.dy * Self.pillFloat)
            }
            out.append(item)
        }
        // Keep badges and pills off each other and off the arrows.
        var boxes: [LoftOverlayLayout.Box] = []
        for d in out {
            if let arrow = d.arrow { boxes.append(.init(centre: arrow, size: Self.arrowSize, movable: false)) }
        }
        let options = showsOptions ? Self.optionsSide(shownPills(out)) : nil
        for d in out {
            boxes.append(.init(centre: d.badge, size: Self.badgeSize, movable: true))
            if let pill = d.pill {
                boxes.append(.init(centre: pill,
                                   size: d.handle.side == options ? Self.pillWithOptionsSize : Self.pillSize,
                                   movable: true))
            }
        }
        let placed = LoftOverlayLayout.separate(boxes, in: CGRect(origin: .zero, size: size))
        var k = out.compactMap(\.arrow).count
        for i in out.indices {
            out[i].badge = placed[k]
            k += 1
            if out[i].pill != nil {
                out[i].pill = placed[k]
                k += 1
            }
        }
        return out
    }

    /// The ends whose value pill is up (not open as a field).
    private func shownPills(_ items: [Drawn]) -> [LoftEndSide] {
        items.filter { $0.pill != nil && $0.handle.side != viewModel.editingLoftMagnitude }.map(\.handle.side)
    }

    var body: some View {
        let _ = viewModel.cameraEpoch
        GeometryReader { geo in
            let items = drawn(in: geo.size)
            let optionsSide = Self.optionsSide(shownPills(items))
            ZStack {
                ForEach(items, id: \.handle.side) { d in
                    let color = d.handle.isValid ? RevolveGizmoOverlay.validColor : RevolveGizmoOverlay.invalidColor
                    guide(d, color: color)
                    if viewModel.editingLoftMagnitude != d.handle.side { arrow(d) }
                    badge(d.handle).position(d.badge)
                    if let pill = d.pill {
                        let editing = viewModel.editingLoftMagnitude == d.handle.side
                        valuePill(d.handle, withOptions: d.handle.side == optionsSide)
                            .position(editing ? MoveDistanceOverlay.clearOfKeyboard(pill, in: geo.size) : pill)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .reportsOptionsPlace(viewModel, drawn: optionsSide != nil,
                                 owns: viewModel.toolOutline != nil && viewModel.mode == .pickingLoftProfiles)
        }
        // Full-screen: `worldToScreenPoint` is in the Metal view's space.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
    }

    private static func name(_ side: LoftEndSide) -> String { side == .start ? "Start" : "End" }

    private func guide(_ d: Drawn, color: Color) -> some View {
        Path { path in
            if let arrow = d.arrow {
                path.move(to: d.rim)
                path.addLine(to: arrow)
            }
        }
        .stroke(color.opacity(0.8), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [6, 5]))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func arrow(_ d: Drawn) -> some View {
        ZStack {
            if let faces = d.faces, let eye = d.eye {
                ZStack(alignment: .topLeading) {
                    ForEach(faces.indices, id: \.self) { i in
                        let fill = ExtrudeGizmoOverlay.handleColor(faces[i].face, valid: d.handle.isValid, eye: eye)
                        ZStack {
                            faces[i].path.fill(fill)
                            faces[i].path.stroke(fill, lineWidth: 0.6)
                        }
                    }
                }
                .allowsHitTesting(false)
            }
            if let arrow = d.arrow {
                // The grab point, for UI tests (drags reach the viewport).
                Color.clear
                    .frame(width: Self.arrowSize.width, height: Self.arrowSize.height)
                    .contentShape(Rectangle())
                    .position(arrow)
                    .allowsHitTesting(false)
                    .accessibilityElement()
                    .accessibilityIdentifier("Loft\(Self.name(d.handle.side))Handle")
                    .accessibilityValue(d.handle.isValid ? "valid" : "invalid")
            }
        }
    }

    private func badge(_ handle: LoftEndHandle) -> some View {
        Menu {
            ForEach(LoftContinuity.allCases, id: \.self) { continuity in
                Button {
                    viewModel.setLoftContinuity(handle.side, continuity)
                } label: {
                    if continuity == handle.continuity {
                        Label(continuity.title, systemImage: "checkmark")
                    } else {
                        Text(continuity.title)
                    }
                }
                .accessibilityIdentifier("Loft\(Self.name(handle.side))Badge-\(continuity.rawValue)")
            }
        } label: {
            GizmoPillLabel(text: handle.continuity.badge, tone: handle.isValid ? .neutral : .failed, menu: true)
        }
        .disabled(viewModel.isComputingLoftCommit)
        .accessibilityLabel(handle.side == .start ? L("Start continuity") : L("End continuity"))
        .accessibilityValue(handle.continuity.badge)
        .accessibilityIdentifier("Loft\(Self.name(handle.side))Badge")
    }

    @ViewBuilder
    private func valuePill(_ handle: LoftEndHandle, withOptions: Bool) -> some View {
        let text = EditorViewModel.loftMagnitudeText(handle.magnitude)
        if viewModel.editingLoftMagnitude == handle.side {
            ArrowValueField(
                placeholder: "×", identifier: "Loft\(Self.name(handle.side))ValueField", initial: text,
                commit: { viewModel.commitLoftMagnitudeEdit(handle.side, $0) })
        } else {
            Button {
                viewModel.beginLoftMagnitudeEdit(handle.side)
            } label: {
                GizmoPillLabel(text: text, tone: handle.isValid ? .active : .failed)
            }
            .buttonStyle(.plain)
            .disabled(viewModel.isComputingLoftCommit)
            .accessibilityLabel(handle.side == .start ? L("Start magnitude") : L("End magnitude"))
            .accessibilityValue(text)
            .accessibilityIdentifier("Loft\(Self.name(handle.side))Value")
            .overlay(alignment: .trailing) {
                if withOptions, showsOptions {
                    ToolOptionsButton(viewModel: viewModel)
                        .fixedSize()
                        .offset(x: 28 + 6)
                }
            }
        }
    }
}

/// Moves overlay boxes apart: pure, for the loft's badges and pills.
nonisolated enum LoftOverlayLayout {
    struct Box {
        var centre: CGPoint
        var size: CGSize
        /// Fixed boxes (the arrows) push; movable ones are pushed.
        var movable: Bool

        var frame: CGRect {
            CGRect(x: centre.x - size.width / 2, y: centre.y - size.height / 2,
                   width: size.width, height: size.height)
        }
    }

    /// The boxes' centres after pushing overlapping ones apart (along the
    /// line between them), kept inside `bounds` when it is not empty.
    static func separate(_ input: [Box], in bounds: CGRect, gap: CGFloat = 4) -> [CGPoint] {
        var boxes = input
        for _ in 0..<24 {
            var moved = false
            for i in boxes.indices {
                for j in boxes.indices where j > i && (boxes[i].movable || boxes[j].movable) {
                    let a = boxes[i].frame.insetBy(dx: -gap / 2, dy: -gap / 2)
                    let b = boxes[j].frame.insetBy(dx: -gap / 2, dy: -gap / 2)
                    guard a.intersects(b) else { continue }
                    let overlapX = min(a.maxX, b.maxX) - max(a.minX, b.minX)
                    let overlapY = min(a.maxY, b.maxY) - max(a.minY, b.minY)
                    var dx = boxes[j].centre.x - boxes[i].centre.x
                    var dy = boxes[j].centre.y - boxes[i].centre.y
                    if abs(dx) < 1e-3 && abs(dy) < 1e-3 { dy = 1 }
                    // Out along the shorter overlap.
                    if overlapX < overlapY { dx = dx >= 0 ? overlapX : -overlapX; dy = 0 }
                    else { dy = dy >= 0 ? overlapY : -overlapY; dx = 0 }
                    let share: CGFloat = boxes[i].movable && boxes[j].movable ? 0.5 : 1
                    if boxes[j].movable {
                        boxes[j].centre.x += dx * share
                        boxes[j].centre.y += dy * share
                    }
                    if boxes[i].movable {
                        boxes[i].centre.x -= dx * share
                        boxes[i].centre.y -= dy * share
                    }
                    moved = true
                }
            }
            if !bounds.isEmpty {
                for i in boxes.indices where boxes[i].movable {
                    let hw = boxes[i].size.width / 2 + 8, hh = boxes[i].size.height / 2 + 8
                    boxes[i].centre.x = min(max(boxes[i].centre.x, bounds.minX + hw), max(bounds.maxX - hw, bounds.minX + hw))
                    boxes[i].centre.y = min(max(boxes[i].centre.y, bounds.minY + hh), max(bounds.maxY - hh, bounds.minY + hh))
                }
            }
            if !moved { break }
        }
        return boxes.map(\.centre)
    }
}
