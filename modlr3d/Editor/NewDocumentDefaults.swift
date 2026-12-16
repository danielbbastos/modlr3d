//
//  NewDocumentDefaults.swift
//  modlr3d
//
//  What a design created from the gallery starts with, as opposed to one
//  reopened: the grid locked at 1 mm, as if picked from the grid-size menu.
//  The gallery marks the new project; the editor takes the mark once.
//

import Foundation
import SwiftData

/// Ids marked as just created, each taken at most once.
nonisolated struct FreshDocumentMarks<ID: Hashable> {
    private var ids: Set<ID> = []

    mutating func mark(_ id: ID) { ids.insert(id) }

    /// True the first time for a marked id, then false (a reopen).
    mutating func take(_ id: ID) -> Bool { ids.remove(id) != nil }
}

enum NewDocumentDefaults {
    /// The grid size a new design starts locked at, mm (metric and imperial
    /// alike).
    static let lockedGridSpacingMM: Double = 1

    private static var marks = FreshDocumentMarks<PersistentIdentifier>()

    static func markNew(_ id: PersistentIdentifier) { marks.mark(id) }

    static func takeNew(_ id: PersistentIdentifier) -> Bool { marks.take(id) }

    /// Applied once to a new design's editor.
    static func apply(to viewModel: EditorViewModel) {
        viewModel.lockGridSize(lockedGridSpacingMM)
    }
}
