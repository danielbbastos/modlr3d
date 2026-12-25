//
//  EditorViewModel+PlaneHandles.swift
//  modlr3d
//
//  Construct ▸ Plane's two hands-on tools. Parallel to Face at Point: one tap
//  on a face picks the face and the point, and the point is then dragged (or
//  tapped) anywhere on the model, snapping to corners, middles and centres,
//  while the plane stays parallel. Through Edge at Angle: one tap on an edge
//  picks the edge and a face beside it to measure from, and a ring about the
//  edge turns the plane. Their slots fill in either order, and taking one
//  pick back leaves the other.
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

/// Dragging the point of Plane Parallel to Face at Point.
nonisolated struct PlanePointDrag {
    /// Where the point goes back to when it is let go off the model.
    var startPick: ConstructionPick
    var startSource: ConstructionSource
    var startHost: PlanePointHost?
    /// The finger's place while it is off the model; nil on it.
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
        for known in [planePointHost, planeReferenceHost] {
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

    // MARK: Dragging the point

    /// The point that can be dragged.
    var planePointHandle: SIMD3<Double>? {
        guard case .pickingPlaneReferences = mode, planeConstruction == .parallelToFaceAtPoint,
              planePickIndex(.face) != nil, let index = planePickIndex(.point),
              case let .point(p) = planePicks[index] else { return nil }
        return p
    }

    func beginPlanePointDrag() -> Bool {
        guard planePointHandle != nil, let index = planePickIndex(.point) else { return false }
        planePointDrag = PlanePointDrag(startPick: planePicks[index], startSource: planePickSources[index],
                                        startHost: planePointHost)
        return true
    }

    /// The point follows the finger over the model. Off it, the plane waits
    /// where it last was and the dot turns red.
    func updatePlanePointDrag(ray: Ray) {
        guard var drag = planePointDrag, let current = planePointHandle else { return }
        if let hit = planePointHit(ray: ray, reachPoints: Self.planeDragSnapReach) {
            drag.offModel = nil
            planePointDrag = drag
            movePlanePoint(to: hit)
            recomputePlanePreview()
        } else {
            let depth = simd_dot(current - SIMD3<Double>(ray.origin), SIMD3<Double>(ray.direction))
            drag.offModel = SIMD3<Double>(ray.origin) + SIMD3<Double>(ray.direction) * depth
            planePointDrag = drag
        }
    }

    /// Let go off the model: back to where the drag began.
    func endPlanePointDrag() {
        guard let drag = planePointDrag else { return }
        planePointDrag = nil
        guard drag.offModel != nil else { return }
        setPlanePick(drag.startPick, drag.startSource)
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
            color: SIMD4(0.545, 0.361, 0.965, 0.32)))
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
            return planePointHandle == nil ? planePickMarkers.map { PointMarker(position: $0) } : planePointMarkers
        case .pickingAxisReferences:
            return axisPicks.compactMap {
                if case let .point(p) = $0 { return PointMarker(position: p) }
                return nil
            }
        default:
            return []
        }
    }

    /// The draggable point over the snap points of both faces.
    private var planePointMarkers: [PointMarker] {
        guard let point = planePointHandle else { return [] }
        var hints: [SIMD3<Double>] = []
        if let host = planeReferenceHost, isCurrent(host) { hints += host.hints }
        if let host = planePointHost, isCurrent(host), host != planeReferenceHost { hints += host.hints }
        let handle: PointMarker
        if let off = planePointDrag?.offModel {
            handle = PointMarker(position: off, style: .invalid, onTop: true)
        } else {
            handle = PointMarker(position: point, style: planePointDrag == nil ? .picked : .active, onTop: true)
        }
        return Self.hintMarkers(hints, clearOf: [handle.position]) + [handle]
    }

    /// Snap points as dots, without the ones a picked point sits on.
    static func hintMarkers(_ hints: [SIMD3<Double>], clearOf picked: [SIMD3<Double>]) -> [PointMarker] {
        hints.filter { hint in !picked.contains { simd_length($0 - hint) < 1e-6 } }
            .map { PointMarker(position: $0, style: .hint) }
    }
}
