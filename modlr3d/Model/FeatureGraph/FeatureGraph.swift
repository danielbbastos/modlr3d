//
//  FeatureGraph.swift
//  modlr3d
//
//  Phase D (Task B1) — the parametric history ENGINE. A `FeatureGraph` is an
//  ordered list of editable `FeatureNode`s; `evaluate` replays them in order into
//  a live set of bodies + per-body `FaceTable`s, reproducing exactly the geometry
//  the live tools build (primitive → mesh, profile → extrude → boolean, planar
//  face push/pull) so that editing any step's parameter and re-evaluating
//  rebuilds everything downstream — including re-resolving a persisted `FaceRef`
//  against the freshly rebuilt geometry (the topological-naming payoff).
//
//  Everything here is `nonisolated` pure geometry, replayed off the main actor
//  and round-tripped through the SwiftData store as JSON. Model space is Double;
//  every emitted `Body` gets a FRESH `meshRevision` from `nextRevision()` so the
//  GPU cache invalidates, and reuses `node.outputBodyIDs` (never mints a new
//  `BodyID` on rebuild) so selection / transform / material survive an edit.
//
//  Tranche 1 EVALUATES `.primitive`, `.extrude`, `.boolean`, and
//  `.pushPull(.planarAxial)`. The remaining kinds are DEFINED (so the graph type
//  is total and Codable) but return `.kernelFailure` from `evaluate` rather than
//  building geometry — they are recorded/evaluated in tranche 2.
//

import Foundation
import simd
import Euclid

// MARK: - Placeholder value types (tranche-2 payloads)

/// One direction of a linear body pattern: copies step along `axis`
/// (world, normalised on use). `distance` is signed — negative steps the
/// other way. Spacing: `distance` is between neighbours; Total: it is first
/// to last centre, split over `count − 1` steps.
nonisolated struct PatternDirection: Codable, Hashable, Sendable {
    enum DistanceType: String, Codable, Hashable, Sendable { case spacing, total }
    var axis: SIMD3<Double>
    var distanceType: DistanceType
    var distance: Double
    var count: Int                // instances along this direction incl. the original

    init(axis: SIMD3<Double>, distanceType: DistanceType = .spacing, distance: Double, count: Int) {
        self.axis = axis
        self.distanceType = distanceType
        self.distance = distance
        self.count = count
    }

    /// Centre-to-centre step between neighbours.
    var step: Double {
        switch distanceType {
        case .spacing: return distance
        case .total: return count < 2 ? 0 : distance / Double(count - 1)
        }
    }
}

/// Linear/circular/along-path 3D body-pattern descriptor (tranche 4). `count` is
/// the TOTAL number of instances including the original, so a pattern EMITS
/// `count − 1` copies; `axis` is the linear direction or the circular rotation
/// axis (world); `totalAngle` is the circular first→last sweep in RADIANS.
nonisolated struct PatternSpec: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Hashable, Sendable { case linear, circular, alongPath }
    var kind: Kind
    var axis: SIMD3<Double>       // linear: direction; circular: rotation axis (world)
    /// Circular only: a point ON the rotation axis. Was implicitly the world
    /// origin before construction axes existed (spec §6.2), which is why it
    /// decodes to `.zero` when absent — every pattern written before this
    /// field spun about the origin, and must keep doing so.
    var center: SIMD3<Double>
    var count: Int                // TOTAL instances incl. the original (>=1)
    var spacing: Double           // linear / alongPath: adjacent-center distance
    var totalAngle: Double        // circular: first->last sweep in RADIANS
    var rotateInstances: Bool
    /// Linear only: up to three directions (line, grid, block). Nil for
    /// circular, alongPath, older documents and old-style agent calls, which
    /// use `axis` / `spacing` / `count`. When set, those mirror the first
    /// direction that repeats so they always read sensibly.
    var directions: [PatternDirection]?
    /// Circular only: whether `totalAngle` is the full sweep (`.total`, default
    /// when nil) or the step between adjacent copies (`.spacing`).
    var angleType: PatternDirection.DistanceType?
    /// Along-path only: ordered connected segments in world space (mm).
    var path: [SweepPathSegment]?
    /// Along-path only: whether copies step by `spacing` (`.spacing`, default
    /// when nil) or distribute evenly along the full path length (`.total`).
    var pathDistanceType: PatternDirection.DistanceType?
    /// Along-path only: traverse `path` in reverse order (default false).
    var reverseDirection: Bool?

    init(
        kind: Kind = .linear,
        axis: SIMD3<Double> = SIMD3(1, 0, 0),
        center: SIMD3<Double> = .zero,
        count: Int = 1,
        spacing: Double = 0,
        totalAngle: Double = 2 * .pi,
        rotateInstances: Bool = true,
        directions: [PatternDirection]? = nil,
        angleType: PatternDirection.DistanceType? = nil,
        path: [SweepPathSegment]? = nil,
        pathDistanceType: PatternDirection.DistanceType? = nil,
        reverseDirection: Bool? = nil
    ) {
        self.kind = kind
        self.axis = axis
        self.center = center
        self.count = count
        self.spacing = spacing
        self.totalAngle = totalAngle
        self.rotateInstances = rotateInstances
        self.directions = nil
        self.angleType = angleType
        self.path = path
        self.pathDistanceType = pathDistanceType
        self.reverseDirection = reverseDirection
        if let directions { setDirections(directions) }
    }

    /// Store `directions` and refill the legacy fields from the first one
    /// that repeats (else the first).
    mutating func setDirections(_ directions: [PatternDirection]) {
        self.directions = directions
        guard let lead = directions.first(where: { $0.count > 1 }) ?? directions.first else { return }
        axis = lead.axis
        spacing = lead.step
        count = lead.count
    }

    /// The linear directions to build: `directions`, else one from the
    /// legacy fields.
    var linearDirections: [PatternDirection] {
        if let directions { return directions }
        return [PatternDirection(axis: axis, distanceType: .spacing, distance: spacing, count: count)]
    }

    /// Total positions including the original (grid size for linear).
    var instanceCount: Int {
        switch kind {
        case .circular, .alongPath: return max(1, count)
        case .linear: return PatternKit.saturatingProduct(linearDirections.map { max(1, $0.count) })
        }
    }

    /// Circular angle interpretation: `.total` when nil (backward compatible).
    var circularAngleType: PatternDirection.DistanceType { angleType ?? .total }

    /// Along-path distance interpretation: `.spacing` when nil.
    var resolvedPathDistanceType: PatternDirection.DistanceType { pathDistanceType ?? .spacing }

    /// Along-path traversal direction: `false` when nil.
    var isPathReversed: Bool { reverseDirection ?? false }

    private enum CodingKeys: String, CodingKey {
        case kind, axis, center, count, spacing, totalAngle, rotateInstances, directions, angleType
        case path, pathDistanceType, reverseDirection
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(kind, forKey: .kind)
        try c.encode(axis, forKey: .axis)
        try c.encode(center, forKey: .center)
        try c.encode(count, forKey: .count)
        try c.encode(spacing, forKey: .spacing)
        try c.encode(totalAngle, forKey: .totalAngle)
        try c.encode(rotateInstances, forKey: .rotateInstances)
        try c.encodeIfPresent(directions, forKey: .directions)
        try c.encodeIfPresent(angleType, forKey: .angleType)
        try c.encodeIfPresent(path, forKey: .path)
        try c.encodeIfPresent(pathDistanceType, forKey: .pathDistanceType)
        try c.encodeIfPresent(reverseDirection, forKey: .reverseDirection)
    }

    /// Hand-written because a synthesized `init(from:)` ignores property
    /// defaults: a stored spec with no `center` key would fail to decode
    /// outright, taking the whole feature node with it.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decode(Kind.self, forKey: .kind)
        axis = try c.decode(SIMD3<Double>.self, forKey: .axis)
        center = try c.decodeIfPresent(SIMD3<Double>.self, forKey: .center) ?? .zero
        count = try c.decode(Int.self, forKey: .count)
        spacing = try c.decode(Double.self, forKey: .spacing)
        totalAngle = try c.decode(Double.self, forKey: .totalAngle)
        rotateInstances = try c.decode(Bool.self, forKey: .rotateInstances)
        directions = try c.decodeIfPresent([PatternDirection].self, forKey: .directions)
        angleType = try c.decodeIfPresent(PatternDirection.DistanceType.self, forKey: .angleType)
        path = try c.decodeIfPresent([SweepPathSegment].self, forKey: .path)
        pathDistanceType = try c.decodeIfPresent(PatternDirection.DistanceType.self, forKey: .pathDistanceType)
        reverseDirection = try c.decodeIfPresent(Bool.self, forKey: .reverseDirection)
    }
}

/// A Codable/Hashable wrapper around a 3D point so `FeatureKind.sweep`'s spine is
/// a plain `[PointWrapper]` (kept a struct so tranche-2 can extend it).
nonisolated struct PointWrapper: Codable, Hashable, Sendable {
    var point: SIMD3<Double>
    init(_ point: SIMD3<Double>) { self.point = point }
}

/// An EXACT helical spine for a sweep — threads, springs, wire inserts.
/// The sweep node still stores its sampled polyline `spine` (what the render
/// mesh follows and what a kernel without the spec would use); when this is
/// present the B-rep is swept along the true helix instead: a 2D line on a
/// cylindrical surface is an exact helix edge, so the wall is the true
/// helicoid and, by Pappus, the volume is section area × true helix length.
///
/// `referenceDirection` (perpendicular to the axis) is where angle 0 points,
/// so the caller's sampled polyline and the kernel's cylinder frame agree on
/// where the helix starts. Positive `pitch` rises along `axisDirection` per
/// turn, right-handed about it when `leftHanded` is false (and left-handed /
/// clockwise looking down `axisDirection` when true); negative pitch descends.
nonisolated struct HelixSpec: Codable, Hashable, Sendable {
    var axisPoint: SIMD3<Double>
    var axisDirection: SIMD3<Double>
    var referenceDirection: SIMD3<Double>
    var radius: Double
    var pitch: Double
    var turns: Double
    var startAngle: Double = 0
    var leftHanded: Bool = false

    init(
        axisPoint: SIMD3<Double>,
        axisDirection: SIMD3<Double>,
        referenceDirection: SIMD3<Double>,
        radius: Double,
        pitch: Double,
        turns: Double,
        startAngle: Double = 0,
        leftHanded: Bool = false
    ) {
        self.axisPoint = axisPoint
        self.axisDirection = axisDirection
        self.referenceDirection = referenceDirection
        self.radius = radius
        self.pitch = pitch
        self.turns = turns
        self.startAngle = startAngle
        self.leftHanded = leftHanded
    }

    private enum CodingKeys: String, CodingKey {
        case axisPoint, axisDirection, referenceDirection, radius, pitch, turns, startAngle, leftHanded
    }

    /// Hand-written because a synthesized `init(from:)` ignores property
    /// defaults: documents saved before `leftHanded` existed omit the key.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        axisPoint = try c.decode(SIMD3<Double>.self, forKey: .axisPoint)
        axisDirection = try c.decode(SIMD3<Double>.self, forKey: .axisDirection)
        referenceDirection = try c.decode(SIMD3<Double>.self, forKey: .referenceDirection)
        radius = try c.decode(Double.self, forKey: .radius)
        pitch = try c.decode(Double.self, forKey: .pitch)
        turns = try c.decode(Double.self, forKey: .turns)
        startAngle = try c.decodeIfPresent(Double.self, forKey: .startAngle) ?? 0
        leftHanded = try c.decodeIfPresent(Bool.self, forKey: .leftHanded) ?? false
    }

    /// Angular progression sign (+1 right-handed, -1 left-handed).
    var angleSign: Double { leftHanded ? -1.0 : 1.0 }

    /// The helix point at angle `theta` (radians from `referenceDirection`).
    func point(at theta: Double) -> SIMD3<Double> {
        let n = simd_normalize(axisDirection)
        let x = simd_normalize(referenceDirection - simd_dot(referenceDirection, n) * n)
        let y = simd_cross(n, x)
        let turn = angleSign * (theta - startAngle) / (2 * .pi)
        return axisPoint + (x * cos(theta) + y * sin(theta)) * radius + n * (pitch * turn)
    }

    /// The unit tangent at angle `theta`.
    func tangent(at theta: Double) -> SIMD3<Double> {
        let n = simd_normalize(axisDirection)
        let x = simd_normalize(referenceDirection - simd_dot(referenceDirection, n) * n)
        let y = simd_cross(n, x)
        return simd_normalize(angleSign * (-x * sin(theta) + y * cos(theta)) * radius + n * (pitch / (2 * .pi)))
    }

    /// Sampled polyline from `startAngle` over `turns`, `perTurn` chords each.
    func sampledSpine(perTurn: Int = 36) -> [SIMD3<Double>] {
        let count = max(1, Int((turns * Double(perTurn)).rounded()))
        return (0...count).map { point(at: startAngle + angleSign * 2 * .pi * turns * Double($0) / Double(count)) }
    }

    /// True helix length: turns × √((2πr)² + pitch²).
    var length: Double { turns * ((2 * .pi * radius) * (2 * .pi * radius) + pitch * pitch).squareRoot() }
}

// MARK: - Feature kinds / nodes / graph (frozen contract)

/// How a shell's wall meets itself at the body's edges. `.round` is the
/// kernel's arc join (rounded outer corners on an outward wall), `.sharp`
/// extends the offset faces until they intersect (mitred corners).
nonisolated enum ShellCorner: String, Codable, Sendable, CaseIterable {
    case sharp, round
}

/// Bodies moved, or copied, from one picked point to another, as one step.
/// Points are world positions. If an earlier step changes, the bodies follow
/// it, but the distance and direction stay as recorded because no saved
/// reference to a picked point exists.
nonisolated struct TranslateDesign: Codable, Hashable, Sendable {
    var bodies: [BodyRef]
    var start: SIMD3<Double>
    var end: SIMD3<Double>
    var copy: Bool
    var delta: SIMD3<Double> { end - start }
}

/// Bodies, planar faces, or edges rotated about a world axis `(axisPoint,
/// axisDirection)` by `angle` (degrees, supporting variable formulas).
/// When `copy` is true (body-only), originals remain and rotated copies are
/// emitted into `node.outputBodyIDs`.
nonisolated struct RotateAroundAxisDesign: Codable, Hashable, Sendable {
    var bodies: [BodyRef]
    var faces: [FaceRef]
    var edges: [EdgeRef]
    var axisPoint: SIMD3<Double>
    var axisDirection: SIMD3<Double>
    var angle: Expr
    var copy: Bool
}

/// One editable operation in the history. Tranche 1 records/evaluates
/// `primitive`, `extrude`, `boolean`, `pushPull(.planarAxial)`; the rest are
/// defined for schema stability and evaluated in tranche 2.
nonisolated enum FeatureKind: Codable, Sendable {
    case primitive(spec: PrimitiveSpec, placement: Transform3D)
    case extrude(
        profile: ProfileRef,
        plane: PlaneRef,
        distance: Expr,
        symmetric: Bool,
        boolean: BooleanIntent,
        extraProfiles: [ProfileRef]
    )
    /// Draft/taper extrude (playbook M1): the profile is lofted to an OFFSET
    /// copy of itself `distance` away, offset = tan(`taperAngle`)·distance, so
    /// the walls slope by the draft angle (cast/mould release). A distinct kind
    /// because it is a genuinely different construction — a loft between two
    /// sections, not a straight prism. `taperAngle` is degrees (converted at
    /// eval); a zero angle would be a plain extrude and is never recorded here.
    case draftExtrude(profile: ProfileRef, plane: PlaneRef, distance: Expr,
                      taperAngle: Expr, symmetric: Bool, boolean: BooleanIntent)
    /// `elevation` lifts the revolve along its axis into a coil: millimetres
    /// along the axis direction, signed, for the whole sweep (not per turn).
    /// It is optional so documents written before it existed decode (nil);
    /// nil, like a value of 0, is the flat revolve those designs always built.
    case revolve(profile: ProfileRef, plane: PlaneRef, axis: AxisRef, angle: Expr, boolean: BooleanIntent,
                 elevation: Expr?)
    /// `helix`, when present, is the EXACT spine the B-rep follows; `spine`
    /// stays the sampled polyline the render mesh sweeps along (and is what
    /// documents written before helices carried — they decode with `helix`
    /// absent, i.e. nil). See `HelixSpec`. `design` is the Sweep tool's exact
    /// path and settings (`SweepDesign`), which then decides the solid; nil on
    /// helices, agent sweeps and documents written before it existed.
    case sweep(profile: ProfileRef, plane: PlaneRef, spine: [PointWrapper], boolean: BooleanIntent,
               helix: HelixSpec?, design: SweepDesign? = nil)
    /// `design` is the Loft tool's sections and end settings (`LoftDesign`),
    /// which then decide the solid; `sections` then holds its sketch profiles
    /// only (made together by `designedLoft`). Nil on agent lofts and
    /// documents written before it existed, which build as they always did.
    case loft(sections: [ProfileRef], boolean: BooleanIntent, design: LoftDesign? = nil)
    /// `design` holds what a Union, Subtract or Intersect of several bodies
    /// needs beyond one target (`BooleanDesign`). Nil for one target whose
    /// originals are consumed, and on documents written before it existed.
    case boolean(kind: BooleanKind, target: BodyRef, tools: [BodyRef], design: BooleanDesign? = nil)
    case transform(body: BodyRef, delta: Transform3D)
    case translate(design: TranslateDesign)
    case rotateAroundAxis(design: RotateAroundAxisDesign)
    case scale(body: BodyRef, factors: PointWrapper, pivot: PointWrapper)
    case mirror(body: BodyRef, plane: PlaneRef, keepOriginal: Bool)
    /// `extraBodies` are further sources patterned alongside `body` (nil on
    /// single-body patterns and documents written before it existed).
    /// `result` combines the originals and copies with its targets (Union,
    /// Subtract, Intersect); nil is New Body. Never `.newBody`.
    case pattern(body: BodyRef, spec: PatternSpec, extraBodies: [BodyRef]? = nil, result: BooleanIntent? = nil)
    case pushPull(face: FaceRef, distance: Expr, mode: PushPullMode)
    /// Spec §5 (face move): translate the referenced planar face by `delta`,
    /// deforming the solid (a lateral move shears it). `delta` is stored in the
    /// face's own basis — (u, v, n) along basisX / basisY / normal — so it is
    /// intrinsic to the face and replays correctly after an upstream edit.
    case moveFace(face: FaceRef, delta: PointWrapper)
    /// Spec §5 (face scale): uniformly scale the referenced planar face about its
    /// centre by `factor`, tapering the solid. Intrinsic (a pure ratio), so it
    /// replays against the re-resolved face after an upstream edit.
    case scaleFace(face: FaceRef, factor: Expr)
    /// Spec §5 (face rotate): rotate the referenced planar face by `angle`
    /// (radians) about a line through its centre. `axis` is stored in the face's
    /// own basis — (u, v, n) along basisX / basisY / normal — so it is intrinsic
    /// to the face and replays correctly after an upstream edit (an in-plane axis
    /// tilts the solid, the normal axis twists it).
    case rotateFace(face: FaceRef, angle: Expr, axis: PointWrapper)
    /// Draft (taper) an EXISTING face by `angle` degrees about the line where
    /// it meets the neutral plane — Draft, the "ALL DRAFT 5°" of a
    /// cast part. Positive narrows the body away from the neutral plane.
    /// Distinct from `draftExtrude`, which tapers as it CREATES the prism.
    case draftFace(face: FaceRef, neutralOrigin: PointWrapper,
                   neutralNormal: PointWrapper, angle: Expr)
    /// Phase E: bevel the referenced convex edges of `body` by a flat `setback`.
    case chamfer(body: BodyRef, edges: [EdgeRef], setback: Expr)
    /// Phase E: round the referenced convex edges of `body` to `radius`.
    case fillet(body: BodyRef, edges: [EdgeRef], radius: Expr)
    /// Phase E: hollow `body` to a wall of `thickness`, cutting the referenced
    /// planar faces open (empty = fully enclosed hollow). Positive `thickness`
    /// hollows inward, negative grows the wall outward. `corner` is optional
    /// so documents written before it existed decode (nil); nil means
    /// `.round`, which is what the kernel always built before, so old designs
    /// keep their geometry.
    case shell(body: BodyRef, openFaces: [FaceRef], thickness: Expr, corner: ShellCorner?)
    /// Spec §4.16: remove the referenced faces and HEAL the surrounding
    /// surfaces back together, deleting the feature (hole, pocket, boss) they
    /// belong to. B-rep only — a mesh has no surfaces to extend.
    case deleteFace(body: BodyRef, faces: [FaceRef])
    /// Offset Face (spec §4.2, the default tool for a picked face):
    /// move `faces` `distance` along their own outward normals — positive
    /// adds material — and let the neighbouring faces extend or trim to meet
    /// them. No Boolean, so it never makes a new body or cuts through.
    /// Planar and curved faces alike: a hole's wall changes its radius, a
    /// fillet its radius. Faces tangent to `faces` move with them; that
    /// chain is found again at every replay, so only the picks are stored.
    /// B-rep only.
    case offsetFace(body: BodyRef, faces: [FaceRef], distance: Expr)
    /// Offset Face's Radius / Diameter on a round: re-make the
    /// blend `faces` — and every round of the same radius tangent to them,
    /// found again at each replay — at `radius`, still tangent to the faces
    /// they round. Not tied to the fillet feature that made them, so it works
    /// on any body's rounds, imported ones included. B-rep only.
    case blendRadius(body: BodyRef, faces: [FaceRef], radius: Expr)
    /// Replace Face (spec §4.12): extend or trim `face` until it lies on the
    /// plane given by `targetOrigin`/`targetNormal`, `flip` choosing which
    /// side when both readings are valid.
    ///
    /// The target is stored as a PLANE, not a `FaceRef`. That is the v1
    /// limitation to know about: the replace is associative to the face it
    /// MOVES (which rebuilds with its body) but not to the face it moves TO —
    /// if that one later shifts, this does not follow it. `sweep` stores its
    /// spine the same way, for the same reason: a ref needs an owning body,
    /// and the target is routinely on a different one.
    case replaceFace(
        face: FaceRef, targetOrigin: PointWrapper, targetNormal: PointWrapper, flip: Bool)
    /// Imprint Edge (spec §4.17): split `body`'s faces along the curves of
    /// `sketches` that lie in them, so a region of a face becomes a face of
    /// its own (to push/pull, offset or paint). B-rep only. The sketches stay
    /// live inputs: editing one re-imprints.
    case imprint(body: BodyRef, sketches: [SketchID])
    /// Delete Body: take `bodies` out of the design. Recorded rather than
    /// done to the document alone, since a body the history produced comes
    /// back at the next rebuild otherwise (2026-12-03, found on device: a
    /// deleted solid reappeared when a new sketch was extruded). Removing
    /// this node from the history brings the bodies back.
    case deleteBody(bodies: [BodyRef])
}

/// A node in the feature graph: stable identity, display name, its operation, a
/// suppress flag, and the `BodyID`s it owns (minted once, reused every rebuild).
extension FeatureKind {
    /// The sketch regions this feature builds from (outer profiles; extras
    /// and loft sections included). Empty for body/face operations.
    var profileRefs: [ProfileRef] {
        switch self {
        case let .extrude(profile, _, _, _, _, extras): return [profile] + extras
        case let .draftExtrude(profile, _, _, _, _, _): return [profile]
        case let .revolve(profile, _, _, _, _, _): return [profile]
        case let .sweep(profile, _, _, _, _, _): return [profile]
        case let .loft(sections, _, _): return sections
        default: return []
        }
    }
}

nonisolated struct FeatureNode: Codable, Identifiable, Sendable {
    let id: FeatureID
    var name: String
    var kind: FeatureKind
    var suppressed: Bool
    var outputBodyIDs: [BodyID]

    init(
        id: FeatureID = FeatureID(),
        name: String,
        kind: FeatureKind,
        suppressed: Bool = false,
        outputBodyIDs: [BodyID]
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.suppressed = suppressed
        self.outputBodyIDs = outputBodyIDs
    }
}

nonisolated extension FeatureNode {
    /// Every sketch this node reads — the union of its profile/extra-profile/loft-
    /// section `ProfileRef.sketchID`s, its `PlaneRef.sketch(sid)` build plane, and
    /// its `AxisRef.sketchLine(sid,_)` axis. `DocumentSession.rebuildForSketchChange`
    /// uses this to skip nodes a given sketch edit does not touch.
    var referencedSketchIDs: Set<SketchID> {
        var ids = Set<SketchID>()
        func addPlane(_ ref: PlaneRef) {
            if case let .sketch(sid) = ref.source { ids.insert(sid) }
        }
        func addAxis(_ ref: AxisRef) {
            if case let .sketchLine(sid, _) = ref.source { ids.insert(sid) }
        }
        switch kind {
        case let .extrude(profile, plane, _, _, _, extraProfiles):
            ids.insert(profile.sketchID)
            for extra in extraProfiles { ids.insert(extra.sketchID) }
            addPlane(plane)
        case let .draftExtrude(profile, plane, _, _, _, _):
            ids.insert(profile.sketchID)
            addPlane(plane)
        case let .revolve(profile, plane, axis, _, _, _):
            ids.insert(profile.sketchID)
            addPlane(plane)
            addAxis(axis)
        case let .sweep(profile, plane, _, _, _, _):
            ids.insert(profile.sketchID)
            addPlane(plane)
        case let .loft(sections, _, _):
            for ref in sections { ids.insert(ref.sketchID) }
        case let .mirror(_, plane, _):
            addPlane(plane)
        case let .imprint(_, sketches):
            ids.formUnion(sketches)
        case .primitive, .boolean, .transform, .translate, .rotateAroundAxis, .scale, .pattern, .pushPull, .moveFace,
             .scaleFace, .rotateFace, .draftFace, .chamfer, .fillet, .shell,
             .deleteFace, .offsetFace, .blendRadius, .replaceFace, .deleteBody:
            break
        }
        return ids
    }

    /// Every construction plane this node builds on — the other sketch-side
    /// input a memo fingerprint must cover (docs/INCREMENTAL_EVAL_DESIGN.md).
    var referencedConstructionPlaneIDs: Set<ConstructionPlaneID> {
        var ids = Set<ConstructionPlaneID>()
        func add(_ ref: PlaneRef) {
            if case let .construction(cid) = ref.source { ids.insert(cid) }
        }
        switch kind {
        case let .extrude(_, plane, _, _, _, _), let .draftExtrude(_, plane, _, _, _, _),
             let .revolve(_, plane, _, _, _, _), let .sweep(_, plane, _, _, _, _),
             let .mirror(_, plane, _):
            add(plane)
        case .primitive, .loft, .boolean, .transform, .translate, .rotateAroundAxis, .scale, .pattern, .pushPull, .moveFace,
             .scaleFace, .rotateFace, .draftFace, .chamfer, .fillet, .shell,
             .deleteFace, .offsetFace, .blendRadius, .replaceFace, .imprint, .deleteBody:
            break
        }
        return ids
    }

    /// Every body this node CONSUMES, read straight off its refs — the
    /// identity layer the memoised replay stamps. A node whose output could
    /// depend on a body NOT listed here must add it, or be evaluated uncached;
    /// the memo is only as correct as this enumeration.
    var consumedBodyIDs: [BodyID] {
        switch kind {
        case .primitive:
            return []
        case let .extrude(_, _, _, _, boolean, _), let .draftExtrude(_, _, _, _, _, boolean),
             let .revolve(_, _, _, _, boolean, _), let .sweep(_, _, _, boolean, _, _):
            return boolean.resolvedTargets.map(\.bodyID)
        case let .loft(_, boolean, design):
            // A face section reads its body: the memo must see it change.
            var ids = boolean.resolvedTargets.map(\.bodyID)
            for section in design?.sections ?? [] {
                if case let .face(face) = section, !ids.contains(face.body.bodyID) { ids.append(face.body.bodyID) }
            }
            return ids
        case let .boolean(_, target, tools, design):
            return ([target] + (design?.extraTargets ?? []) + tools).map(\.bodyID)
        case let .pattern(body, _, extras, result):
            // An original can be a target too.
            let own = ([body] + (extras ?? [])).map(\.bodyID)
            return own + (result?.resolvedTargets ?? []).map(\.bodyID).filter { !own.contains($0) }
        case let .transform(body, _), let .scale(body, _, _), let .mirror(body, _, _),
             let .chamfer(body, _, _), let .fillet(body, _, _), let .shell(body, _, _, _),
             let .deleteFace(body, _), let .imprint(body, _), let .offsetFace(body, _, _),
             let .blendRadius(body, _, _):
            return [body.bodyID]
        case let .translate(design):
            return design.bodies.map(\.bodyID)
        case let .rotateAroundAxis(design):
            var ids: [BodyID] = []
            var seen = Set<BodyID>()
            for id in design.bodies.map(\.bodyID)
                + design.faces.map(\.body.bodyID)
                + design.edges.map(\.body.bodyID) where seen.insert(id).inserted {
                ids.append(id)
            }
            return ids
        case let .pushPull(face, _, _), let .moveFace(face, _), let .scaleFace(face, _),
             let .rotateFace(face, _, _), let .draftFace(face, _, _, _),
             let .replaceFace(face, _, _, _):
            return [face.body.bodyID]
        case let .deleteBody(bodies):
            return bodies.map(\.bodyID)
        }
    }
}

/// The ordered feature history. `evaluate` is a pure function of the graph plus
/// the sketches/planes the profiles/planes reference.
nonisolated struct FeatureGraph: Codable, Sendable {
    var nodes: [FeatureNode]
    /// Rollback marker: the number of ACTIVE (leading) nodes. `nil` = every node
    /// active; `k` = `nodes[0..<k]` active, nodes at/after `k` rolled back (not
    /// evaluated → their bodies are removed). Synthesized Codable decodes this via
    /// `decodeIfPresent`, so pre-rollback blobs load with `rollbackIndex == nil`.
    var rollbackIndex: Int? = nil

    init(nodes: [FeatureNode] = [], rollbackIndex: Int? = nil) {
        self.nodes = nodes
        self.rollbackIndex = rollbackIndex
    }

    /// The node with `id`, if present.
    func node(_ id: FeatureID) -> FeatureNode? {
        nodes.first { $0.id == id }
    }

    /// Index of the node with `id`, if present.
    func index(of id: FeatureID) -> Int? {
        nodes.firstIndex { $0.id == id }
    }

    /// True when both graphs have the same `rollbackIndex`, node count, and CoW
    /// `nodes` buffer (O(1), avoiding JSON encoding on the main actor).
    func sharesStorage(with other: FeatureGraph) -> Bool {
        guard rollbackIndex == other.rollbackIndex,
              nodes.count == other.nodes.count else { return false }
        return nodes.withUnsafeBufferPointer { lhs in
            other.nodes.withUnsafeBufferPointer { rhs in
                lhs.baseAddress == rhs.baseAddress
            }
        }
    }
}

// MARK: - Evaluation result

/// Why a node failed to build. `evaluate` records these per node and keeps
/// going; a failed node simply emits no geometry (the graph stays total).
nonisolated enum FeatureError: Sendable, Equatable {
    /// A referenced body / profile / plane / face could not be resolved.
    case brokenRef(String)
    /// The operation ran but produced an empty mesh.
    case emptyGeometry
    /// The kernel op failed or is not implemented in this tranche.
    case kernelFailure(String)
}

/// The output of replaying a `FeatureGraph`: the live bodies (in creation order),
/// their face tables, and any per-node errors.
nonisolated struct EvalResult: Sendable {
    var bodies: [Body]
    var faceTables: [BodyID: FaceTable]
    /// Per-body kernel-face name maps (step 3/4) — retained by
    /// `DocumentSession` so live picks can mint edge identities.
    var kernelNames: [BodyID: [Int: ElementName]]
    /// Step 5b: kinds whose legacy refs earned names this replay. Advisory —
    /// only `performRebuild` acts on them, inside its own undo step.
    var proposedUpgrades: [FeatureID: FeatureKind]
    var errors: [FeatureID: FeatureError]
    /// Features that built, but not as well as asked (a loft that fell back
    /// to a mesh). Shown to the user; never stops the replay.
    var warnings: [FeatureID: String]
    var wasCancelled: Bool

    init(
        bodies: [Body] = [],
        faceTables: [BodyID: FaceTable] = [:],
        kernelNames: [BodyID: [Int: ElementName]] = [:],
        proposedUpgrades: [FeatureID: FeatureKind] = [:],
        errors: [FeatureID: FeatureError] = [:],
        warnings: [FeatureID: String] = [:],
        wasCancelled: Bool = false
    ) {
        self.bodies = bodies
        self.faceTables = faceTables
        self.kernelNames = kernelNames
        self.proposedUpgrades = proposedUpgrades
        self.errors = errors
        self.warnings = warnings
        self.wasCancelled = wasCancelled
    }
}

// MARK: - The replay engine

nonisolated extension FeatureGraph {

    /// Replay every non-suppressed node in order, building the document geometry.
    ///
    /// - Parameters:
    ///   - sketches: sketches the `ProfileRef`/`PlaneRef`s resolve against.
    ///   - planes: construction planes a `PlaneRef.construction` resolves against.
    ///   - naming: the topological-naming strategy (labels faces, propagates
    ///     labels through booleans/push-pull, re-resolves persisted `FaceRef`s).
    ///   - nextRevision: mints a monotonically fresh `meshRevision` per emitted
    ///     body so the GPU/render caches invalidate.
    func evaluate(
        sketches: [Sketch],
        planes: [ConstructionPlane],
        naming: TopoNaming,
        nextRevision: () -> UInt64
    ) -> EvalResult {
        // Uncached: every node runs. The behaviour from before the memo, and
        // what the pure-value tests and any caller that has not opted into a
        // cache get.
        var scratch = EvalCache()
        return evaluate(sketches: sketches, planes: planes, naming: naming,
                        nextRevision: nextRevision, cache: &scratch)
    }

    /// Older entries to keep as alternates: de-duplicated by fingerprint, most
    /// recent first, without the fingerprint just used, capped.
    private static func retainedAlternates(_ previous: [EvalCacheEntry],
                                           excluding used: UInt64?) -> [EvalCacheEntry] {
        var seen = Set<UInt64>()
        var out: [EvalCacheEntry] = []
        for entry in previous where entry.fingerprint != used && seen.insert(entry.fingerprint).inserted {
            out.append(entry)
            if out.count == EvalCache.maxAlternatesPerNode { break }
        }
        return out
    }

    /// Memoised replay (docs/INCREMENTAL_EVAL_DESIGN.md).
    ///
    /// Each node is fingerprinted from its inputs — its kind, the sketches and
    /// construction planes it references, and the STAMPS of the bodies it
    /// consumes (a stamp is the fingerprint of the node that last put that
    /// body, so the chain is Merkle-like and never leans on `meshRevision`).
    /// A node whose fingerprint matches `cache` is spliced back in by
    /// re-applying its recorded delta — no kernel work, and its bodies keep
    /// their revisions, so nothing downstream (the GPU included) rebuilds.
    /// Everything else runs exactly as before and is journaled for next time.
    /// `cache` is rewritten to describe THIS replay, which prunes nodes that
    /// left the graph for free.
    func evaluate(
        sketches: [Sketch],
        planes: [ConstructionPlane],
        naming: TopoNaming,
        nextRevision: () -> UInt64,
        cache: inout EvalCache,
        isCancelled: () -> Bool = { false }
    ) -> EvalResult {
        var state = EvalState(sketches: sketches, planes: planes, naming: naming)
        // Input hashes once per replay, not once per node.
        let sketchHash = Dictionary(sketches.map { ($0.id, EvalFingerprint.hash($0.evalMemoKey)) },
                                    uniquingKeysWith: { first, _ in first })
        let planeHash = Dictionary(planes.map { ($0.id, EvalFingerprint.hash($0)) },
                                   uniquingKeysWith: { first, _ in first })
        var next = EvalCache()
        var cancelled = false

        // Replay only the active prefix: nodes at/after the rollback marker are not
        // evaluated (their bodies never enter the live set). `prefix` clamps to the
        // node count, so an out-of-range marker is safe. `nil` = all nodes active.
        let activeCount = min(rollbackIndex ?? nodes.count, nodes.count)
        for (index, node) in nodes.enumerated() {
            if isCancelled() {
                cancelled = true
                break
            }
            let previous = (cache.entries[node.id].map { [$0] } ?? []) + (cache.alternates[node.id] ?? [])
            guard index < activeCount, !node.suppressed else {
                // Inactive (suppressed or past the rollback marker): not
                // replayed, but its results stay available to splice later.
                let kept = Self.retainedAlternates(previous, excluding: nil)
                if !kept.isEmpty { next.alternates[node.id] = kept }
                continue
            }
            let fingerprint = Self.fingerprint(
                of: node, sketchHash: sketchHash, planeHash: planeHash, stamps: state.stamps)
            let delta: EvalNodeDelta
            if let hit = previous.first(where: { $0.fingerprint == fingerprint }) {
                state.apply(hit.delta, for: node.id)
                delta = hit.delta
                next.lastSkipped += 1
            } else {
                state.currentNode = node.id
                state.journal[node.id] = EvalNodeDelta()
                evaluate(node, into: &state, nextRevision: nextRevision)
                state.currentNode = nil
                var recorded = state.journal[node.id] ?? EvalNodeDelta()
                // Ops write kernel-face names AFTER their put; capture each
                // body's final map now that the node is done.
                recorded.ops = recorded.ops.map { op in
                    guard case let .put(body, table, _) = op else { return op }
                    return .put(body, table, kernelNames: state.kernelNames[body.id])
                }
                recorded.error = state.errors[node.id]
                recorded.warning = state.warnings[node.id]
                delta = recorded
                next.lastRan += 1
            }
            next.entries[node.id] = EvalCacheEntry(fingerprint: fingerprint, delta: delta)
            let kept = Self.retainedAlternates(previous, excluding: fingerprint)
            if !kept.isEmpty { next.alternates[node.id] = kept }
            // Whatever this node put now carries its fingerprint as its stamp;
            // whatever it consumed loses one.
            for op in delta.ops {
                switch op {
                case let .put(body, _, _): state.stamps[body.id] = fingerprint
                case let .remove(id): state.stamps[id] = nil
                }
            }
        }
        if cancelled {
            // Preserve untouched downstream entries when stopping early; only
            // merge nodes that finished before cancellation.
            for (id, entry) in next.entries { cache.entries[id] = entry }
            for (id, alts) in next.alternates { cache.alternates[id] = alts }
            cache.lastRan = next.lastRan
            cache.lastSkipped = next.lastSkipped
            return EvalResult(
                bodies: [],
                faceTables: [:],
                kernelNames: [:],
                proposedUpgrades: [:],
                errors: [:],
                wasCancelled: true
            )
        }
        cache = next

        return EvalResult(
            bodies: state.order.compactMap { state.bodies[$0] },
            faceTables: state.faceTables,
            kernelNames: state.kernelNames,
            proposedUpgrades: state.proposedUpgrades,
            errors: state.errors,
            warnings: state.warnings,
            wasCancelled: false
        )
    }

    /// The memo key for `node` at this point of the replay.
    private static func fingerprint(
        of node: FeatureNode,
        sketchHash: [SketchID: UInt64],
        planeHash: [ConstructionPlaneID: UInt64],
        stamps: [BodyID: UInt64]
    ) -> UInt64 {
        var f = EvalFingerprint()
        if let kind = EvalFingerprint.json(node.kind) {
            f.combine(kind)
        } else {
            // An unencodable kind (a non-finite parameter): salt so it never
            // falsely matches — it re-runs every replay, exactly as before.
            f.combine(UInt64.random(in: .min ... .max))
        }
        for sid in node.referencedSketchIDs.sorted(by: { $0.raw.uuidString < $1.raw.uuidString }) {
            f.combine(sketchHash[sid] ?? 0)
        }
        for cid in node.referencedConstructionPlaneIDs.sorted(by: { $0.raw.uuidString < $1.raw.uuidString }) {
            f.combine(planeHash[cid] ?? 0)
        }
        for bid in node.consumedBodyIDs.sorted(by: { $0.raw.uuidString < $1.raw.uuidString }) {
            f.combine(stamps[bid] ?? 0)
        }
        return f.value
    }

    // MARK: Per-node dispatch

    func evaluate(
        _ node: FeatureNode,
        into state: inout EvalState,
        nextRevision: () -> UInt64
    ) {
        switch node.kind {
        case let .primitive(spec, placement):
            evalPrimitive(node, spec: spec, placement: placement, into: &state, next: nextRevision)
        case let .extrude(profile, plane, distance, symmetric, boolean, extraProfiles):
            evalExtrude(
                node, profileRef: profile, planeRef: plane, distance: distance,
                symmetric: symmetric, boolean: boolean, extraProfileRefs: extraProfiles,
                into: &state, next: nextRevision)
        case let .draftExtrude(profile, plane, distance, taperAngle, symmetric, boolean):
            evalDraftExtrude(
                node, profileRef: profile, planeRef: plane, distance: distance,
                taperAngle: taperAngle, symmetric: symmetric, boolean: boolean,
                into: &state, next: nextRevision)
        case let .boolean(kind, target, tools, design):
            evalBoolean(node, kind: kind, target: target, tools: tools, design: design, into: &state, next: nextRevision)
        case let .pushPull(face, distance, mode):
            evalPushPull(node, face: face, distance: distance, mode: mode, into: &state, next: nextRevision)
        case let .moveFace(face, delta):
            evalMoveFace(node, face: face, delta: delta.point, into: &state, next: nextRevision)
        case let .scaleFace(face, factor):
            evalScaleFace(node, face: face, factor: factor.value, into: &state, next: nextRevision)
        case let .rotateFace(face, angle, axis):
            evalRotateFace(node, face: face, angle: angle.value, axis: axis.point,
                           into: &state, next: nextRevision)
        case let .draftFace(face, neutralOrigin, neutralNormal, angle):
            evalDraftFace(node, face: face, neutralOrigin: neutralOrigin.point,
                          neutralNormal: neutralNormal.point, degrees: angle.value,
                          into: &state, next: nextRevision)
        case let .revolve(profile, plane, axis, angle, boolean, elevation):
            evalRevolve(
                node, profileRef: profile, planeRef: plane, axisRef: axis,
                angle: angle, boolean: boolean, elevation: elevation,
                into: &state, next: nextRevision)
        case let .sweep(profile, plane, spine, boolean, helix, design):
            evalSweep(
                node, profileRef: profile, planeRef: plane, spine: spine,
                boolean: boolean, helix: helix, design: design, into: &state, next: nextRevision)
        case let .loft(sections, boolean, design):
            if let design {
                evalDesignedLoft(node, design: design, boolean: boolean, into: &state, next: nextRevision)
            } else {
                evalLoft(node, sectionRefs: sections, boolean: boolean, into: &state, next: nextRevision)
            }
        case let .mirror(body, plane, keepOriginal):
            evalMirror(
                node, bodyRef: body, planeRef: plane, keepOriginal: keepOriginal,
                into: &state, next: nextRevision)
        case let .pattern(body, spec, extras, result):
            if let result = PatternBuild.normalised(result), let kind = result.op.kernelKind {
                evalPatternResult(node, bodyRefs: [body] + (extras ?? []), spec: spec, kind: kind,
                                  targetRefs: result.resolvedTargets, into: &state, next: nextRevision)
            } else {
                evalPattern(node, bodyRefs: [body] + (extras ?? []), spec: spec, into: &state, next: nextRevision)
            }
        case let .chamfer(body, edges, setback):
            evalEdgeBlend(
                node, bodyRef: body, edgeRefs: edges, amount: setback.value,
                isFillet: false, into: &state, next: nextRevision)
        case let .fillet(body, edges, radius):
            evalEdgeBlend(
                node, bodyRef: body, edgeRefs: edges, amount: radius.value,
                isFillet: true, into: &state, next: nextRevision)
        case let .shell(body, openFaces, thickness, corner):
            evalShell(
                node, bodyRef: body, openFaceRefs: openFaces,
                thickness: thickness.value, corner: corner ?? .round,
                into: &state, next: nextRevision)
        case let .deleteFace(body, faces):
            evalDeleteFace(
                node, bodyRef: body, faceRefs: faces, into: &state, next: nextRevision)
        case let .offsetFace(body, faces, distance):
            evalOffsetFace(
                node, bodyRef: body, faceRefs: faces, distance: distance.value,
                into: &state, next: nextRevision)
        case let .blendRadius(body, faces, radius):
            evalBlendRadius(
                node, bodyRef: body, faceRefs: faces, radius: radius.value,
                into: &state, next: nextRevision)
        case let .replaceFace(face, targetOrigin, targetNormal, flip):
            evalReplaceFace(
                node, faceRef: face, targetOrigin: targetOrigin.point,
                targetNormal: targetNormal.point, flip: flip,
                into: &state, next: nextRevision)
        case let .imprint(body, sketchIDs):
            evalImprint(node, bodyRef: body, sketchIDs: sketchIDs, into: &state, next: nextRevision)
        case let .deleteBody(bodies):
            // A body an earlier node already consumed is simply not there to
            // delete; only a delete that finds none of its bodies is broken.
            let present = bodies.map(\.bodyID).filter { state.bodies[$0] != nil }
            guard !present.isEmpty || bodies.isEmpty else {
                state.errors[node.id] = .brokenRef("deleted body unresolved")
                return
            }
            for id in present { state.remove(id) }

        case let .transform(body, delta):
            evalTransform(node, bodyRef: body, delta: delta, into: &state, next: nextRevision)
        case let .translate(design):
            evalTranslate(node, design: design, into: &state, next: nextRevision)
        case let .rotateAroundAxis(design):
            evalRotateAroundAxis(node, design: design, into: &state, next: nextRevision)
        case let .scale(body, factors, pivot):
            evalScale(node, bodyRef: body, factors: factors.point, pivot: pivot.point,
                      into: &state, next: nextRevision)
        }
    }

    // MARK: Transform

    // MARK: Primitive

    // MARK: Extrude

    // MARK: Boolean

    // MARK: Opportunistic ref upgrade (step 5b)

    // MARK: Push/pull

    // MARK: Move face

    // MARK: Scale face

    // MARK: Rotate face

    // MARK: Chamfer / Fillet (edge blends)

    // MARK: Shell

    // MARK: Delete Face (direct modeling, spec §4.16)

    // MARK: Offset Face (spec §4.2)

    // MARK: Blend radius (Offset Face's Radius on a round)

    // MARK: Imprint Edge (spec §4.17)

    // MARK: Replace Face (direct modeling, spec §4.12)

    // MARK: Revolve / Sweep / Loft (full-solid ops)

    // MARK: Draft / taper extrude (playbook M1)

    // MARK: Mirror

    // MARK: Pattern

}

// MARK: - Live evaluation state

/// Mutable replay state: the live bodies (with a stable creation order), their
/// face tables, accumulated errors, and the sketch/plane inputs + resolvers.
nonisolated struct EvalState {
    let sketches: [Sketch]
    let planes: [ConstructionPlane]
    let naming: TopoNaming

    var bodies: [BodyID: Body] = [:]
    var order: [BodyID] = []
    var faceTables: [BodyID: FaceTable] = [:]
    /// Per-body kernel-face name maps (1-based OCCT face index →
    /// ElementName) — the COMPOSABLE identity layer booleans inherit
    /// through (step 3). Transient like `faceTables`; `put` clears a
    /// replaced body's map so staleness is impossible by construction.
    var kernelNames: [BodyID: [Int: ElementName]] = [:]
    /// Step 5b: kinds whose legacy refs EARNED names this replay — applied
    /// by `DocumentSession.performRebuild` as `EditFeatureCommand`s inside
    /// the rebuild's own undo step, and deliberately ignored by the
    /// load/undo error replay, which must never mutate the document.
    var proposedUpgrades: [FeatureID: FeatureKind] = [:]
    var errors: [FeatureID: FeatureError] = [:]
    var warnings: [FeatureID: String] = [:]

    // MARK: Memo instrumentation (docs/INCREMENTAL_EVAL_DESIGN.md)

    /// The node being evaluated: `put`/`remove` journal against it. Nil while
    /// a cached delta is being re-applied, so a splice is never re-recorded.
    var currentNode: FeatureID? = nil
    var journal: [FeatureID: EvalNodeDelta] = [:]
    /// Per live body, the fingerprint of the node that last put it — what a
    /// consumer's own fingerprint reads, so a changed input changes the key.
    var stamps: [BodyID: UInt64] = [:]

    /// Insert or replace a body (keeping its slot on replace) with its face table.
    ///
    /// Always clears the body's kernel-face names: any op that replaces a
    /// body without composing names must not leave a STALE map behind — a
    /// wrong name is worse than none. Ops that did compose (creation ops,
    /// booleans) write `kernelNames[body.id]` back after this call.
    mutating func put(_ body: Body, table: FaceTable) {
        if bodies[body.id] == nil { order.append(body.id) }
        bodies[body.id] = body
        faceTables[body.id] = table
        kernelNames[body.id] = nil
        if let node = currentNode {
            journal[node, default: EvalNodeDelta()].ops.append(.put(body, table, kernelNames: nil))
        }
    }

    /// Remove a consumed body from the live set.
    mutating func remove(_ id: BodyID) {
        bodies[id] = nil
        faceTables[id] = nil
        kernelNames[id] = nil
        order.removeAll { $0 == id }
        if let node = currentNode {
            journal[node, default: EvalNodeDelta()].ops.append(.remove(id))
        }
    }

    /// Re-apply a recorded delta — the memo's splice. Does exactly what the
    /// node's own puts and removes did, in order, then restores the kernel
    /// names each put was back-filled with, and the node's error.
    mutating func apply(_ delta: EvalNodeDelta, for node: FeatureID) {
        for op in delta.ops {
            switch op {
            case let .put(body, table, names):
                put(body, table: table)
                kernelNames[body.id] = names
            case let .remove(id):
                remove(id)
            }
        }
        if let error = delta.error { errors[node] = error }
        if let warning = delta.warning { warnings[node] = warning }
    }

    // MARK: Reference resolution

    /// A `PlaneRef` → concrete `SketchPlane`.
    func resolvePlane(_ ref: PlaneRef) -> SketchPlane? {
        switch ref.source {
        case let .sketch(sid):
            return sketch(sid)?.plane
        case let .construction(cid):
            return planes.first { $0.id == cid }?.plane
        case .ground:
            return .ground
        case let .explicit(plane):
            return plane
        }
    }

    /// A `ProfileRef` → the outer `Profile` plus its hole profiles, detected from
    /// the referenced sketch. Matches the outer loop by entity ids (falling back
    /// to the seed point) and each hole loop by its recorded entity ids.
    func resolveProfile(_ ref: ProfileRef) -> (outer: Profile, holes: [Profile])? {
        guard let sketch = sketch(ref.sketchID) else { return nil }
        let detected = ProfileDetector.detectProfiles(in: sketch)
        guard !detected.isEmpty else { return nil }

        let wanted = Set(ref.entityIDs)
        var outer: Profile?
        if !wanted.isEmpty {
            // Several regions can be bounded by the SAME entities — a circle
            // crossed by a rectangle's edge splits into two regions that both
            // list {circle, rect} — so the recorded seed decides between id
            // matches before the first match is taken on faith (a reported
            // counterbore, 2026-09-04: the wrong region replayed
            // and the touch commit fell back to a broken mesh).
            let exact = detected.filter { $0.sourceEntityIDs == wanted }
            let supersets = detected.filter { wanted.isSubset(of: $0.sourceEntityIDs) }
            if let seed = ref.seedPoint {
                outer = exact.first { $0.contains(seed) } ?? supersets.first { $0.contains(seed) }
            }
            outer = outer ?? exact.first ?? supersets.first
        }
        if outer == nil, let seed = ref.seedPoint {
            // Innermost enclosing region at the seed point.
            outer = ProfileDetector.profiles(at: seed, in: sketch).first
        }
        guard let outer else { return nil }

        var holes: [Profile] = []
        if ref.holeEntityIDs.isEmpty {
            // No explicit holes recorded — nothing to punch.
            holes = []
        } else {
            for group in ref.holeEntityIDs {
                let ids = Set(group)
                if let hole = detected.first(where: { $0.sourceEntityIDs == ids })
                    ?? detected.first(where: { ids.isSubset(of: $0.sourceEntityIDs) && $0.id != outer.id }) {
                    holes.append(hole)
                }
            }
        }
        return (outer, holes)
    }

    /// An `AxisRef` → a plane-local `RevolveAxis`. `.explicit` passes through;
    /// `.sketchLine` finds the named `.line` entity in the referenced sketch and
    /// builds an axis from its endpoints: point = a, direction = b − a.
    func resolveAxis(_ ref: AxisRef) -> RevolveAxis? {
        switch ref.source {
        case let .explicit(axis):
            return axis
        case let .sketchLine(sid, entityID):
            guard let sketch = sketch(sid) else { return nil }
            for entity in sketch.entities {
                if case let .line(id, a, b) = entity, id == entityID {
                    return RevolveAxis(point: a, direction: b - a)
                }
            }
            return nil
        }
    }

    func sketch(_ id: SketchID) -> Sketch? {
        sketches.first { $0.id == id }
    }
}

// MARK: - Small mappings

nonisolated extension BooleanIntent.Op {
    /// The kernel boolean for this intent, or nil for `.newBody`.
    var kernelKind: BooleanKind? {
        switch self {
        case .newBody: return nil
        case .union: return .union
        case .subtract: return .subtract
        case .intersect: return .intersect
        }
    }
}

// MARK: - Conformance bridge for a reused kernel type
//
// `FeatureKind.boolean(kind: BooleanKind, …)` needs `BooleanKind` (a String raw
// enum in EditorMode.swift) to be Codable so `FeatureKind` synthesizes Codable.
// RawRepresentable-with-Codable-RawValue gives the encode/decode for free; the
// conformance just has to be stated. (It is already Sendable-usable — TopoOp
// wraps it — so only Codable is added here.)
nonisolated extension BooleanKind: Codable {}
