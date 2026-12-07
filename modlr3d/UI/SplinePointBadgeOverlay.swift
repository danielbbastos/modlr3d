//
//  SplinePointBadgeOverlay.swift
//  modlr3d
//
//  The small badge under a picked spline fit point (spec §1.4), as in the
//  reference: its ^ button switches the point between smooth (the tangent
//  handle's arms stay collinear) and sharp (each arm turns on its own).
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
                    Image(systemName: "chevron.up")
                        .font(.system(size: 13, weight: badge.isSharp ? .bold : .regular))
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
