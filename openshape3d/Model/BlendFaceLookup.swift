//
//  BlendFaceLookup.swift
//  openshape3d
//
//  Which fillet or chamfer made a face. Tapping the round of a fillet (or
//  the bevel of a chamfer) reopens that feature with its edges and its
//  drag handle, so its size can be changed in place, as in other direct
//  modellers. A face belongs to a blend when every point of it lies within
//  the blend's size of one of the sharp edges the blend replaced: a
//  fillet's round never strays further than its radius from the edge it
//  rounded, a chamfer's bevel no further than its setback.
//
//  Points and stored edge signatures are both in the body's local space.
//

import Foundation
import simd

nonisolated extension FeatureGraph {
    /// The active fillet or chamfer of `bodyID` that made the face carrying
    /// the kernel name `name` and made of `facePoints` (body-local), or nil.
    ///
    /// The name narrows it to the blend that minted the face: its creator,
    /// or the operation of an `opFace` — never a face a later op made from
    /// it (a cut through the round names its section face after the round
    /// among its parents; that face is not the round). A blend's name alone
    /// is not enough either: it also mints a wall it merged or split, which
    /// a name cannot tell from the round it generated. So the face must also
    /// lie within the blend's size of one of its edges' LINES — the round or
    /// bevel always does, a wall reaching away from the edge does not. The
    /// line, not the edge's span, is what the distance test below lacks: a
    /// round that runs on past its edge's end (into a chamfer, at a slant)
    /// fails the span and is found here.
    func blendFeature(forBody bodyID: BodyID, named name: ElementName,
                      facePoints: [SIMD3<Double>]) -> FeatureID? {
        guard !facePoints.isEmpty else { return nil }
        var candidates = [name.creator]
        if case let .opFace(operation, _, _) = name.source, operation != name.creator {
            candidates.append(operation)
        }
        let activeCount = rollbackIndex ?? nodes.count
        for id in candidates {
            guard let index = index(of: id), index < activeCount, !nodes[index].suppressed,
                  let blend = Self.blend(nodes[index].kind, of: bodyID) else { continue }
            for edge in blend.edges
            where Self.allWithin(blend.reach, of: edge.signature, facePoints, alongLine: true) {
                return id
            }
        }
        return nil
    }

    /// A fillet's or chamfer's edges on `bodyID` and how far its face can
    /// stray from them, or nil for any other feature.
    private static func blend(_ kind: FeatureKind, of bodyID: BodyID)
        -> (edges: [EdgeRef], reach: Double)? {
        let edges: [EdgeRef]
        let size: Double
        switch kind {
        case let .fillet(body, refs, radius) where body.bodyID == bodyID:
            edges = refs; size = radius.value
        case let .chamfer(body, refs, setback) where body.bodyID == bodyID:
            edges = refs; size = setback.value
        default:
            return nil
        }
        guard size > 0 else { return nil }
        // Chord sag and float rounding: a few percent of the size.
        return (edges, size * 1.05 + 1e-4)
    }

    /// The latest active fillet or chamfer of `bodyID` that made the face
    /// whose points are `facePoints` (body-local), or nil.
    func blendFeature(forBody bodyID: BodyID, facePoints: [SIMD3<Double>]) -> FeatureID? {
        guard !facePoints.isEmpty else { return nil }
        let active = nodes.prefix(rollbackIndex ?? nodes.count)
        for node in active.reversed() where !node.suppressed {
            guard let blend = Self.blend(node.kind, of: bodyID) else { continue }
            for edge in blend.edges where Self.allWithin(blend.reach, of: edge.signature, facePoints) {
                return node.id
            }
        }
        return nil
    }

    /// Every point within `reach` of the edge — of its span, or with
    /// `alongLine` of the whole line it lies on.
    private static func allWithin(_ reach: Double, of edge: EdgeSignature, _ points: [SIMD3<Double>],
                                  alongLine: Bool = false) -> Bool {
        let length = simd_length(edge.direction)
        guard length > 1e-12 else { return false }
        let d = edge.direction / length
        let a = edge.midpoint - d * (edge.length / 2)
        for p in points {
            let t = simd_dot(p - a, d)
            let closest: SIMD3<Double>
            if alongLine {
                closest = a + d * t
            } else {
                // A round meets the edge's end faces square, so its points
                // project within the edge's span; a point well past either
                // end is elsewhere.
                guard t >= -reach, t <= edge.length + reach else { return false }
                closest = a + d * min(max(t, 0), edge.length)
            }
            if simd_distance(p, closest) > reach { return false }
        }
        return true
    }
}
