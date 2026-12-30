//
//  EditorViewModel+HistoryRows.swift
//  modlr3d
//
//  What a History row says about its step in one line: what it worked on
//  (`historyDetail`) and its main value (`historyValueText`), and whether a
//  tap reopens it in its tool (`reopensInTool`). Pure: names and counts only,
//  no kernel work, since the rows are rebuilt on every document change.
//

import Foundation
import simd

extension EditorViewModel {

    /// Whether a kind of step has a tool its row can open. The single routing
    /// point: `selectHistoryRow` follows it, and so does `FeatureRow.opensInTool`,
    /// which also asks whether this step can open now.
    nonisolated static func reopensInTool(_ kind: FeatureKind) -> Bool {
        switch kind {
        case .loft, .extrude, .revolve, .fillet, .chamfer, .shell, .deleteFace, .boolean: return true
        case .transform, .mirror, .pattern, .offsetFace, .blendRadius, .translate, .rotateAroundAxis: return true
        // A helix, or a sweep with no recorded design, has no tool to open in;
        // a draft extrude has no interactive tool.
        case let .sweep(_, _, _, _, helix, design): return helix == nil && design != nil
        default: return false
        }
    }

    /// Whether that tool is also where the step's edges, faces or bodies are
    /// picked again, so a separate "Edit Edges" would only repeat the tap.
    nonisolated static func toolRepicksReferences(_ kind: FeatureKind) -> Bool {
        switch kind {
        case .fillet, .chamfer, .shell, .deleteFace, .boolean, .translate, .rotateAroundAxis: return true
        default: return false
        }
    }

    /// What the step worked on: the sketch of its profile, its edges or
    /// faces, its tools, its body. Nil when there is nothing to say.
    nonisolated static func historyDetail(
        _ kind: FeatureKind, sketchName: (SketchID) -> String?, bodyName: (BodyID) -> String?
    ) -> String? {
        switch kind {
        case let .loft(sections, _, design):
            let n = design?.sections.count ?? sections.count
            return LCount(n, one: "1 section", other: "\(n) sections")
        case .extrude, .draftExtrude, .revolve, .sweep:
            return sketches(kind.profileRefs.map(\.sketchID), sketchName: sketchName,
                            several: { LCount($0, one: "1 profile", other: "\($0) profiles") })
        case let .fillet(_, edges, _), let .chamfer(_, edges, _):
            return edgeCount(edges.count)
        case let .shell(_, faces, _, _):
            return faceCount(faces.count)
        case let .deleteFace(_, faces), let .offsetFace(_, faces, _), let .blendRadius(_, faces, _):
            return faceCount(faces.count)
        case .pushPull, .moveFace, .scaleFace, .rotateFace, .draftFace, .replaceFace:
            return faceCount(1)
        case let .boolean(kind, _, tools, design):
            if kind == .union {
                let n = 1 + (design?.extraTargets.count ?? 0) + tools.count
                return LCount(n, one: "1 body", other: "\(n) bodies")
            }
            return LCount(tools.count, one: "1 tool", other: "\(tools.count) tools")
        case let .pattern(_, _, extras?, _) where !extras.isEmpty:
            let n = 1 + extras.count
            return LCount(n, one: "1 body", other: "\(n) bodies")
        case let .mirror(body, _, _), let .pattern(body, _, _, _), let .transform(body, _),
             let .scale(body, _, _):
            return bodyName(body.bodyID) ?? L("1 body")
        case let .translate(design):
            if design.bodies.count == 1, let only = design.bodies.first {
                return bodyName(only.bodyID) ?? L("1 body")
            }
            return LCount(design.bodies.count, one: "1 body", other: "\(design.bodies.count) bodies")
        case let .rotateAroundAxis(design):
            if design.faces.isEmpty && design.edges.isEmpty {
                if design.bodies.count == 1, let only = design.bodies.first {
                    return bodyName(only.bodyID) ?? L("1 body")
                }
                return LCount(design.bodies.count, one: "1 body", other: "\(design.bodies.count) bodies")
            }
            if design.bodies.isEmpty && design.edges.isEmpty {
                return faceCount(design.faces.count)
            }
            if design.bodies.isEmpty && design.faces.isEmpty {
                return edgeCount(design.edges.count)
            }
            let total = design.bodies.count + design.faces.count + design.edges.count
            return LCount(total, one: "1 item", other: "\(total) items")
        case let .deleteBody(bodies):
            return LCount(bodies.count, one: "1 body", other: "\(bodies.count) bodies")
        case let .imprint(_, sketchIDs):
            return sketches(sketchIDs, sketchName: sketchName,
                            several: { LCount($0, one: "1 sketch", other: "\($0) sketches") })
        case .primitive:
            return nil
        }
    }

    /// The step's main value with its unit, lengths in the person's unit;
    /// nil when it has none (booleans, moves, mirrors…).
    nonisolated static func historyValueText(_ kind: FeatureKind, unit: DisplayUnit) -> String? {
        func length(_ mm: Double) -> String { unit.compactLengthString(fromMM: mm) }
        func degrees(_ value: Double) -> String { DisplayUnit.groupedNumber(value, maxFractionDigits: 2) + "°" }
        switch kind {
        case let .extrude(_, _, distance, _, _, _): return length(distance.value)
        case let .draftExtrude(_, _, distance, _, _, _): return length(distance.value)
        case let .pushPull(_, distance, _): return length(distance.value)
        case let .offsetFace(_, _, distance): return length(distance.value)
        case let .blendRadius(_, _, radius): return length(radius.value)
        case let .chamfer(_, _, setback): return length(setback.value)
        case let .fillet(_, _, radius): return length(radius.value)
        case let .shell(_, _, thickness, _): return length(thickness.value)
        case let .revolve(_, _, _, angle, _, _): return degrees(angle.value)
        case let .draftFace(_, _, _, angle): return degrees(angle.value)
        case let .rotateFace(_, angle, _): return degrees(angle.value * 180 / .pi)
        case let .rotateAroundAxis(design): return degrees(design.angle.value)
        case let .scaleFace(_, factor): return "×" + DisplayUnit.groupedNumber(factor.value, maxFractionDigits: 3)
        case let .pattern(_, spec, _, _): return "×\(spec.instanceCount)"
        case let .translate(design):
            return length(simd_length(design.delta))
        default: return nil
        }
    }

    private nonisolated static func edgeCount(_ n: Int) -> String {
        LCount(n, one: "1 edge", other: "\(n) edges")
    }

    private nonisolated static func faceCount(_ n: Int) -> String {
        LCount(n, one: "1 face", other: "\(n) faces")
    }

    /// One sketch: its name. Several: "N …" of the refs.
    private nonisolated static func sketches(
        _ ids: [SketchID], sketchName: (SketchID) -> String?, several: (Int) -> String
    ) -> String? {
        guard let first = ids.first else { return nil }
        var distinct: [SketchID] = []
        for id in ids where !distinct.contains(id) { distinct.append(id) }
        if distinct.count > 1 { return several(ids.count) }
        return sketchName(first) ?? several(ids.count)
    }
}
