//
//  MirrorBadgeOverlay.swift
//  modlr3d
//
//  Round badges shown on the active Mirror tool's picked bodies (tap to
//  remove) and its active mirror plane (tap to clear/re-pick). Placed with
//  `BooleanBadgeLayout` so badges never overlap, and reprojected each camera
//  move via `cameraEpoch`.
//

import SwiftUI

struct MirrorBadgeOverlay: View {
    @Bindable var viewModel: EditorViewModel

    var body: some View {
        let _ = viewModel.cameraEpoch
        let _ = viewModel.session.changeCount
        ZStack(alignment: .topLeading) {
            Color.clear.allowsHitTesting(false)
            if viewModel.armedMirrorTool != nil {
                ForEach(viewModel.mirrorBadges()) { badge in
                    MirrorBadgeButton(badge: badge) {
                        switch badge.kind {
                        case .target(let id):
                            viewModel.removeMirrorToolBody(id)
                        case .plane:
                            viewModel.clearMirrorToolPlane()
                        }
                    }
                    .position(badge.center)
                }
            }
        }
        .ignoresSafeArea()
    }
}

private struct MirrorBadgeButton: View {
    let badge: EditorViewModel.MirrorBadge
    let action: () -> Void

    private var isPlane: Bool {
        if case .plane = badge.kind { return true }
        return false
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: isPlane ? ToolGlyphs.mirror : "cube.fill")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: BooleanBadgeLayout.diameter, height: BooleanBadgeLayout.diameter)
                .background(Circle().fill(isPlane ? Color.purple : Color.indigo))
                .overlay(Circle().stroke(.white.opacity(0.85), lineWidth: 1.5))
                .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(badge.label)
        .accessibilityHint(isPlane ? L("Clears the mirror plane") : L("Removes from mirror"))
        .accessibilityIdentifier(isPlane ? "MirrorPlaneBadge" : "MirrorBodyBadge-\(badge.label)")
    }
}
