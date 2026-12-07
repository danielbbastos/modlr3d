//
//  SplinePointBadgeOverlay.swift
//  modlr3d
//
//  The small badge under a picked spline fit point (spec §1.4), as in the
//  reference: tapping it switches the point between smooth (the tangent
//  handle's arms stay collinear) and sharp (each arm turns on its own).
//  The icon shows the point's current mode: a rounded arch for smooth, a
//  pointed ^ for sharp, each with a dot for the fit point.
//  Only the button takes taps; the rest of the canvas stays interactive.
//  Projected from world space each camera move via `cameraEpoch`.
//

import SwiftUI

struct SplinePointBadgeOverlay: View {
    @Bindable var viewModel: EditorViewModel

    var body: some View {
        let _ = viewModel.cameraEpoch
        ZStack(alignment: .topLeading) {
            Color.clear.allowsHitTesting(false)
            if let badge = viewModel.splinePointBadge,
               let pt = viewModel.cameraControl?.worldToScreenPoint(badge.world) {
                Button {
                    viewModel.toggleSelectedSplinePointSharp()
                } label: {
                    SplinePointModeIcon(isSharp: badge.isSharp)
                        .foregroundStyle(badge.isSharp ? Color.orange : Color.white)
                        .frame(width: 30, height: 26)
                        .background(Color(white: 0.18).opacity(0.92), in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .position(x: pt.x, y: pt.y + 30)
                .accessibilityIdentifier("SplinePointSharpToggle")
                .accessibilityLabel(badge.isSharp ? "Make Smooth" : "Make Sharp")
                .accessibilityValue(badge.isSharp ? "sharp" : "smooth")
            }
        }
        // The Metal viewport is full-bleed; match its coordinates.
        .ignoresSafeArea()
    }
}

/// Arch (smooth) or ^ (sharp) with a dot at the apex — the fit point.
private struct SplinePointModeIcon: View {
    let isSharp: Bool

    var body: some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            let left = CGPoint(x: 1, y: h - 1), right = CGPoint(x: w - 1, y: h - 1)
            var path = Path()
            path.move(to: left)
            let apex: CGPoint
            if isSharp {
                apex = CGPoint(x: w / 2, y: 2)
                path.addLine(to: apex)
                path.addLine(to: right)
            } else {
                // A cubic whose controls sit above the ends peaks at 3/4 of their height.
                let top: CGFloat = 2, controlY = h - 1 - (h - 1 - top) * 4 / 3
                path.addCurve(to: right, control1: CGPoint(x: 1, y: controlY),
                              control2: CGPoint(x: w - 1, y: controlY))
                apex = CGPoint(x: w / 2, y: top)
            }
            let ink = GraphicsContext.Shading.foreground
            context.stroke(path, with: ink,
                           style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
            let r: CGFloat = 2.2
            context.fill(Path(ellipseIn: CGRect(x: apex.x - r, y: apex.y - r, width: 2 * r, height: 2 * r)),
                         with: ink)
        }
        .frame(width: 16, height: 12)
    }
}
