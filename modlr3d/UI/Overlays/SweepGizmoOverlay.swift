//
//  SweepGizmoOverlay.swift
//  modlr3d
//
//  Sweep's one handle: a ring at the far end of the path, about the
//  direction of travel, that twists the section.
//

import SwiftUI

struct SweepGizmoOverlay: View {
    @Bindable var viewModel: EditorViewModel

    var body: some View {
        // The ring's state follows the camera.
        let _ = viewModel.cameraEpoch
        RingHandleOverlay(
            viewModel: viewModel, state: viewModel.sweepHandleState, label: viewModel.sweepTwistLabel,
            name: L("Twist"), identifier: "SweepTwist", isEditing: $viewModel.editingSweepTwist,
            isDisabled: viewModel.isComputingSweepCommit,
            ownsValuePill: viewModel.toolOutline?.kind == .sweep,
            commit: { viewModel.commitSweepTwistEdit($0) })
    }
}
