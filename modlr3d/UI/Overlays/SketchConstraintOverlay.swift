//
//  SketchConstraintOverlay.swift
//  modlr3d
//
//  On-canvas constraint glyphs (plan §C3). Each symbolic constraint draws a
//  small code badge offset off its geometry (never overlapping the line or
//  dimension value labels), projected from world space each camera move via
//  `cameraEpoch`. Tapping a glyph selects the constraint (blue highlight);
//  Delete Constraint at the top of the constraints rail/menu (or Delete key)
//  then removes it (undoable) and re-solves. Mirrors `SketchDimensionOverlay`.
//

import SwiftUI

struct SketchConstraintOverlay: View {
    @Bindable var viewModel: EditorViewModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var hoveredConstraintID: UUID?

    /// Black on the light canvas, white on the dark one.
    private var ink: Color { colorScheme == .dark ? .white : .black }

    private static let badgeHitSize: CGFloat = 40
    static let badgeFootprint = CGSize(width: 34, height: 34)
    private static let lineClearance: CGFloat = 36
    private static let stackSpacing: CGFloat = 36

    var body: some View {
        // Reproject whenever the camera moves.
        let _ = viewModel.cameraEpoch
        // Mirrors `SketchDimensionOverlay`, including gating on content rather
        // than mode so an empty overlay never sits over the viewport.
        let glyphs = viewModel.sketchConstraintGlyphs.filter { !$0.isRectangleCenterLock }
        let centerControls = viewModel.sketchRectangleCenterLockMarkers
        if !glyphs.isEmpty || !centerControls.isEmpty {
            let placed = resolvePositions(for: glyphs)
            ZStack(alignment: .topLeading) {
                // Dashed extension lines connecting tangent line endpoints to
                // their tangent contact points on circles/arcs (same style as
                // angle dimension extensions).
                ForEach(glyphs) { glyph in
                    if let ws = glyph.worldTangentExtensionStart,
                       let we = glyph.worldTangentExtensionEnd,
                       let s = viewModel.cameraControl?.worldToScreenPoint(ws),
                       let e = viewModel.cameraControl?.worldToScreenPoint(we) {
                        Path { path in
                            path.move(to: s)
                            path.addLine(to: e)
                        }
                        .stroke(ink.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                        .allowsHitTesting(false)
                    }
                }
                ForEach(glyphs) { glyph in
                    if let position = placed[glyph.id] {
                        glyphView(glyph, at: position)
                    }
                }
                ForEach(centerControls) { marker in
                    if let center = viewModel.cameraControl?.worldToScreenPoint(SIMD3<Double>(marker.world)) {
                        Button {
                            viewModel.toggleRectangleCenterLock()
                        } label: {
                            Image(systemName: "lock.fill")
                                .font(.system(size: 12, weight: .regular))
                                .foregroundStyle(ink)
                                .frame(width: EditorViewModel.rectangleCenterLockHitSize, height: EditorViewModel.rectangleCenterLockHitSize)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .position(x: center.x, y: center.y + EditorViewModel.rectangleCenterLockOffset)
                        .accessibilityIdentifier(marker.id.hasSuffix(":circleCenter") ? "CircleCenterLockToggle" : "RectangleCenterLockToggle")
                        .accessibilityLabel(viewModel.canUnlockSketchSelection ? "Unlock center" : "Lock center")
                    }
                }
            }
            .allowsHitTesting(true)
            // The Metal viewport is full-bleed; a SwiftUI overlay is safe-area
            // inset by default, which would draw every projected point ~85pt
            // below the geometry it annotates.
            .ignoresSafeArea()
        }
    }

    @ViewBuilder
    private func glyphView(_ glyph: EditorViewModel.SketchConstraintGlyph, at position: CGPoint) -> some View {
        let selected = viewModel.selectedConstraintID == glyph.id
        let hovered = hoveredConstraintID == glyph.id
        // Stage-2 conflict attribution: this constraint is one the solver
        // could not satisfy — paint it red so the chip's "Constraints
        // conflict" has a WHERE. Tap-to-select still works (that is how
        // the user deletes their way out of the conflict).
        let conflicting =
            viewModel.sketchConflictAttribution.constraintIDs.contains(glyph.id)
        let tint = conflicting ? Color.red : Color.blue
        Button {
            viewModel.selectConstraint(glyph.id, in: glyph.sketchID)
        } label: {
            Group {
                if glyph.isCircleCenterConnection {
                    Image(systemName: "link")
                        .font(.system(size: 12))
                        .foregroundStyle(selected ? Color.white : (conflicting ? Color.red : ink))
                        .frame(width: 24, height: 24)
                        .background(
                            selected ? tint
                                : (hovered ? Color.blue.opacity(0.16) : Color(.systemBackground).opacity(0.92)),
                            in: RoundedRectangle(cornerRadius: 5)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 5)
                                .stroke(selected || conflicting ? tint : tint.opacity(0.5),
                                        lineWidth: selected || conflicting ? 2 : 1)
                        )
                } else {
                    SketchToolIcon(
                        kind: .constraint(glyph.kind),
                        selected: selected,
                        color: selected ? Color.white : tint
                    )
                    .frame(width: 18, height: 18)
                    .padding(4)
                    .background(
                        selected ? tint
                            : (hovered ? tint.opacity(0.16) : Color(.systemBackground).opacity(0.94)),
                        in: RoundedRectangle(cornerRadius: 6)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(tint, lineWidth: selected || conflicting ? 2 : (hovered ? 1.5 : 1))
                    )
                    .overlay {
                        if selected {
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(tint.opacity(0.45), lineWidth: 2.5)
                                .padding(-2)
                        }
                    }
                    .shadow(color: selected ? tint.opacity(0.45) : (hovered ? tint.opacity(0.25) : .clear),
                            radius: selected ? 4 : 2)
                }
            }
            .scaleEffect(selected ? 1.14 : (hovered ? 1.08 : 1.0))
            .frame(minWidth: Self.badgeHitSize, minHeight: Self.badgeHitSize)
            .contentShape(Rectangle())
        }
        .buttonStyle(ConstraintGlyphButtonStyle())
        .onHover { inside in
            withAnimation(.easeOut(duration: 0.12)) {
                hoveredConstraintID = inside ? glyph.id : (hoveredConstraintID == glyph.id ? nil : hoveredConstraintID)
            }
        }
        .contextMenu {
            Button(role: .destructive) {
                viewModel.deleteConstraint(glyph.id)
            } label: {
                Label(L("Delete Constraint"), systemImage: "trash")
            }
        }
        // Keep constraint badges tappable immediately after drawing a line,
        // even while a drawing tool remains armed.
        .allowsHitTesting(true)
        .position(position)
        .accessibilityIdentifier(
            conflicting ? "ConstraintGlyphConflict" : "ConstraintGlyph")
        .accessibilityLabel(glyph.isCircleCenterConnection ? L("Connected circle centers") : glyph.code)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// Compute collision-free screen positions for all visible constraint glyphs,
    /// avoiding lines, dimension value labels, rectangle center controls, and
    /// other constraint glyphs.
    private func resolvePositions(for glyphs: [EditorViewModel.SketchConstraintGlyph]) -> [UUID: CGPoint] {
        guard let camera = viewModel.cameraControl else { return [:] }
        var avoidRects = dimensionLabelRects(camera: camera)

        // Reserve space around rectangle center lock controls too.
        for marker in viewModel.sketchRectangleCenterMarkers {
            if let center = camera.worldToScreenPoint(SIMD3<Double>(marker.world)) {
                avoidRects.append(Self.rectCentered(at: CGPoint(x: center.x, y: center.y + EditorViewModel.rectangleCenterLockOffset),
                                                    size: CGSize(width: 36, height: 36)))
            }
        }

        var result: [UUID: CGPoint] = [:]
        var placedRects: [CGRect] = []

        for glyph in glyphs {
            guard let anchor = camera.worldToScreenPoint(glyph.worldAnchor) else { continue }
            let slotOffset = CGFloat(glyph.slot) * Self.stackSpacing

            let position: CGPoint
            if glyph.isCircleCenterConnection {
                position = Self.pickFreePosition(
                    candidates: [
                        CGPoint(x: anchor.x - 36, y: anchor.y + 42 + slotOffset),
                        CGPoint(x: anchor.x + 36, y: anchor.y + 42 + slotOffset),
                        CGPoint(x: anchor.x - 36, y: anchor.y - 42 - slotOffset),
                        CGPoint(x: anchor.x + 36, y: anchor.y - 42 - slotOffset)
                    ],
                    avoid: avoidRects + placedRects
                )
            } else if let ws = glyph.worldLineStart, let we = glyph.worldLineEnd,
                      let ls = camera.worldToScreenPoint(ws), let le = camera.worldToScreenPoint(we),
                      hypot(le.x - ls.x, le.y - ls.y) > 4 {
                position = Self.lineOffsetPosition(
                    anchor: anchor, lineStart: ls, lineEnd: le,
                    kind: glyph.kind, slotOffset: slotOffset,
                    avoid: avoidRects + placedRects
                )
            } else {
                position = Self.pointOffsetPosition(
                    anchor: anchor, slotOffset: slotOffset,
                    avoid: avoidRects + placedRects
                )
            }

            result[glyph.id] = position
            placedRects.append(Self.rectCentered(at: position, size: Self.badgeFootprint))
        }
        return result
    }

    /// Place a line-based constraint badge cleanly perpendicular to the line
    /// segment so it never overlaps the line stroke, then step to the opposite
    /// side or along the tangent if it would collide with a dimension label or
    /// another constraint badge.
    static func lineOffsetPosition(
        anchor: CGPoint,
        lineStart: CGPoint,
        lineEnd: CGPoint,
        kind: SketchConstraintKind,
        slotOffset: CGFloat,
        avoid: [CGRect]
    ) -> CGPoint {
        let dx = lineEnd.x - lineStart.x
        let dy = lineEnd.y - lineStart.y
        let len = max(hypot(dx, dy), 1)
        let tx = dx / len
        let ty = dy / len
        var nx = -ty
        var ny = tx

        // Consistent preferred side: above for horizontal-ish lines, right for vertical-ish.
        switch kind {
        case .horizontal:
            if ny > 0 { nx = -nx; ny = -ny }
        case .vertical:
            if nx < 0 { nx = -nx; ny = -ny }
        default:
            if abs(nx) > abs(ny) {
                if nx < 0 { nx = -nx; ny = -ny }
            } else if ny > 0 {
                nx = -nx; ny = -ny
            }
        }

        let baseT = slotOffset
        var candidates: [CGPoint] = []
        let dists: [CGFloat] = [Self.lineClearance, Self.lineClearance + 30, Self.lineClearance + 60]
        let tShifts: [CGFloat] = [0, 44, -44, 88, -88]
        for dist in dists {
            for shift in tShifts {
                let along = baseT + shift
                candidates.append(CGPoint(x: anchor.x + nx * dist + tx * along,
                                          y: anchor.y + ny * dist + ty * along))
                candidates.append(CGPoint(x: anchor.x - nx * dist + tx * along,
                                          y: anchor.y - ny * dist + ty * along))
            }
        }
        return pickFreePosition(candidates: candidates, avoid: avoid)
    }

    /// Place a point or multi-entity constraint badge diagonally off the anchor
    /// so it never covers the vertex or intersecting lines.
    static func pointOffsetPosition(
        anchor: CGPoint,
        slotOffset: CGFloat,
        avoid: [CGRect]
    ) -> CGPoint {
        let baseDirections: [(CGFloat, CGFloat)] = [
            (0.707, -0.707), (-0.707, -0.707), (0.707, 0.707), (-0.707, 0.707),
            (0, -1), (0, 1), (1, 0), (-1, 0)
        ]
        var candidates: [CGPoint] = []
        for ring in 0..<3 {
            let r = 34 + slotOffset + CGFloat(ring) * 30
            for (dx, dy) in baseDirections {
                candidates.append(CGPoint(x: anchor.x + dx * r, y: anchor.y + dy * r))
            }
        }
        return pickFreePosition(candidates: candidates, avoid: avoid)
    }

    static func pickFreePosition(candidates: [CGPoint], avoid: [CGRect]) -> CGPoint {
        for candidate in candidates {
            let box = rectCentered(at: candidate, size: Self.badgeFootprint)
            if !avoid.contains(where: { $0.intersects(box) }) {
                return candidate
            }
        }
        return candidates[0]
    }

    /// Approximate screen-space bounding boxes of every visible dimension value
    /// badge so constraint indicators steer clear of size numbers.
    private func dimensionLabelRects(camera: any ViewportCameraControl) -> [CGRect] {
        var rects: [CGRect] = []
        for label in viewModel.sketchDimensionLabels {
            guard let anchor = camera.worldToScreenPoint(label.worldAnchor),
                  let start = camera.worldToScreenPoint(label.worldStart),
                  let end = camera.worldToScreenPoint(label.worldEnd) else { continue }

            let badgeCenter: CGPoint
            if label.isStandaloneLineLength || label.isRectangleSize {
                let interior = label.worldRectangleCenter.flatMap { camera.worldToScreenPoint($0) }
                let manual = label.worldLinearLabelAnchor.flatMap { camera.worldToScreenPoint($0) }
                let draggedLeader = manual.flatMap {
                    SketchLinearDimensionLayout.leaderOffset(start: start, end: end, textAnchor: $0, awayFrom: interior)
                }
                let defaultLeader: CGFloat = label.isProjectedLineLength ? 0 : (label.isRectangleSize ? 100 : 60)
                if let linear = SketchLinearDimensionLayout.make(
                    start: start, end: end,
                    leaderOffset: draggedLeader ?? defaultLeader,
                    awayFrom: interior
                ) {
                    badgeCenter = linear.anchor
                } else {
                    badgeCenter = anchor
                }
            } else if label.kind == .diameter,
                      let manual = label.worldDiameterLabelAnchor.flatMap({ camera.worldToScreenPoint($0) }) {
                badgeCenter = manual
            } else {
                badgeCenter = anchor
            }

            // Generous width/height covering the text + 44pt tap target padding.
            let width = max(68, CGFloat(label.text.count) * 11 + 24)
            let height: CGFloat = 48
            rects.append(Self.rectCentered(at: badgeCenter, size: CGSize(width: width, height: height)))
        }
        return rects
    }

    private static func rectCentered(at center: CGPoint, size: CGSize) -> CGRect {
        CGRect(x: center.x - size.width / 2,
               y: center.y - size.height / 2,
               width: size.width,
               height: size.height)
    }
}

private struct ConstraintGlyphButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1.0)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}
