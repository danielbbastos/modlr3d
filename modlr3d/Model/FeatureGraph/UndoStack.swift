//
//  UndoStack.swift
//  modlr3d
//
//  Own command stack rather than UndoManager: no responder-chain surprises,
//  and drag coalescing is explicit (amendLast).
//

import Foundation
import Observation

@MainActor
@Observable
final class UndoStack {
    private(set) var undoCommands: [DocumentCommand] = []
    private(set) var redoCommands: [DocumentCommand] = []
    private let limit = 50

    var canUndo: Bool { !undoCommands.isEmpty }
    var canRedo: Bool { !redoCommands.isEmpty }
    var undoTitle: String? { undoCommands.last?.title }

    // Nonisolated: an isolated deinit on a @MainActor @Observable class
    // double-frees in TaskLocal::StopLookupScope.
    nonisolated deinit {}

    func perform(_ command: DocumentCommand, on document: inout DesignDocument) {
        command.apply(to: &document)
        undoCommands.append(command)
        if undoCommands.count > limit {
            undoCommands.removeFirst()
        }
        redoCommands.removeAll()
    }

    /// Replace the most recent command (drag coalescing: push once on gesture
    /// end, then amend if the same interaction continues).
    func amendLast(_ command: DocumentCommand, on document: inout DesignDocument) {
        guard !undoCommands.isEmpty, redoCommands.isEmpty else {
            perform(command, on: &document)
            return
        }
        undoCommands[undoCommands.count - 1] = command
        command.apply(to: &document)
    }

    /// Replace the command at `index` without re-applying it (used when a
    /// deferred rebuild folds body commands into an already-applied sketch edit).
    func replaceWithoutApplying(at index: Int, with command: DocumentCommand) {
        guard undoCommands.indices.contains(index) else { return }
        undoCommands[index] = command
    }

    /// Insert a command just below the top `count` undo steps without applying
    /// it (caller applies to the document). Used to commute a detached rebuild
    /// below pure sketch edits that landed while it was warming.
    func insertBeforeTop(count: Int, command: DocumentCommand) {
        let index = max(0, undoCommands.count - max(0, count))
        undoCommands.insert(command, at: index)
        if undoCommands.count > limit {
            undoCommands.removeFirst()
        }
        redoCommands.removeAll()
    }

    func undo(on document: inout DesignDocument) {
        guard let command = undoCommands.popLast() else { return }
        command.revert(in: &document)
        redoCommands.append(command)
    }

    /// Undo the step below the top `count` without offering Redo: a step the
    /// app takes back itself, because what it built was refused, is not the
    /// person's to redo. The steps above must be ones it commuted below
    /// (`insertBeforeTop`), so reverting it leaves them as they are.
    func rollBack(belowTop count: Int, on document: inout DesignDocument) {
        let index = undoCommands.count - 1 - count
        guard undoCommands.indices.contains(index) else { return }
        undoCommands.remove(at: index).revert(in: &document)
    }

    func redo(on document: inout DesignDocument) {
        guard let command = redoCommands.popLast() else { return }
        command.apply(to: &document)
        undoCommands.append(command)
    }

    func reset() {
        undoCommands.removeAll()
        redoCommands.removeAll()
    }
}
