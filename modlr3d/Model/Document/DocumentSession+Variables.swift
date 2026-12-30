//
//  DocumentSession+Variables.swift
//  modlr3d
//
//  Extracted from DocumentSession.swift: Variables.
//

import Foundation
import SwiftData
import Observation
import os
import simd
import Euclid

extension DocumentSession {
    /// The current `[name: value]` map of successfully-resolved document
    /// variables (creation-order rule; failed/forward refs are absent). Feature
    /// `Expr` formulas and sketch `SketchDimension` formulas evaluate against this.
    func variableValues() -> [String: Double] {
        VariableTable.resolve(document.variables).values
    }

    /// Re-evaluate every formula-bearing `Expr` on `kind` against `values`,
    /// returning a new kind if ANY of its values changed, or `nil` when nothing
    /// changed (so callers only emit an edit for genuinely affected nodes).
    /// `FeatureKind` is not Equatable, so change detection is per-`Expr` value.
    /// The `formula` is always preserved on the rebuilt `Expr`.
    static func reevaluatedKind(
        _ kind: FeatureKind, with values: [String: Double]
    ) -> FeatureKind? {
        func updated(_ expr: Expr) -> Expr? {
            guard let formula = expr.formula else { return nil }  // not variable-driven
            // A formula that no longer resolves — its variable was deleted or
            // renamed — errors to 0 (spec §6.6). Propagate the 0 so the breakage
            // surfaces (the step goes empty/errored) rather than silently keeping
            // the last resolved value with a now-dangling formula.
            let v = ExpressionEvaluator.evaluate(formula, variables: values) ?? 0
            guard v != expr.value else { return nil }
            return Expr(value: v, formula: formula)
        }
        switch kind {
        case let .extrude(profile, plane, distance, symmetric, boolean, extras):
            guard let d = updated(distance) else { return nil }
            return .extrude(
                profile: profile, plane: plane, distance: d,
                symmetric: symmetric, boolean: boolean, extraProfiles: extras)
        case let .revolve(profile, plane, axis, angle, boolean, elevation):
            // Either or both may be formula-driven.
            let a = updated(angle)
            let e = elevation.flatMap(updated)
            guard a != nil || e != nil else { return nil }
            return .revolve(profile: profile, plane: plane, axis: axis, angle: a ?? angle,
                            boolean: boolean, elevation: e ?? elevation)
        case let .sweep(profile, plane, spine, boolean, helix, design?):
            let twist = updated(design.twist), scale = updated(design.scale)
            guard twist != nil || scale != nil else { return nil }
            var next = design
            next.twist = twist ?? design.twist
            next.scale = scale ?? design.scale
            return .sweep(profile: profile, plane: plane, spine: spine, boolean: boolean,
                          helix: helix, design: next)
        case let .loft(sections, boolean, design?):
            let start = updated(design.start.magnitude), end = updated(design.end.magnitude)
            guard start != nil || end != nil else { return nil }
            var next = design
            next.start.magnitude = start ?? design.start.magnitude
            next.end.magnitude = end ?? design.end.magnitude
            return .loft(sections: sections, boolean: boolean, design: next)
        case let .pushPull(face, distance, mode):
            guard let d = updated(distance) else { return nil }
            return .pushPull(face: face, distance: d, mode: mode)
        case let .scaleFace(face, factor):
            guard let f = updated(factor) else { return nil }
            return .scaleFace(face: face, factor: f)
        case let .rotateFace(face, angle, axis):
            guard let a = updated(angle) else { return nil }
            return .rotateFace(face: face, angle: a, axis: axis)
        case let .rotateAroundAxis(design):
            guard let a = updated(design.angle) else { return nil }
            var next = design
            next.angle = a
            return .rotateAroundAxis(design: next)
        case let .fillet(body, edges, radius):
            guard let r = updated(radius) else { return nil }
            return .fillet(body: body, edges: edges, radius: r)
        case let .chamfer(body, edges, setback):
            guard let s = updated(setback) else { return nil }
            return .chamfer(body: body, edges: edges, setback: s)
        case let .shell(body, openFaces, thickness, corner):
            guard let t = updated(thickness) else { return nil }
            return .shell(body: body, openFaces: openFaces, thickness: t, corner: corner)
        // The other kinds the History field takes a variable for
        // (`EditorViewModel.kind(_:replacingExpr:)`).
        case let .draftExtrude(profile, plane, distance, taperAngle, symmetric, boolean):
            guard let d = updated(distance) else { return nil }
            return .draftExtrude(profile: profile, plane: plane, distance: d, taperAngle: taperAngle,
                                 symmetric: symmetric, boolean: boolean)
        case let .offsetFace(body, faces, distance):
            guard let d = updated(distance) else { return nil }
            return .offsetFace(body: body, faces: faces, distance: d)
        case let .blendRadius(body, faces, radius):
            guard let r = updated(radius) else { return nil }
            return .blendRadius(body: body, faces: faces, radius: r)
        default:
            return nil
        }
    }

    /// The variable formulas a node's parameters are driven by (empty when
    /// every value was typed). The same parameters `reevaluatedKind` revisits.
    static func formulas(of kind: FeatureKind) -> [String] {
        let exprs: [Expr]
        switch kind {
        case let .extrude(_, _, distance, _, _, _): exprs = [distance]
        case let .revolve(_, _, _, angle, _, elevation): exprs = [angle] + [elevation].compactMap { $0 }
        case let .sweep(_, _, _, _, _, design?): exprs = [design.twist, design.scale]
        case let .loft(_, _, design?): exprs = [design.start.magnitude, design.end.magnitude]
        case let .pushPull(_, distance, _): exprs = [distance]
        case let .scaleFace(_, factor): exprs = [factor]
        case let .rotateFace(_, angle, _): exprs = [angle]
        case let .rotateAroundAxis(design): exprs = [design.angle]
        case let .fillet(_, _, size), let .chamfer(_, _, size), let .shell(_, _, size, _),
             let .draftExtrude(_, _, size, _, _, _), let .offsetFace(_, _, size), let .blendRadius(_, _, size):
            exprs = [size]
        default: exprs = []
        }
        return exprs.compactMap(\.formula)
    }

    /// Pre-resolve feature `Expr` formulas against the current variable values,
    /// writing the fresh `.value` into `document.features` IN PLACE. Optional hook
    /// for a rebuild triggered by means OTHER than a variable edit (so it still
    /// honours current variable values): `evaluate()` reads `Expr.value`, never
    /// `.formula`, so the graph must already hold the resolved values before any
    /// `performRebuild`. Not undoable — `.value` is a derived cache of `.formula`.
    func resolveExprFormulas() {
        let values = variableValues()
        for index in document.features.nodes.indices {
            if let newKind = Self.reevaluatedKind(document.features.nodes[index].kind, with: values) {
                document.features.nodes[index].kind = newKind
            }
        }
    }

    /// Fan-out after any variable add/edit/delete (the VM performs the mutating
    /// command, then calls this):
    ///
    /// (a) Re-resolve `document.variables` (creation-order rule) and write the
    ///     resolved `.value` back into each variable — a derived cache, updated in
    ///     place (not a separate undo step; undoing the triggering command restores
    ///     the prior snapshots).
    /// (b) FEATURE fan-out: recompute every feature `Expr` that carries a `formula`;
    ///     the changed nodes' `EditFeatureCommand`s ride the SAME `performRebuild`
    ///     as the downstream mesh diff, so one undo reverts the whole feature
    ///     rebuild. The edited graph is pre-resolved so `evaluate()` reads the new
    ///     `.value`.
    /// (c) SKETCH fan-out: recompute every `SketchDimension` that carries a
    ///     `formula`; each affected sketch re-solves (SketchSolverBridge) and
    ///     rebuilds its dependents via `rebuildForSketchChange` — as its OWN undo
    ///     step, SEPARATE from the feature rebuild (atomic bundling is a later
    ///     tranche).
    ///
    /// Steps (a)–(c) and the dependent feature/sketch rebuilds are deferred
    /// through the rebuild queue so an in-flight rebuild settles before
    /// variables or sketches mutate. Guarded by `isRebuilding` so a rebuild
    /// already in flight never re-enters.
    @discardableResult
    func variablesDidChange(mode: RebuildMode = .detached,
                            then: (@MainActor () -> Void)? = nil) -> RebuildTicket {
        guard !isRebuilding else {
            then?()
            let ticket = RebuildTicket()
            ticket.markLanded()
            return ticket
        }

        var didPrepare = false
        var touchedSketchIDs: Set<SketchID> = []

        @MainActor
        func prepareIfNeeded(_ session: DocumentSession) {
            guard !didPrepare else { return }
            didPrepare = true

            // (a) Resolve + cache values back into the variables.
            let resolved = VariableTable.resolve(session.document.variables)
            let values = resolved.values
            for index in session.document.variables.indices where index < resolved.resolved.count {
                session.document.variables[index].value = resolved.resolved[index].value
            }
            session.didChange()

            // (c) Sketch dimension formulas -> one re-solve step per sketch.
            for sketchIndex in session.document.sketches.indices {
                let sketch = session.document.sketches[sketchIndex]
                var proposed = sketch
                var dimCommands: [DocumentCommand] = []
                for dimIndex in sketch.dimensions.indices {
                    let before = sketch.dimensions[dimIndex]
                    guard let formula = before.formula else { continue }
                    // Broken formula (deleted/renamed variable) errors to 0 — surface
                    // it rather than silently keeping the stale dimension value.
                    let v = ExpressionEvaluator.evaluate(formula, variables: values) ?? 0
                    guard v != before.value else { continue }
                    var after = before
                    after.value = v
                    proposed.dimensions[dimIndex] = after
                    dimCommands.append(UpdateSketchDimensionCommand(
                        sketchID: sketch.id, before: before, after: after))
                }
                guard !dimCommands.isEmpty else { continue }

                let outcome = SketchSolverBridge.solveOutcome(
                    proposed, movingEntity: nil, dragTarget: nil)
                var commands = dimCommands
                // Same gate as the drag path (R2-3): if the new dimension values
                // make the system CONFLICTING, the dimensions still update (they
                // are what the user's variable edit means) but the solver's
                // best-fit compromise is NOT written over the geometry.
                if outcome.structuralResidual <= 1e-3 {
                    for (before, after) in zip(sketch.entities, outcome.entities) where before != after {
                        commands.append(UpdateSketchEntityCommand(
                            sketchID: sketch.id, before: before, after: after))
                    }
                }
                session.perform(CompositeCommand(title: L("Variables"), commands: commands))
                touchedSketchIDs.insert(sketch.id)
            }
        }

        enqueueRebuild(mode, then: nil) { [weak self] in
            guard let self, !self.isRebuilding else { return nil }
            prepareIfNeeded(self)
            let resolved = VariableTable.resolve(self.document.variables)
            let currentValues = resolved.values
            var editedGraph = self.document.features
            var editCommands: [DocumentCommand] = []
            for (index, node) in self.document.features.nodes.enumerated() {
                guard let newKind = Self.reevaluatedKind(node.kind, with: currentValues) else { continue }
                editCommands.append(EditFeatureCommand(
                    featureID: node.id, before: node.kind, after: newKind))
                editedGraph.nodes[index].kind = newKind
            }
            guard !editCommands.isEmpty else { return nil }
            return RebuildRequest(editedGraph: editedGraph, leadingCommands: editCommands,
                                  title: L("Variables"))
        }

        return enqueueRebuild(mode, then: then) { [weak self] in
            guard let self, !self.isRebuilding else { return nil }
            prepareIfNeeded(self)
            guard !touchedSketchIDs.isEmpty,
                  self.document.features.nodes.contains(where: {
                      !$0.referencedSketchIDs.isDisjoint(with: touchedSketchIDs)
                  }) else { return nil }
            return RebuildRequest(editedGraph: self.document.features, leadingCommands: [],
                                  title: L("Update Sketch"))
        }
    }
}
