//
//  EditorViewModel+PlaneHandles.swift
//  modlr3d
//
//  Construct ▸ Plane's hands-on tools. Parallel to Face at Point: one tap
//  on a face picks the face and the point, and the point is then dragged (or
//  tapped) anywhere on the model, snapping to corners, middles and centres,
//  while the plane stays parallel. Through Edge at Angle: one tap on an edge
//  picks the edge and a face beside it to measure from, and a ring about the
//  edge turns the plane. On Curve at Point: the point slides along the curve,
//  and onto others. Perpendicular to Edge at Point: one tap on an edge picks
//  the edge and the point, which is then dragged to any snap point or
//  straight edge. Through 3 Points: each point snaps, and can be dragged to
//  another snap point. Slots of different kinds fill in either order, and
//  taking one pick back leaves the other.
//
//  Also the dots every point pick is drawn with (`PointMarker`).
//

import Foundation
import simd

/// The face a plane's point can slide on, and where on it the point snaps.
nonisolated struct PlanePointHost: Equatable {
    var bodyID: BodyID
    var meshRevision: UInt64
    var triangles: Set<Int>
    /// The face's corners, edge middles, circle centres and own centre.
    var hints: [SIMD3<Double>]

    func contains(_ hit: PickHit, revision: UInt64) -> Bool {
        hit.bodyID == bodyID && revision == meshRevision && triangles.contains(hit.triangleIndex)
    }
}

/// What a plane's points can snap to, lit up with its snap points: tapped
/// away from any of them, or under a point being dragged.
nonisolated enum PlaneHint: Equatable {
    case face(PlanePointHost)
    /// An edge or a sketch curve.
    case line(points: [SIMD3<Double>], source: ConstructionSource, snaps: [SIMD3<Double>])

    var snaps: [SIMD3<Double>] {
        switch self {
        case .face(let host): return host.hints
        case .line(_, _, let snaps): return snaps
        }
    }
}

/// Dragging one of a plane's points.
nonisolated struct PlanePointDrag {
    /// Which of the picks.
    var index: Int
    /// Where the point goes back to when it is let go off the model.
    var startPick: ConstructionPick
    var startSource: ConstructionSource
    var startHost: PlanePointHost?
    /// The finger's place while the point can't go there; nil where it can.
    var offModel: SIMD3<Double>?
}

extension EditorViewModel {

    /// A face with more snap points than this shows and uses none: a dense
    /// mesh's facet corners are not places anyone means.
    nonisolated static let maximumPlaneHints = 64

    /// Reach of a snap point, in screen points: a tap lands less surely
    /// than a drag, which shows where it is.
    nonisolated static let planeTapSnapReach = 20.0
    nonisolated static let planeDragSnapReach = 14.0

    func resetPlaneHandles() {
        planeFaceIsAutomatic = false
        planeReferenceHost = nil
        planePointHost = nil
        planeHint = nil
        planePointDrag = nil
        planeAngleDrag = nil
        editingPlaneAngle = false
    }

    /// The index of the picked reference of `kind`.
    func planePickIndex(_ kind: ConstructionPickKind) -> Int? {
        planePicks.firstIndex { $0.kind == kind }
    }

    /// Puts `pick` in the slot of its kind, replacing what was there and
    /// keeping slot order.
    private func setPlanePick(_ pick: ConstructionPick, _ source: ConstructionSource) {
        if let index = planePickIndex(pick.kind) {
            planePicks[index] = pick
            planePickSources[index] = source
        } else {
            let slots = planeConstruction.slots
            let slot = slots.firstIndex(of: pick.kind) ?? slots.count
            let at = planePicks.firstIndex { (slots.firstIndex(of: $0.kind) ?? slots.count) > slot } ?? planePicks.count
            planePicks.insert(pick, at: at)
            planePickSources.insert(source, at: at)
        }
    }

    /// Fills in what the tool's first tap would have when a selection
    /// seeded it: the point at the face's middle, or the face beside the edge.
    func completePlaneSeed() {
        switch planeConstruction {
        case .parallelToFaceAtPoint:
            guard case let .face(origin, _)? = planePicks.first else { return }
            setPlanePick(.point(origin), .point(origin, snapped: true))
            refreshPlaneHosts()
            planePointHost = planeReferenceHost
        case .perpendicularToEdgeAtPoint:
            guard case let .edge(start, end, _)? = planePicks.first else { return }
            let middle = (start + end) / 2
            setPlanePick(.point(middle), .point(middle, snapped: true))
        case .throughEdgeAtAngle:
            guard planePickIndex(.edge) != nil, planePickIndex(.face) == nil else { return }
            pickFaceBesidePlaneEdge(ray: nil)
        default:
            break
        }
    }

    // MARK: The picks as option rows

    struct PlaneSlotRow: Identifiable, Equatable {
        /// The slot's place in the construction.
        var id: Int
        var title: String
        /// What the chip says once picked.
        var picked: String
        /// The pick in this slot; nil while it is empty.
        var pickIndex: Int?
    }

    /// One row per thing the construction needs, numbered where it needs
    /// several of a kind.
    var planeSlotRows: [PlaneSlotRow] {
        let slots = planeConstruction.slots
        return slots.enumerated().map { id, kind in
            let earlier = slots[..<id].count { $0 == kind }
            let ofKind = planePicks.indices.filter { planePicks[$0].kind == kind }
            let title = slots.count { $0 == kind } > 1 ? L("\(kind.name) \(earlier + 1)") : kind.name
            return PlaneSlotRow(id: id, title: title, picked: kind.pickedText,
                                pickIndex: earlier < ofKind.count ? ofKind[earlier] : nil)
        }
    }

    // MARK: Parallel to Face at Point

    func handleParallelPlaneTap(ray: Ray) {
        guard planePickIndex(.face) != nil else {
            // The face; and the plane goes where it was tapped, unless a
            // point is already picked.
            guard let hit = faceReferenceHit(ray: ray) else {
                showNotice(ConstructionPickKind.face.prompt)
                return
            }
            setPlanePick(hit.reference.pick, hit.reference.constructionSource)
            refreshPlaneHosts()
            if planePickIndex(.point) == nil {
                setPlanePick(.point(hit.tapped), .point(hit.tapped))
                planePointHost = planeReferenceHost
            }
            recomputePlanePreview()
            return
        }
        if let hit = planePointHit(ray: ray, reachPoints: Self.planeTapSnapReach) {
            movePlanePoint(to: hit)
        } else if planePickIndex(.point) == nil, let onGrid = translateSnapPoint(to: ray) {
            // Asked for a point, the ground grid will do; a stray tap on
            // the canvas never moves one already placed.
            movePlanePoint(to: PlanePointHit(point: onGrid, snapped: false, host: nil))
        } else {
            showNotice(L("Tap a corner, a sketch point, or a surface"))
            return
        }
        recomputePlanePreview()
    }

    struct PlanePointHit {
        var point: SIMD3<Double>
        var snapped: Bool
        var host: PlanePointHost?
    }

    private func movePlanePoint(to hit: PlanePointHit) {
        setPlanePick(.point(hit.point), .point(hit.point, snapped: hit.snapped))
        planePointHost = hit.host
    }

    /// Where on the model `ray` puts the point: the nearest snap point in
    /// reach on the face under it (or a sketch point), else the spot itself.
    /// Nil off every surface and point.
    func planePointHit(ray: Ray, reachPoints: Double) -> PlanePointHit? {
        let scene = self.scene
        let bodyHit = HitTester.pickBody(ray: ray, in: scene)
        // Construction planes, and the origin plane picked as the reference.
        var tiles = constructionPlaneTiles
        if let index = planePickIndex(.face), case let .originPlane(normal) = planePickSources[index] {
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
        let host = tileHit == nil ? bodyHit.flatMap(planeHost(under:)) : nil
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
        if let best { return PlanePointHit(point: best.point, snapped: true, host: host) }
        return surface.map { PlanePointHit(point: origin + direction * $0, snapped: false, host: host) }
    }

    /// The face under a hit. A drag asks on every move, so one already known
    /// is reused rather than walked again.
    private func planeHost(under hit: PickHit) -> PlanePointHost? {
        guard let body = session.document.body(with: hit.bodyID) else { return nil }
        var hinted: PlanePointHost?
        if case .face(let host)? = planeHint { hinted = host }
        for known in [planePointHost, planeReferenceHost, hinted] {
            if let known, known.contains(hit, revision: body.meshRevision) { return known }
        }
        return planeHost(body: body, triangle: hit.triangleIndex)
    }

    private func planeHost(body: Body, triangle: Int) -> PlanePointHost {
        var triangles = [triangle]
        var flat: PlaneOffsetReference?
        if worldFacePlane(bodyID: body.id, triangleIndex: triangle) != nil,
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
        if hints.count > Self.maximumPlaneHints { hints = [] }
        return PlanePointHost(bodyID: body.id, meshRevision: body.meshRevision,
                              triangles: Set(triangles), hints: hints)
    }

    /// Brings the snap faces in step with the picks.
    func refreshPlaneHosts() {
        guard planeConstruction == .parallelToFaceAtPoint else { return }
        if planePickIndex(.point) == nil { planePointHost = nil }
        guard let index = planePickIndex(.face),
              case let .bodyFace(id, triangles, revision) = planePickSources[index],
              let seed = triangles.first, let body = session.document.body(with: id),
              body.meshRevision == revision else {
            planeReferenceHost = nil
            return
        }
        if let known = planeReferenceHost, known.bodyID == id, known.meshRevision == revision,
           known.triangles.contains(seed) { return }
        planeReferenceHost = planeHost(body: body, triangle: seed)
    }

    private func isCurrent(_ host: PlanePointHost) -> Bool {
        guard let body = session.document.body(with: host.bodyID) else { return false }
        return !body.isHidden && body.meshRevision == host.meshRevision
    }

    // MARK: Through 3 Points, Perpendicular to Edge at Point

    /// Where `ray` puts a point of these two tools, and what to light up
    /// there. A face that shows snap points takes only those, so a plane
    /// never rests on a spot that only looks right; Perpendicular to Edge at
    /// Point also takes any place on a straight edge in view, within
    /// `edgeReach` (world units; as far as a snap point if nil).
    func planeSpot(ray: Ray, reachPoints: Double, edgeReach: Double? = nil)
        -> (hit: PlanePointHit?, hint: PlaneHint?) {
        let hit = planePointHit(ray: ray, reachPoints: reachPoints)
        let face = hit?.host.map { PlaneHint.face($0) }
        if let hit, hit.snapped { return (hit, face) }
        let reach = reachPoints * worldPerPoint
        if planeConstruction == .perpendicularToEdgeAtPoint,
           let line = constructionLineHit(.edge, ray: ray, tolerance: edgeReach ?? reach, includeWorldAxes: true,
                                          hidden: .allHidden),
           case let .edge(start, end, at) = line.pick {
            let spot = snappedPlaneSpot(at, along: [start, end], of: line.source, reachPoints: reachPoints)
            return (PlanePointHit(point: spot.point, snapped: spot.snapped, host: hit?.host),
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

    private func lineHint(_ points: [SIMD3<Double>], _ source: ConstructionSource) -> PlaneHint {
        .line(points: points, source: source, snaps: Self.planeSnaps(along: points, source))
    }

    /// The snap points of a picked line or curve.
    private static func planeSnaps(along points: [SIMD3<Double>], _ source: ConstructionSource) -> [SIMD3<Double>] {
        // A world axis has no ends, only the origin.
        if case .worldAxis = source { return [.zero] }
        return ConstructionPlaneKit.snapPoints(along: points)
    }

    /// `spot`, or the snap point of its curve within reach. On a curve small
    /// on screen the reach shrinks, so the places between stay reachable.
    private func snappedPlaneSpot(_ spot: SIMD3<Double>, along points: [SIMD3<Double>],
                                  of source: ConstructionSource, reachPoints: Double)
        -> (point: SIMD3<Double>, snapped: Bool) {
        let snaps = Self.planeSnaps(along: points, source)
        let spacing = ConstructionPlaneKit.length(points) / Double(max(snaps.count, 2))
        let reach = min(reachPoints * worldPerPoint, spacing * 0.15)
        guard let near = snaps.min(by: { simd_length($0 - spot) < simd_length($1 - spot) }),
              simd_length(near - spot) <= reach else { return (spot, false) }
        return (near, true)
    }

    func handleThreePointTap(ray: Ray) {
        guard let hit = tappedPlaneSpot(ray: ray) else { return }
        planeHint = nil
        applyPlaneSlotTap(ConstructionPicker.slotTap(
            slots: planeConstruction.slots, picked: planePickSources, tolerance: constructionPickTolerance,
            resolve: { _ in (.point(hit.point), .point(hit.point, snapped: hit.snapped)) }))
    }

    /// The spot a tap means; nil when it only lit something up, or missed.
    private func tappedPlaneSpot(ray: Ray) -> PlanePointHit? {
        // Edges reach no further here than where a tap picks them, or the
        // point would land on an edge the tap didn't take.
        let (hit, hint) = planeSpot(ray: ray, reachPoints: Self.planeTapSnapReach,
                                    edgeReach: constructionPickTolerance)
        if let hit { return hit }
        planeHint = hint
        guard hint == nil else { return nil }
        // Asked for a point, the ground grid will do.
        if planeNextSlot == .point, let onGrid = translateSnapPoint(to: ray) {
            return PlanePointHit(point: onGrid, snapped: false, host: nil)
        }
        // With none asked for, a point already on the grid can still be tapped.
        if planeNextSlot == nil, let picked = pickedPlanePoint(under: ray) {
            return PlanePointHit(point: picked, snapped: false, host: nil)
        }
        showNotice(planeNextSlot == .edge ? ConstructionPickKind.edge.prompt
                                          : L("Tap a corner, the middle of an edge, or a sketch point"))
        return nil
    }

    /// The picked point nearest `ray`, within a tap's reach.
    private func pickedPlanePoint(under ray: Ray) -> SIMD3<Double>? {
        let origin = SIMD3<Double>(ray.origin), direction = simd_normalize(SIMD3<Double>(ray.direction))
        func distance(_ p: SIMD3<Double>) -> Double {
            simd_length(p - origin - direction * simd_dot(p - origin, direction))
        }
        return planePointHandles.map(\.position).min { distance($0) < distance($1) }
            .flatMap { distance($0) <= constructionPickTolerance ? $0 : nil }
    }

    /// The first edge brings the spot it was tapped at. After that a tap
    /// moves the point, and one along another edge takes that edge instead.
    func handlePerpendicularPlaneTap(ray: Ray) {
        let edgeIndex = planePickIndex(.edge)
        // An axis inside a body only counts while an edge is asked for.
        let edge = constructionLineHit(.edge, ray: ray, tolerance: constructionPickTolerance,
                                       includeWorldAxes: true, hidden: edgeIndex == nil ? .visibleFirst : .allHidden)
        func take(_ edge: (pick: ConstructionPick, source: ConstructionSource), movingPoint: Bool) {
            planeHint = nil
            setPlanePick(edge.pick, edge.source)
            if movingPoint, case let .edge(start, end, at) = edge.pick {
                let spot = snappedPlaneSpot(at, along: [start, end], of: edge.source,
                                            reachPoints: Self.planeTapSnapReach)
                setPlanePick(.point(spot.point), .point(spot.point, snapped: spot.snapped))
            }
            recomputePlanePreview()
        }
        if edgeIndex == nil, let edge {
            return take(edge, movingPoint: planePickIndex(.point) == nil)
        }
        guard let hit = tappedPlaneSpot(ray: ray) else { return }
        if let edge, let edgeIndex, planePickIndex(.point) != nil, !hit.snapped,
           !planePickSources[edgeIndex].isSame(as: edge.source, tolerance: constructionPickTolerance) {
            return take(edge, movingPoint: true)
        }
        planeHint = nil
        movePlanePoint(to: hit)
        recomputePlanePreview()
    }

    private func isCurrent(_ hint: PlaneHint) -> Bool {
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

    /// The face, edge or curve whose snap points are shown, in their violet.
    func appendPlaneHint(into scene: inout ViewportScene) {
        guard case .pickingPlaneReferences = mode, let hint = planeHint, isCurrent(hint) else { return }
        switch hint {
        case .face(let host):
            guard let body = session.document.body(with: host.bodyID) else { return }
            scene.profileFills.append(SketchFillBatch(
                triangles: Self.worldTriangles(of: body, triangles: Array(host.triangles)),
                color: Self.planeHintFill))
        case .line(let points, _, _):
            let segments = zip(points, points.dropFirst()).flatMap { [SIMD3<Float>($0), SIMD3<Float>($1)] }
            scene.sketchLines.append(SketchLineBatch(segments: segments, color: SIMD4(0.545, 0.361, 0.965, 1)))
        }
    }

    private static let planeHintFill = SIMD4<Float>(0.545, 0.361, 0.965, 0.32)

    // MARK: On Curve at Point

    func handleCurvePlaneTap(ray: Ray) {
        func resolve() -> (pick: ConstructionPick, source: ConstructionSource)? {
            guard let hit = constructionLineHit(.curve, ray: ray, tolerance: constructionPickTolerance,
                                                includeWorldAxes: false, hidden: .visibleFirst),
                  case let .curve(points, at) = hit.pick else { return nil }
            let spot = snappedPlaneSpot(at, along: points, of: hit.source,
                                        reachPoints: Self.planeTapSnapReach).point
            return (.curve(points: points, at: spot), hit.source)
        }
        // Compared with where the plane is now: the position may have been
        // typed since.
        let tap = ConstructionPicker.slotTap(
            slots: planeConstruction.slots, picked: planePickSources, tolerance: constructionPickTolerance,
            spotRule: .own, pickedSpots: [curvePlanePoint.map { .point($0) }],
            spot: {
                guard case let .curve(_, at) = $0 else { return nil }
                return .point(at)
            },
            resolve: { _ in resolve() })
        switch tap {
        case let .append(pick, _), let .restart(pick, _), let .move(_, pick, _):
            setPlaneCurveFraction(from: pick)
        case .remove, .miss:
            break
        }
        applyPlaneSlotTap(tap)
    }

    private func setPlaneCurveFraction(from pick: ConstructionPick) {
        guard case let .curve(points, at) = pick else { return }
        planeCurveFraction = ConstructionPlaneKit.fraction(of: at, along: points)
    }

    /// Where the plane sits on its curve.
    private var curvePlanePoint: SIMD3<Double>? {
        guard case let .curve(points, _)? = planePicks.first else { return nil }
        return Self.point(along: points, fraction: planeCurveFraction)
    }

    /// The point slides along its curve, and onto another one once the
    /// finger has left it for that. Away from every curve it keeps to the
    /// nearest place on its own, so there is nowhere it can't be let go.
    private func slidePlaneCurvePoint(ray: Ray) {
        guard case let .curve(own, _)? = planePicks.first else { return }
        let origin = SIMD3<Double>(ray.origin), direction = SIMD3<Double>(ray.direction)
        var points = own
        var near = ConstructionPicker.nearest(on: own, rayOrigin: origin, direction: direction)
        var source = planePickSources[0]
        if near.map({ $0.distance > Self.planeDragSnapReach * worldPerPoint }) ?? true,
           let other = constructionLineHit(.curve, ray: ray, tolerance: constructionPickTolerance,
                                           includeWorldAxes: false, hidden: .allHidden),
           case let .curve(line, at) = other.pick {
            points = line
            near = (at, 0)
            source = other.source
        }
        guard let near else { return }
        let spot = snappedPlaneSpot(near.point, along: points, of: source,
                                    reachPoints: Self.planeDragSnapReach).point
        let pick = ConstructionPick.curve(points: points, at: spot)
        planePicks[0] = pick
        planePickSources[0] = source
        setPlaneCurveFraction(from: pick)
        recomputePlanePreview()
    }

    // MARK: Dragging a point

    /// The points that can be dragged, by their place among the picks.
    var planePointHandles: [(index: Int, position: SIMD3<Double>)] {
        guard case .pickingPlaneReferences = mode else { return [] }
        switch planeConstruction {
        case .offset, .midplane, .throughEdgeAtAngle:
            return []
        case .onCurveAtPoint:
            return curvePlanePoint.map { [(0, $0)] } ?? []
        case .parallelToFaceAtPoint where planePickIndex(.face) == nil:
            return []
        case .threePoints, .perpendicularToEdgeAtPoint, .parallelToFaceAtPoint:
            return planePicks.enumerated().compactMap { index, pick in
                if case let .point(p) = pick { return (index, p) }
                return nil
            }
        }
    }

    func beginPlanePointDrag(index: Int? = nil) -> Bool {
        guard let handle = planePointHandles.first(where: { index == nil || $0.index == index }) else { return false }
        planeHint = nil
        planePointDrag = PlanePointDrag(index: handle.index, startPick: planePicks[handle.index],
                                        startSource: planePickSources[handle.index], startHost: planePointHost)
        return true
    }

    /// The point follows the finger over the model. Where it can't go, the
    /// plane waits where it last was and the dot turns red.
    func updatePlanePointDrag(ray: Ray) {
        guard var drag = planePointDrag,
              let current = planePointHandles.first(where: { $0.index == drag.index })?.position else { return }
        var hit: PlanePointHit?
        /// On a surface, but not at a place on it the point can go.
        var refused: SIMD3<Double>?
        switch planeConstruction {
        case .onCurveAtPoint:
            return slidePlaneCurvePoint(ray: ray)
        case .threePoints, .perpendicularToEdgeAtPoint:
            (hit, planeHint) = planeSpot(ray: ray, reachPoints: Self.planeDragSnapReach)
            if hit == nil, case .face? = planeHint {
                refused = HitTester.pickBody(ray: ray, in: scene).map { SIMD3<Double>($0.worldPoint) }
            }
        default:
            hit = planePointHit(ray: ray, reachPoints: Self.planeDragSnapReach)
        }
        if let hit {
            drag.offModel = nil
            planePointDrag = drag
            planePicks[drag.index] = .point(hit.point)
            planePickSources[drag.index] = .point(hit.point, snapped: hit.snapped)
            planePointHost = hit.host
            recomputePlanePreview()
        } else {
            let depth = simd_dot(current - SIMD3<Double>(ray.origin), SIMD3<Double>(ray.direction))
            drag.offModel = refused ?? SIMD3<Double>(ray.origin) + SIMD3<Double>(ray.direction) * depth
            planePointDrag = drag
        }
    }

    /// Let go where it can't be: back to where the drag began.
    func endPlanePointDrag() {
        guard let drag = planePointDrag else { return }
        planePointDrag = nil
        planeHint = nil
        guard drag.offModel != nil, planePicks.indices.contains(drag.index) else { return }
        planePicks[drag.index] = drag.startPick
        planePickSources[drag.index] = drag.startSource
        planePointHost = drag.startHost
        recomputePlanePreview()
    }

    /// The face under the point, tinted when it is not the reference.
    func appendPlanePointHostTint(into scene: inout ViewportScene) {
        guard planeConstruction == .parallelToFaceAtPoint, case .pickingPlaneReferences = mode,
              let host = planePointHost, isCurrent(host), host != planeReferenceHost,
              let body = session.document.body(with: host.bodyID) else { return }
        scene.profileFills.append(SketchFillBatch(
            triangles: Self.worldTriangles(of: body, triangles: Array(host.triangles)),
            color: Self.planeHintFill))
    }

    // MARK: Through Edge at Angle

    func handleAnglePlaneTap(ray: Ray) {
        func edge(_ hidden: ConstructionPicker.HiddenLines) -> (pick: ConstructionPick, source: ConstructionSource)? {
            constructionLineHit(.edge, ray: ray, tolerance: constructionPickTolerance,
                                includeWorldAxes: true, hidden: hidden)
        }
        let face = faceReferenceHit(ray: ray)?.reference
        // Only the face missing: a tap beside the edge means the face.
        if planeNextSlot == .face, let face {
            tapPlaneAngleFace(face)
        } else if let hit = edge(.allHidden) {
            tapPlaneAngleEdge(hit, ray: ray)
        } else if let face {
            tapPlaneAngleFace(face)
        } else if let hit = edge(.visibleFirst) {
            tapPlaneAngleEdge(hit, ray: ray)
        } else if HitTester.pickBody(ray: ray, in: scene) != nil {
            showNotice(L("That face is curved. Tap a flat one, or a straight edge."))
        } else {
            showNotice(planeNextSlot == .face ? ConstructionPickKind.face.prompt : ConstructionPickKind.edge.prompt)
        }
    }

    private func tapPlaneAngleEdge(_ hit: (pick: ConstructionPick, source: ConstructionSource), ray: Ray) {
        if let index = planePickIndex(.edge),
           planePickSources[index].isSame(as: hit.source, tolerance: constructionPickTolerance) {
            removePlanePicks(at: [index])
            return
        }
        editingPlaneAngle = false
        setPlanePick(hit.pick, hit.source)
        // A face someone chose stays as long as this edge runs along it.
        if let index = planePickIndex(.face), planeFaceIsAutomatic || !planeEdgeRunsAlong(planePicks[index]) {
            planePicks.remove(at: index)
            planePickSources.remove(at: index)
        }
        if planePickIndex(.face) == nil { pickFaceBesidePlaneEdge(ray: ray) }
        recomputePlanePreview()
    }

    private func tapPlaneAngleFace(_ reference: PlaneOffsetReference) {
        if let index = planePickIndex(.face),
           planePickSources[index].isSame(as: reference.constructionSource, tolerance: constructionPickTolerance) {
            planeFaceIsAutomatic = false
            removePlanePicks(at: [index])
            return
        }
        guard planePickIndex(.edge) == nil || planeEdgeRunsAlong(reference.pick) else {
            showNotice(L("The edge doesn't run along that face. Tap a face beside it."))
            return
        }
        editingPlaneAngle = false
        planeFaceIsAutomatic = false
        setPlanePick(reference.pick, reference.constructionSource)
        recomputePlanePreview()
    }

    private func planeEdgeRunsAlong(_ face: ConstructionPick) -> Bool {
        guard case let .face(_, normal) = face, let index = planePickIndex(.edge),
              case let .edge(start, end, _) = planePicks[index] else { return false }
        return ConstructionPlaneKit.runsAlong(from: start, to: end, planeNormal: normal)
    }

    /// Measures from a flat face that meets the picked body edge: the one
    /// tapped, else the one turned most toward the viewer. Leaves the slot
    /// open for a line with no face beside it.
    private func pickFaceBesidePlaneEdge(ray: Ray?) {
        planeFaceIsAutomatic = false
        guard let index = planePickIndex(.edge), case let .edge(start, end, _) = planePicks[index],
              case let .bodyEdge(id, _, _) = planePickSources[index],
              let body = session.document.body(with: id) else { return }
        let tapped = ray.flatMap { HitTester.pickBody(ray: $0, in: scene) }
        let side = ray.map { -simd_normalize(SIMD3<Double>($0.direction)) }
            ?? cameraControl?.cameraSide ?? SIMD3(0, 1, 0)
        var seen = Set<Int>()
        var best: (reference: PlaneOffsetReference, score: Double)?
        for triangle in Self.triangles(of: body, alongEdgeFrom: start, to: end) where !seen.contains(triangle) {
            seen.insert(triangle)
            guard worldFacePlane(bodyID: id, triangleIndex: triangle) != nil,
                  let face = FaceTopology.planarFace(in: body.render, seedTriangle: triangle) else { continue }
            seen.formUnion(face.triangles)
            let reference = Self.bodyFaceReference(context: faceContext(body: body, face: face), body: body)
            guard planeEdgeRunsAlong(reference.pick) else { continue }
            let isTapped = tapped.map { $0.bodyID == id && face.triangles.contains($0.triangleIndex) } ?? false
            let score = isTapped ? .infinity : simd_dot(reference.normal, side)
            if best == nil || score > best!.score { best = (reference, score) }
        }
        guard let best else { return }
        setPlanePick(best.reference.pick, best.reference.constructionSource)
        planeFaceIsAutomatic = true
    }

    /// The triangles with a side on the world segment `start`–`end`.
    nonisolated static func triangles(of body: Body, alongEdgeFrom start: SIMD3<Double>,
                                      to end: SIMD3<Double>) -> [Int] {
        let length = simd_length(end - start)
        guard length > 1e-9 else { return [] }
        let u = (end - start) / length
        let slack = 1e-3 + length * 1e-4
        let onEdge = body.render.positions.map { local -> Bool in
            let p = body.transform.applying(to: SIMD3<Double>(local)) - start
            let along = simd_dot(p, u)
            return along >= -slack && along <= length + slack && simd_length(p - u * along) <= slack
        }
        let indices = body.render.indices
        return (0..<body.render.triangleCount).filter { t in
            let corners = (0..<3).map { Int(indices[t * 3 + $0]) }.filter { onEdge[$0] }
            // Two corners apart: one at a tiny facet's welded corner is not a side.
            return corners.count == 2 && body.render.positions[corners[0]] != body.render.positions[corners[1]]
        }
    }

    /// The ring that turns the plane about its edge: 0° lies along the
    /// reference face, on the side away from it.
    var planeAngleHandleState: RevolveHandleState? {
        guard case .pickingPlaneReferences = mode, planeConstruction == .throughEdgeAtAngle,
              pendingPlanePreview != nil,
              let edge = planePickIndex(.edge), case let .edge(start, end, _) = planePicks[edge],
              let face = planePickIndex(.face), case let .face(origin, normal) = planePicks[face] else { return nil }
        let center = (start + end) / 2
        let axis = simd_normalize(end - start)
        let square = normal - axis * simd_dot(normal, axis)
        guard simd_length(square) > 1e-9 else { return nil }
        var radial = simd_cross(axis, simd_normalize(square))
        if simd_dot(radial, origin - center) > 0 { radial = -radial }
        // About 110 points on screen at any zoom.
        let radius = cameraControl.map { Double($0.gizmoWorldScale(at: SIMD3<Float>(center))) * 1.1 }
            ?? planeSize * 0.35
        return RevolveHandleState(center: center, axis: axis, radial: radial, radius: radius,
                                  angle: planeAngleDegrees, isValid: true, axisStart: start, axisEnd: end)
    }

    var planeAngleLabel: String? {
        planeAngleHandleState.map { Self.revolveAngleText($0.angle) }
    }

    /// Any turn, kept within half a turn either way.
    func setPlaneAngle(_ degrees: Double) {
        guard degrees.isFinite else { return }
        planeAngleDegrees = Self.halfTurn(degrees)
    }

    /// `degrees` as the same turn in −180 (left out) … 180.
    nonisolated static func halfTurn(_ degrees: Double) -> Double {
        let turn = degrees.truncatingRemainder(dividingBy: 360)
        if turn > 180 { return turn - 360 }
        return turn <= -180 ? turn + 360 : turn
    }

    /// Five degrees at a time, landing on multiples of five.
    func stepPlaneAngle(up: Bool) {
        setPlaneAngle(Self.steppedRevolveElevation(planeAngleDegrees, up: up, step: GridScale.rotationStepDegrees))
    }

    func beginPlaneAngleDrag(ray: Ray) -> Bool {
        guard let handle = planeAngleHandleState else { return false }
        planeAngleDrag = RevolveRingDrag(
            center: handle.center, axis: handle.axis, radial: handle.radial, radius: handle.radius,
            startValue: handle.angle,
            grabOrigin: SIMD3<Double>(ray.origin), grabDirection: SIMD3<Double>(ray.direction),
            snapToGrid: AppSettings.shared.snapToGrid, limit: .infinity)
        return true
    }

    /// `screenAlong` as for `updateSweepTwistDrag`.
    func updatePlaneAngleDrag(ray: Ray, screenAlong: Double) {
        guard var drag = planeAngleDrag else { return }
        let value = drag.update(rayOrigin: SIMD3<Double>(ray.origin),
                                rayDirection: SIMD3<Double>(ray.direction), screenAlong: screenAlong)
        planeAngleDrag = drag
        setPlaneAngle(value)
    }

    func endPlaneAngleDrag() {
        planeAngleDrag = nil
    }

    /// A typed angle, then applied, as Offset Plane's distance.
    func commitPlaneAngleEdit(_ text: String) {
        defer { editingPlaneAngle = false }
        guard let typed = ExpressionEvaluator.evaluate(text) else {
            errorMessage = L("Couldn't read \"\(text)\" as an angle.")
            return
        }
        setPlaneAngle(typed)
        applyBodyTool()
    }

    // MARK: Point markers

    /// The dots for the open tool's picked points.
    var pickPointMarkers: [PointMarker] {
        switch mode {
        case .measuring:
            return measurePoints.enumerated().map {
                PointMarker(position: $1, style: $0 == measureDragIndex ? .active : .picked)
            }
        case .translating, .aligning:
            return transformPickPoints.map { PointMarker(position: $0) }
        case .pickingPlaneReferences:
            return planePointMarkers
        case .pickingAxisReferences:
            return axisPicks.compactMap {
                if case let .point(p) = $0 { return PointMarker(position: p) }
                return nil
            }
        default:
            return []
        }
    }

    /// The draggable points over the snap points there are to use.
    private var planePointMarkers: [PointMarker] {
        var hints: [SIMD3<Double>] = []
        switch planeConstruction {
        case .parallelToFaceAtPoint:
            if let host = planeReferenceHost, isCurrent(host) { hints += host.hints }
            if let host = planePointHost, isCurrent(host), host != planeReferenceHost { hints += host.hints }
        case .onCurveAtPoint:
            if planePointDrag != nil, case let .curve(points, _)? = planePicks.first {
                hints = ConstructionPlaneKit.snapPoints(along: points)
            }
        default:
            hints = planeHintSnaps
        }
        var handles = planePointHandles.map { handle -> PointMarker in
            guard let drag = planePointDrag, drag.index == handle.index else {
                return PointMarker(position: handle.position, onTop: true)
            }
            return PointMarker(position: drag.offModel ?? handle.position,
                               style: drag.offModel == nil ? .active : .invalid, onTop: true)
        }
        // A point picked before its face can't be dragged yet, but shows.
        if handles.isEmpty { handles = planePickMarkers.map { PointMarker(position: $0) } }
        return Self.hintMarkers(hints, clearOf: handles.map(\.position)) + handles
    }

    /// The snap points of what is lit up, and of a picked edge.
    private var planeHintSnaps: [SIMD3<Double>] {
        var snaps: [SIMD3<Double>] = []
        if let index = planePickIndex(.edge), planeConstruction == .perpendicularToEdgeAtPoint,
           case let .edge(start, end, _) = planePicks[index] {
            snaps = Self.planeSnaps(along: [start, end], planePickSources[index])
        }
        if let hint = planeHint, isCurrent(hint) {
            snaps += hint.snaps.filter { new in !snaps.contains { simd_length($0 - new) < 1e-6 } }
        }
        return snaps
    }

    /// Snap points as dots, without the ones a picked point sits on.
    static func hintMarkers(_ hints: [SIMD3<Double>], clearOf picked: [SIMD3<Double>]) -> [PointMarker] {
        hints.filter { hint in !picked.contains { simd_length($0 - hint) < 1e-6 } }
            .map { PointMarker(position: $0, style: .hint) }
    }
}
