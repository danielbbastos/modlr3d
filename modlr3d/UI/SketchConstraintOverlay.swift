//
//  SketchConstraintOverlay.swift
//  modlr3d
//
//  On-canvas constraint glyphs (plan §C3). Each symbolic constraint draws a
//  small code badge at its location (a relationship has no geometry of its own,
//  so the anchor is the average of its operand points, projected from world
//  space each camera move via `cameraEpoch`). Tapping a glyph selects the
//  constraint (blue highlight); the palette / Delete key then removes it
//  (undoable) and re-solves. Mirrors `SketchDimensionOverlay`.
//

import SwiftUI

struct SketchConstraintOverlay: View {
    @Bindable var viewModel: EditorViewModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var hoveredConstraintID: UUID?

    /// Black on the light canvas, white on the dark one.
    private var ink: Color { colorScheme == .dark ? .white : .black }

    var body: some View {
        // Reproject whenever the camera moves.
        let _ = viewModel.cameraEpoch
        // Mirrors `SketchDimensionOverlay`, including gating on content rather
        // than mode so an empty overlay never sits over the viewport.
        let glyphs = viewModel.sketchConstraintGlyphs.filter { !$0.isRectangleCenterLock }
        let centerControls = viewModel.sketchRectangleCenterLockMarkers
        if !glyphs.isEmpty || !centerControls.isEmpty {
            ZStack(alignment: .topLeading) {
                ForEach(glyphs) { glyph in
                    glyphView(glyph)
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
    private func glyphView(_ glyph: EditorViewModel.SketchConstraintGlyph) -> some View {
        if let anchor = viewModel.cameraControl?.worldToScreenPoint(glyph.worldAnchor) {
            let selected = viewModel.selectedConstraintID == glyph.id
            let hovered = hoveredConstraintID == glyph.id
            // Stage-2 conflict attribution: this constraint is one the solver
            // could not satisfy — paint it red so the chip's "Constraints
            // conflict" has a WHERE. Tap-to-select still works (that is how
            // the user deletes their way out of the conflict).
            let conflicting =
                viewModel.sketchConflictAttribution.constraintIDs.contains(glyph.id)
            let tint = conflicting ? Color.red : Color.blue
            // Fan out glyphs that share an anchor so each stays tappable.
            let offset = CGFloat(glyph.slot) * 22
            // Do not put a clickable constraint badge over the transform's
            // center drag target. Native keeps these glyphs beside its axes.
            let position = glyph.isCircleCenterConnection
                ? CGPoint(x: anchor.x - 32, y: anchor.y + 40 + offset)
                : glyphPosition(anchor: anchor, kind: glyph.kind, offset: offset, sketchID: glyph.sketchID)
            Button {
                viewModel.selectConstraint(glyph.id, in: glyph.sketchID)
            } label: {
                Group {
                    if glyph.isCircleCenterConnection {
                        Image(systemName: "link")
                            .font(.system(size: 12))
                            .foregroundStyle(conflicting ? Color.red : ink)
                            .frame(width: 22, height: 22)
                            .background(selected ? Color.blue.opacity(0.25) : (hovered ? Color.blue.opacity(0.12) : Color.clear),
                                        in: RoundedRectangle(cornerRadius: 5))
                    } else {
                        SketchToolIcon(
                            kind: .constraint(glyph.kind),
                            selected: selected,
                            color: selected ? Color.white : tint
                        )
                        .frame(width: 18, height: 18)
                        .padding(3)
                        .background(
                            selected ? tint
                                : (hovered ? tint.opacity(0.16) : Color(.systemBackground).opacity(0.92)),
                            in: RoundedRectangle(cornerRadius: 5)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 5)
                                .stroke(tint, lineWidth: selected || conflicting ? 2 : (hovered ? 1.5 : 1))
                        )
                        .overlay {
                            if selected {
                                RoundedRectangle(cornerRadius: 7)
                                    .stroke(tint.opacity(0.45), lineWidth: 2)
                                    .padding(-2)
                            }
                        }
                        .shadow(color: selected ? tint.opacity(0.45) : (hovered ? tint.opacity(0.25) : .clear),
                                radius: selected ? 4 : 2)
                    }
                }
                .scaleEffect(selected ? 1.12 : (hovered ? 1.08 : 1.0))
                .frame(minWidth: 32, minHeight: 32)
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
            // A drawing tool owns the canvas stroke. Constraint badges remain
            // visible as feedback, but must not swallow a new shape that starts
            // exactly on their anchor (notably Circle on a line midpoint's H/V
            // badge). Center Lock controls above remain separately interactive.
            .allowsHitTesting(viewModel.mode.sketchTool == nil)
            .position(position)
            .accessibilityIdentifier(
                conflicting ? "ConstraintGlyphConflict" : "ConstraintGlyph")
            .accessibilityLabel(glyph.isCircleCenterConnection ? L("Connected circle centers") : glyph.code)
        }
    }

    private func glyphPosition(anchor: CGPoint, kind: SketchConstraintKind, offset: CGFloat, sketchID: SketchID) -> CGPoint {
        var original = CGPoint(x: anchor.x, y: anchor.y + offset)
        // Offset H/V badges slightly off the line midpoint so they stay
        // clearly visible, don't block midpoint snapping, and don't collide
        // with linear dimension labels.
        switch kind {
        case .horizontal:
            original.y -= 22
        case .vertical:
            original.x += 22
        default:
            break
        }
        // Keep the rectangle's center control available below a local Lock.
        if let sketch = viewModel.activeSketch, sketch.id == sketchID,
           viewModel.sketchRectangleCenterMarkers.contains(where: { marker in
               guard let center = viewModel.cameraControl?.worldToScreenPoint(SIMD3<Double>(marker.world)) else { return false }
               return abs(anchor.x - center.x) < 4 && abs(anchor.y - center.y) < 4
           }) {
            original.y += 40
        }
        return original
    }
}

private struct ConstraintGlyphButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1.0)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}
