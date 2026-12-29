//
//  TranslateGizmoOverlay.swift
//  modlr3d
//
//  On-canvas dashed vector guide and upright Copy / Options pill for the
//  interactive Translate tool, projected between Start and End points.
//

import SwiftUI
import simd

struct TranslateGizmoOverlay: View {
    @Bindable var viewModel: EditorViewModel
    @State private var viewportSize: CGSize = .zero

    private struct ProjectedVector {
        var start: CGPoint
        var end: CGPoint
        var midpoint: CGPoint
        var perp: CGVector
    }

    var body: some View {
        let _ = viewModel.cameraEpoch
        let owns = viewModel.mode == .translating || viewModel.isFaceTranslateActive
        let state = owns ? viewModel.translateTool : nil
        let cam = owns ? viewModel.cameraControl : nil
        // Project BEFORE `GeometryReader` so the closure captures fresh
        // screen coordinates on every `cameraEpoch` tick (otherwise SwiftUI
        // sees unchanged closure captures and freezes the overlay on orbit).
        let projected: ProjectedVector? = {
            guard let state, state.hasPreview,
                  let start = state.start, let end = state.end,
                  let cam,
                  let startPt = cam.worldToScreenPoint(start),
                  let endPt = cam.worldToScreenPoint(end)
            else { return nil }
            let midpoint = CGPoint(x: (startPt.x + endPt.x) / 2, y: (startPt.y + endPt.y) / 2)
            let dx = endPt.x - startPt.x, dy = endPt.y - startPt.y, len = hypot(dx, dy)
            var perp = len > 1e-6 ? CGVector(dx: -dy / len, dy: dx / len) : CGVector(dx: 0, dy: -1)
            if perp.dy > 0 {
                perp = CGVector(dx: -perp.dx, dy: -perp.dy)
            }
            return ProjectedVector(start: startPt, end: endPt, midpoint: midpoint, perp: perp)
        }()
        let midpointOnScreen = projected.map {
            viewportSize.width > 0 && viewportSize.height > 0
                && CGRect(origin: .zero, size: viewportSize).contains($0.midpoint)
        } ?? false
        let pillDrawn = projected != nil && midpointOnScreen

        Group {
            if owns {
                GeometryReader { _ in
                    if let state, let projected, pillDrawn {
                        let showsOptions = viewModel.toolOptionsLocation == .valuePill && viewModel.toolHasOptions
                        ZStack {
                            PatternGizmoOverlay.dashedArrowGuide(
                                from: projected.start,
                                to: projected.end,
                                darkCanvas: viewModel.darkCanvas
                            )
                            if state.canCopy || showsOptions {
                                GizmoPillPlacement(anchor: projected.midpoint, direction: projected.perp, gap: 10) {
                                    pillRow(state, showsOptions: showsOptions)
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
                .onGeometryChange(for: CGSize.self) { $0.size } action: { viewportSize = $0 }
            }
        }
        .reportsOptionsPlace(viewModel, drawn: pillDrawn, owns: owns)
    }

    private func pillRow(_ state: TranslateToolState, showsOptions: Bool) -> some View {
        HStack(spacing: 4) {
            if state.canCopy {
                Button { viewModel.toggleTranslateCopy() } label: {
                    GizmoPillLabel(text: L("Copy"), tone: state.copy ? .active : .neutral)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("TranslateCopyPill")
            }
            if showsOptions {
                ToolOptionsButton(viewModel: viewModel)
            }
        }
    }
}
