//
//  BooleanDesign.swift
//  modlr3d
//
//  What a Union, Subtract or Intersect of several bodies records beyond its
//  first target and its tools.
//

import Foundation

/// The rest of a boolean step. The step's targets are its `target` followed by
/// `extraTargets`, in pick order:
/// - Union joins every target and tool into one body.
/// - Subtract cuts all the tools from each target.
/// - Intersect keeps, of each target, what it shares with the tools taken
///   together.
///
/// Subtract and Intersect give one body per target. A result stands in for its
/// target (same body id) unless `keepTargets`, when it is a new body with an id
/// from the step's `outputBodyIDs`, in target order.
nonisolated struct BooleanDesign: Codable, Hashable, Sendable {
    var extraTargets: [BodyRef] = []
    /// The targets stay and each result is a copy. For Union, all the originals.
    var keepTargets = false
    /// The tools stay. Union has no separate setting: it follows `keepTargets`.
    var keepTools = false

    func mapped(_ body: (BodyRef) -> BodyRef) -> BooleanDesign {
        var copy = self
        copy.extraTargets = extraTargets.map(body)
        return copy
    }
}
