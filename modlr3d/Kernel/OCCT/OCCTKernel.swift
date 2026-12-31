//
//  OCCTKernel.swift
//  modlr3d — OCCT B-rep port, Milestone 1
//
//  Thin Swift-native wrapper over the Obj-C++ `OCCTBridge` facade. Everything
//  in the app (and `@testable` tests) talks to OCCT through this type, so the
//  Obj-C surface never leaks into feature/kernel code. As real ops are ported
//  (extrude, boolean, …) they land here, routed behind the `M3D_BREP` flag
//  from `KernelOps`. For now it exposes the Milestone-0 spike surface so the
//  wiring is verifiable in-suite.
//

import Foundation
import os
import simd

/// Owns an OCCT solid handle (`TopoDS_Shape`), world-space. Freed when the
/// handle is released.
///
/// `@unchecked Sendable` — CAVEAT (2026-08-25 review, S1): the shape is NOT
/// deeply immutable. `renderMesh(from:)` runs `BRepMesh_IncrementalMesh`,
/// which stores triangulations into the faces' shared `TShape`, and handles
/// are aliased (undo snapshots retain the same instance; identity transforms
/// return `self`). This is only safe because every OCCT call currently runs
/// on the MainActor. Before moving any OCCT work off-main, all access to
/// handles MUST be serialized on one executor — do not rely on this
/// annotation for actual thread safety.
nonisolated final class BRepHandle: @unchecked Sendable {
    let shape: OCCTShape
    init(_ shape: OCCTShape) { self.shape = shape }

    /// Set once this solid proved too big to mesh at render quality before the
    /// mesher's deadline (a long coil, a big import): every later mesh, face
    /// channel and edge read of it uses the coarse deflections, so they agree.
    var meshesCoarse: Bool {
        get { coarseFlag.withLock { $0 } }
        set { coarseFlag.withLock { $0 = newValue } }
    }
    private let coarseFlag = OSAllocatedUnfairLock(initialState: false)
}

/// `@unchecked Sendable`: backed by a thread-safe `std::shared_ptr<std::atomic<bool>>`
/// (`cancel()` and `isCancelled` use relaxed atomic operations).
nonisolated extension OCCTCancelToken: @unchecked Sendable {}

/// Typed failure from an OCCT op — the bridge's `OCCTOpStatus` lifted into
/// Swift, so callers can finally say WHY an op failed instead of guessing
/// from a nil ("radius too large" was a guess covering six distinct causes).
/// `message` is ready-made copy for `EvalError.kernelFailure`.
nonisolated enum OCCTOpError: Error, Equatable {
    /// Nothing pickable within tolerance (or nothing usable — the string
    /// says which: seam edge, tangent edge, degenerate…).
    case noTargetMatched(String)
    /// The op succeeded on `requested - failed` targets and failed on the
    /// rest. The partial shape was DISCARDED, never returned.
    case partialResult(failed: Int, requested: Int)
    /// The op "succeeded" but its result failed validity checking (after one
    /// healing attempt) or a sanity check (a shell that removed no material).
    case invalidResult(String)
    /// The kernel declined the inputs or threw.
    case kernelRefused(String)
    /// Abandoned at the kernel deadline: not final, a longer deadline (the
    /// commit's) may still get there.
    case timedOut(String)
    /// A background preview dropped before it built (its ticket was revoked):
    /// says nothing about the input.
    case superseded

    /// A refusal the same input would get again: not a time-out, not a
    /// preview that was dropped.
    var isFinal: Bool {
        switch self {
        case .timedOut, .superseded: return false
        case .noTargetMatched, .partialResult, .invalidResult, .kernelRefused: return true
        }
    }

    init(_ status: OCCTOpStatus) {
        let detail = status.detail ?? L("no diagnostic")
        switch status.code {
        case .noTargetMatched: self = .noTargetMatched(detail)
        case .partialResult:
            self = .partialResult(failed: status.failedCount,
                                  requested: status.requestedCount)
        case .invalidResult: self = .invalidResult(detail)
        case .timedOut: self = .timedOut(detail)
        default: self = .kernelRefused(detail)
        }
    }

    /// One user-facing sentence, specific enough to act on.
    var message: String {
        switch self {
        case let .noTargetMatched(detail):
            return detail
        case let .partialResult(failed, requested):
            return requested > 1
                ? L("\(failed) of \(requested) edges can't take this size — "
                  + "try a smaller value or fewer edges")
                : L("this size is too large for the local geometry — "
                  + "try a smaller value")
        case let .invalidResult(detail):
            return detail
        case let .kernelRefused(detail), let .timedOut(detail):
            return detail
        case .superseded:
            return L("superseded")
        }
    }
}

/// Namespace for OCCT-backed geometry. `nonisolated` — kernel work runs off the
/// main actor, same contract as `KernelOps`.
nonisolated enum OCCTKernel {

    /// Tessellation quality for B-rep render meshes. Angular deflection (radians)
    /// governs facets-around-a-curve → roundness; it's size-independent.
    /// Settings ▸ Tessellation Quality as of this launch (High = 0.08 / 0.1).
    static let renderAngularDeflection = TessellationQuality.launch.deflection.angular
    static let renderLinearDeflection = TessellationQuality.launch.deflection.linear

    /// Master switch for the B-rep path. When true, solids that OCCT can build
    /// (extrudes, primitives, and booleans between them) carry an analytic
    /// `Body.brep` and derive BOTH their render and CSG meshes from it. Flip to
    /// false to fall back to the pure-Euclid kernel everywhere.
    static let useOCCTAsSourceOfTruth = true

    /// The linked OCCT version (proves the xcframework is present + linked).
    static var version: String { OCCTBridge.occtVersion() }

    // MARK: - Cancellation & preview validation

    /// Shared `rethrows` + `Result` forwarder across non-throwing Obj-C scope
    /// blocks so return values and thrown errors propagate without `@escaping`.
    private static func runScoped<T>(
        _ body: () throws -> T,
        in scope: (() -> Void) -> Void
    ) rethrows -> T {
        func impl(_ fn: () throws -> T, _ rethrowError: (Error) throws -> Never) rethrows -> T {
            var result: Result<T, Error>!
            withoutActuallyEscaping(fn) { escapingFn in
                scope {
                    result = Result { try escapingFn() }
                }
            }
            switch result! {
            case let .success(value): return value
            case let .failure(error): try rethrowError(error)
            }
        }
        return try impl(body, { throw $0 })
    }

    /// Run `body` with `token` bound to thread-local OCCT progress indicators
    /// (`M3DDeadlineProgress`), restoring the prior token on exit.
    static func withCancelToken<T>(_ token: OCCTCancelToken?, _ body: () throws -> T) rethrows -> T {
        try runScoped(body) { work in
            OCCTBridge.run(with: token, block: work)
        }
    }

    /// Run `body` with post-op `BRepCheck_Analyzer` / `ShapeFix` skipped in
    /// blends, booleans, and `offsetFacesOfShape:`. Promote the returned
    /// handle via `ensureValid(_:)` before committing it.
    static func withPreviewValidationSkipped<T>(_ body: () throws -> T) rethrows -> T {
        try runScoped(body) { work in
            OCCTBridge.run(previewValidationSkipped: work)
        }
    }

    /// Whether `handle` has already passed `BRepCheck_Analyzer` (or was healed).
    static func isKnownValid(_ handle: BRepHandle) -> Bool {
        OCCTBridge.isKnownValidShape(handle.shape)
    }

    /// Validate `handle` (healing once if needed) unless already known-valid.
    /// Preserves `handle` identity when already valid or valid as-is.
    static func ensureValid(_ handle: BRepHandle) -> Result<BRepHandle, OCCTOpError> {
        let status = OCCTOpStatus()
        guard let validated = OCCTBridge.ensureValidShape(handle.shape, status: status) else {
            return .failure(OCCTOpError(status))
        }
        return .success(validated === handle.shape ? handle : BRepHandle(validated))
    }

    /// A smooth, world-space render mesh for an extruded circle. The cylinder is
    /// built analytically in plane-local space (circle `center`/`radius`, spanning
    /// plane-local z ∈ [`zMin`,`zMax`]) then mapped to world through the sketch
    /// plane's orthonormal basis — matching where `KernelOps.extrude` places the
    /// Euclid solid, so geometry and display coincide.
    static func cylinderRenderMesh(
        center: SIMD2<Double>, radius: Double, zMin: Double, zMax: Double,
        origin: SIMD3<Double>, xAxis: SIMD3<Double>,
        yAxis: SIMD3<Double>, normal: SIMD3<Double>
    ) -> (positions: [SIMD3<Float>], normals: [SIMD3<Float>], indices: [UInt32]) {
        // ~0.08 rad angular deflection ≈ 80 facets around the circle (visually
        // round); linear deflection bounds chord error to a fraction of the size.
        let ang = 0.08
        let lin = max(radius, zMax - zMin) * 0.002
        let mesh = OCCTBridge.cylinderRenderMesh(
            withCenterX: center.x, centerY: center.y, radius: radius,
            zMin: zMin, zMax: zMax, angularDeflection: ang, linearDeflection: lin)

        let localPos = mesh.positions.floatArray()
        let localNrm = mesh.normals.floatArray()
        let indices = mesh.indices.uint32Array()

        let ox = SIMD3<Float>(Float(xAxis.x), Float(xAxis.y), Float(xAxis.z))
        let oy = SIMD3<Float>(Float(yAxis.x), Float(yAxis.y), Float(yAxis.z))
        let oz = SIMD3<Float>(Float(normal.x), Float(normal.y), Float(normal.z))
        let org = SIMD3<Float>(Float(origin.x), Float(origin.y), Float(origin.z))

        // Rotate a plane-local vector into world by the orthonormal basis.
        func rotate(_ p: SIMD3<Float>) -> SIMD3<Float> {
            let a: SIMD3<Float> = ox * p.x
            let b: SIMD3<Float> = oy * p.y
            let c: SIMD3<Float> = oz * p.z
            return a + b + c
        }

        let n = mesh.vertexCount
        var positions = [SIMD3<Float>](); positions.reserveCapacity(n)
        var normals = [SIMD3<Float>](); normals.reserveCapacity(n)
        for v in 0..<n {
            let lp = SIMD3<Float>(localPos[3*v], localPos[3*v+1], localPos[3*v+2])
            let ln = SIMD3<Float>(localNrm[3*v], localNrm[3*v+1], localNrm[3*v+2])
            positions.append(org + rotate(lp))
            normals.append(simd_normalize(rotate(ln)))
        }
        return (positions, normals, indices)
    }

    /// Plane-local z-span an extrude occupies, matching `KernelOps.extrude`'s
    /// placement: one-sided sits on the plane (`[min(0,d), max(0,d)]`), symmetric
    /// straddles it (`[-|d|, +|d|]`).
    ///
    /// `cut: true` (a subtract tool) overshoots the START side — the sketch
    /// plane — by `cutStartOvershoot`, never the requested depth. A sketch
    /// on a body's face puts the prism's start cap ON that face; when the
    /// picked plane carries float rounding a hair inside the solid, the
    /// boolean keeps a sub-micron membrane over the hole (a flush disk skin).
    /// Symmetric tools have no start cap and are left alone.
    static func extrudeZRange(distance d: Double, symmetric: Bool,
                              cut: Bool = false) -> (zMin: Double, zMax: Double) {
        if symmetric { return (-abs(d), abs(d)) }
        let pad = cut ? cutStartOvershoot : 0
        return d < 0 ? (d, pad) : (-pad, d)
    }

    /// How far a cut tool's start cap backs off the sketch plane (mm): far
    /// above float-pick error and OCCT's 1e-7 precision, far below anything
    /// visible. Matches the Euclid overlap tool's 0.001 start pad.
    static let cutStartOvershoot = 1e-3

    // MARK: - B-rep source of truth (extrude → boolean → render)

    /// Build a world-space OCCT solid for an extruded profile. `outerLoop` is the
    /// plane-local boundary; when `isCircle` an analytic circle is used (true
    /// cylinder). `holes` are polygonal inner boundaries. Returns nil on failure.
    /// A true circle, in plane-local coordinates.
    /// An exact conic boundary: a circle or an ellipse.
    ///
    /// One type rather than two, because to every caller these are the same
    /// thing — "this whole loop is a curve OCCT can build exactly, so ignore
    /// the polyline". A circle is just the case where the semi-axes are equal,
    /// and the bridge picks `gp_Circ` or `gp_Elips` from that.
    nonisolated struct ConicSpec: Sendable, Equatable {
        var center: SIMD2<Double>
        /// Semi-axes BEFORE `rotation`; either may be the larger one.
        var radiusX: Double
        var radiusY: Double
        var rotation: Double

        init(center: SIMD2<Double>, radiusX: Double, radiusY: Double, rotation: Double) {
            self.center = center
            self.radiusX = radiusX
            self.radiusY = radiusY
            self.rotation = rotation
        }

        init(center: SIMD2<Double>, radius: Double) {
            self.init(center: center, radiusX: radius, radiusY: radius, rotation: 0)
        }

        /// The conic a profile names, if it names one.
        init?(_ kind: Profile.Kind) {
            switch kind {
            case .polygonal:
                return nil
            case let .circle(center, radius):
                self.init(center: center, radius: radius)
            case let .ellipse(center, radiusX, radiusY, rotation):
                self.init(center: center, radiusX: radiusX,
                          radiusY: radiusY, rotation: rotation)
            }
        }
    }

    /// One inner boundary of an extrude profile.
    ///
    /// `circle` present = an analytic cylindrical wall; absent = the polyline
    /// it was drawn as. Carrying this per HOLE (rather than the single
    /// outer-loop `isCircle` flag the port shipped with) is what stops a plate
    /// with a Ø8 hole coming back with a 64-sided bore.
    nonisolated struct ExtrudeHole: Sendable {
        var loop: [SIMD2<Double>]
        /// The whole boundary as one exact curve, when it is one.
        var conic: ConicSpec?
        /// Exact boundary when the hole is neither a conic nor all-straight —
        /// a slot punched through a plate. See `Profile.Segment`.
        var segments: [Profile.Segment]

        init(loop: [SIMD2<Double>], conic: ConicSpec? = nil,
             segments: [Profile.Segment] = []) {
            self.loop = loop
            self.conic = conic
            self.segments = segments
        }
    }

    static func extrudeShape(
        outerLoop: [SIMD2<Double>], outerConic: ConicSpec? = nil,
        holes: [ExtrudeHole], zMin: Double, zMax: Double,
        origin: SIMD3<Double>, xAxis: SIMD3<Double>,
        yAxis: SIMD3<Double>, normal: SIMD3<Double>,
        outerSegments: [Profile.Segment] = [],
        history: OCCTShapeHistory? = nil
    ) -> BRepHandle? {
        let basis = OCCTPlaneBasis(
            originX: origin.x, originY: origin.y, originZ: origin.z,
            xAxisX: xAxis.x, xAxisY: xAxis.y, xAxisZ: xAxis.z,
            yAxisX: yAxis.x, yAxisY: yAxis.y, yAxisZ: yAxis.z,
            normalX: normal.x, normalY: normal.y, normalZ: normal.z)
        let conicData = packConics(holes.map(\.conic))
        guard let shape = OCCTBridge.extrudedShape(
            withOuterLoop: packLoop(outerLoop),
            outerConic: packConics([outerConic]),
            holes: holes.map { packLoop($0.loop) },
            holeConics: conicData,
            outerSegments: packSegments(outerSegments),
            holeSegments: holes.map { packSegments($0.segments) },
            zMin: zMin, zMax: zMax, basis: basis,
            history: history) else { return nil }
        return BRepHandle(shape)
    }

    static func extrudePlanarFace(
        _ handle: BRepHandle,
        at point: SIMD3<Double>,
        tolerance: Double,
        normal: SIMD3<Double>,
        zMin: Double,
        zMax: Double
    ) -> BRepHandle? {
        guard let shape = OCCTBridge.extrudedPlanarFace(
            of: handle.shape,
            atPointX: point.x, y: point.y, z: point.z,
            tolerance: tolerance,
            normalX: normal.x, y: normal.y, z: normal.z,
            zMin: zMin, zMax: zMax
        ) else { return nil }
        return BRepHandle(shape)
    }

    /// Plain polyline boundaries, for callers with no analytic information
    /// about their holes — `ReplaceFaceKit`'s swept prism takes its
    /// boundaries from a tessellated `PlanarFace`, which has no idea which of
    /// them were circles. Deliberately a NAMED helper rather than an overload
    /// of `extrudeShape`: an overload makes the common `holes: []` ambiguous.
    static func polylineHoles(_ loops: [[SIMD2<Double>]]) -> [ExtrudeHole] {
        loops.map { ExtrudeHole(loop: $0) }
    }

    /// The analytic solid for a whole extrude: the outer profile plus any
    /// EXTRA profiles fused into it.
    ///
    /// Multi-profile extrudes used to skip the B-rep path entirely (the call
    /// sites read `extras.isEmpty`), so selecting two regions and pulling them
    /// produced a mesh-only body — no analytic fillets, no exact STEP, and a
    /// silent degrade the moment a second region joined the selection. A union
    /// of prisms is just a union of prisms; there was no reason for it to be a
    /// cliff.
    ///
    /// Nil when any piece fails to build, so callers fall back to Euclid as a
    /// whole rather than shipping a partial solid.
    static func extrudeSolid(
        outer: Profile, holes: [Profile],
        extras: [(profile: Profile, holes: [Profile])],
        zMin: Double, zMax: Double,
        origin: SIMD3<Double>, xAxis: SIMD3<Double>,
        yAxis: SIMD3<Double>, normal: SIMD3<Double>,
        history: OCCTShapeHistory? = nil
    ) -> BRepHandle? {
        func prism(_ profile: Profile, _ profileHoles: [Profile],
                   history: OCCTShapeHistory? = nil) -> BRepHandle? {
            extrudeShape(
                outerLoop: profile.loop, outerConic: ConicSpec(profile.kind),
                holes: extrudeHoles(profileHoles), zMin: zMin, zMax: zMax,
                origin: origin, xAxis: xAxis, yAxis: yAxis, normal: normal,
                outerSegments: profile.segments, history: history)
        }
        // Ancestry only for the single-profile case: fusing extras rebuilds
        // the face set, and un-composed rows would name the WRONG faces —
        // exactly what element naming must never do.
        guard var solid = prism(outer, holes,
                                history: extras.isEmpty ? history : nil)
        else { return nil }
        for extra in extras {
            guard let piece = prism(extra.profile, extra.holes),
                  let fused = boolean(solid, piece, op: 0) else { return nil }
            // Touching regions meet on shared faces; without this the fuse
            // leaves both of them plus a seam edge (same trap Replace Face
            // hit — see `unified`).
            solid = unified(fused)
        }
        return solid
    }

    /// One profile's packed arguments, shared by every profile-driven op so
    /// they cannot drift apart. Extrude, revolve, sweep and loft must all start
    /// from the SAME wires — a circle that stays round when extruded and goes
    /// faceted when revolved is exactly the inconsistency this avoids.
    private static func packedProfile(_ profile: Profile, holes: [Profile])
        -> (loop: Data, conic: Data, holeLoops: [Data], holeConics: Data,
            segments: Data, holeSegments: [Data]) {
        let extrudeHoles = extrudeHoles(holes)
        return (packLoop(profile.loop),
                packConics([ConicSpec(profile.kind)]),
                extrudeHoles.map { packLoop($0.loop) },
                packConics(extrudeHoles.map(\.conic)),
                packSegments(profile.segments),
                extrudeHoles.map { packSegments($0.segments) })
    }

    private static func planeBasis(_ plane: SketchPlane) -> OCCTPlaneBasis {
        let n = simd_normalize(simd_cross(plane.xAxis, plane.yAxis))
        return OCCTPlaneBasis(
            originX: plane.origin.x, originY: plane.origin.y, originZ: plane.origin.z,
            xAxisX: plane.xAxis.x, xAxisY: plane.xAxis.y, xAxisZ: plane.xAxis.z,
            yAxisX: plane.yAxis.x, yAxisY: plane.yAxis.y, yAxisZ: plane.yAxis.z,
            normalX: n.x, normalY: n.y, normalZ: n.z)
    }

    /// Revolve a profile about a world-space axis. Nil when OCCT refuses —
    /// most often a profile that crosses the axis, which is a real modelling
    /// error and which the mesh path reports as empty geometry.
    ///
    /// `angleRadians` is named for its units on purpose: the feature graph
    /// stores revolve angles in DEGREES (`KernelOps.revolve` and
    /// `ApproximateRevolve` take degrees), while OCCT wants radians. Passing
    /// 360 straight through would not fail loudly — a 360-radian revolve still
    /// closes into a full solid — so the mistake would have looked correct.
    static func revolveSolid(outer: Profile, holes: [Profile], plane: SketchPlane,
                             axisOrigin: SIMD3<Double>, axisDirection: SIMD3<Double>,
                             angleRadians: Double,
                             history: OCCTShapeHistory? = nil) -> BRepHandle? {
        let p = packedProfile(outer, holes: holes)
        let axis = [axisOrigin.x, axisOrigin.y, axisOrigin.z,
                    axisDirection.x, axisDirection.y, axisDirection.z]
        let axisData = axis.withUnsafeBytes { Data($0) }
        return OCCTBridge.revolvedShape(
            withOuterLoop: p.loop, outerConic: p.conic, holes: p.holeLoops,
            holeConics: p.holeConics, outerSegments: p.segments,
            holeSegments: p.holeSegments, basis: planeBasis(plane),
            axis: axisData, angle: angleRadians,
            history: history).map(BRepHandle.init)
    }

    /// Revolve with elevation: an exact screw motion about a world-space
    /// axis in the profile's plane. `angleRadians` and `elevation` (mm along
    /// `axisDirection`) are both signed; the section stays in the half-plane
    /// through the axis. Nil when OCCT refuses.
    static func coilSolid(outer: Profile, holes: [Profile], plane: SketchPlane,
                          axisOrigin: SIMD3<Double>, axisDirection: SIMD3<Double>,
                          angleRadians: Double, elevation: Double,
                          history: OCCTShapeHistory? = nil) -> BRepHandle? {
        let p = packedProfile(outer, holes: holes)
        let axis = [axisOrigin.x, axisOrigin.y, axisOrigin.z,
                    axisDirection.x, axisDirection.y, axisDirection.z]
        let axisData = axis.withUnsafeBytes { Data($0) }
        return OCCTBridge.coiledShape(
            withOuterLoop: p.loop, outerConic: p.conic, holes: p.holeLoops,
            holeConics: p.holeConics, outerSegments: p.segments,
            holeSegments: p.holeSegments, basis: planeBasis(plane),
            axis: axisData, angle: angleRadians, elevation: elevation,
            history: history).map(BRepHandle.init)
    }

    /// Loft through ordered sections. Holes are dropped: OCCT's ThruSections
    /// takes ONE wire per section, so a section with inner loops cannot be
    /// expressed here — callers must fall back to the mesh for those.
    /// `ruled`: straight bands between consecutive sections — what a
    /// symmetric draft needs (two frustums), never what a user loft wants.
    static func loftSolid(sections: [(profile: Profile, plane: SketchPlane)],
                          ruled: Bool = false,
                          history: OCCTShapeHistory? = nil) -> BRepHandle? {
        guard sections.count >= 2 else { return nil }
        var loops: [Data] = [], conics: [Data] = [], segments: [Data] = []
        var bases: [OCCTPlaneBasis] = []
        for section in sections {
            let p = packedProfile(section.profile, holes: [])
            loops.append(p.loop)
            conics.append(p.conic)
            segments.append(p.segments)
            bases.append(planeBasis(section.plane))
        }
        return OCCTBridge.loftedShape(
            withOuterLoops: loops, outerConics: conics,
            outerSegments: segments, bases: bases, ruled: ruled,
            history: history).map(BRepHandle.init)
    }

    /// Sweep a profile along a world-space polyline spine — or, when `helix`
    /// is given, along that EXACT helix (the polyline then only seeds the
    /// section's placement and serves callers without the spec).
    static func sweepSolid(outer: Profile, holes: [Profile], plane: SketchPlane,
                           spine: [SIMD3<Double>], helix: HelixSpec? = nil,
                           history: OCCTShapeHistory? = nil) -> BRepHandle? {
        guard spine.count >= 2 else { return nil }
        let p = packedProfile(outer, holes: holes)
        var flat = [Double](); flat.reserveCapacity(spine.count * 3)
        for point in spine { flat.append(point.x); flat.append(point.y); flat.append(point.z) }
        let spineData = flat.withUnsafeBytes { Data($0) }
        // 14 doubles: axis point, axis direction, reference direction, radius,
        // pitch, turns, start angle, left-handed flag (0 or 1) — matching
        // M3DHelixWire in the bridge (which also accepts legacy 13-double buffers).
        var helixData: Data?
        if let h = helix {
            let n = simd_normalize(h.axisDirection)
            let x = simd_normalize(h.referenceDirection - simd_dot(h.referenceDirection, n) * n)
            let v: [Double] = [h.axisPoint.x, h.axisPoint.y, h.axisPoint.z, n.x, n.y, n.z,
                               x.x, x.y, x.z, h.radius, h.pitch, h.turns, h.startAngle,
                               h.leftHanded ? 1.0 : 0.0]
            helixData = v.withUnsafeBytes { Data($0) }
        }
        return OCCTBridge.sweptShape(
            withOuterLoop: p.loop, outerConic: p.conic, holes: p.holeLoops,
            holeConics: p.holeConics, outerSegments: p.segments,
            holeSegments: p.holeSegments, basis: planeBasis(plane),
            spine: spineData, helix: helixData, history: history).map(BRepHandle.init)
    }

    /// One loop swept along an exact path; `start` is the section where the
    /// path begins, already in place (see the bridge). Nil when OCCT refuses.
    static func pipeSolid(loop: Profile, start: SketchPlane, path: [SweepPathSegment],
                          fixed: Bool, roundCorners: Bool,
                          history: OCCTShapeHistory? = nil) -> BRepHandle? {
        var flat: [Double] = []
        for segment in path {
            switch segment.shape {
            case .line: flat.append(0)
            case .arc: flat.append(1)
            case .spline:
                let spans = (segment.points.count - 1) / 3
                flat += [2, Double(spans)]
                flat += segment.intervals ?? Array(repeating: 1, count: spans)
            }
            for p in segment.points { flat += [p.x, p.y, p.z] }
        }
        let p = packedProfile(loop, holes: [])
        return OCCTBridge.pipedShape(
            withOuterLoop: p.loop, outerConic: p.conic, outerSegments: p.segments,
            basis: planeBasis(start), path: flat.withUnsafeBytes { Data($0) },
            fixed: fixed, roundCorners: roundCorners, history: history).map(BRepHandle.init)
    }

    /// One loop skinned through placed (turned, scaled, sheared) copies of itself.
    static func skinSolid(loop: Profile, sections: [SweepLayout.Section], ruled: Bool) -> BRepHandle? {
        let p = packedProfile(loop, holes: [])
        return OCCTBridge.skinnedShape(
            withOuterLoop: p.loop, outerConic: p.conic, outerSegments: p.segments,
            sections: packSections(sections), ruled: ruled).map(BRepHandle.init)
    }

    enum BendResult {
        case solid(BRepHandle)
        /// No part of the loop lies outside the bend: nothing to add.
        case nothing
        case failed
    }

    /// The rounded outside of a sweep corner for one loop.
    static func bendSolid(loop: Profile, bend: SweepLayout.Bend) -> BendResult {
        let p = packedProfile(loop, holes: [])
        let b = [bend.pivot, bend.axis, bend.outward].flatMap { [$0.x, $0.y, $0.z] }
        var empty = ObjCBool(false)
        let shape = OCCTBridge.bendShape(
            withOuterLoop: p.loop, outerConic: p.conic, outerSegments: p.segments,
            section: packSections([bend.section]), bend: b.withUnsafeBytes { Data($0) },
            angle: bend.angle, empty: &empty)
        if let shape { return .solid(BRepHandle(shape)) }
        return empty.boolValue ? .nothing : .failed
    }

    private static func packSections(_ sections: [SweepLayout.Section]) -> Data {
        var flat: [Double] = []
        flat.reserveCapacity(sections.count * 9)
        for s in sections {
            for p in [s.origin, s.u, s.v] { flat += [p.x, p.y, p.z] }
        }
        return flat.withUnsafeBytes { Data($0) }
    }

    /// Turn resolved profile holes into extrude boundaries, keeping the ones
    /// that are circles analytic. One place, because both the new-body and the
    /// boolean-into-target paths need it and they must not disagree.
    static func extrudeHoles(_ profiles: [Profile]) -> [ExtrudeHole] {
        profiles.map { profile in
            if let conic = ConicSpec(profile.kind) {
                return ExtrudeHole(loop: profile.loop, conic: conic)
            }
            return ExtrudeHole(loop: profile.loop, segments: profile.segments)
        }
    }

    /// Build the analytic OCCT solid for a primitive, matching Euclid's placement
    /// conventions so B-rep and CSG mesh coincide. `placement` is baked in.
    static func primitiveShape(_ spec: PrimitiveSpec, placement: Transform3D) -> BRepHandle? {
        let kind: Int, a: Double, b: Double, c: Double
        switch spec {
        case let .box(width, depth, height): kind = 0; a = width; b = depth; c = height
        case let .cylinder(radius, height):  kind = 1; a = radius; b = height; c = 0
        case let .sphere(radius):            kind = 2; a = radius; b = 0; c = 0
        }
        var data: Data?
        if placement != .identity {
            let m = placement.matrix  // simd is column-major: m[col][row]
            var flat = [Double]()
            for r in 0..<3 { for col in 0..<4 { flat.append(m[col][r]) } }
            data = flat.withUnsafeBytes { Data($0) }
        }
        return OCCTBridge.primitiveShape(ofKind: kind, a: a, b: b, c: c, transform: data)
            .map(BRepHandle.init)
    }

    /// True when a primitive has curved faces worth re-rendering through OCCT.
    /// A box looks identical either way, so it keeps the Euclid render mesh.
    static func hasCurvedFaces(_ spec: PrimitiveSpec) -> Bool {
        switch spec {
        case .box: return false
        case .cylinder, .sphere: return true
        }
    }

    /// A private deep copy (fresh TShapes and geometry). It shares only the
    /// immutable triangulation / polygon handles with the original, which
    /// nothing mutates in place: BRepMesh on the copy replaces or nullifies the
    /// copy's own TFace/TEdge slots, never editing a Poly_Triangulation, and
    /// handle refcounts are atomic. So it can run outside `PreviewKernelGate`,
    /// and only faces an op creates or modifies are re-meshed.
    static func deepCopy(_ handle: BRepHandle) -> BRepHandle? {
        OCCTBridge.deepCopiedShape(handle.shape).map(BRepHandle.init)
    }

    /// Bake a `Body.transform` into a solid. A body's `brep` lives in the SAME
    /// space as its `render` mesh (body-local), so any op combining two bodies
    /// must place both into a common space first — exactly what
    /// `KernelOps.boolean` does for the Euclid meshes. Identity is a no-op.
    static func transformed(_ handle: BRepHandle, by transform: Transform3D) -> BRepHandle? {
        guard transform != .identity else { return handle }
        let m = transform.matrix  // simd is column-major: m[col][row]
        var flat = [Double]()
        for r in 0..<3 { for col in 0..<4 { flat.append(m[col][r]) } }
        let data = flat.withUnsafeBytes { Data($0) }
        return OCCTBridge.transformedShape(handle.shape, matrix: data).map(BRepHandle.init)
    }

    /// Reflect a solid in the plane through `origin` with `normal`.
    ///
    /// Deliberately not routed through `transformed(_:by:)`: `Transform3D` is
    /// translation + rotation + a single uniform scale and cannot represent a
    /// plane reflection at all. (A negative uniform scale is a point
    /// reflection — a different transform, and not what Mirror means.)
    static func mirrored(_ handle: BRepHandle,
                         origin: SIMD3<Double>, normal: SIMD3<Double>) -> BRepHandle? {
        OCCTBridge.mirroredShape(
            handle.shape,
            originX: origin.x, originY: origin.y, originZ: origin.z,
            normalX: normal.x, normalY: normal.y, normalZ: normal.z
        ).map(BRepHandle.init)
    }

    /// Non-uniformly scale a solid about `origin` by per-axis `factors`.
    static func nonUniformlyScaled(_ handle: BRepHandle,
                                   about origin: SIMD3<Double>,
                                   factors: SIMD3<Double>) -> BRepHandle? {
        guard factors.x > 1e-6, factors.y > 1e-6, factors.z > 1e-6 else { return nil }
        return OCCTBridge.nonUniformlyScaledShape(
            handle.shape,
            originX: origin.x, originY: origin.y, originZ: origin.z,
            scaleX: factors.x, scaleY: factors.y, scaleZ: factors.z
        ).map(BRepHandle.init)
    }

    /// OCCT boolean of two solids. op: 0 = union, 1 = subtract (a − b), 2 = intersect.
    /// Map a `BooleanKind` to `OCCTBridge`'s op code (0 union, 1 subtract,
    /// 2 intersect).
    static func booleanOp(_ kind: BooleanKind) -> Int {
        switch kind {
        case .union: 0
        case .subtract: 1
        case .intersect: 2
        }
    }

    /// Compose two bodies' analytic solids with an OCCT boolean, in world
    /// space (each body's transform applied first, mirroring what
    /// `KernelOps.boolean` does for the Euclid meshes). Nil when either body
    /// is mesh-only or OCCT fails — the caller keeps the Euclid result.
    /// Shared by feature replay AND the live boolean tool, so both paths make
    /// the same kernel decision (2026-08-25 review, C4).
    static func composedBoolean(
        _ kind: BooleanKind, target: Body, tool: Body
    ) -> BRepHandle? {
        guard let outcome = composedBooleanResult(kind, target: target, tool: tool)
        else { return nil }
        return try? outcome.get().handle
    }

    /// `composedBoolean` with the reason when OCCT fails. Nil means OCCT
    /// DECLINED the op (an operand is mesh-only, or the B-rep flag is off) —
    /// the Euclid fallback is then legitimate. A `.failure` means OCCT owned
    /// the op and failed for cause; callers surface that instead of silently
    /// degrading to the mesh result (which drops the brep and goes faceted
    /// forever — the "corrupt-looking boolean" class).
    static func composedBooleanResult(
        _ kind: BooleanKind, target: Body, tool: Body
    ) -> Result<BooleanOutcome, OCCTOpError>? {
        guard useOCCTAsSourceOfTruth,
              let a0 = target.brep, let b0 = tool.brep,
              let a = transformed(a0, by: target.transform),
              let b = transformed(b0, by: tool.transform)
        else { return nil }
        return booleanResult(a, b, op: booleanOp(kind))
    }

    /// Merge faces sharing one underlying surface (and the seams between
    /// them). A fuse against a coplanar face otherwise leaves BOTH faces and
    /// the seam edge — right shape, wrong topology, and the extra edges are
    /// selectable and blendable. Returns the input unchanged when OCCT
    /// declines, since the un-unified solid is still valid.
    static func unified(_ handle: BRepHandle) -> BRepHandle {
        OCCTBridge.unifiedShape(handle.shape).map(BRepHandle.init) ?? handle
    }

    /// A boolean's result plus how many disjoint solids it holds. The shape
    /// is unwrapped/unified/validated by the bridge; `solidCount > 1` means a
    /// cut split the body apart — a legitimate geometric outcome the caller
    /// decides how to present, not a silent one (review R4-O3).
    nonisolated struct BooleanOutcome {
        let handle: BRepHandle
        let solidCount: Int
    }

    static func booleanResult(_ a: BRepHandle, _ b: BRepHandle, op: Int)
        -> Result<BooleanOutcome, OCCTOpError> {
        let status = OCCTOpStatus()
        guard let shape = OCCTBridge.boolean(of: a.shape, with: b.shape,
                                             op: op, status: status) else {
            let error = OCCTOpError(status)
            KernelCapture.recordFailure(op: "boolean",
                                        inputs: [("a", a), ("b", b)],
                                        params: ["op": op], error: error)
            return .failure(error)
        }
        let solids = status.code == .multiSolid ? status.solidCount : 1
        return .success(BooleanOutcome(handle: BRepHandle(shape),
                                       solidCount: solids))
    }

    static func boolean(_ a: BRepHandle, _ b: BRepHandle, op: Int) -> BRepHandle? {
        try? booleanResult(a, b, op: op).get().handle
    }

    /// Remove the faces nearest `points` and heal the solid (spec §4.16 Delete
    /// Face). Failure says whether nothing matched or OCCT couldn't close the
    /// result — the caller surfaces it rather than mutating the body.
    static func removingFacesResult(
        _ handle: BRepHandle, at points: [SIMD3<Double>], tolerance: Double
    ) -> Result<BRepHandle, OCCTOpError> {
        guard !points.isEmpty else {
            return .failure(.noTargetMatched(L("no face was picked")))
        }
        let status = OCCTOpStatus()
        guard let shape = OCCTBridge.defeaturedShape(
            handle.shape, atWorldPoints: pack(points),
            tolerance: tolerance, status: status) else {
            let error = OCCTOpError(status)
            KernelCapture.recordFailure(
                op: "removeFaces", inputs: [("shape", handle)],
                params: ["tolerance": tolerance,
                         "points": points.map { [$0.x, $0.y, $0.z] }],
                error: error)
            return .failure(error)
        }
        return .success(BRepHandle(shape))
    }

    static func removingFaces(_ handle: BRepHandle, at points: [SIMD3<Double>],
                              tolerance: Double) -> BRepHandle? {
        try? removingFacesResult(handle, at: points, tolerance: tolerance).get()
    }

    /// The poles of the B-spline edge the kernel builds for a sketch spline —
    /// the cross-language pin for `CatmullRomBezier` (a test compares them
    /// pole for pole with the Swift conversion). Nil if the edge fails.
    static func splineEdgePoles(_ points: [SIMD2<Double>], closed: Bool) -> [SIMD2<Double>]? {
        var flat = [Double](); flat.reserveCapacity(points.count * 2)
        for p in points { flat.append(p.x); flat.append(p.y) }
        let data = flat.withUnsafeBytes { Data($0) }
        guard let out = OCCTBridge.splineEdgePoles(forPoints: data, closed: closed) else { return nil }
        let values: [Double] = out.withUnsafeBytes { Array($0.bindMemory(to: Double.self)) }
        return stride(from: 0, to: values.count - 1, by: 2).map { SIMD2(values[$0], values[$0 + 1]) }
    }

    /// Analytic face-type histogram of a solid — how we assert that geometry
    /// stayed exact through an operation.
    static func faceTypeCounts(_ handle: BRepHandle)
        -> (planar: Int, cylindrical: Int, other: Int) {
        let c = OCCTBridge.faceTypeCounts(of: handle.shape)
        return (c.planar, c.cylindrical, c.other)
    }

    /// One kernel face's geometry, straight from the shape — the identity
    /// source when the body's RENDER is not the kernel tessellation
    /// (revolve/sweep/loft assign their brep), where the mesh-table channel
    /// votes garbage against a different tessellation.
    nonisolated struct KernelFaceInfo: Sendable {
        let index: Int
        /// Nil for surface kinds `FaceSignature` cannot express (torus,
        /// sphere, swept surfaces) — listed for discovery, not
        /// referenceable by a FaceRef.
        let signature: FaceSignature?
        let normal: SIMD3<Double>
        let centroid: SIMD3<Double>
        let area: Double
    }

    /// Per-kernel-face geometry in the shared 1-based numbering. Planar
    /// normals point OUT of the solid; a cylindrical face's "normal" is its
    /// axis direction, matching `FaceSignature` conventions.
    /// The plane's intersection with the solid as world-space polylines, one
    /// per kernel section edge (a line as its two ends, a curve sampled at
    /// `deflection` mm chord error), unordered. `SectionKit.loops` chains
    /// them into the closed loops a drawing shows.
    static func sectionPolylines(_ handle: BRepHandle, origin: SIMD3<Double>,
                                 normal: SIMD3<Double>, deflection: Double = 0.05) -> [[SIMD3<Double>]] {
        var plane: [Double] = [origin.x, origin.y, origin.z, normal.x, normal.y, normal.z]
        let data = Data(bytes: &plane, count: 6 * MemoryLayout<Double>.size)
        guard let out = OCCTBridge.section(of: handle.shape, plane: data, deflection: deflection) else { return [] }
        let values: [Double] = out.withUnsafeBytes { Array($0.bindMemory(to: Double.self)) }
        var result: [[SIMD3<Double>]] = []
        var i = 0
        while i < values.count {
            let count = Int(values[i]); i += 1
            guard count >= 1, i + count * 3 <= values.count else { break }
            var pts: [SIMD3<Double>] = []
            pts.reserveCapacity(count)
            for k in 0..<count {
                pts.append(SIMD3(values[i + 3 * k], values[i + 3 * k + 1], values[i + 3 * k + 2]))
            }
            i += count * 3
            result.append(pts)
        }
        return result
    }

    static func faceInfo(_ handle: BRepHandle) -> [KernelFaceInfo] {
        guard let data = OCCTBridge.faceInfo(of: handle.shape) else { return [] }
        let values: [Double] = data.withUnsafeBytes {
            Array($0.bindMemory(to: Double.self))
        }
        var out: [KernelFaceInfo] = []
        out.reserveCapacity(values.count / 10)
        for base in stride(from: 0, to: (values.count / 10) * 10, by: 10) {
            let normal = SIMD3(values[base + 2], values[base + 3], values[base + 4])
            let centroid = SIMD3(values[base + 5], values[base + 6], values[base + 7])
            let area = values[base + 8]
            let signature: FaceSignature?
            switch values[base + 1] {
            case 0:
                signature = FaceSignature(kind: .planar, normal: normal,
                                          centroid: centroid, area: area,
                                          planeOffset: values[base + 9])
            case 1:
                signature = FaceSignature(kind: .cylindrical(radius: values[base + 9]),
                                          normal: normal, centroid: centroid,
                                          area: area,
                                          planeOffset: simd_dot(normal, centroid))
            default:
                signature = nil
            }
            out.append(KernelFaceInfo(index: Int(values[base]),
                                      signature: signature, normal: normal,
                                      centroid: centroid, area: area))
        }
        return out
    }

    /// Round the analytic edges nearest `points` to `radius`. `points` are
    /// world positions on the edges to blend (mesh-edge midpoints from the
    /// picker); pass `matchTolerance(for:)` as `tolerance`.
    ///
    /// The failure says what actually went wrong: nothing near the pick, the
    /// pick was a seam/tangent edge, the radius is too large for N of M
    /// edges (a partial build is DISCARDED, never returned — review R4-O4),
    /// or the result failed validation.
    static func filletResult(_ handle: BRepHandle, at points: [SIMD3<Double>],
                             radius: Double, tolerance: Double)
        -> Result<BRepHandle, OCCTOpError> {
        guard !points.isEmpty, radius > 0 else {
            return .failure(.kernelRefused(L("nothing to fillet")))
        }
        let status = OCCTOpStatus()
        guard let shape = OCCTBridge.filletedShape(
            handle.shape, atWorldPoints: pack(points),
            radius: radius, tolerance: tolerance, status: status) else {
            let error = OCCTOpError(status)
            KernelCapture.recordFailure(
                op: "fillet", inputs: [("shape", handle)],
                params: ["radius": radius, "tolerance": tolerance,
                         "points": points.map { [$0.x, $0.y, $0.z] }],
                error: error)
            return .failure(error)
        }
        return .success(BRepHandle(shape))
    }

    static func fillet(_ handle: BRepHandle, at points: [SIMD3<Double>],
                       radius: Double, tolerance: Double) -> BRepHandle? {
        try? filletResult(handle, at: points, radius: radius,
                          tolerance: tolerance).get()
    }

    /// Bevel the analytic edges nearest `points` by `distance` (spec §4.3
    /// chamfer). Same contract as `filletResult`.
    static func chamferResult(_ handle: BRepHandle, at points: [SIMD3<Double>],
                              distance: Double, tolerance: Double)
        -> Result<BRepHandle, OCCTOpError> {
        guard !points.isEmpty, distance > 0 else {
            return .failure(.kernelRefused(L("nothing to chamfer")))
        }
        let status = OCCTOpStatus()
        guard let shape = OCCTBridge.chamferedShape(
            handle.shape, atWorldPoints: pack(points),
            distance: distance, tolerance: tolerance, status: status) else {
            let error = OCCTOpError(status)
            KernelCapture.recordFailure(
                op: "chamfer", inputs: [("shape", handle)],
                params: ["distance": distance, "tolerance": tolerance,
                         "points": points.map { [$0.x, $0.y, $0.z] }],
                error: error)
            return .failure(error)
        }
        return .success(BRepHandle(shape))
    }

    static func chamfer(_ handle: BRepHandle, at points: [SIMD3<Double>],
                        distance: Double, tolerance: Double) -> BRepHandle? {
        try? chamferResult(handle, at: points, distance: distance,
                           tolerance: tolerance).get()
    }

    // MARK: Identity-addressed blends (TOPO_NAMING_HISTORY_DESIGN step 4b)

    /// Every edge with exactly two distinct adjacent faces: `(edge, faceA,
    /// faceB)` in the shared 1-based indexed-map numbering. Seams/borders
    /// are omitted — no pair identity, and the blend pre-qualifier vetoes
    /// them anyway.
    static func edgeFaceAdjacency(_ handle: BRepHandle)
        -> [(edge: Int, faceA: Int, faceB: Int)] {
        guard let data = OCCTBridge.edgeFaceAdjacency(of: handle.shape) else { return [] }
        let values = data.int32Array()
        var out: [(edge: Int, faceA: Int, faceB: Int)] = []
        out.reserveCapacity(values.count / 3)
        for base in stride(from: 0, to: (values.count / 3) * 3, by: 3) {
            out.append((Int(values[base]), Int(values[base + 1]),
                        Int(values[base + 2])))
        }
        return out
    }

    /// The kernel edge nearest a world point — the mint-time bridge from a
    /// picked mesh edge to its kernel identity. Same matching the
    /// point-based blends use; nil when nothing is within tolerance.
    static func nearestEdgeIndex(_ handle: BRepHandle, to point: SIMD3<Double>,
                                 tolerance: Double) -> Int? {
        let index = OCCTBridge.nearestEdgeIndex(
            of: handle.shape, toPointX: point.x, y: point.y, z: point.z,
            tolerance: tolerance)
        return index > 0 ? Int(index) : nil
    }

    /// The kernel face nearest a point in the shape's own frame — a tapped
    /// render triangle's face (Measure). Nil when nothing is within tolerance.
    static func nearestFaceIndex(_ handle: BRepHandle, to point: SIMD3<Double>,
                                 tolerance: Double) -> Int? {
        let index = OCCTBridge.nearestFaceIndex(
            of: handle.shape, toPointX: point.x, y: point.y, z: point.z,
            tolerance: tolerance)
        return index > 0 ? Int(index) : nil
    }

    /// Each kernel edge's point halfway along its curve by arc length, keyed
    /// by the shared 1-based edge index. Degenerate edges, and any whose
    /// length the kernel cannot compute, are absent.
    static func edgeMidpoints(_ handle: BRepHandle) -> [Int: SIMD3<Double>] {
        guard let data = OCCTBridge.edgeMidpoints(of: handle.shape) else { return [:] }
        let values: [Double] = data.withUnsafeBytes { Array($0.bindMemory(to: Double.self)) }
        var out: [Int: SIMD3<Double>] = [:]
        for i in 0..<(values.count / 3) {
            let p = SIMD3(values[3 * i], values[3 * i + 1], values[3 * i + 2])
            guard p.x.isFinite, p.y.isFinite, p.z.isFinite else { continue }
            out[i + 1] = p
        }
        return out
    }

    /// What `/v1/edges` reports for one kernel edge, besides its index and
    /// faces. Body-local, like the brep and the render mesh.
    nonisolated struct EdgeGeometry: Equatable, Sendable {
        /// Halfway along the kernel curve by arc length.
        var midpoint: SIMD3<Double>
        /// Sum of the mesh segments that map to the edge (chords, for a
        /// curve).
        var length: Double
        var isConvex: Bool
    }

    /// Per kernel edge, the geometry `/v1/edges` reports. The MESH side still
    /// decides which edges get any: each selectable mesh edge maps to its
    /// nearest kernel edge, so an edge with no crease (a tangent join) has
    /// no entry. Nothing depends on the order of `meshEdges`, which comes
    /// out of `EdgeTopology` in per-process dictionary order: the midpoint
    /// is the kernel's, the lengths are summed in sorted order, and the
    /// convexity comes from the segment nearest that midpoint. Keeping the
    /// FIRST segment's midpoint made a curved edge's midpoint change from one
    /// launch to the next (2026-09-16).
    static func edgeGeometry(_ handle: BRepHandle, meshEdges: [SelectableEdge],
                             tolerance: Double) -> [Int: EdgeGeometry] {
        func d3(_ v: SIMD3<Float>) -> SIMD3<Double> {
            SIMD3(Double(v.x), Double(v.y), Double(v.z))
        }
        var segments: [Int: [SelectableEdge]] = [:]
        for edge in meshEdges {
            guard let index = edge.kernelEdge ?? nearestEdgeIndex(
                handle, to: d3(edge.midpoint), tolerance: tolerance) else { continue }
            segments[index, default: []].append(edge)
        }
        let kernelMidpoints = edgeMidpoints(handle)
        var out: [Int: EdgeGeometry] = [:]
        for (index, group) in segments {
            let reference = kernelMidpoints[index]
            // Nearest the kernel midpoint, ties (and a missing midpoint)
            // broken by coordinates, so the choice is a function of the set.
            let representative = group.min { a, b in
                let ma = d3(a.midpoint), mb = d3(b.midpoint)
                if let r = reference {
                    let da = simd_distance(ma, r), db = simd_distance(mb, r)
                    if da != db { return da < db }
                }
                return (ma.x, ma.y, ma.z) < (mb.x, mb.y, mb.z)
            }!
            out[index] = EdgeGeometry(
                midpoint: reference ?? d3(representative.midpoint),
                length: group.map { Double($0.length) }.sorted().reduce(0, +),
                isConvex: representative.isConvex)
        }
        return out
    }

    /// Blend BY IDENTITY: edges chosen by index, not by proximity to a
    /// point — same qualification and validation as the point path (they
    /// share one implementation).
    static func filletResult(_ handle: BRepHandle, edgeIndices: [Int],
                             radius: Double) -> Result<BRepHandle, OCCTOpError> {
        guard !edgeIndices.isEmpty, radius > 0 else {
            return .failure(.kernelRefused(L("nothing to fillet")))
        }
        let status = OCCTOpStatus()
        guard let shape = OCCTBridge.filletedShape(
            handle.shape, edgeIndices: packIndices(edgeIndices),
            radius: radius, status: status, history: nil) else {
            let error = OCCTOpError(status)
            KernelCapture.recordFailure(
                op: "fillet", inputs: [("shape", handle)],
                params: ["radius": radius, "edgeIndices": edgeIndices],
                error: error)
            return .failure(error)
        }
        return .success(BRepHandle(shape))
    }

    static func chamferResult(_ handle: BRepHandle, edgeIndices: [Int],
                              distance: Double) -> Result<BRepHandle, OCCTOpError> {
        guard !edgeIndices.isEmpty, distance > 0 else {
            return .failure(.kernelRefused(L("nothing to chamfer")))
        }
        let status = OCCTOpStatus()
        guard let shape = OCCTBridge.chamferedShape(
            handle.shape, edgeIndices: packIndices(edgeIndices),
            distance: distance, status: status, history: nil) else {
            let error = OCCTOpError(status)
            KernelCapture.recordFailure(
                op: "chamfer", inputs: [("shape", handle)],
                params: ["distance": distance, "edgeIndices": edgeIndices],
                error: error)
            return .failure(error)
        }
        return .success(BRepHandle(shape))
    }

    nonisolated final class BlendPlan: @unchecked Sendable {
        let plan: OCCTBlendPlan
        init(_ plan: OCCTBlendPlan) { self.plan = plan }
    }

    nonisolated final class ShellPlan: @unchecked Sendable {
        let plan: OCCTShellPlan
        init(_ plan: OCCTShellPlan) { self.plan = plan }
    }

    nonisolated final class OffsetFacePlan: @unchecked Sendable {
        let plan: OCCTOffsetFacePlan
        init(_ plan: OCCTOffsetFacePlan) { self.plan = plan }
    }

    nonisolated final class ReblendPlan: @unchecked Sendable {
        let plan: OCCTReblendPlan
        init(_ plan: OCCTReblendPlan) { self.plan = plan }
    }

    static func prepareBlendPlan(_ handle: BRepHandle, edgeIndices: [Int])
        -> Result<BlendPlan, OCCTOpError> {
        guard !edgeIndices.isEmpty else {
            return .failure(.kernelRefused(L("nothing to blend")))
        }
        let status = OCCTOpStatus()
        guard let plan = OCCTBridge.prepareBlendPlan(
            for: handle.shape, edgeIndices: packIndices(edgeIndices), status: status) else {
            return .failure(OCCTOpError(status))
        }
        return .success(BlendPlan(plan))
    }

    static func prepareBlendPlan(_ handle: BRepHandle, at points: [SIMD3<Double>],
                                 tolerance: Double) -> Result<BlendPlan, OCCTOpError> {
        guard !points.isEmpty else {
            return .failure(.kernelRefused(L("nothing to blend")))
        }
        let status = OCCTOpStatus()
        guard let plan = OCCTBridge.prepareBlendPlan(
            for: handle.shape, atWorldPoints: pack(points),
            tolerance: tolerance, status: status) else {
            return .failure(OCCTOpError(status))
        }
        return .success(BlendPlan(plan))
    }

    static func blendResult(with plan: BlendPlan, amount: Double, isFillet: Bool)
        -> Result<BRepHandle, OCCTOpError> {
        guard amount > 0 else {
            return .failure(.kernelRefused(L(isFillet ? "nothing to fillet" : "nothing to chamfer")))
        }
        let status = OCCTOpStatus()
        guard let shape = OCCTBridge.blendedShape(
            with: plan.plan, amount: amount, isFillet: isFillet,
            status: status, history: nil) else {
            return .failure(OCCTOpError(status))
        }
        return .success(BRepHandle(shape))
    }

    static func prepareShellPlan(_ handle: BRepHandle, openingAt points: [SIMD3<Double>],
                                 tolerance: Double) -> Result<ShellPlan, OCCTOpError> {
        let status = OCCTOpStatus()
        guard let plan = OCCTBridge.prepareShellPlan(
            for: handle.shape, atWorldPoints: pack(points),
            tolerance: tolerance, status: status) else {
            return .failure(OCCTOpError(status))
        }
        return .success(ShellPlan(plan))
    }

    static func shellResult(with plan: ShellPlan, thickness: Double,
                            corner: ShellCorner = .round)
        -> Result<BRepHandle, OCCTOpError> {
        guard thickness.isFinite, abs(thickness) > 0 else {
            return .failure(.kernelRefused(L("thickness must be non-zero")))
        }
        let status = OCCTOpStatus()
        guard let shape = OCCTBridge.shelledShape(
            with: plan.plan, thickness: thickness, sharpCorners: corner == .sharp,
            status: status, history: nil) else {
            return .failure(OCCTOpError(status))
        }
        return .success(BRepHandle(shape))
    }

    static func prepareOffsetFacePlan(_ handle: BRepHandle, at points: [SIMD3<Double>],
                                      tolerance: Double, includeTangent: Bool = true)
        -> Result<OffsetFacePlan, OCCTOpError> {
        guard !points.isEmpty else {
            return .failure(.noTargetMatched(L("no face was picked")))
        }
        let status = OCCTOpStatus()
        guard let plan = OCCTBridge.prepareOffsetFacePlan(
            for: handle.shape, atWorldPoints: pack(points),
            tolerance: tolerance, includeTangent: includeTangent, status: status) else {
            return .failure(OCCTOpError(status))
        }
        return .success(OffsetFacePlan(plan))
    }

    static func offsetFacesResult(with plan: OffsetFacePlan, source: BRepHandle,
                                  distance: Double, capturingFailure: Bool = true,
                                  deadlineSeconds: Double = 0)
        -> Result<BRepHandle, OCCTOpError> {
        let status = OCCTOpStatus()
        guard let shape = OCCTBridge.offsetFaces(
            with: plan.plan, distance: distance,
            deadlineSeconds: deadlineSeconds, status: status, history: nil) else {
            let error = OCCTOpError(status)
            if capturingFailure {
                KernelCapture.recordFailure(
                    op: "offsetFaces", inputs: [("shape", source)],
                    params: ["distance": distance],
                    error: error)
            }
            return .failure(error)
        }
        return .success(BRepHandle(shape))
    }

    static func prepareReblendPlan(_ handle: BRepHandle, at points: [SIMD3<Double>],
                                   tolerance: Double, deadlineSeconds: Double = 0)
        -> Result<ReblendPlan, OCCTOpError> {
        guard !points.isEmpty else {
            return .failure(.noTargetMatched(L("no face was picked")))
        }
        let status = OCCTOpStatus()
        guard let plan = OCCTBridge.prepareReblendPlan(
            for: handle.shape, atWorldPoints: pack(points),
            tolerance: tolerance, deadlineSeconds: deadlineSeconds, status: status) else {
            return .failure(OCCTOpError(status))
        }
        return .success(ReblendPlan(plan))
    }

    static func reblendResult(with plan: ReblendPlan, source: BRepHandle,
                              radius: Double, capturingFailure: Bool = true,
                              deadlineSeconds: Double = 0)
        -> Result<BRepHandle, OCCTOpError> {
        let status = OCCTOpStatus()
        guard let shape = OCCTBridge.reblendedShape(
            with: plan.plan, radius: radius,
            deadlineSeconds: deadlineSeconds, status: status) else {
            let error = OCCTOpError(status)
            if capturingFailure {
                KernelCapture.recordFailure(
                    op: "reblend", inputs: [("shape", source)],
                    params: ["radius": radius],
                    error: error)
            }
            return .failure(error)
        }
        return .success(BRepHandle(shape))
    }

    /// Internal (not private): the ancestry variants in ShapeAncestry.swift
    /// share these packers.
    static func packIndices(_ indices: [Int]) -> Data {
        indices.map(Int32.init).withUnsafeBytes { Data($0) }
    }

    /// Hollow a solid to `thickness`, opening the faces nearest `points` (spec
    /// §4.4 Shell). Empty `points` = fully-enclosed hollow. Correct on curved
    /// walls, unlike the mesh inset. The failure distinguishes "no face near
    /// the pick" from "thickness out of range" from "result didn't validate"
    /// (including a shell that removed no material — the silent sealed-body
    /// case).
    /// `thickness` is SIGNED: positive hollows inward, negative grows the
    /// wall outward (the original surface becomes the cavity).
    static func shellResult(_ handle: BRepHandle, openingAt points: [SIMD3<Double>],
                            thickness: Double, tolerance: Double,
                            corner: ShellCorner = .round)
        -> Result<BRepHandle, OCCTOpError> {
        guard abs(thickness) > 0 else {
            return .failure(.kernelRefused(L("thickness must be non-zero")))
        }
        let status = OCCTOpStatus()
        guard let shape = OCCTBridge.shelledShape(
            handle.shape, atWorldPoints: pack(points),
            thickness: thickness, tolerance: tolerance,
            sharpCorners: corner == .sharp, status: status) else {
            let error = OCCTOpError(status)
            KernelCapture.recordFailure(
                op: "shell", inputs: [("shape", handle)],
                params: ["thickness": thickness, "tolerance": tolerance,
                         "sharpCorners": corner == .sharp,
                         "points": points.map { [$0.x, $0.y, $0.z] }],
                error: error)
            return .failure(error)
        }
        return .success(BRepHandle(shape))
    }

    /// Fast (< 2 ms) upper-bound estimate of the maximum inward shell thickness
    /// for `handle` with the given opening points. Returns 0 when unknown.
    static func estimatedInwardShellCap(_ handle: BRepHandle,
                                        openingAt points: [SIMD3<Double>],
                                        tolerance: Double) -> Double {
        return OCCTBridge.estimatedInwardShellCap(
            for: handle.shape, atWorldPoints: pack(points), tolerance: tolerance)
    }

    /// Exact maximum inward shell thickness for `handle` via bisection over real
    /// builds (respecting `withCancelToken`). Returns 0 when unknown.
    static func maxInwardShellThickness(_ handle: BRepHandle,
                                        openingAt points: [SIMD3<Double>],
                                        tolerance: Double,
                                        corner: ShellCorner = .round) -> Double {
        return OCCTBridge.maxInwardShellThickness(
            for: handle.shape, atWorldPoints: pack(points),
            tolerance: tolerance, sharpCorners: corner == .sharp)
    }

    /// Exact face draft (`BRepOffsetAPI_DraftAngle`): the faces nearest the
    /// picked points tilt by `degrees` about their intersection with the
    /// neutral plane, pulled along `neutralNormal`. Positive narrows the
    /// body away from the neutral plane — the mesh path's sign
    /// (`KernelOps.draftFace`), so a node evaluates the same either way.
    static func draftResult(_ handle: BRepHandle, facesAt points: [SIMD3<Double>],
                            degrees: Double, neutralOrigin: SIMD3<Double>,
                            neutralNormal: SIMD3<Double>, tolerance: Double)
        -> Result<BRepHandle, OCCTOpError> {
        guard !points.isEmpty, abs(degrees) > 1e-9, simd_length(neutralNormal) > 1e-9 else {
            return .failure(.kernelRefused(L("nothing to draft")))
        }
        let n = simd_normalize(neutralNormal)
        let status = OCCTOpStatus()
        guard let shape = OCCTBridge.draftedShape(
            handle.shape, atWorldPoints: pack(points),
            angleRadians: degrees * .pi / 180,
            directionX: n.x, directionY: n.y, directionZ: n.z,
            neutralOriginX: neutralOrigin.x, neutralOriginY: neutralOrigin.y, neutralOriginZ: neutralOrigin.z,
            neutralNormalX: n.x, neutralNormalY: n.y, neutralNormalZ: n.z,
            tolerance: tolerance, status: status) else {
            let error = OCCTOpError(status)
            KernelCapture.recordFailure(
                op: "draftFace", inputs: [("shape", handle)],
                params: ["degrees": degrees, "tolerance": tolerance,
                         "points": points.map { [$0.x, $0.y, $0.z] },
                         "neutralOrigin": [neutralOrigin.x, neutralOrigin.y, neutralOrigin.z],
                         "neutralNormal": [n.x, n.y, n.z]],
                error: error)
            return .failure(error)
        }
        return .success(BRepHandle(shape))
    }

    /// Push/pull one PLANAR face of an analytic body by `distance` along its
    /// outward normal and stay analytic. Pull fuses the face's own prism; push
    /// removes it — the semantics of the mesh path
    /// (`KernelOps.pushPullPlanarFace`), so a design that used to replay
    /// through the mesh keeps its shape. `face` is body-local, from the render
    /// mesh; the kernel face is found by a point inside its largest triangle.
    ///
    /// Before this, every face push/pull dropped the body to a mesh for good,
    /// and everything after it — booleans, fillets, sketches projected from
    /// its now-faceted edges — inherited the mesh path's defects (bug report
    /// a6fea315: a fillet downstream of a push/pull left holes).
    ///
    /// `cachingRoundStrip`: reuse (and keep) the face's rounds-removed body
    /// across calls — the drag preview's case, on the main thread or in its
    /// gated background job (`PreviewKernelGate`). History replay, which may
    /// run detached, computes fresh.
    static func pushPullResult(_ handle: BRepHandle, face: PlanarFace,
                               render: RenderMesh, distance: Double,
                               cachingRoundStrip: Bool = Thread.isMainThread)
        -> Result<BRepHandle, OCCTOpError> {
        guard abs(distance) > 1e-9,
              let point = interiorPoint(of: face.triangles, in: render) else {
            return .failure(.kernelRefused(L("nothing to push or pull")))
        }
        let n = simd_normalize(SIMD3<Double>(
            Double(face.normal.x), Double(face.normal.y), Double(face.normal.z)))
        let tolerance = matchTolerance(for: handle)
        if let carried = pushPullCarryingRounds(handle, point: point, normal: n,
                                                distance: distance, tolerance: tolerance,
                                                caching: cachingRoundStrip) {
            return .success(carried)
        }
        return plainPushPull(handle, point: point, normal: n,
                             distance: distance, tolerance: tolerance)
    }

    /// The body with the face's rounds removed, and where they were. It
    /// depends only on the body and the face, never on the distance, so a
    /// drag reuses it: removing the rounds was half of every preview frame
    /// (≈27 ms of ≈55 on the armrest plate, debug build). One entry, keyed
    /// by the source handle's identity (held, so it cannot be reused) and
    /// the pick. Used only by the drag preview and the commit (on the main
    /// thread, or in the preview's background job under `PreviewKernelGate`),
    /// behind its own lock; history replay may run detached, and it computes
    /// fresh without touching the cache (a replay does not evict the drag's
    /// entry).
    private struct RoundStrip {
        let source: BRepHandle
        let point: SIMD3<Double>
        let normal: SIMD3<Double>
        /// Nil: the face has no round to carry.
        let stripped: BRepHandle?
        let corners: [Double]
        let radii: [Double]
    }
    nonisolated(unsafe) private static var lastRoundStrip: RoundStrip?
    private static let roundStripLock = NSLock()

    /// Let go of the cached body and its stripped copy (the editor calls
    /// this when the face tool closes, so a large part is not kept alive).
    static func forgetPushPullCache() {
        roundStripLock.withLock { lastRoundStrip = nil }
    }

    private static func roundStrip(_ handle: BRepHandle, point: SIMD3<Double>,
                                   normal n: SIMD3<Double>, tolerance: Double,
                                   caching cacheable: Bool) -> RoundStrip? {
        if cacheable, let last = roundStripLock.withLock({ lastRoundStrip }), last.source === handle,
           simd_length(last.point - point) < 1e-9, simd_length(last.normal - n) < 1e-9 {
            return last
        }
        let cornerData = NSMutableData(), radiusData = NSMutableData()
        let stripped = OCCTBridge.removingRoundsTangentToFace(
            of: handle.shape, pointX: point.x, pointY: point.y, pointZ: point.z,
            normalX: n.x, normalY: n.y, normalZ: n.z, tolerance: tolerance,
            corners: cornerData, radii: radiusData, status: OCCTOpStatus())
        let corners = [Double](unsafeUninitializedCapacity: cornerData.length / 8) { buf, count in
            cornerData.getBytes(buf.baseAddress!, length: cornerData.length)
            count = cornerData.length / 8
        }
        let radii = [Double](unsafeUninitializedCapacity: radiusData.length / 8) { buf, count in
            radiusData.getBytes(buf.baseAddress!, length: radiusData.length)
            count = radiusData.length / 8
        }
        let strip = RoundStrip(source: handle, point: point, normal: n,
                               stripped: stripped.map(BRepHandle.init),
                               corners: corners, radii: radii)
        if cacheable { roundStripLock.withLock { lastRoundStrip = strip } }
        return strip
    }

    /// A push/pull that takes the face's rounded edges with it: the rounds
    /// tangent to the face come off (the face runs out to the sharp edges
    /// they replaced), the face moves, and the same edges are rounded again
    /// where they now are. Without this a round along the face's edge stayed
    /// put — a push left a sliver of it standing, a pull a notch under the
    /// extension. Nil when the face has no such round, or any step fails;
    /// the plain push/pull then applies.
    private static func pushPullCarryingRounds(
        _ handle: BRepHandle, point: SIMD3<Double>, normal n: SIMD3<Double>,
        distance: Double, tolerance: Double, caching: Bool
    ) -> BRepHandle? {
        guard let strip = roundStrip(handle, point: point, normal: n, tolerance: tolerance,
                                     caching: caching),
              let stripped = strip.stripped
        else { return nil }
        let flat = strip.corners, radii = strip.radii
        guard flat.count == radii.count * 3, !radii.isEmpty,
              case let .success(moved) = plainPushPull(
                  stripped, point: point, normal: n,
                  distance: distance, tolerance: tolerance)
        else { return nil }
        // Round the moved edges again, one call per radius.
        var groups: [(radius: Double, points: [SIMD3<Double>])] = []
        for (i, r) in radii.enumerated() {
            // The far face is square to this one (the bridge's rule), so
            // the sharp edge moves with the face.
            let corner = SIMD3(flat[3 * i], flat[3 * i + 1], flat[3 * i + 2]) + n * distance
            if let g = groups.firstIndex(where: { abs($0.radius - r) < 1e-7 }) {
                groups[g].points.append(corner)
            } else {
                groups.append((r, [corner]))
            }
        }
        var result = moved
        for group in groups {
            guard case let .success(rounded) = filletResult(
                result, at: group.points, radius: group.radius, tolerance: tolerance)
            else {
                // A round whose ends run into other rounds (the slot under the
                // armrest lid's boss, 2026-12-10) cannot be re-made on its own.
                // Move the round's own material with the face instead: what
                // rounding took off (or put on), shifted by the push.
                guard let carried = movingRoundMaterial(
                    original: handle, stripped: stripped, moved: moved, by: n * distance)
                else { return nil }
                result = carried
                break
            }
            result = rounded
        }
        // Trust the result only when it looks like what was asked: a valid
        // solid, the same number of round faces as before (each round came
        // off and went back on, so a fillet that landed on some other edge
        // shows up as an extra one), and a volume change in the drag's
        // direction. Otherwise the plain push/pull applies.
        guard healthReport(for: result).isValid,
              faceTypeCounts(result).cylindrical == faceTypeCounts(handle).cylindrical,
              (volume(result) - volume(handle)) * distance > 0
        else { return nil }
        return result
    }

    /// `moved` (the round-free body after the push) with the rounds'
    /// material moved along with the face: `original − stripped` (what a
    /// concave round added) unioned in and `stripped − original` (what a
    /// convex round took off) cut out, both shifted by `shift`.
    private static func movingRoundMaterial(
        original: BRepHandle, stripped: BRepHandle, moved: BRepHandle, by shift: SIMD3<Double>
    ) -> BRepHandle? {
        let move = Transform3D(translation: shift)
        var result = moved
        if let removed = boolean(stripped, original, op: 1), volume(removed) > 1e-9 {
            guard let shifted = transformed(removed, by: move),
                  let cut = boolean(result, shifted, op: 1) else { return nil }
            result = cut
        }
        if let added = boolean(original, stripped, op: 1), volume(added) > 1e-9 {
            guard let shifted = transformed(added, by: move),
                  let joined = boolean(result, shifted, op: 0) else { return nil }
            result = joined
        }
        return result
    }

    private static func plainPushPull(
        _ handle: BRepHandle, point: SIMD3<Double>, normal n: SIMD3<Double>,
        distance: Double, tolerance: Double
    ) -> Result<BRepHandle, OCCTOpError> {
        let status = OCCTOpStatus()
        guard let tool = OCCTBridge.pushPullTool(
            for: handle.shape, pointX: point.x, pointY: point.y, pointZ: point.z,
            normalX: n.x, normalY: n.y, normalZ: n.z,
            distance: distance, tolerance: tolerance, status: status) else {
            let error = OCCTOpError(status)
            KernelCapture.recordFailure(
                op: "pushPull", inputs: [("shape", handle)],
                params: ["distance": distance, "tolerance": tolerance,
                         "point": [point.x, point.y, point.z],
                         "normal": [n.x, n.y, n.z]],
                error: error)
            return .failure(error)
        }
        return booleanResult(handle, BRepHandle(tool), op: distance > 0 ? 0 : 1)
            .map(\.handle)
    }

    /// How a face deform moves the picked face — the B-rep side of
    /// `KernelOps.moveFace` / `scaleFace` / `rotateFace`. Every case is a
    /// similarity, so the face's own curves (holes, arcs) carry over exactly.
    enum FaceDeform {
        /// Translate the face by `delta` (body-local).
        case move(SIMD3<Double>)
        /// Scale the face about its centroid by `factor`.
        case scale(Double)
        /// Rotate the face about the line through its centroid along `axis`
        /// by `angle` radians. Only a TILT (axis in the face's plane, give or
        /// take) stays exact; a twist about the normal makes ruled walls and
        /// is refused here, which leaves it to the mesh path.
        case rotate(angle: Double, axis: SIMD3<Double>)
    }

    /// Move, scale or tilt one planar face of an analytic body and stay
    /// analytic: the face's corners move (picked with the mesh path's own
    /// `KernelOps.faceContains`, so the preview and the commit agree) and the
    /// walls that meet it are rebuilt on their new planes. `face` is
    /// body-local, like `pushPullResult`'s. Fails — and the caller falls back
    /// to the mesh deform, as every face deform did before — when a wall
    /// would have to bend (a twist, a curved wall, a non-prismatic wall), or
    /// the result does not validate.
    static func faceDeformResult(_ handle: BRepHandle, face: PlanarFace,
                                 deform: FaceDeform,
                                 pivot: SIMD3<Double>? = nil) -> Result<BRepHandle, OCCTOpError> {
        let center = pivot ?? KernelOps.faceCentroidPoint(face)
        var matrix: [Double]
        switch deform {
        case let .move(delta):
            guard simd_length(delta) > 1e-9 else {
                return .failure(.kernelRefused("nothing to move"))
            }
            matrix = [
                1, 0, 0, delta.x,
                0, 1, 0, delta.y,
                0, 0, 1, delta.z,
            ]
        case let .scale(factor):
            guard factor > 1e-6, abs(factor - 1) > 1e-9 else {
                return .failure(.kernelRefused("nothing to scale"))
            }
            let translation = center * (1 - factor)
            matrix = [
                factor, 0, 0, translation.x,
                0, factor, 0, translation.y,
                0, 0, factor, translation.z,
            ]
        case let .rotate(angle, axis):
            guard abs(angle) > 1e-9, simd_length(axis) > 1e-9 else {
                return .failure(.kernelRefused("nothing to rotate"))
            }
            matrix = rotationTransformMatrix(
                angleRadians: angle,
                axisPoint: center,
                axisDirection: simd_normalize(axis)
            )
        }

        let moving = vertexIndices(onFace: face, in: handle)
        guard !moving.isEmpty else {
            return .failure(.noTargetMatched("no kernel vertex lies on the face"))
        }
        let tolerance = matchTolerance(for: handle)
        let status = OCCTOpStatus()
        guard let shape = OCCTBridge.shape(
            byTransformingVertices: handle.shape, vertexIndices: packIndices(moving),
            matrix: matrix.withUnsafeBytes { Data($0) },
            tolerance: tolerance, status: status) else {
            let error = OCCTOpError(status)
            KernelCapture.recordFailure(
                op: "faceDeform", inputs: [("shape", handle)],
                params: ["matrix": matrix, "tolerance": tolerance, "vertices": moving],
                error: error)
            return .failure(error)
        }
        return .success(BRepHandle(shape))
    }

    /// Rotates the named B-rep vertices about the body-local axis
    /// `(axisPoint, axisDirection)` by `angleRadians` (right-handed),
    /// rebuilding planar and ruled faces around them.
    static func rotateVerticesResult(
        _ handle: BRepHandle,
        vertexIndices: [Int],
        angleRadians: Double,
        axisPoint: SIMD3<Double>,
        axisDirection: SIMD3<Double>
    ) -> Result<BRepHandle, OCCTOpError> {
        guard angleRadians.isFinite,
              abs(angleRadians) > 1e-9,
              simd_length(axisDirection) > 1e-9,
              !vertexIndices.isEmpty else {
            return .failure(.kernelRefused(L("nothing to rotate")))
        }
        let uniqueIndices = Array(Set(vertexIndices)).sorted()
        let matrix = rotationTransformMatrix(
            angleRadians: angleRadians,
            axisPoint: axisPoint,
            axisDirection: simd_normalize(axisDirection)
        )
        let tolerance = matchTolerance(for: handle)
        let status = OCCTOpStatus()
        guard let shape = OCCTBridge.shape(
            byTransformingVertices: handle.shape,
            vertexIndices: packIndices(uniqueIndices),
            matrix: matrix.withUnsafeBytes { Data($0) },
            tolerance: tolerance,
            status: status
        ) else {
            let error = OCCTOpError(status)
            KernelCapture.recordFailure(
                op: "rotateVertices", inputs: [("shape", handle)],
                params: ["matrix": matrix, "tolerance": tolerance, "vertices": uniqueIndices],
                error: error)
            return .failure(error)
        }
        return .success(BRepHandle(shape))
    }

    /// Deduplicated, sorted 0-based vertex indices in `handle` matching `face`.
    static func vertexIndices(onFace face: PlanarFace, in handle: BRepHandle) -> [Int] {
        let onFace = KernelOps.faceContains(face)
        let positions = OCCTBridge.vertexPositions(of: handle.shape)
        var moving = [Int]()
        positions.withUnsafeBytes { raw in
            let xyz = raw.bindMemory(to: Double.self)
            for i in 0..<(xyz.count / 3)
            where onFace(SIMD3(xyz[3 * i], xyz[3 * i + 1], xyz[3 * i + 2])) {
                moving.append(i)
            }
        }
        return moving
    }

    /// Deduplicated, sorted 0-based vertex indices in `handle` matching any point
    /// in `endpoints` within `max(matchTolerance(for: handle), 1e-3)`.
    static func vertexIndices(ofEdge endpoints: [SIMD3<Double>], in handle: BRepHandle) -> [Int] {
        guard !endpoints.isEmpty else { return [] }
        let tolerance = max(matchTolerance(for: handle), 1e-3)
        let tolSq = tolerance * tolerance
        let positions = OCCTBridge.vertexPositions(of: handle.shape)
        var matched = Set<Int>()
        positions.withUnsafeBytes { raw in
            let xyz = raw.bindMemory(to: Double.self)
            let count = xyz.count / 3
            for i in 0..<count {
                let p = SIMD3<Double>(xyz[3 * i], xyz[3 * i + 1], xyz[3 * i + 2])
                if endpoints.contains(where: { simd_length_squared(p - $0) <= tolSq }) {
                    matched.insert(i)
                }
            }
        }
        return matched.sorted()
    }

    /// True when every point's perpendicular distance to the line
    /// `(axisPoint, axisDirection)` is `< tolerance`.
    static func isEdgeOnAxis(
        points: [SIMD3<Double>],
        axisPoint: SIMD3<Double>,
        axisDirection: SIMD3<Double>,
        tolerance: Double = 1e-4
    ) -> Bool {
        guard !points.isEmpty, tolerance > 0 else { return false }
        let len = simd_length(axisDirection)
        guard len > 1e-12 else { return false }
        let u = axisDirection / len
        return points.allSatisfy { p in
            let rel = p - axisPoint
            let perp = rel - u * simd_dot(rel, u)
            return simd_length(perp) < tolerance
        }
    }

    private static func rotationTransformMatrix(
        angleRadians: Double,
        axisPoint: SIMD3<Double>,
        axisDirection unitAxis: SIMD3<Double>
    ) -> [Double] {
        let r = simd_double3x3(simd_quatd(angle: angleRadians, axis: unitAxis))
        let rows = (0..<3).map { SIMD3(r.columns.0[$0], r.columns.1[$0], r.columns.2[$0]) }
        let rc = SIMD3(
            simd_dot(rows[0], axisPoint),
            simd_dot(rows[1], axisPoint),
            simd_dot(rows[2], axisPoint)
        )
        let translation = axisPoint - rc
        return [
            rows[0].x, rows[0].y, rows[0].z, translation.x,
            rows[1].x, rows[1].y, rows[1].z, translation.y,
            rows[2].x, rows[2].y, rows[2].z, translation.z,
        ]
    }

    /// Imprint Edge (spec §4.17): split the faces of `handle` along
    /// `segments`, plane-local to `plane` — both already in the body's own
    /// frame (`ImprintKit.bodyLocal`). Fails with `noTargetMatched` when no
    /// curve lies in a face, which is what drawing on the wrong plane gives.
    static func imprintResultWithAncestry(_ handle: BRepHandle, segments: [Profile.Segment],
                                          plane: SketchPlane)
        -> Result<(handle: BRepHandle, ancestry: ShapeAncestry), OCCTOpError> {
        let packed = packSegments(segments)
        guard !packed.isEmpty else { return .failure(.kernelRefused(L("nothing to imprint"))) }
        let tolerance = matchTolerance(for: handle)
        let status = OCCTOpStatus()
        let history = OCCTShapeHistory()
        guard let shape = OCCTBridge.imprintedShape(
            handle.shape, segments: packed, basis: planeBasis(plane),
            tolerance: tolerance, status: status, history: history) else {
            let error = OCCTOpError(status)
            KernelCapture.recordFailure(
                op: "imprint", inputs: [("shape", handle)],
                params: ["tolerance": tolerance, "segments": segments.count,
                         "origin": [plane.origin.x, plane.origin.y, plane.origin.z]],
                error: error)
            return .failure(error)
        }
        return .success((BRepHandle(shape), ShapeAncestry(history)))
    }

    /// The centroid of the largest of `triangles` — a point strictly inside
    /// the face, unlike the face's centroid, which a ring face has in its hole.
    static func interiorPoint(of triangles: [Int], in render: RenderMesh)
        -> SIMD3<Double>? {
        var best: (area: Float, point: SIMD3<Float>)?
        for t in triangles where t >= 0 && t < render.triangleCount {
            let a = render.positions[Int(render.indices[3 * t])]
            let b = render.positions[Int(render.indices[3 * t + 1])]
            let c = render.positions[Int(render.indices[3 * t + 2])]
            let area = simd_length(simd_cross(b - a, c - a))
            if area > (best?.area ?? 0) { best = (area, (a + b + c) / 3) }
        }
        return best.map { SIMD3(Double($0.point.x), Double($0.point.y), Double($0.point.z)) }
    }

    static func shell(_ handle: BRepHandle, openingAt points: [SIMD3<Double>],
                      thickness: Double, tolerance: Double,
                      corner: ShellCorner = .round) -> BRepHandle? {
        try? shellResult(handle, openingAt: points, thickness: thickness,
                         tolerance: tolerance, corner: corner).get()
    }

    /// Exact solid volume in mm³ (`BRepGProp`); 0 on failure.
    static func volume(_ handle: BRepHandle) -> Double {
        OCCTBridge.volume(of: handle.shape)
    }

    // MARK: Measure

    /// Measure ▸ one piece of a shape (the whole shape, a face or an edge),
    /// decoded from `OCCTBridge.measureGeometry` (20 doubles; layout there).
    /// `onFace` lies on the face; `mid` is an edge's middle by arc length.
    nonisolated enum MeasureGeometry: Equatable {
        case solid(volume: Double, centroid: SIMD3<Double>)
        case surface(MeasureSurface, area: Double, centroid: SIMD3<Double>, onFace: SIMD3<Double>)
        case curve(MeasureCurve, length: Double, start: SIMD3<Double>, end: SIMD3<Double>, mid: SIMD3<Double>)
    }

    static func measureGeometry(_ handle: BRepHandle, kind: MeasureKernelPiece.Kind,
                                index: Int) -> MeasureGeometry? {
        guard let data = OCCTBridge.measureGeometry(of: handle.shape, kind: kind.rawValue, index: index)
        else { return nil }
        let v: [Double] = data.withUnsafeBytes { Array($0.bindMemory(to: Double.self)) }
        guard v.count == 20 else { return nil }
        func p(_ at: Int) -> SIMD3<Double> { SIMD3(v[at], v[at + 1], v[at + 2]) }
        switch kind {
        case .body:
            return .solid(volume: v[1], centroid: p(2))
        case .face:
            let surface: MeasureSurface
            switch Int(v[1]) {
            case 0: surface = .plane(origin: p(6), normal: p(9))
            case 1: surface = .cylinder(point: p(6), axis: p(9), radius: v[12])
            case 2: surface = .cone(apex: p(6), axis: p(9), semiAngle: v[12], referenceRadius: v[13])
            case 3: surface = .sphere(center: p(6), radius: v[12])
            default: surface = .other
            }
            return .surface(surface, area: v[2], centroid: p(3), onFace: p(14))
        case .edge:
            let start = p(3), end = p(6)
            let curve: MeasureCurve
            switch Int(v[1]) {
            case 0:
                curve = .line(start, end)
            case 1:
                let center = p(9), axis = p(12), radius = v[15]
                // Sweep from the chord and the length: L = r·θ.
                let sweep = radius > 1e-12 ? min(v[2] / radius, 2 * .pi) : 0
                curve = .circle(center: center, axis: axis, radius: radius, sweep: sweep)
            default:
                curve = .other
            }
            return .curve(curve, length: v[2], start: start, end: end, mid: p(16))
        }
    }

    /// Measure ▸ exact minimum distance between two pieces already in the
    /// same (world) frame.
    static func minimumDistance(_ a: MeasureKernelPiece, _ b: MeasureKernelPiece) -> MeasureQuery.Span? {
        guard let data = OCCTBridge.minimumDistance(
            between: a.shape.shape, kind: a.kind.rawValue, index: a.index,
            and: b.shape.shape, kind: b.kind.rawValue, index: b.index)
        else { return nil }
        let v: [Double] = data.withUnsafeBytes { Array($0.bindMemory(to: Double.self)) }
        guard v.count == 7, v[0].isFinite else { return nil }
        return MeasureQuery.Span(distance: v[0], a: SIMD3(v[1], v[2], v[3]), b: SIMD3(v[4], v[5], v[6]))
    }

    /// The gap between two solids in the same frame; 0 when they meet or one
    /// is inside the other. Nil when the kernel can't tell.
    static func minimumDistance(_ a: BRepHandle, _ b: BRepHandle) -> Double? {
        minimumDistance(MeasureKernelPiece(shape: a, kind: .body, index: 0),
                        MeasureKernelPiece(shape: b, kind: .body, index: 0))?.distance
    }

    /// Tight bounds of the exact geometry in the body's own frame — no
    /// tessellation chord error, no tolerance padding. Nil for an empty
    /// shape.
    static func bounds(_ handle: BRepHandle) -> (min: SIMD3<Double>, max: SIMD3<Double>)? {
        var lo = [Double](repeating: 0, count: 3)
        var hi = [Double](repeating: 0, count: 3)
        guard OCCTBridge.bounds(of: handle.shape, min: &lo, max: &hi) else { return nil }
        return (SIMD3(lo[0], lo[1], lo[2]), SIMD3(hi[0], hi[1], hi[2]))
    }

    /// The largest fillet radius the edges nearest `points` can actually
    /// take — bisection over real, fully-checked `BRepFilletAPI` builds, so
    /// the drag clamp and the commit agree by construction
    /// (docs/FREECAD_PLAYBOOK.md F3). Costs a handful of fillet builds:
    /// compute once per drag, never per tick. 0 when nothing blendable is
    /// near the points.
    static func maxFilletRadius(_ handle: BRepHandle, at points: [SIMD3<Double>],
                                tolerance: Double) -> Double {
        guard !points.isEmpty else { return 0 }
        return OCCTBridge.maxFilletRadius(for: handle.shape,
                                          atWorldPoints: pack(points),
                                          tolerance: tolerance)
    }

    /// The largest chamfer setback the edges near `points` take (see
    /// `maxFilletRadius`); 0 when unknown.
    static func maxChamferDistance(_ handle: BRepHandle, at points: [SIMD3<Double>],
                                   tolerance: Double) -> Double {
        guard !points.isEmpty else { return 0 }
        return OCCTBridge.maxChamferDistance(for: handle.shape,
                                             atWorldPoints: pack(points),
                                             tolerance: tolerance)
    }

    /// Pick-matching tolerance for a B-rep body — docs/FREECAD_PLAYBOOK.md T1.
    ///
    /// The points the pickers hand the bridge are midpoints of the OCCT
    /// tessellation's own mesh edges/faces, so their distance from the
    /// analytic geometry is bounded by the tessellation deflection — NOT by
    /// the body's size. Scaling tolerance to the AABB diagonal was how a
    /// 100×100×1 mm plate got a millimetre-scale pick ball against a 1 mm
    /// wall: shelling the top also opened the bottom (review S5). The second
    /// term grows the ball only when the shape itself carries fat tolerances
    /// (a healed import), which is the one case geometry legitimately sits
    /// farther from where the mesh says it is.
    static func matchTolerance(for handle: BRepHandle) -> Double {
        max(4 * renderLinearDeflection,
            10 * OCCTBridge.maxTolerance(of: handle.shape))
    }

    static func pack(_ points: [SIMD3<Double>]) -> Data {
        var flat = [Double](); flat.reserveCapacity(points.count * 3)
        for p in points { flat.append(p.x); flat.append(p.y); flat.append(p.z) }
        return flat.withUnsafeBytes { Data($0) }
    }

    // MARK: - STEP interchange (spec §12.1 / §12.2)

    /// Write solids to a STEP AP214 file. Unlike STL/OBJ/3MF (which export
    /// triangles), STEP carries the EXACT B-rep, so analytic surfaces survive
    /// into other CAD. False if any transfer or the write fails.
    @discardableResult
    static func writeSTEP(_ handles: [BRepHandle], to url: URL) -> Bool {
        guard !handles.isEmpty else { return false }
        return OCCTBridge.writeSTEP(handles.map(\.shape), toPath: url.path)
    }

    /// `writeSTEP(_:to:)` with each solid as a named, coloured product
    /// (#133). `names` and `colors` run alongside `handles`; an empty name or
    /// a nil colour leaves that one out.
    @discardableResult
    static func writeSTEP(_ handles: [BRepHandle], names: [String], colors: [SIMD4<Double>?], to url: URL) -> Bool {
        guard !handles.isEmpty else { return false }
        let rows: [[NSNumber]] = handles.indices.map { index in
            guard index < colors.count, let color = colors[index] else { return [] }
            return [color.x, color.y, color.z, color.w].map { NSNumber(value: $0) }
        }
        return OCCTBridge.writeSTEP(handles.map(\.shape), names: names, colors: rows, toPath: url.path)
    }

    /// The same with faces in their own colours: `faceColors[i]` lists the
    /// painted faces of solid i by their kernel face number (the numbering
    /// of `renderMeshFaceChannel`).
    @discardableResult
    static func writeSTEP(_ handles: [BRepHandle], names: [String], colors: [SIMD4<Double>?],
                          faceColors: [[(face: Int, color: SIMD4<Double>)]], to url: URL) -> Bool {
        guard !handles.isEmpty else { return false }
        let rows: [[NSNumber]] = handles.indices.map { index in
            guard index < colors.count, let color = colors[index] else { return [] }
            return [color.x, color.y, color.z, color.w].map { NSNumber(value: $0) }
        }
        let faceRows: [[NSNumber]] = handles.indices.map { index in
            guard index < faceColors.count else { return [] }
            return faceColors[index].flatMap { entry in
                [NSNumber(value: entry.face)] + [entry.color.x, entry.color.y, entry.color.z, entry.color.w].map { NSNumber(value: $0) }
            }
        }
        return OCCTBridge.writeSTEP(handles.map(\.shape), names: names, colors: rows, faceColors: faceRows,
                                    toPath: url.path)
    }

    /// Read every solid from a STEP file; empty when the file is unreadable or
    /// holds no solids, so the caller surfaces a recoverable import error.
    static func readSTEP(from url: URL) -> [BRepHandle] {
        readSTEPWithSummary(from: url).handles
    }

    /// The same read, with what it found: the solids the file declared, the
    /// ones stitched closed from loose faces, the open sheets kept, the loose
    /// faces seen, and the shapes dropped as unhealable — the import notice
    /// is written from these.
    static func readSTEPWithSummary(from url: URL) -> (handles: [BRepHandle], summary: STEPReadSummary) {
        let stats = NSMutableDictionary()
        let handles = OCCTBridge.readSTEP(fromPath: url.path, stats: stats).map(BRepHandle.init)
        func count(_ key: String) -> Int { (stats[key] as? NSNumber)?.intValue ?? 0 }
        return (handles, STEPReadSummary(
            solids: count("solids"), sewnSolids: count("sewnSolids"), openShells: count("openShells"),
            freeFaces: count("freeFaces"), dropped: count("dropped")))
    }

    /// `readSTEPWithSummary` plus what the file says each shape is called
    /// and how it is coloured (#133), one entry per handle.
    static func readSTEPWithParts(from url: URL) -> (handles: [BRepHandle], summary: STEPReadSummary, parts: [STEPPart]) {
        let stats = NSMutableDictionary()
        let found = NSMutableArray()
        let handles = OCCTBridge.readSTEP(fromPath: url.path, stats: stats, parts: found).map(BRepHandle.init)
        func count(_ key: String) -> Int { (stats[key] as? NSNumber)?.intValue ?? 0 }
        var parts: [STEPPart] = []
        for case let entry as OCCTImportedPart in found {
            var part = STEPPart(name: entry.name)
            let c = entry.color.map(\.doubleValue)
            if c.count >= 4 { part.color = SIMD4(c[0], c[1], c[2], c[3]) }
            let rows: [Double] = entry.faces.withUnsafeBytes { raw in
                (0..<raw.count / 8).map { raw.loadUnaligned(fromByteOffset: $0 * 8, as: Double.self) }
            }
            var i = 0
            while i + 10 < rows.count {
                part.faces.append(STEPPart.Face(
                    point: SIMD3(rows[i], rows[i + 1], rows[i + 2]),
                    normal: SIMD3(rows[i + 3], rows[i + 4], rows[i + 5]),
                    color: SIMD4(rows[i + 6], rows[i + 7], rows[i + 8], rows[i + 9]),
                    area: rows[i + 10]))
                i += 11
            }
            parts.append(part)
        }
        if parts.count != handles.count { parts = handles.map { _ in STEPPart() } }
        return (handles, STEPReadSummary(
            solids: count("solids"), sewnSolids: count("sewnSolids"), openShells: count("openShells"),
            freeFaces: count("freeFaces"), dropped: count("dropped")), parts)
    }

    /// Solids in a handle: 0 for a sheet body, whose volume is not a number
    /// worth showing.
    static func solidCount(_ handle: BRepHandle) -> Int {
        OCCTBridge.solidCount(of: handle.shape)
    }

    /// Write analytic solids to an IGES file (B-rep, millimetres).
    static func writeIGES(_ handles: [BRepHandle], to url: URL) -> Bool {
        guard !handles.isEmpty else { return false }
        return OCCTBridge.writeIGES(handles.map(\.shape), toPath: url.path)
    }

    /// Read the solids from an IGES file (surfaces are sewn into solids where
    /// they close); empty when unreadable or there are none.
    static func readIGES(from url: URL) -> [BRepHandle] {
        readIGESWithSummary(from: url).handles
    }

    /// `readIGES(from:)` with the ledger `readSTEPWithSummary(from:)` keeps:
    /// IGES is the format most likely to arrive as loose trimmed surfaces.
    static func readIGESWithSummary(from url: URL) -> (handles: [BRepHandle], summary: STEPReadSummary) {
        let stats = NSMutableDictionary()
        let handles = OCCTBridge.readIGES(fromPath: url.path, stats: stats).map(BRepHandle.init)
        func count(_ key: String) -> Int { (stats[key] as? NSNumber)?.intValue ?? 0 }
        return (handles, STEPReadSummary(
            solids: count("solids"), sewnSolids: count("sewnSolids"), openShells: count("openShells"),
            freeFaces: count("freeFaces"), dropped: count("dropped")))
    }

    /// Serialize a solid so the analytic geometry survives a document reload.
    static func serialize(_ handle: BRepHandle) -> Data? {
        OCCTBridge.serializedShape(handle.shape)
    }

    /// Restore a solid from `serialize(_:)`. Nil on any failure — callers keep
    /// the persisted render mesh, so a bad/incompatible blob degrades to the
    /// pre-B-rep behaviour instead of breaking the document.
    static func deserialize(_ data: Data) -> BRepHandle? {
        OCCTBridge.shape(fromSerialized: data).map(BRepHandle.init)
    }

    /// Deflections for a solid too big to mesh at render quality inside the
    /// mesher's deadline (an imported engine block with many holes: 72k
    /// triangles, ~3 s native and past 5 s in the browser; a long coil) —
    /// coarser, so it arrives rather than being dropped.
    static let coarseAngularDeflection = 0.3
    static var coarseLinearDeflection: Double { max(renderLinearDeflection * 5, 0.5) }

    /// Smooth world-space render mesh for a B-rep solid.
    static func renderMesh(from handle: BRepHandle)
        -> (positions: [SIMD3<Float>], normals: [SIMD3<Float>], indices: [UInt32]) {
        let m = renderMeshData(from: handle)
        return (m.positions, m.normals, m.indices)
    }

    #if DEBUG
    /// Tests: a shorter deadline for the render-quality pass, so a small solid
    /// takes the coarse path a big one would. 0 = the kernel's own.
    nonisolated(unsafe) static var debugRenderDeadline: Double = 0
    #endif

    /// The solid's mesh at render quality or, when that misses the mesher's
    /// deadline, at the coarse deflections. Empty when it meshes at neither.
    private static func tessellate(_ handle: BRepHandle) -> OCCTRenderMesh {
        if !handle.meshesCoarse {
            let fine = fineMesh(handle)
            if fine.vertexCount > 0 { return fine }
        }
        let coarse = OCCTBridge.renderMesh(
            from: handle.shape, angularDeflection: coarseAngularDeflection,
            linearDeflection: coarseLinearDeflection)
        if coarse.vertexCount > 0 { handle.meshesCoarse = true }
        return coarse
    }

    private static func fineMesh(_ handle: BRepHandle) -> OCCTRenderMesh {
        #if DEBUG
        if debugRenderDeadline > 0 {
            return OCCTBridge.renderMesh(
                from: handle.shape, angularDeflection: renderAngularDeflection,
                linearDeflection: renderLinearDeflection, deadlineSeconds: debugRenderDeadline)
        }
        #endif
        return OCCTBridge.renderMesh(
            from: handle.shape, angularDeflection: renderAngularDeflection,
            linearDeflection: renderLinearDeflection)
    }

    static func renderMeshData(from handle: BRepHandle)
        -> (positions: [SIMD3<Float>], normals: [SIMD3<Float>], indices: [UInt32], faceRanges: [FaceMeshRange]) {
        let mesh = tessellate(handle)
        let p = mesh.positions.floatArray()
        let nn = mesh.normals.floatArray()
        let indices = mesh.indices.uint32Array()
        let n = mesh.vertexCount
        var positions = [SIMD3<Float>](); positions.reserveCapacity(n)
        var normals = [SIMD3<Float>](); normals.reserveCapacity(n)
        for v in 0..<n {
            positions.append(SIMD3<Float>(p[3*v], p[3*v+1], p[3*v+2]))
            normals.append(SIMD3<Float>(nn[3*v], nn[3*v+1], nn[3*v+2]))
        }
        let faceRanges: [FaceMeshRange] = mesh.faceRanges.withUnsafeBytes { raw in
            let count = raw.count / MemoryLayout<OCCTFaceMeshRange>.stride
            guard count > 0 else { return [] }
            let bound = raw.bindMemory(to: OCCTFaceMeshRange.self)
            var out = [FaceMeshRange]()
            out.reserveCapacity(count)
            for i in 0..<count {
                let r = bound[i]
                out.append(FaceMeshRange(
                    faceIndex: r.faceIndex,
                    vertexOffset: r.vertexOffset,
                    vertexCount: r.vertexCount,
                    indexOffset: r.indexOffset,
                    indexCount: r.indexCount,
                    contentKey: r.contentKey
                ))
            }
            return out
        }
        return (positions, normals, indices, faceRanges)
    }

    /// Per-triangle OCCT face channel for a B-rep render mesh: entry i is the
    /// 1-based indexed-map face number triangle i tessellates (0 = unknown) —
    /// the same numbering the health report's "Face3" findings use. Step 1 of
    /// docs/TOPO_NAMING_HISTORY_DESIGN.md: element naming attaches kernel
    /// identities to mesh-derived face groups by majority vote over this.
    /// Cheap to call after `renderMesh(from:)` — the triangulation is cached
    /// on the shape, so the mesher does not run twice.
    /// The B-rep's edges as a line list on its render mesh (`RenderMesh.kernelEdgeSegments`)
    /// paired with each segment's 1-based OCCT edge-map index (`RenderMesh.kernelEdgeIDs`).
    /// `remesh` tessellates a mesh-free copy with the render deflections first,
    /// leaving `handle` untouched, so it is safe off the main thread (a document
    /// reopened without a mesh). A solid too big for that is read at the coarse
    /// deflections, like its mesh.
    static func kernelEdgeData(from handle: BRepHandle, remesh: Bool = false)
        -> (segments: [SIMD3<Float>], ids: [UInt32])? {
        if !handle.meshesCoarse, let fine = edgeData(from: handle, coarse: false, remesh: remesh) { return fine }
        return edgeData(from: handle, coarse: true, remesh: remesh)
    }

    private static func edgeData(from handle: BRepHandle, coarse: Bool, remesh: Bool)
        -> (segments: [SIMD3<Float>], ids: [UInt32])? {
        guard let edgeData = OCCTBridge.edgeSegments(
            of: handle.shape,
            angularDeflection: coarse ? coarseAngularDeflection : renderAngularDeflection,
            linearDeflection: coarse ? coarseLinearDeflection : renderLinearDeflection,
            remesh: remesh) else { return nil }
        let f = edgeData.segments.floatArray()
        let ids = edgeData.edgeIndices.uint32Array()
        guard f.count >= 6, f.count % 6 == 0 else { return nil }
        var out = [SIMD3<Float>](); out.reserveCapacity(f.count / 3)
        var i = 0
        while i < f.count { out.append(SIMD3<Float>(f[i], f[i + 1], f[i + 2])); i += 3 }
        guard ids.count * 2 == out.count else { return nil }
        return (out, ids)
    }

    static func kernelEdgeSegments(from handle: BRepHandle, remesh: Bool = false) -> [SIMD3<Float>]? {
        kernelEdgeData(from: handle, remesh: remesh)?.segments
    }

    static func renderMeshFaceChannel(from handle: BRepHandle) -> [UInt32] {
        tessellate(handle).faceIndices.uint32Array()
    }

    /// 5 doubles per entry — `cx, cy, rx, ry, rotation` — parallel to the
    /// loops they describe. A non-positive `rx` means "no conic here, use the
    /// polyline", which is how one flat array carries the absent case too.
    private static func packConics(_ conics: [ConicSpec?]) -> Data {
        var flat = [Double](); flat.reserveCapacity(conics.count * 5)
        for conic in conics {
            flat.append(conic?.center.x ?? 0)
            flat.append(conic?.center.y ?? 0)
            flat.append(conic?.radiusX ?? 0)
            flat.append(conic?.radiusY ?? 0)
            flat.append(conic?.rotation ?? 0)
        }
        return flat.withUnsafeBytes { Data($0) }
    }

    /// Segment records for `SegWire`, which walks them by KIND. A line or arc
    /// is 7 doubles — `kind (0 line / 1 arc), x1, y1, x2, y2, midX, midY` —
    /// and a spline is `kind (2 open / 3 closed), count, then count x,y
    /// control points` (docs/SPLINE_PROFILE_DESIGN.md) — or, with an exact
    /// curve from its design, `kind (4 open / 5 closed), spans, the spans'
    /// knot intervals (negated where a span starts at a corner), then
    /// 3·spans + 1 x,y Bézier poles` — so lines and arcs are
    /// byte-for-byte what they always were. Empty in, empty out: an all-
    /// straight loop has nothing to say here that its polyline does not
    /// already say exactly.
    private static func packSegments(_ segments: [Profile.Segment]) -> Data {
        guard !segments.isEmpty else { return Data() }
        var flat = [Double](); flat.reserveCapacity(segments.count * 7)
        for s in segments {
            if let exact = s.exact {
                // `kind (4 open / 5 closed), spans, spans knot intervals,
                // then 3·spans + 1 x,y Bézier poles` — the exact curve.
                flat.append(exact.closed ? 5 : 4)
                flat.append(Double(exact.intervals.count))
                // A span that starts at a corner carries its interval
                // negated: the kernel cuts exactly at those joints.
                let corners = Set(exact.cornerJoints)
                flat.append(contentsOf: exact.intervals.enumerated().map { corners.contains($0) ? -$1 : $1 })
                for p in exact.poles { flat.append(p.x); flat.append(p.y) }
                continue
            }
            if let points = s.controlPoints {
                flat.append(s.closed ? 3 : 2)
                flat.append(Double(points.count))
                for p in points { flat.append(p.x); flat.append(p.y) }
                continue
            }
            flat.append(s.mid == nil ? 0 : 1)
            flat.append(s.start.x); flat.append(s.start.y)
            flat.append(s.end.x); flat.append(s.end.y)
            flat.append(s.mid?.x ?? 0); flat.append(s.mid?.y ?? 0)
        }
        return flat.withUnsafeBytes { Data($0) }
    }

    private static func packLoop(_ pts: [SIMD2<Double>]) -> Data {
        var flat = [Double](); flat.reserveCapacity(pts.count * 2)
        for p in pts { flat.append(p.x); flat.append(p.y) }
        return flat.withUnsafeBytes { Data($0) }
    }

    /// Tessellate a box; returns (triangleCount, exact volume).
    static func meshBox(size: Double) -> (triangles: Int, volume: Double) {
        let r = OCCTBridge.meshBox(withSize: size)
        return (r.triangleCount, r.volume)
    }

    /// Face-type histogram of an extruded circle. A true cylinder is
    /// (planar: 2 caps, cylindrical: 1 wall, other: 0) — the analytic-surface
    /// guarantee the Euclid mesh path can't give.
    static func extrudedCircleFaceCounts(radius: Double, height: Double)
        -> (planar: Int, cylindrical: Int, other: Int) {
        let c = OCCTBridge.extrudeCircleFaceCounts(withRadius: radius, height: height)
        return (c.planar, c.cylindrical, c.other)
    }

#if DEBUG
    static func debugSetOffsetPreferLocalIntersection(_ enabled: Bool) {
        OCCTBridge.debugSetOffsetPreferLocalIntersection(enabled)
    }

    static func debugSetSkipPreviewValidation(_ enabled: Bool) {
        OCCTBridge.debugSetSkipPreviewValidation(enabled)
    }

    static var debugValidationCallCount: Int {
        OCCTBridge.debugValidationCallCount
    }

    static func debugResetValidationCallCount() {
        OCCTBridge.debugResetValidationCallCount()
    }

    static var debugDragCacheStats: (boundsBuilds: Int, volumeBuilds: Int, edgeFacesBuilds: Int, dragPlanBuilds: Int) {
        let stats = OCCTBridge.debugDragCacheStats()
        return (
            boundsBuilds: stats["boundsBuilds"]?.intValue ?? 0,
            volumeBuilds: stats["volumeBuilds"]?.intValue ?? 0,
            edgeFacesBuilds: stats["edgeFacesBuilds"]?.intValue ?? 0,
            dragPlanBuilds: stats["dragPlanBuilds"]?.intValue ?? 0
        )
    }

    static func debugResetDragCacheStats() {
        OCCTBridge.debugResetDragCacheStats()
    }
#endif
}

nonisolated extension Body {
    /// Adopt an OCCT solid as this body's SOURCE OF TRUTH.
    ///
    /// Both the render mesh and any on-demand CSG (`euclid`) mesh are derived
    /// from the same OCCT tessellation, so what you see and what booleans/blends
    /// actually cut can never disagree. Ops not yet ported to OCCT keep working —
    /// they just operate on the accurate tessellation of the analytic solid
    /// instead of a coarse 48-gon. Returns false (leaving the body untouched) if
    /// the solid fails to tessellate, so callers fall back to the Euclid path.
    ///
    /// `keepingFaceRegions` (Imprint Edge, spec §4.17) also records which
    /// kernel face each triangle belongs to, so picking honours faces the
    /// solid's geometry alone cannot show — coplanar pieces of a split face.
    /// By default (`buildingEuclid: false`), `adoptBRep` leaves `euclid = nil`
    /// and `euclidMesh()` rebuilds it lazily on demand when a mesh-only op
    /// needs it; passing `buildingEuclid: true` opts into eager construction.
    @discardableResult
    mutating func adoptBRep(_ handle: BRepHandle, keepingFaceRegions: Bool = false,
                            buildingEuclid: Bool = false) -> Bool {
        let m = OCCTKernel.renderMeshData(from: handle)
        guard !m.positions.isEmpty, !m.indices.isEmpty else { return false }
        var mesh = RenderMesh(positions: m.positions, normals: m.normals, indices: m.indices)
        if !m.faceRanges.isEmpty { mesh.faceRanges = m.faceRanges }
        if keepingFaceRegions {
            let regions = OCCTKernel.renderMeshFaceChannel(from: handle)
            if regions.count == mesh.triangleCount { mesh.faceRegions = regions }
        }
        let edgeData = RenderMesh.matchingKernelEdgeData(
            OCCTKernel.kernelEdgeData(from: handle), on: mesh)
        mesh.kernelEdgeSegments = edgeData?.segments
        mesh.kernelEdgeIDs = edgeData?.ids
        brep = handle
        render = mesh
        edges = FeatureEdgeExtractor.edges(from: mesh)
        euclid = buildingEuclid ? EuclidBridge.euclidMesh(from: mesh) : nil
        return true
    }
}

private nonisolated extension Data {
    /// Reinterpret the packed bytes as tightly-packed `Float`s.
    func floatArray() -> [Float] {
        withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }
    /// Reinterpret the packed bytes as tightly-packed `UInt32`s.
    func uint32Array() -> [UInt32] {
        withUnsafeBytes { Array($0.bindMemory(to: UInt32.self)) }
    }
    /// Reinterpret the packed bytes as tightly-packed `Int32`s.
    func int32Array() -> [Int32] {
        withUnsafeBytes { Array($0.bindMemory(to: Int32.self)) }
    }
}
