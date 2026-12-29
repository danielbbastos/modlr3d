//
//  GizmoOptionsOverlay.swift
//  modlr3d
//
//  Small option pills that ride just under the move gizmo (spec §5.1):
//  Copy (each drag or typed move duplicates the selection while on) and
//  Orient (line the gizmo up with the selection's own axes). While the
//  gizmo is being repositioned (tap its centre) they give way to a hint and
//  a Recenter pill. Styled like the option pills by the tool arrows
//  (`ExtrudeGizmoOverlay`), with finger-sized hit areas.
//

import SwiftUI
import simd

struct GizmoOptionsOverlay: View {
    @Bindable var viewModel: EditorViewModel

    /// Bottom strip the pills keep out of (the corner clusters and bars):
    /// below it they flip above the gizmo.
    static let bottomKeepOut: CGFloat = 120
    /// Top strip they keep out of (the tool bar), when the gizmo is near or
    /// past the top edge.
    static let topKeepOut: CGFloat = 100
    /// How far off screen, in gizmo units, the centre can be with a handle
    /// still in reach.
    static let handleReach: CGFloat = 1.3
    /// Half the widest pill row, for keeping it on screen.
    static let halfRowWidth: CGFloat = 70
    /// The same with the options button at its end.
    static let halfOptionsRowWidth: CGFloat = 90
    /// Half the repositioning hint's width: one long line, wider than the pills.
    static let halfHintWidth: CGFloat = 160

    var body: some View {
        // Reproject whenever the camera moves.
        let _ = viewModel.cameraEpoch
        GeometryReader { geo in
            let centre = pillCentre(in: geo.size)
            ZStack {
                if showsPills, let centre {
                    pills
                        .fixedSize()
                        .position(centre)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Still theirs while a drag hides the pills: the button would
            // otherwise jump to the top pill and back. Not while a value is
            // typed, which can take a while.
            .reportsOptionsPlace(viewModel, drawn: centre != nil && !viewModel.gizmoRepositionArmed
                                     && viewModel.axisEntryPart == nil && viewModel.angleEntryPart == nil,
                                 owns: ownsOptions)
        }
        // `worldToScreenPoint` is in full-screen (MTKView) coordinates.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
    }

    private func pillCentre(in size: CGSize) -> CGPoint? {
        guard viewModel.gizmoOrigin != nil || viewModel.isRotatingModelSketches,
              let world = viewModel.gizmoOptionsAnchor,
              let gizmo = viewModel.cameraControl?.worldToScreenPoint(world) else { return nil }
        let halfWidth = viewModel.gizmoRepositionArmed ? Self.halfHintWidth
            : ownsOptions ? Self.halfOptionsRowWidth : Self.halfRowWidth
        return Self.pillCenter(gizmo: gizmo, viewSize: size, halfWidth: halfWidth)
    }

    /// The tools with options whose arrows are the gizmo's: a reopened Move
    /// step and the primitive edit.
    private var ownsOptions: Bool {
        viewModel.toolOutline == nil && viewModel.gizmoOrigin != nil
            && [.move, .primitive].contains(viewModel.activeBodyTool)
    }

    private var showsPills: Bool {
        (viewModel.gizmoOrigin != nil || viewModel.isRotatingModelSketches)
            && !viewModel.gizmoEntryOrDragActive
    }

    @ViewBuilder
    private var pills: some View {
        if viewModel.gizmoOrigin != nil, viewModel.gizmoRepositionArmed {
            VStack(spacing: 0) {
                Text("Tap or drag to place. Tap the center to finish.")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.orange, in: Capsule())
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("GizmoRepositionHint")
                if viewModel.gizmoPivotIsOffset {
                    pill(L("Recenter"), on: false) { viewModel.recenterGizmoPivot() }
                        .accessibilityIdentifier("RecenterBadge")
                }
            }
        } else {
            HStack(spacing: 4) {
                if !isFaceSelected, !viewModel.isEditingMoveStep {
                    pill(L("Copy"), on: viewModel.copyOnDrag) { viewModel.copyOnDrag.toggle() }
                        .accessibilityIdentifier("CopyBadge")
                        .accessibilityValue(viewModel.copyOnDrag ? "on" : "off")
                        .accessibilityAddTraits(viewModel.copyOnDrag ? .isSelected : [])
                }
                if viewModel.gizmoOrigin != nil,
                   viewModel.gizmoCanAutoOrient || viewModel.gizmoAutoOrient {
                    pill(L("Orient"), on: viewModel.gizmoAutoOrient) { viewModel.toggleGizmoAutoOrient() }
                        .accessibilityIdentifier("OrientBadge")
                        .accessibilityValue(viewModel.gizmoAutoOrient ? "on" : "off")
                }
                if ownsOptions, viewModel.toolOptionsLocation == .valuePill, viewModel.toolHasOptions {
                    ToolOptionsButton(viewModel: viewModel)
                }
            }
        }
    }

    private var isFaceSelected: Bool {
        if case .faceSelected = viewModel.mode { return true }
        return false
    }

    /// A gizmo pill with a 44pt-high hit area, blue while on.
    private func pill(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            GizmoPillLabel(text: title, tone: on ? .active : .neutral)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Centre of the pill row for a gizmo whose centre projects to `gizmo`:
    /// below it by 1.15 gizmo units + 22pt, or above it by as much when that
    /// would land in the bottom `bottomKeepOut` strip; kept on screen. nil
    /// once the gizmo is so far off that none of its handles show: a handle
    /// in reach always has its pills, so Copy never applies unseen.
    static func pillCenter(gizmo: CGPoint, viewSize: CGSize,
                           halfWidth: CGFloat = halfRowWidth) -> CGPoint? {
        guard viewSize.width > 0, viewSize.height > 0 else { return nil }
        let unitPoints = CGFloat(Renderer.gizmoViewFraction) * viewSize.height / 2
        let reach = handleReach * unitPoints
        guard (-reach...viewSize.width + reach).contains(gizmo.x),
              (-reach...viewSize.height + reach).contains(gizmo.y) else { return nil }
        let offset = 1.15 * unitPoints + 22
        var y = gizmo.y + offset
        if y > viewSize.height - bottomKeepOut { y = gizmo.y - offset }
        y = max(topKeepOut, min(y, viewSize.height - bottomKeepOut))
        let margin = min(halfWidth, viewSize.width / 2)
        let x = min(max(gizmo.x, margin), viewSize.width - margin)
        return CGPoint(x: x, y: y)
    }
}
