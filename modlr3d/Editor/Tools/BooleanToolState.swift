//
//  BooleanToolState.swift
//  modlr3d
//
//  What the Union, Subtract and Intersect tool holds while it is armed: the
//  two sets of bodies in pick order and whether each set is kept. Plain
//  values, so the tool's rules are tested without an editor.
//

import CoreGraphics
import Foundation

nonisolated struct BooleanToolState: Equatable, Sendable {
    var kind: BooleanKind
    /// Union: every body to join. Subtract: the bodies cut from. Intersect:
    /// the first set.
    var primary: [BodyID] = []
    /// Subtract: the bodies to cut away. Intersect: the second set. Union
    /// never uses it.
    var secondary: [BodyID] = []
    var keepPrimary = false
    var keepSecondary = false

    init(kind: BooleanKind, primary: [BodyID] = [], secondary: [BodyID] = [],
         keepPrimary: Bool = false, keepSecondary: Bool = false) {
        self.kind = kind
        self.primary = primary
        self.secondary = secondary
        self.keepPrimary = keepPrimary
        self.keepSecondary = keepSecondary
    }

    /// From what was selected, in pick order: Union takes them all; the
    /// others take the first as the primary set and the rest as the second.
    init(kind: BooleanKind, ordered selection: [BodyID]) {
        self.kind = kind
        var seen = Set<BodyID>()
        let unique = selection.filter { seen.insert($0).inserted }
        if kind == .union {
            primary = unique
        } else {
            primary = Array(unique.prefix(1))
            secondary = Array(unique.dropFirst())
        }
    }

    /// The same bodies under another kind, for an edited step. Union's one
    /// set splits as `init(kind:ordered:)` does, and its one toggle was for
    /// every body.
    func retyped(to kind: BooleanKind) -> BooleanToolState {
        guard kind != self.kind else { return self }
        var next = self
        next.kind = kind
        if kind == .union {
            next.primary = picked
            next.secondary = []
        } else if self.kind == .union {
            next.primary = Array(primary.prefix(1))
            next.secondary = Array(primary.dropFirst())
            next.keepSecondary = keepPrimary
        }
        return next
    }

    var picked: [BodyID] { primary + secondary }

    func contains(_ id: BodyID) -> Bool { primary.contains(id) || secondary.contains(id) }

    /// A tap on a body: a picked one leaves; otherwise Union adds it, the
    /// others fill the primary set first, then the second.
    mutating func tap(_ id: BodyID) {
        if contains(id) {
            remove(id)
        } else if kind == .union || primary.isEmpty {
            primary.append(id)
        } else {
            secondary.append(id)
        }
    }

    /// Moves a picked body to the other set. Union has one set.
    mutating func flip(_ id: BodyID) {
        guard kind != .union else { return }
        if let index = primary.firstIndex(of: id) {
            primary.remove(at: index)
            secondary.append(id)
        } else if let index = secondary.firstIndex(of: id) {
            secondary.remove(at: index)
            primary.append(id)
        }
    }

    mutating func remove(_ id: BodyID) {
        primary.removeAll { $0 == id }
        secondary.removeAll { $0 == id }
    }

    /// Union joins two bodies or more; the others need a body in each set.
    var canBuild: Bool {
        kind == .union ? primary.count >= 2 : !primary.isEmpty && !secondary.isEmpty
    }

    /// What the commands and the replay build on, one result per target:
    /// Union has one, its first body, and the rest are its tools.
    var targets: [BodyID] { kind == .union ? Array(primary.prefix(1)) : primary }
    var tools: [BodyID] { kind == .union ? Array(primary.dropFirst()) : secondary }
    var keepTargets: Bool { keepPrimary }
    /// Union's one toggle keeps all its bodies.
    var keepTools: Bool { kind == .union ? keepPrimary : keepSecondary }

    /// Without the bodies that are gone (or cannot be picked now).
    func pruned(keeping available: Set<BodyID>) -> BooleanToolState {
        var copy = self
        copy.primary = primary.filter(available.contains)
        copy.secondary = secondary.filter(available.contains)
        return copy
    }

    /// Whether `id` is in the primary set, for its badge and colour.
    func isPrimary(_ id: BodyID) -> Bool { primary.contains(id) }
}

/// Where the set badges go on screen: each at its body's centre, pushed
/// apart so no two overlap.
nonisolated enum BooleanBadgeLayout {
    /// The badge's drawn diameter, in points.
    static let diameter: CGFloat = 30
    /// The smallest distance between two badge centres.
    static let spacing: CGFloat = 36

    /// `anchors` in order; a badge that would sit on an earlier one or on any
    /// point in `avoiding` moves down (then right) until it is clear of all of them.
    static func layout(_ anchors: [CGPoint], avoiding: [CGPoint] = [], spacing: CGFloat = spacing) -> [CGPoint] {
        var placed: [CGPoint] = []
        for anchor in anchors {
            var point = anchor
            var tries = 0
            while tries < 64,
                  (avoiding + placed).contains(where: { hypot($0.x - point.x, $0.y - point.y) < spacing - 1e-6 }) {
                tries += 1
                // Down first, then the next column to the right.
                let column = CGFloat(tries / 8)
                let row = CGFloat(tries % 8)
                point = CGPoint(x: anchor.x + column * spacing, y: anchor.y + row * spacing)
            }
            placed.append(point)
        }
        return placed
    }
}
