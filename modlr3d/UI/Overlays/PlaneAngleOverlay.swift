//
//  PlaneAngleOverlay.swift
//  modlr3d
//
//  Plane Through Edge at Angle's handle: a ring about the middle of the edge
//  that turns the plane, from the reference face at 0°.
//

import SwiftUI

struct PlaneAngleOverlay: View {
    @Bindable var viewModel: EditorViewModel

    var body: some View {
        // The ring keeps its size on screen, so it follows the camera.
        let _ = viewModel.cameraEpoch
        RingHandleOverlay(
            viewModel: viewModel, state: viewModel.planeAngleHandleState, label: viewModel.planeAngleLabel,
            name: L("Angle"), identifier: "PlaneAngle", isEditing: $viewModel.editingPlaneAngle,
            ownsValuePill: viewModel.toolOutline == nil && viewModel.activeBodyTool == .plane
                && viewModel.planeConstruction == .throughEdgeAtAngle,
            commit: { viewModel.commitPlaneAngleEdit($0) })
    }
}
