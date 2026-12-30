//
//  EditorViewModel+Closing.swift
//  modlr3d
//
//  Leaving a design while a Done is still computing: the editor stays alive
//  without its screen until the result is in the document, saves it, and only
//  then gives up the design. Opening the design again meanwhile picks this
//  editor up where it is; a second one would find the design taken and open
//  it read-only.
//

import Foundation
import Observation
import SwiftData

extension EditorViewModel {
    /// Editors without a screen, each finishing a Done.
    private static var closing: [EditorViewModel] = []

    /// A Done is computing: the "Computing…" card is up.
    var isComputingCommit: Bool {
        isComputingBoolean || isComputingFaceCommit || isComputingBlendCommit
            || isComputingShellCommit || isComputingRevolveCommit || isComputingSweepCommit
            || isComputingLoftCommit || isComputingLinearPattern
    }

    /// Something is still on its way into the document.
    private var hasUnlandedWork: Bool { isComputingCommit || session.isRebuildPending }

    /// The screen is gone: save, run `recordVersion` and give up the design,
    /// at once or when what is still computing has landed. Rotate around Axis
    /// closes first: its angle was never applied, so it is neither saved nor
    /// what a landing result is computed against.
    func close(then recordVersion: @escaping @MainActor () -> Void) {
        if rotateAxisState != nil || rotateAroundAxisState != nil {
            cancelRotateAxis()
            session.save()
        }
        guard hasUnlandedWork else {
            recordVersion()
            session.close()
            return
        }
        isClosing = true
        guard !Self.closing.contains(where: { $0 === self }) else { return }
        Self.closing.append(self)
        Task {
            while hasUnlandedWork { await workChanges() }
            guard isClosing else { return }
            keepOpen()
            if !session.projectIsGone {
                session.save()
                recordVersion()
            }
            session.close()
        }
    }

    /// Back on screen, or done: no longer closing.
    func keepOpen() {
        isClosing = false
        Self.closing.removeAll { $0 === self }
    }

    /// The editor still finishing a Done in `project`, open again.
    static func reopenClosing(_ project: Project) -> EditorViewModel? {
        let editor = closing.first { $0.session.project === project }
        editor?.keepOpen()
        return editor
    }

    private func workChanges() async {
        await withCheckedContinuation { continuation in
            withObservationTracking { _ = hasUnlandedWork } onChange: { continuation.resume() }
        }
    }
}
