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
//  Where a point lands, what lights up and the drag itself are shared with
//  the other construction tools, in EditorViewModel+ConstructionPoints.swift.
//  Also the dots every point pick is drawn with (`PointMarker`).
//

import Foundation
import simd

extension EditorViewModel {

    func resetPlaneHandles() {
        planeFaceIsAutomatic = false
        resetConstructionPoints()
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
            let at = ConstructionPicker.insertionIndex(of: pick.kind, among: planePicks.map(\.kind),
                                                       slots: planeConstruction.slots)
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
            refreshConstructionHosts()
            constructionPointHost = constructionFaceHost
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

    struct ConstructionSlotRow: Identifiable, Equatable {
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
    var planeSlotRows: [ConstructionSlotRow] {
        Self.slotRows(slots: planeConstruction.slots, picked: planePicks.map(\.kind))
    }

    /// One row per slot, holding the pick of its kind (the first of them
    /// for the first such slot, and so on).
    static func slotRows(slots: [ConstructionPickKind], picked: [ConstructionPickKind]) -> [ConstructionSlotRow] {
        slots.enumerated().map { id, kind in
            let earlier = slots[..<id].count { $0 == kind }
            let ofKind = picked.indices.filter { picked[$0] == kind }
            let title = slots.count { $0 == kind } > 1 ? L("\(kind.name) \(earlier + 1)") : kind.name
            return ConstructionSlotRow(id: id, title: title, picked: kind.pickedText,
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
            refreshConstructionHosts()
            if planePickIndex(.point) == nil {
                setPlanePick(.point(hit.tapped), .point(hit.tapped))
                constructionPointHost = constructionFaceHost
            }
            recomputePlanePreview()
            return
        }
        if let hit = constructionPointHit(ray: ray, reachPoints: Self.constructionTapSnapReach) {
            movePlanePoint(to: hit)
        } else if planePickIndex(.point) == nil, let onGrid = translateSnapPoint(to: ray) {
            // Asked for a point, the ground grid will do; a stray tap on
            // the canvas never moves one already placed.
            movePlanePoint(to: ConstructionPointHit(point: onGrid, snapped: false, host: nil))
        } else {
            showNotice(L("Tap a corner, a sketch point, or a surface"))
            return
        }
        recomputePlanePreview()
    }

    private func movePlanePoint(to hit: ConstructionPointHit) {
        setPlanePick(.point(hit.point), .point(hit.point, snapped: hit.snapped))
        constructionPointHost = hit.host
    }


    func handleThreePointTap(ray: Ray) {
        guard let hit = tappedConstructionSpot(ray: ray) else { return }
        constructionHint = nil
        applyPlaneSlotTap(ConstructionPicker.slotTap(
            slots: planeConstruction.slots, picked: planePickSources, tolerance: constructionPickTolerance,
            resolve: { _ in (.point(hit.point), .point(hit.point, snapped: hit.snapped)) }))
    }

    /// The first edge brings the spot it was tapped at. After that a tap
    /// moves the point, and one along another edge takes that edge instead.
    func handlePerpendicularPlaneTap(ray: Ray) {
        let edgeIndex = planePickIndex(.edge)
        // An axis inside a body only counts while an edge is asked for.
        let edge = constructionLineHit(.edge, ray: ray, tolerance: constructionPickTolerance,
                                       includeWorldAxes: true, hidden: edgeIndex == nil ? .visibleFirst : .allHidden)
        func take(_ edge: (pick: ConstructionPick, source: ConstructionSource), movingPoint: Bool) {
            constructionHint = nil
            setPlanePick(edge.pick, edge.source)
            if movingPoint, case let .edge(start, end, at) = edge.pick {
                let spot = snappedConstructionSpot(at, along: [start, end], of: edge.source,
                                                   reachPoints: Self.constructionTapSnapReach)
                setPlanePick(.point(spot.point), .point(spot.point, snapped: spot.snapped))
            }
            recomputePlanePreview()
        }
        if edgeIndex == nil, let edge {
            return take(edge, movingPoint: planePickIndex(.point) == nil)
        }
        guard let hit = tappedConstructionSpot(ray: ray) else { return }
        if let edge, let edgeIndex, planePickIndex(.point) != nil, !hit.snapped,
           !planePickSources[edgeIndex].isSame(as: edge.source, tolerance: constructionPickTolerance) {
            return take(edge, movingPoint: true)
        }
        constructionHint = nil
        movePlanePoint(to: hit)
        recomputePlanePreview()
    }

    // MARK: On Curve at Point

    func handleCurvePlaneTap(ray: Ray) {
        func resolve() -> (pick: ConstructionPick, source: ConstructionSource)? {
            guard let hit = constructionLineHit(.curve, ray: ray, tolerance: constructionPickTolerance,
                                                includeWorldAxes: false, hidden: .visibleFirst),
                  case let .curve(points, at) = hit.pick else { return nil }
            let spot = snappedConstructionSpot(at, along: points, of: hit.source,
                                               reachPoints: Self.constructionTapSnapReach).point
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
    func slidePlaneCurvePoint(ray: Ray) {
        guard case let .curve(own, _)? = planePicks.first else { return }
        let origin = SIMD3<Double>(ray.origin), direction = SIMD3<Double>(ray.direction)
        var points = own
        var near = ConstructionPicker.nearest(on: own, rayOrigin: origin, direction: direction)
        var source = planePickSources[0]
        if near.map({ $0.distance > Self.constructionDragSnapReach * worldPerPoint }) ?? true,
           let other = constructionLineHit(.curve, ray: ray, tolerance: constructionPickTolerance,
                                           includeWorldAxes: false, hidden: .allHidden),
           case let .curve(line, at) = other.pick {
            points = line
            near = (at, 0)
            source = other.source
        }
        guard let near else { return }
        let spot = snappedConstructionSpot(near.point, along: points, of: source,
                                           reachPoints: Self.constructionDragSnapReach).point
        let pick = ConstructionPick.curve(points: points, at: spot)
        planePicks[0] = pick
        planePickSources[0] = source
        setPlaneCurveFraction(from: pick)
        recomputePlanePreview()
    }

    // MARK: Dragging a point

    /// The plane's points that can be dragged, by their place among the picks.
    var planeDraggablePoints: [(index: Int, position: SIMD3<Double>)] {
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
            ?? cameraControl?.cameraSide ?? SIMD3(0, 0, 1)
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
        case .translating:
            return translatePointMarkers
        case .faceSelected where isFaceTranslateActive:
            return translatePointMarkers
        case .aligning:
            return transformPickPoints.map { PointMarker(position: $0) }
        case .pickingPlaneReferences:
            return planePointMarkers
        case .pickingAxisReferences:
            return axisPointMarkers
        default:
            return []
        }
    }

    /// The draggable points over the snap points there are to use.
    private var planePointMarkers: [PointMarker] {
        var hints: [SIMD3<Double>] = []
        switch planeConstruction {
        case .parallelToFaceAtPoint:
            hints = constructionHostHints
        case .onCurveAtPoint:
            if constructionPointDrag != nil, case let .curve(points, _)? = planePicks.first {
                hints = ConstructionPlaneKit.snapPoints(along: points)
            }
        default:
            hints = planeHintSnaps
        }
        return constructionPointMarkers(hints: hints, fallback: planePickMarkers)
    }

    /// The snap points of what is lit up, and of a picked edge.
    private var planeHintSnaps: [SIMD3<Double>] {
        var snaps: [SIMD3<Double>] = []
        if let index = planePickIndex(.edge), planeConstruction == .perpendicularToEdgeAtPoint,
           case let .edge(start, end, _) = planePicks[index] {
            snaps = Self.constructionSnaps(along: [start, end], planePickSources[index])
        }
        snaps += constructionHintSnaps.filter { new in !snaps.contains { simd_length($0 - new) < 1e-6 } }
        return snaps
    }
}
