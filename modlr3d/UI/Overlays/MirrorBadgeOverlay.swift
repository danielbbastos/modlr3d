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
            if let state = viewModel.armedMirrorTool {
                ForEach(viewModel.mirrorBadges()) { badge in
                    MirrorBadgeButton(
                        badge: badge,
                        canConvertPlane: state.canConvertMirrorPlaneToTarget
                    ) {
                        switch badge.kind {
                        case .targetBody(let id):
                            viewModel.removeMirrorToolBody(id)
                        case .targetPlane(let id):
                            viewModel.removeMirrorToolPlaneTarget(id)
                        case .plane:
                            viewModel.tapMirrorPlaneBadge()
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
    let canConvertPlane: Bool
    let action: () -> Void

    private var iconName: String {
        switch badge.kind {
        case .plane: return ToolGlyphs.mirror
        case .targetBody: return "cube.fill"
        case .targetPlane: return "square.3.layers.3d"
        }
    }

    private var fillColor: Color {
        switch badge.kind {
        case .plane: return Color.purple
        case .targetBody, .targetPlane: return Color.indigo
        }
    }

    private var accessibilityHintText: String {
        switch badge.kind {
        case .plane:
            return canConvertPlane ? L("Converts to item to mirror") : L("Clears the mirror plane")
        case .targetBody, .targetPlane:
            return L("Removes from mirror")
        }
    }

    private var accessibilityID: String {
        switch badge.kind {
        case .plane: return "MirrorPlaneBadge"
        case .targetBody: return "MirrorBodyBadge-\(badge.label)"
        case .targetPlane: return "MirrorPlaneTargetBadge-\(badge.label)"
        }
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: iconName)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: BooleanBadgeLayout.diameter, height: BooleanBadgeLayout.diameter)
                .background(Circle().fill(fillColor))
                .overlay(Circle().stroke(.white.opacity(0.85), lineWidth: 1.5))
                .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(badge.label)
        .accessibilityHint(accessibilityHintText)
        .accessibilityIdentifier(accessibilityID)
    }
}
