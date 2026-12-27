//
//  SketchMerge.swift
//  modlr3d
//
//  Sketch menu ▸ Merge Sketches: fold other sketches lying in the active
//  sketch's plane into it. Pure values: the editor wraps the result in one
//  `MergeSketchesCommand`. Coplanar sketches may still have different
//  origins, axes and even opposite normals, so every plane-local value is
//  re-expressed through `SketchFrameMap`; entity ids are kept, so the
//  constraints, dimensions and features naming them keep working.
//

import Foundation
import simd

nonisolated enum SketchMerge {

    enum Failure: Error, Equatable {
        /// A source is not in the target's plane.
        case notCoplanar
        /// An axis-aligned rectangle (`.rect`) would have to turn or flip.
        case rectangleCannotTurn
        /// Horizontal/Vertical relations under a turn that is not a multiple of 90°.
        case axisRelationCannotTurn
        /// A feature built on a source facing the other way cannot be
        /// re-pointed exactly (a formula-driven distance, a revolve, a sweep).
        case featureCannotFlip

        var message: String {
            switch self {
            case .notCoplanar: L("The sketches are not on the same plane.")
            case .rectangleCannotTurn:
                L("A rectangle in the sketches cannot be turned to the merged sketch's axes.")
            case .axisRelationCannotTurn:
                L("Horizontal or vertical constraints cannot follow a turn of the sketch axes.")
            case .featureCannotFlip:
                L("A feature built on a sketch facing the other way cannot be moved onto this one.")
            }
        }
    }

    struct Result {
        /// The target with every source's content appended (target frame).
        var merged: Sketch
        /// The feature graph with every reference to a source re-pointed at the target.
        var features: FeatureGraph
    }

    /// Merge `sources` into `target`. Fails, changing nothing, rather than
    /// dropping or reshaping geometry it cannot carry exactly.
    static func merge(_ sources: [Sketch], into target: Sketch,
                      features: FeatureGraph) -> Swift.Result<Result, Failure> {
        var merged = target
        var maps: [SketchID: SketchFrameMap] = [:]
        for source in sources {
            guard let map = SketchTransform.frameMap(from: source.plane, to: target.plane)
            else { return .failure(.notCoplanar) }
            switch mapped(source, by: map) {
            case .failure(let failure): return .failure(failure)
            case .success(let content): append(content, to: &merged)
            }
            maps[source.id] = map
        }
        switch rewrite(features, maps: maps, target: target.id) {
        case .failure(let failure): return .failure(failure)
        case .success(let graph): return .success(Result(merged: merged, features: graph))
        }
    }

    /// `source`'s content re-expressed in the target frame (plane untouched).
    static func mapped(_ source: Sketch, by map: SketchFrameMap) -> Swift.Result<Sketch, Failure> {
        guard let entities = SketchTransform.map(entities: source.entities, by: map)
        else { return .failure(.rectangleCannotTurn) }
        let axisKinds = source.constraints.contains { $0.kind == .horizontal || $0.kind == .vertical }
            || source.dimensions.contains { $0.kind == .horizontal || $0.kind == .vertical }
            || source.lineDimensionKinds.values.contains { $0 == .horizontal || $0 == .vertical }
        if axisKinds, !map.isAxisAligned { return .failure(.axisRelationCannotTurn) }
        let swap = map.isAxisAligned && map.swapsAxes
        // A reflected arc swaps its start and end, so refs to its ends swap too.
        let arcs = Set(source.entities.compactMap { e -> UUID? in
            if case .arc = e { return e.id }; return nil
        })
        func ref(_ r: ConstraintRef) -> ConstraintRef {
            guard map.mirrored, arcs.contains(r.entityID) else { return r }
            var out = r
            switch r.role {
            case .endpointA: out.role = .endpointB
            case .endpointB: out.role = .endpointA
            default: break
            }
            return out
        }
        var out = source
        out.entities = entities
        out.constraints = source.constraints.map { c in
            var c = c
            c.refs = c.refs.map(ref)
            if swap, c.kind == .horizontal { c.kind = .vertical }
            else if swap, c.kind == .vertical { c.kind = .horizontal }
            return c
        }
        out.dimensions = source.dimensions.map { d in
            var d = d
            d.refs = d.refs.map(ref)
            d.labelOffset = d.labelOffset.map(map.vector)
            if swap, d.kind == .horizontal { d.kind = .vertical }
            else if swap, d.kind == .vertical { d.kind = .horizontal }
            return d
        }
        // A line's horizontal / vertical dimension measures along the other
        // axis once the frame turns a quarter, like the dimensions above.
        out.lineDimensionKinds = source.lineDimensionKinds.mapValues { kind in
            guard swap else { return kind }
            switch kind {
            case .horizontal: return .vertical
            case .vertical: return .horizontal
            default: return kind
            }
        }
        out.disconnectedEndpoints = source.disconnectedEndpoints.map(ref)
        out.circleRadiusDirections = source.circleRadiusDirections.mapValues(map.vector)
        out.rectangleSizingAnchors = source.rectangleSizingAnchors.mapValues { anchor(anchorOf: $0, map) }
        out.splineDesigns = source.splineDesigns.mapValues { design in
            var d = design
            d.points = design.points.map(map.point)
            d.tangents = design.tangents.mapValues { t in
                var t = t
                t.direction = map.vector(t.direction)
                t.inDirection = t.inDirection.map(map.vector)
                return t
            }
            return d
        }
        // Linear links keep their step direction in (axis.x, axis.z);
        // circular ones always turn about the sketch origin, so when the
        // origin moves the link is released (its copies stay as ordinary
        // entities, as Delete Constraints leaves them) rather than regenerate
        // about the wrong centre. A reflection reverses the turn.
        out.patternLinks = source.patternLinks.compactMap { link in
            var link = link
            switch link.spec.kind {
            case .linear:
                let axis = map.vector(SIMD2(link.spec.axis.x, link.spec.axis.z))
                link.spec.axis = SIMD3(axis.x, link.spec.axis.y, axis.y)
            case .circular:
                guard simd_length(map.offset) < 1e-9 else { return nil }
                if map.mirrored { link.spec.totalAngle = -link.spec.totalAngle }
            case .alongPath:
                return nil
            }
            return link
        }
        return .success(out)
    }

    /// A rectangle's remembered creation corner, after the frame turns.
    private static func anchor(anchorOf a: RectangleSizingAnchor, _ map: SketchFrameMap) -> RectangleSizingAnchor {
        func turned(_ corner: (x: Bool, y: Bool)) -> (x: Bool, y: Bool) {
            let v = map.vector(SIMD2(corner.x ? 1 : -1, corner.y ? 1 : -1))
            return (v.x > 0, v.y > 0)
        }
        switch a {
        case .center: return .center
        case .minMin, .minMax, .maxMin, .maxMax:
            let c = turned(a.cornerUsesMax ?? (false, false))
            switch (c.x, c.y) {
            case (false, false): return .minMin
            case (false, true): return .minMax
            case (true, false): return .maxMin
            case (true, true): return .maxMax
            }
        case .centerMinMin, .centerMinMax, .centerMaxMin, .centerMaxMax:
            let c = turned(a.annotationCornerUsesMax ?? (false, false))
            switch (c.x, c.y) {
            case (false, false): return .centerMinMin
            case (true, false): return .centerMinMax
            case (false, true): return .centerMaxMin
            case (true, true): return .centerMaxMax
            }
        }
    }

    /// Every per-sketch field, so nothing a source carried is lost.
    private static func append(_ s: Sketch, to merged: inout Sketch) {
        merged.entities += s.entities
        merged.constructionEntityIDs.formUnion(s.constructionEntityIDs)
        merged.constraints += s.constraints
        merged.dimensions += s.dimensions
        merged.patternLinks += s.patternLinks
        merged.rectangleSizingAnchors.merge(s.rectangleSizingAnchors) { a, _ in a }
        merged.rotatedRectangleEdges.merge(s.rotatedRectangleEdges) { a, _ in a }
        merged.disconnectedEndpoints += s.disconnectedEndpoints
        merged.circleRadiusDirections.merge(s.circleRadiusDirections) { a, _ in a }
        merged.lineDimensionKinds.merge(s.lineDimensionKinds) { a, _ in a }
        merged.splineDesigns.merge(s.splineDesigns) { a, _ in a }
    }

    // MARK: - Features

    /// Re-point every reference to a merged source at `target`: profile seeds
    /// move into the target frame. A source facing the other way flips the
    /// extrude direction, so its plain extrudes negate their distance; any
    /// other direction-bearing feature on such a source refuses the merge.
    static func rewrite(_ graph: FeatureGraph, maps: [SketchID: SketchFrameMap],
                        target: SketchID) -> Swift.Result<FeatureGraph, Failure> {
        func profile(_ p: ProfileRef) -> ProfileRef {
            guard let map = maps[p.sketchID] else { return p }
            var p = p
            p.sketchID = target
            p.seedPoint = p.seedPoint.map(map.point)
            return p
        }
        func plane(_ ref: PlaneRef) -> PlaneRef {
            guard case .sketch(let id) = ref.source, maps[id] != nil else { return ref }
            return PlaneRef(source: .sketch(target))
        }
        func flips(_ ref: PlaneRef) -> Bool {
            guard case .sketch(let id) = ref.source else { return false }
            return maps[id]?.mirrored == true
        }
        func flipped(_ e: Expr) -> Expr? {
            e.formula == nil ? Expr(value: -e.value) : nil
        }
        var out = graph
        for i in out.nodes.indices {
            switch out.nodes[i].kind {
            case let .extrude(p, pl, distance, symmetric, boolean, extras):
                var d = distance
                if flips(pl), !symmetric {
                    guard let f = flipped(distance) else { return .failure(.featureCannotFlip) }
                    d = f
                }
                out.nodes[i].kind = .extrude(profile: profile(p), plane: plane(pl), distance: d,
                                             symmetric: symmetric, boolean: boolean,
                                             extraProfiles: extras.map(profile))
            case let .draftExtrude(p, pl, distance, taper, symmetric, boolean):
                var d = distance
                if flips(pl), !symmetric {
                    guard let f = flipped(distance) else { return .failure(.featureCannotFlip) }
                    d = f
                }
                out.nodes[i].kind = .draftExtrude(profile: profile(p), plane: plane(pl), distance: d,
                                                  taperAngle: taper, symmetric: symmetric, boolean: boolean)
            case let .revolve(p, pl, axis, angle, boolean, elevation):
                if flips(pl) { return .failure(.featureCannotFlip) }
                var a = axis
                if case let .sketchLine(id, line) = axis.source, maps[id] != nil {
                    a = AxisRef(source: .sketchLine(target, line))
                }
                out.nodes[i].kind = .revolve(profile: profile(p), plane: plane(pl), axis: a,
                                             angle: angle, boolean: boolean, elevation: elevation)
            case let .sweep(p, pl, spine, boolean, helix, design):
                if flips(pl) { return .failure(.featureCannotFlip) }
                out.nodes[i].kind = .sweep(profile: profile(p), plane: plane(pl), spine: spine,
                                           boolean: boolean, helix: helix, design: design)
            case let .loft(sections, boolean, design):
                out.nodes[i].kind = .loft(sections: sections.map(profile), boolean: boolean,
                                          design: design?.mapped(profile: profile, face: { $0 }))
            case let .mirror(body, pl, keep):
                // A mirror plane is the same plane whichever way it faces.
                out.nodes[i].kind = .mirror(body: body, plane: plane(pl), keepOriginal: keep)
            case let .imprint(body, sketches):
                var ids: [SketchID] = []
                for id in sketches.map({ maps[$0] != nil ? target : $0 }) where !ids.contains(id) {
                    ids.append(id)
                }
                out.nodes[i].kind = .imprint(body: body, sketches: ids)
            default:
                break
            }
        }
        return .success(out)
    }
}
