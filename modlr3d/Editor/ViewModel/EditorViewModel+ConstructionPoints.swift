//
//  EditorViewModel+ConstructionPoints.swift
//  modlr3d
//
//  The points of Construct ▸ Plane's and Construct ▸ Axis's picks: where a
//  tap or drag puts one (snapping to corners, middles and centres of the
//  face, edge or curve under it), what lights up there, dragging a picked
//  point, and the dots they are drawn with. The open tool says what its
//  points may take through `ConstructionPointRules` and the accessors at
//  the top.
//

import Foundation
import simd

/// The face a construction point can slide on, and where on it the point snaps.
nonisolated struct ConstructionPointHost: Equatable {
    var bodyID: BodyID
    var meshRevision: UInt64
    var triangles: Set<Int>
    /// The face's corners, edge middles, circle centres and own centre.
    var hints: [SIMD3<Double>]

    func contains(_ hit: PickHit, revision: UInt64) -> Bool {
        hit.bodyID == bodyID && revision == meshRevision && triangles.contains(hit.triangleIndex)
    }
}

/// What a construction point can snap to, lit up with its snap points:
/// tapped away from any of them, or under a point being dragged.
nonisolated enum ConstructionHint: Equatable {
    case face(ConstructionPointHost)
    /// An edge or a sketch curve.
    case line(points: [SIMD3<Double>], source: ConstructionSource, snaps: [SIMD3<Double>])

    var snaps: [SIMD3<Double>] {
        switch self {
        case .face(let host): return host.hints
        case .line(_, _, let snaps): return snaps
        }
    }
}

/// Dragging one of the open tool's points.
nonisolated struct ConstructionPointDrag {
    /// Which of the picks.
    var index: Int
    /// Where the point goes back to when it is let go off the model.
    var startPosition: SIMD3<Double>
    var startSource: ConstructionSource
    var startHost: ConstructionPointHost?
    /// The finger's place while the point can't go there; nil where it can.
    var offModel: SIMD3<Double>?
}

/// What the open tool's points may take.
struct ConstructionPointRules {
    /// Any spot on a surface, not only its snap points.
    var freeOnSurface: Bool
    /// Also any place on a straight edge.
    var onStraightEdges: Bool
    /// The kind the tool asks for next; nil when it has all it needs.
    var nextSlot: ConstructionPickKind?
    /// The picked face, if any: an origin plane there can be tapped on.
    var pickedFace: ConstructionSource?
    /// Whether a point is picked yet.
    var pointPicked: Bool
}

struct ConstructionPointHit {
    var point: SIMD3<Double>
    var snapped: Bool
    var host: ConstructionPointHost?
}

extension EditorViewModel {

    // MARK: The open tool

    /// The open tool's rules; nil where its points don't work this way
    /// (or no tool is open).
    var constructionPointRules: ConstructionPointRules? {
        switch mode {
        case .pickingPlaneReferences:
            let face = planePickIndex(.face).map { planePickSources[$0] }
            let point = planePickIndex(.point) != nil
            switch planeConstruction {
            case .parallelToFaceAtPoint:
                return ConstructionPointRules(freeOnSurface: true, onStraightEdges: false,
                                              nextSlot: planeNextSlot, pickedFace: face, pointPicked: point)
            case .threePoints:
                return ConstructionPointRules(freeOnSurface: false, onStraightEdges: false,
                                              nextSlot: planeNextSlot, pickedFace: face, pointPicked: point)
            case .perpendicularToEdgeAtPoint:
                return ConstructionPointRules(freeOnSurface: false, onStraightEdges: true,
                                              nextSlot: planeNextSlot, pickedFace: face, pointPicked: point)
            default:
                return nil
            }
        case .pickingAxisReferences:
            let face = axisPickIndex(.face).map { axisPickSources[$0] }
            let point = axisPickIndex(.point) != nil
            switch axisConstruction {
            case .twoPoints:
                return ConstructionPointRules(freeOnSurface: false, onStraightEdges: false,
                                              nextSlot: axisNextSlot, pickedFace: face, pointPicked: point)
            case .perpendicularToFaceAtPoint:
                return ConstructionPointRules(freeOnSurface: true, onStraightEdges: false,
                                              nextSlot: axisNextSlot, pickedFace: face, pointPicked: point)
            default:
                return nil
            }
        default:
            return nil
        }
    }

    /// The points that can be dragged, by their place among the picks.
    var constructionPointHandles: [(index: Int, position: SIMD3<Double>)] {
        switch mode {
        case .pickingPlaneReferences: return planeDraggablePoints
        case .pickingAxisReferences: return axisDraggablePoints
        default: return []
        }
    }

    /// The open tool's pick at `index`, as a point.
    func constructionPoint(_ index: Int) -> (position: SIMD3<Double>, source: ConstructionSource)? {
        switch mode {
        case .pickingPlaneReferences:
            guard planePicks.indices.contains(index) else { return nil }
            switch planePicks[index] {
            case .point(let p), .curve(_, let p): return (p, planePickSources[index])
            default: return nil
            }
        case .pickingAxisReferences:
            guard axisPicks.indices.contains(index), case let .point(p) = axisPicks[index] else { return nil }
            return (p, axisPickSources[index])
        default:
            return nil
        }
    }

    func setConstructionPoint(_ index: Int, _ position: SIMD3<Double>, _ source: ConstructionSource) {
        switch mode {
        case .pickingPlaneReferences:
            guard planePicks.indices.contains(index) else { return }
            planePicks[index] = .point(position)
            planePickSources[index] = source
        case .pickingAxisReferences:
            guard axisPicks.indices.contains(index) else { return }
            axisPicks[index] = .point(position)
            axisPickSources[index] = source
        default:
            break
        }
    }

    func recomputeConstructionPreview() {
        switch mode {
        case .pickingPlaneReferences: recomputePlanePreview()
        case .pickingAxisReferences: recomputeAxisPreview()
        default: break
        }
    }

    /// Lets go of the hosts, the lit-up hint and any drag: nothing carries
    /// from one tool, or one set of picks, to the next.
    func resetConstructionPoints() {
        constructionFaceHost = nil
        constructionPointHost = nil
        constructionHint = nil
        constructionPointDrag = nil
    }

    /// Brings the snap faces in step with the picks, for a tool whose point
    /// takes any spot.
    func refreshConstructionHosts() {
        guard let rules = constructionPointRules, rules.freeOnSurface else { return }
        if !rules.pointPicked { constructionPointHost = nil }
        guard case let .bodyFace(id, triangles, revision)? = rules.pickedFace,
              let seed = triangles.first, let body = session.document.body(with: id),
              body.meshRevision == revision else {
            constructionFaceHost = nil
            return
        }
        if let known = constructionFaceHost, known.bodyID == id, known.meshRevision == revision,
           known.triangles.contains(seed) { return }
        constructionFaceHost = constructionHost(body: body, triangle: seed)
    }

    // MARK: Where a point goes

    /// A face with more snap points than this shows and uses none: a dense
    /// mesh's facet corners are not places anyone means.
    nonisolated static let maximumConstructionHints = 64

    /// Reach of a snap point, in screen points: a tap lands less surely
    /// than a drag, which shows where it is.
    nonisolated static let constructionTapSnapReach = 20.0
    nonisolated static let constructionDragSnapReach = 14.0

    /// Where on the model `ray` puts the point: the nearest snap point in
    /// reach on the face under it (or a sketch point), else the spot itself.
    /// Nil off every surface and point.
    func constructionPointHit(ray: Ray, reachPoints: Double) -> ConstructionPointHit? {
        let scene = self.scene
        let bodyHit = HitTester.pickBody(ray: ray, in: scene)
        // Construction planes, and the origin plane picked as the reference.
        var tiles = constructionPlaneTiles
        if case let .originPlane(normal)? = constructionPointRules?.pickedFace {
            tiles += worldPlaneTiles.filter { abs(simd_dot(simd_normalize($0.plane.normal), normal)) > 0.999 }
        }
        let tileHit = PlanePicking.pick(ray: ray, tiles: tiles)
            .flatMap { tile in bodyHit.map { tile.distance > $0.distance + 1e-3 } ?? false ? nil : tile }

        let reach = reachPoints * worldPerPoint
        let surface = tileHit.map { Double($0.distance) } ?? bodyHit.map { Double($0.distance) }
        let origin = SIMD3<Double>(ray.origin), direction = simd_normalize(SIMD3<Double>(ray.direction))
        var best: (point: SIMD3<Double>, distance: Double)?
        func consider(_ p: SIMD3<Double>) {
            let t = simd_dot(p - origin, direction)
            guard t > 0, surface.map({ t <= $0 + reach }) ?? true else { return }
            let d = simd_length(p - origin - direction * t)
            if d <= reach, best == nil || d < best!.distance { best = (p, d) }
        }
        let host = tileHit == nil ? bodyHit.flatMap(constructionHost(under:)) : nil
        if let host {
            host.hints.forEach(consider)
        } else if surface == nil {
            // Just beside a corner on the outline.
            for body in session.document.bodies where !body.isHidden {
                notablePoints(of: body).forEach(consider)
            }
        }
        for sketch in session.document.sketches where !sketch.isHidden {
            for local in SnapEngine.snapPoints(of: sketch) { consider(sketch.plane.toWorld(local)) }
        }
        if let best { return ConstructionPointHit(point: best.point, snapped: true, host: host) }
        return surface.map { ConstructionPointHit(point: origin + direction * $0, snapped: false, host: host) }
    }

    /// The face under a hit. A drag asks on every move, so one already known
    /// is reused rather than walked again.
    private func constructionHost(under hit: PickHit) -> ConstructionPointHost? {
        guard let body = session.document.body(with: hit.bodyID) else { return nil }
        var hinted: ConstructionPointHost?
        if case .face(let host)? = constructionHint { hinted = host }
        for known in [constructionPointHost, constructionFaceHost, hinted] {
            if let known, known.contains(hit, revision: body.meshRevision) { return known }
        }
        return constructionHost(body: body, triangle: hit.triangleIndex)
    }

    func constructionHost(body: Body, triangle: Int) -> ConstructionPointHost {
        var triangles = [triangle]
        var flat: PlaneOffsetReference?
        if Self.worldFacePlane(of: body, triangleIndex: triangle) != nil,
           let face = FaceTopology.planarFace(in: body.render, seedTriangle: triangle) {
            flat = Self.bodyFaceReference(context: faceContext(body: body, face: face), body: body)
            triangles = face.triangles
        } else if let region = FaceTopology.smoothRegion(in: body.render, seedTriangle: triangle) {
            triangles = region.triangles
        }
        var low = SIMD3<Double>(repeating: .infinity), high = -low
        for corner in Self.worldTriangles(of: body, triangles: triangles) {
            low = simd_min(low, SIMD3<Double>(corner))
            high = simd_max(high, SIMD3<Double>(corner))
        }
        // The kernel's points are exact, the mesh's corners single precision.
        let slack = 1e-3 + simd_length(high - low) * 1e-5
        var hints = notablePoints(of: body).filter { p in
            guard simd_reduce_min(p - low) >= -slack, simd_reduce_min(high - p) >= -slack else { return false }
            return flat.map { abs(simd_dot(p - $0.origin, $0.normal)) <= slack } ?? true
        }
        if let centre = flat?.origin, !hints.contains(where: { simd_length($0 - centre) <= slack }) {
            hints.append(centre)
        }
        if hints.count > Self.maximumConstructionHints { hints = [] }
        return ConstructionPointHost(bodyID: body.id, meshRevision: body.meshRevision,
                                     triangles: Set(triangles), hints: hints)
    }

    func isCurrent(_ host: ConstructionPointHost) -> Bool {
        guard let body = session.document.body(with: host.bodyID) else { return false }
        return !body.isHidden && body.meshRevision == host.meshRevision
    }

    /// Where `ray` puts a point that takes only snap points, and what to
    /// light up there. A face that shows snap points takes only those, so a
    /// construction never rests on a spot that only looks right; a tool whose
    /// points go on straight edges also takes any place on one in view,
    /// within `edgeReach` (world units; as far as a snap point if nil).
    func constructionSpot(ray: Ray, reachPoints: Double, edgeReach: Double? = nil)
        -> (hit: ConstructionPointHit?, hint: ConstructionHint?) {
        let hit = constructionPointHit(ray: ray, reachPoints: reachPoints)
        let face = hit?.host.map { ConstructionHint.face($0) }
        if let hit, hit.snapped { return (hit, face) }
        let reach = reachPoints * worldPerPoint
        if constructionPointRules?.onStraightEdges == true,
           let line = constructionLineHit(.edge, ray: ray, tolerance: edgeReach ?? reach, includeWorldAxes: true,
                                          hidden: .allHidden),
           case let .edge(start, end, at) = line.pick {
            let spot = snappedConstructionSpot(at, along: [start, end], of: line.source, reachPoints: reachPoints)
            return (ConstructionPointHit(point: spot.point, snapped: spot.snapped, host: hit?.host),
                    lineHint([start, end], line.source))
        }
        // Beside the model or on a sketch curve: that line's own points.
        if hit?.host == nil,
           let line = constructionLineHit(.curve, ray: ray, tolerance: reach, includeWorldAxes: false,
                                          hidden: .allHidden),
           case let .curve(points, _) = line.pick {
            return (nil, lineHint(points, line.source))
        }
        if let hit, hit.host?.hints.isEmpty ?? true { return (hit, nil) }
        return (nil, face)
    }

    private func lineHint(_ points: [SIMD3<Double>], _ source: ConstructionSource) -> ConstructionHint {
        .line(points: points, source: source, snaps: Self.constructionSnaps(along: points, source))
    }

    /// The snap points of a picked line or curve.
    static func constructionSnaps(along points: [SIMD3<Double>], _ source: ConstructionSource) -> [SIMD3<Double>] {
        // A world axis has no ends, only the origin.
        if case .worldAxis = source { return [.zero] }
        return ConstructionPlaneKit.snapPoints(along: points)
    }

    /// `spot`, or the snap point of its curve within reach. On a curve small
    /// on screen the reach shrinks, so the places between stay reachable.
    func snappedConstructionSpot(_ spot: SIMD3<Double>, along points: [SIMD3<Double>],
                                 of source: ConstructionSource, reachPoints: Double)
        -> (point: SIMD3<Double>, snapped: Bool) {
        let snaps = Self.constructionSnaps(along: points, source)
        let spacing = ConstructionPlaneKit.length(points) / Double(max(snaps.count, 2))
        let reach = min(reachPoints * worldPerPoint, spacing * 0.15)
        guard let near = snaps.min(by: { simd_length($0 - spot) < simd_length($1 - spot) }),
              simd_length(near - spot) <= reach else { return (spot, false) }
        return (near, true)
    }

    /// The spot a tap means; nil when it only lit something up, or missed.
    func tappedConstructionSpot(ray: Ray) -> ConstructionPointHit? {
        // Edges reach no further here than where a tap picks them, or the
        // point would land on an edge the tap didn't take.
        let (hit, hint) = constructionSpot(ray: ray, reachPoints: Self.constructionTapSnapReach,
                                           edgeReach: constructionPickTolerance)
        if let hit { return hit }
        constructionHint = hint
        guard hint == nil else { return nil }
        let nextSlot = constructionPointRules?.nextSlot
        // Asked for a point, the ground grid will do.
        if nextSlot == .point, let onGrid = translateSnapPoint(to: ray) {
            return ConstructionPointHit(point: onGrid, snapped: false, host: nil)
        }
        // With none asked for, a point already on the grid can still be tapped.
        if nextSlot == nil, let picked = pickedConstructionPoint(under: ray) {
            return ConstructionPointHit(point: picked, snapped: false, host: nil)
        }
        showNotice(nextSlot == .edge ? ConstructionPickKind.edge.prompt
                                     : L("Tap a corner, the middle of an edge, or a sketch point"))
        return nil
    }

    /// The picked point nearest `ray`, within a tap's reach.
    func pickedConstructionPoint(under ray: Ray) -> SIMD3<Double>? {
        let origin = SIMD3<Double>(ray.origin), direction = simd_normalize(SIMD3<Double>(ray.direction))
        func distance(_ p: SIMD3<Double>) -> Double {
            simd_length(p - origin - direction * simd_dot(p - origin, direction))
        }
        return constructionPointHandles.map(\.position).min { distance($0) < distance($1) }
            .flatMap { distance($0) <= constructionPickTolerance ? $0 : nil }
    }

    // MARK: Dragging a point

    func beginConstructionPointDrag(index: Int? = nil) -> Bool {
        guard let handle = constructionPointHandles.first(where: { index == nil || $0.index == index }),
              let start = constructionPoint(handle.index) else { return false }
        constructionHint = nil
        constructionPointDrag = ConstructionPointDrag(index: handle.index, startPosition: start.position,
                                                      startSource: start.source, startHost: constructionPointHost)
        return true
    }

    /// The point follows the finger over the model. Where it can't go, the
    /// construction waits where it last was and the dot turns red.
    func updateConstructionPointDrag(ray: Ray) {
        guard var drag = constructionPointDrag,
              let current = constructionPointHandles.first(where: { $0.index == drag.index })?.position else { return }
        // On Curve at Point's point slides along its curve instead.
        guard let rules = constructionPointRules else { return slidePlaneCurvePoint(ray: ray) }
        var hit: ConstructionPointHit?
        /// On a surface, but not at a place on it the point can go.
        var refused: SIMD3<Double>?
        if rules.freeOnSurface {
            hit = constructionPointHit(ray: ray, reachPoints: Self.constructionDragSnapReach)
        } else {
            (hit, constructionHint) = constructionSpot(ray: ray, reachPoints: Self.constructionDragSnapReach)
            if hit == nil, case .face? = constructionHint {
                refused = HitTester.pickBody(ray: ray, in: scene).map { SIMD3<Double>($0.worldPoint) }
            }
        }
        if let hit {
            drag.offModel = nil
            constructionPointDrag = drag
            setConstructionPoint(drag.index, hit.point, .point(hit.point, snapped: hit.snapped))
            constructionPointHost = hit.host
            recomputeConstructionPreview()
        } else {
            let depth = simd_dot(current - SIMD3<Double>(ray.origin), SIMD3<Double>(ray.direction))
            drag.offModel = refused ?? SIMD3<Double>(ray.origin) + SIMD3<Double>(ray.direction) * depth
            constructionPointDrag = drag
        }
    }

    /// Let go where it can't be: back to where the drag began.
    func endConstructionPointDrag() {
        guard let drag = constructionPointDrag else { return }
        constructionPointDrag = nil
        constructionHint = nil
        guard drag.offModel != nil, constructionPoint(drag.index) != nil else { return }
        setConstructionPoint(drag.index, drag.startPosition, drag.startSource)
        constructionPointHost = drag.startHost
        recomputeConstructionPreview()
    }

    // MARK: Drawing

    private func isCurrent(_ hint: ConstructionHint) -> Bool {
        switch hint {
        case .face(let host):
            return isCurrent(host)
        case let .line(_, .bodyEdge(id, _, revision), _):
            return session.document.body(with: id).map { !$0.isHidden && $0.meshRevision == revision } ?? false
        case let .line(_, .sketchEntity(id, _, _), _):
            return session.document.sketches.contains { $0.id == id && !$0.isHidden }
        case let .line(_, .constructionAxis(id), _):
            return session.document.axes.contains { $0.id == id && !$0.isHidden }
        case .line:
            return true
        }
    }

    /// The snap points of what is lit up, while it is still there.
    var constructionHintSnaps: [SIMD3<Double>] {
        guard let hint = constructionHint, isCurrent(hint) else { return [] }
        return hint.snaps
    }

    /// The face, edge or curve whose snap points are shown, in their violet.
    func appendConstructionHint(into scene: inout ViewportScene) {
        switch mode {
        case .pickingPlaneReferences, .pickingAxisReferences: break
        default: return
        }
        guard let hint = constructionHint, isCurrent(hint) else { return }
        switch hint {
        case .face(let host):
            guard let body = session.document.body(with: host.bodyID) else { return }
            appendFaceHintFill(body: body, triangles: host.triangles, into: &scene)
        case .line(let points, _, _):
            let segments = zip(points, points.dropFirst()).flatMap { [SIMD3<Float>($0), SIMD3<Float>($1)] }
            scene.sketchLines.append(SketchLineBatch(segments: segments, color: SIMD4(0.545, 0.361, 0.965, 1)))
        }
    }

    func appendFaceHintFill(body: Body, triangles: Set<Int>, into scene: inout ViewportScene) {
        let worldTriangles = Self.worldTriangles(of: body, triangles: Array(triangles))
        guard !worldTriangles.isEmpty else { return }
        scene.profileFills.append(SketchFillBatch(
            triangles: worldTriangles,
            color: Self.constructionHintFill))
    }

    /// The face under a point that takes any spot, tinted when it is not
    /// the picked face.
    func appendConstructionPointHostTint(into scene: inout ViewportScene) {
        guard constructionPointRules?.freeOnSurface == true,
              let host = constructionPointHost, isCurrent(host), host != constructionFaceHost,
              let body = session.document.body(with: host.bodyID) else { return }
        scene.profileFills.append(SketchFillBatch(
            triangles: Self.worldTriangles(of: body, triangles: Array(host.triangles)),
            color: Self.constructionHintFill))
    }

    private static let constructionHintFill = SIMD4<Float>(0.545, 0.361, 0.965, 0.32)

    /// The snap points of the picked face and of the face under the point.
    var constructionHostHints: [SIMD3<Double>] {
        var hints: [SIMD3<Double>] = []
        if let host = constructionFaceHost, isCurrent(host) { hints += host.hints }
        if let host = constructionPointHost, isCurrent(host), host != constructionFaceHost { hints += host.hints }
        return hints
    }

    /// The draggable points over `hints`: blue while dragged, red where it
    /// can't go. With none to drag, `fallback`'s points show plainly.
    func constructionPointMarkers(hints: [SIMD3<Double>], fallback: [SIMD3<Double>]) -> [PointMarker] {
        var handles = constructionPointHandles.map { handle -> PointMarker in
            guard let drag = constructionPointDrag, drag.index == handle.index else {
                return PointMarker(position: handle.position, onTop: true)
            }
            return PointMarker(position: drag.offModel ?? handle.position,
                               style: drag.offModel == nil ? .active : .invalid, onTop: true)
        }
        // A point picked before its face can't be dragged yet, but shows.
        if handles.isEmpty { handles = fallback.map { PointMarker(position: $0) } }
        return Self.hintMarkers(hints, clearOf: handles.map(\.position)) + handles
    }

    /// Snap points as dots, without the ones a picked point sits on.
    static func hintMarkers(_ hints: [SIMD3<Double>], clearOf picked: [SIMD3<Double>],
                            showsThrough: Bool = false) -> [PointMarker] {
        hints.filter { hint in !picked.contains { simd_length($0 - hint) < 1e-6 } }
            .map { PointMarker(position: $0, style: .hint, showsThrough: showsThrough) }
    }
}
