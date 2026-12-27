//
//  DocumentSession+StepBodies.swift
//  modlr3d
//
//  Which bodies a history step really made or changed, and which step a body
//  comes from.
//

import Foundation

extension DocumentSession {

    /// The bodies step `node` made or changed: its `outputBodyIDs`, which Apply
    /// and every rebuild keep to what a pattern's Union really joined
    /// (`RebuildPlan.ownershipEdits`). Skipped or rolled back, a Union changed
    /// none of the bodies it reads.
    func bodyIDs(madeBy node: FeatureNode) -> [BodyID] {
        guard let used = PatternBuild.unionInputs(node.kind) else { return node.outputBodyIDs }
        let graph = document.features
        let isActive = !node.suppressed
            && (graph.index(of: node.id) ?? 0) < (graph.rollbackIndex ?? graph.nodes.count)
        guard isActive else { return node.outputBodyIDs.filter { !used.contains($0) } }
        return node.outputBodyIDs
    }

    /// The last step that made or changed body `id`, among those before `step`
    /// when given. Nil for a body no step made (an import, a copy).
    func producer(of id: BodyID, before step: FeatureID? = nil) -> FeatureNode? {
        let nodes = document.features.nodes
        var end = nodes.count
        if let step {
            guard let index = document.features.index(of: step) else { return nil }
            end = index
        }
        return nodes[..<end].last { bodyIDs(madeBy: $0).contains(id) }
    }
}
