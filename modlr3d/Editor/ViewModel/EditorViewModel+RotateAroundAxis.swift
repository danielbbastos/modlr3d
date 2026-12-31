//
//  EditorViewModel+RotateAroundAxis.swift
//  modlr3d
//
//  Interactive Rotate Around Axis tool runtime: multi-target item picking
//  (bodies, flat faces, straight/curved edges), axis selection (straight edges,
//  construction axes, sketch lines, world X/Y/Z), on-canvas badges, ring
//  handle geometry and drag, live ghost/solid preview, and single-undo commit.
//

import CoreGraphics
import Euclid
import Foundation
import simd

nonisolated struct RotateAroundAxisPreviewEntry: Sendable {
    var bodyID: BodyID
    var transform: Transform3D
    var render: RenderMesh
    var edges: FeatureEdgeSet
    var revision: UInt64
    var material: BodyMaterialSpec?
    var warning: String?
}

nonisolated struct RotateAroundAxisPreviewRequest: Sendable {
    struct BodyDeformInput: Sendable {
        var body: Body
        var faces: [MixedPick.FaceItem]
        var edges: [MixedPick.EdgeItem]
    }

    var generation: UInt64
    var targets: [BodyDeformInput]
    var axisPoint: SIMD3<Double>
    var axisDirection: SIMD3<Double>
    var angleDegrees: Double
}

extension EditorViewModel {
    /// One on-canvas badge for an item or axis in Rotate Around Axis.
    struct RotateAroundAxisBadge: Identifiable {
        enum Kind {
            case item(index: Int, target: RotateAroundAxisState.Target)
            case axis
        }

        let id: String
        let kind: Kind
        let center: CGPoint
        let label: String
    }

    var isRotateAroundAxisOpen: Bool {
        rotateAroundAxisState != nil
    }

    var rotateAroundAxisBodyIDs: Set<BodyID> {
        guard let items = rotateAroundAxisState?.items else { return [] }
        return Set(items.compactMap {
            if case .body(let id) = $0.target { return id }
            return nil
        })
    }

    // MARK: - Lifecycle

    func openRotateAroundAxis() {
        if selection.isEmpty, hasModelSketchSelection {
            beginModelSketchRotate()
            return
        }
        if selection.isEmpty, livePick.isEmpty, let plane = selectedPlane {
            cancelTransientPicks()
            cancelTool()
            axisEntryPart = nil
            scaleEntryActive = false
            rotateAxisState = RotateAxisState(before: [:], planeBaseline: plane)
            mode = .rotatingAroundAxis
            return
        }

        let captured = currentMixedState()
        let rawBodies = captured?.bodies ?? selection
        let rawPick = captured?.pick ?? livePick
        let kept = selectionOrder.filter { rawBodies.contains($0) }
        let remaining = rawBodies.filter { !kept.contains($0) }
            .sorted { $0.raw.uuidString < $1.raw.uuidString }
        let orderedBodies = kept + remaining

        cancelTransientPicks()
        cancelTool()
        axisEntryPart = nil
        scaleEntryActive = false
        modelSketchMoveToolArmed = false
        mixedPick = MixedPick()
        selection = []
        selectedPlaneID = nil
        clearRotateAroundAxisState()

        var state = RotateAroundAxisState()
        if orderedBodies.isEmpty, rawPick.faces.isEmpty, rawPick.edges.count == 1,
           let onlyEdge = rawPick.edges.first,
           let body = session.document.body(with: onlyEdge.bodyID),
           !body.isHidden,
           let info = rotateAroundAxisEdgeInfo(body: body, edgeItem: onlyEdge),
           let straight = info.straightLine {
            state.axis = RotateAroundAxisState.Axis(
                source: info.source,
                point: straight.point,
                direction: straight.direction,
                edge: onlyEdge,
                anchor: info.anchor
            )
        } else {
            for id in orderedBodies {
                guard let body = session.document.body(with: id), !body.isHidden else { continue }
                let center = Self.worldBounds(of: body).center
                state.items.append(RotateAroundAxisState.Item(
                    target: .body(id),
                    anchor: SIMD3<Double>(center.x, center.y, center.z)
                ))
            }
            for face in rawPick.faces {
                guard let body = session.document.body(with: face.bodyID), !body.isHidden,
                      let seed = face.triangles.first,
                      worldFacePlane(bodyID: body.id, triangleIndex: seed) != nil,
                      let anchor = rotateAroundAxisFaceCenter(body: body, triangles: face.triangles) else {
                    continue
                }
                state.items.append(RotateAroundAxisState.Item(
                    target: .face(face),
                    anchor: anchor
                ))
            }
            for edge in rawPick.edges {
                guard let body = session.document.body(with: edge.bodyID), !body.isHidden,
                      let info = rotateAroundAxisEdgeInfo(body: body, edgeItem: edge) else {
                    continue
                }
                state.items.append(RotateAroundAxisState.Item(
                    target: .edge(edge),
                    anchor: info.anchor,
                    hasBeenAxis: false,
                    straightPoint: info.straightLine?.point,
                    straightDirection: info.straightLine?.direction,
                    source: info.source
                ))
            }
        }

        rotateAroundAxisState = state
        mode = .rotatingAroundAxis
    }

    func clearRotateAroundAxisState() {
        rotateAroundAxisPreviewGen &+= 1
        rotateAroundAxisPreviewJobs.discardAll()
        PreviewKernelGate.revoke()
        rotateAroundAxisState = nil
        rotateAroundAxisDrag = nil
        rotateAroundAxisEditingAngle = false
        rotateAroundAxisHandleStartDir = nil
        rotateAroundAxisLastHandle = nil
        rotateAroundAxisDragStartPoint = nil
        rotateAroundAxisPreviewIDs.removeAll()
        rotateAroundAxisPreviewEntries.removeAll()
    }

    func rotateAroundAxisBody(with id: BodyID) -> Body? {
        if let step = bodyStepEdit, case .rotateAroundAxis = step.kind {
            return step.edit.before.bodies[id]
        }
        return session.document.body(with: id)
    }

    private func rotateAroundAxisAvailableBodies() -> [Body] {
        if let step = bodyStepEdit, case .rotateAroundAxis = step.kind {
            return step.edit.before.order.compactMap { step.edit.before.bodies[$0] }
        }
        return session.document.bodies
    }

    func cancelRotateAroundAxis() {
        if let step = bodyStepEdit, case .rotateAroundAxis = step.kind {
            cancelBodyStepEdit()
            return
        }
        clearRotateAroundAxisState()
        if case .rotatingAroundAxis = mode {
            mode = .idle
        }
    }

    // MARK: - Axis & Parameter Helpers

    func setRotateAroundAxisWorld(_ axis: PatternState.Axis) {
        guard var state = rotateAroundAxisState else { return }
        let label: String
        switch axis {
        case .x: label = L("X axis")
        case .y: label = L("Y axis")
        case .z: label = L("Z axis")
        }
        let newAxis = RotateAroundAxisState.Axis(
            source: .worldAxis(axis.direction),
            point: .zero,
            direction: axis.direction,
            edge: nil,
            anchor: .zero,
            label: label
        )
        state.tapAxisLine(newAxis)
        rotateAroundAxisState = state
    }

    func setRotateAroundAxisConstruction(_ id: ConstructionAxisID) {
        guard var state = rotateAroundAxisState,
              let axis = session.document.axes.first(where: { $0.id == id && !$0.isHidden }) else {
            return
        }
        let newAxis = RotateAroundAxisState.Axis(
            source: .constructionAxis(id),
            point: axis.origin,
            direction: axis.direction,
            edge: nil,
            anchor: axis.origin,
            label: axis.name
        )
        state.tapAxisLine(newAxis)
        rotateAroundAxisState = state
    }

    func clearRotateAroundAxis() {
        rotateAroundAxisState?.clearAxis()
    }

    func setRotateAroundAxisAngle(_ degrees: Double) {
        guard var state = rotateAroundAxisState, degrees.isFinite else { return }
        state.angleDegrees = RotateAroundAxisBuild.normalizedDegrees(degrees)
        rotateAroundAxisState = state
    }

    func toggleRotateAroundAxisCopy() {
        guard var state = rotateAroundAxisState, state.canCopy else { return }
        state.copy.toggle()
        rotateAroundAxisState = state
    }

    func setRotateAroundAxisCopy(_ value: Bool) {
        guard var state = rotateAroundAxisState else { return }
        state.copy = state.canCopy ? value : false
        rotateAroundAxisState = state
    }

    // MARK: - Badges

    func rotateAroundAxisBadges() -> [RotateAroundAxisBadge] {
        guard let state = rotateAroundAxisState, let camera = cameraControl else { return [] }
        var raw: [(RotateAroundAxisBadge, CGPoint)] = []
        for (index, item) in state.items.enumerated() {
            let anchor: SIMD3<Double>
            let label: String
            let id: String
            switch item.target {
            case .body(let bodyID):
                anchor = item.anchor
                if let body = rotateAroundAxisBody(with: bodyID) {
                    label = body.name
                } else {
                    label = L("Body")
                }
                id = "item-\(index)-body-\(bodyID.raw)"
            case .face:
                anchor = item.anchor
                label = L("Face")
                id = "item-\(index)-face"
            case .edge:
                anchor = item.anchor
                label = L("Edge")
                id = "item-\(index)-edge"
            }
            guard let pt = camera.worldToScreenPoint(anchor) else { continue }
            raw.append((
                RotateAroundAxisBadge(id: id, kind: .item(index: index, target: item.target), center: pt, label: label),
                pt
            ))
        }
        if let axis = state.axis {
            let axisPoint: CGPoint? = camera.worldToScreenPoint(axis.anchor) ?? {
                guard let center = rotateAroundAxisCenter() else { return nil }
                let dir = simd_normalize(axis.direction)
                guard simd_length(dir) > 1e-12 else { return nil }
                let proj = axis.point + dir * simd_dot(center - axis.point, dir)
                return camera.worldToScreenPoint(proj)
            }()
            if let pt = axisPoint {
                let label = axis.label ?? (axis.edge != nil ? L("Edge") : L("Axis"))
                raw.append((
                    RotateAroundAxisBadge(id: "axis", kind: .axis, center: pt, label: label),
                    pt
                ))
            }
        }
        var avoiding: [CGPoint] = []
        if state.axis != nil,
           !state.items.isEmpty,
           let center = rotateAroundAxisCenter() {
            let unit = Double(camera.gizmoWorldScale(at: SIMD3<Float>(center)))
            if unit > 0,
               let handle = rotateAroundAxisHandle(unit: unit, eye: camera.cameraEyePosition),
               let startPt = camera.worldToScreenPoint(handle.point(atDegrees: 0)) {
                avoiding.append(startPt)
            }
        }
        let placed = BooleanBadgeLayout.layout(raw.map(\.1), avoiding: avoiding)
        return zip(raw, placed).map { item, pt in
            RotateAroundAxisBadge(id: item.0.id, kind: item.0.kind, center: pt, label: item.0.label)
        }
    }

    func tapRotateAroundAxisItemBadge(at index: Int) {
        rotateAroundAxisState?.tapItemBadge(at: index)
    }

    func tapRotateAroundAxisAxisBadge() {
        rotateAroundAxisState?.tapAxisBadge()
    }

    // MARK: - Handle Geometry & Drag

    func rotateAroundAxisCenter() -> SIMD3<Double>? {
        guard let state = rotateAroundAxisState, !state.items.isEmpty else { return nil }
        var sum = SIMD3<Double>.zero
        var count = 0
        for item in state.items {
            switch item.target {
            case .body(let id):
                if let body = rotateAroundAxisBody(with: id) {
                    let c = Self.worldBounds(of: body).center
                    sum += SIMD3<Double>(c.x, c.y, c.z)
                } else {
                    sum += item.anchor
                }
                count += 1
            case .face, .edge:
                sum += item.anchor
                count += 1
            }
        }
        return count > 0 ? sum / Double(count) : nil
    }

    func rotateAroundAxisHandle(unit: Double, eye: SIMD3<Double>?) -> RevolveHandleState? {
        guard let state = rotateAroundAxisState,
              let axis = state.axis,
              !state.items.isEmpty,
              unit > 0,
              let itemsCenter = rotateAroundAxisCenter() else {
            return nil
        }
        let a = simd_normalize(axis.direction)
        guard simd_length(a) > 1e-12 else { return nil }

        let ringCenter = axis.point + a * simd_dot(itemsCenter - axis.point, a)
        let offset = itemsCenter - ringCenter
        let perp = offset - a * simd_dot(offset, a)
        let dist = simd_length(perp)
        let onAxisThreshold = max(1e-4, unit * 0.25)
        let minRadius = max(unit * 1.4, 1.0)

        let radial: SIMD3<Double>
        let radius: Double
        if rotateAroundAxisDrag != nil, let locked = rotateAroundAxisHandleStartDir {
            let clean = locked - a * simd_dot(locked, a)
            radial = simd_length(clean) > 1e-12 ? simd_normalize(clean) : RevolveRingDrag.anyPerpendicular(to: a)
            radius = dist < onAxisThreshold ? minRadius : max(dist, minRadius)
        } else if dist < onAxisThreshold {
            if let eye {
                let toEye = eye - ringCenter
                let perpEye = toEye - a * simd_dot(toEye, a)
                let len = simd_length(perpEye)
                radial = len > 1e-6 ? perpEye / len : RevolveRingDrag.anyPerpendicular(to: a)
            } else {
                radial = RevolveRingDrag.anyPerpendicular(to: a)
            }
            radius = minRadius
        } else {
            radial = perp / dist
            radius = max(dist, minRadius)
        }

        let halfSpan = max(Self.defaultAxisLength(for: session.document) * 0.5, radius * 1.25)
        let handle = RevolveHandleState(
            center: ringCenter,
            axis: a,
            radial: radial,
            radius: radius,
            angle: state.angleDegrees,
            isValid: state.failureMessage == nil,
            axisStart: ringCenter - a * halfSpan,
            axisEnd: ringCenter + a * halfSpan
        )
        rotateAroundAxisLastHandle = handle
        return handle
    }

    func beginRotateAroundAxisDrag(at screenPoint: CGPoint, handle: RevolveHandleState) -> Bool {
        guard let state = rotateAroundAxisState, state.axis != nil, !state.items.isEmpty else {
            return false
        }
        rotateAroundAxisHandleStartDir = handle.radial
        rotateAroundAxisLastHandle = handle
        rotateAroundAxisDragStartPoint = screenPoint
        rotateAroundAxisDragTangent = {
            guard let camera = cameraControl,
                  let a = camera.worldToScreenPoint(handle.handlePoint),
                  let b = camera.worldToScreenPoint(
                      handle.handlePoint + handle.tangent(atDegrees: handle.angle) * max(handle.radius * 0.05, 1e-6)
                  ) else {
                return CGVector(dx: 1, dy: 0)
            }
            let dx = b.x - a.x
            let dy = b.y - a.y
            let len = hypot(dx, dy)
            return len > 1e-3 ? CGVector(dx: dx / len, dy: dy / len) : CGVector(dx: 1, dy: 0)
        }()
        let ray = rotateAroundAxisDragRay(at: screenPoint, handle: handle)
        rotateAroundAxisDrag = RevolveRingDrag(
            center: handle.center,
            axis: handle.axis,
            radial: handle.radial,
            radius: handle.radius,
            startValue: state.angleDegrees,
            grabOrigin: ray.origin,
            grabDirection: ray.direction,
            snapToGrid: AppSettings.shared.snapToGrid,
            limit: 360
        )
        return true
    }

    func updateRotateAroundAxisDrag(to screenPoint: CGPoint) {
        guard var drag = rotateAroundAxisDrag,
              let handle = rotateAroundAxisLastHandle else { return }
        let ray = rotateAroundAxisDragRay(at: screenPoint, handle: handle)
        let raw = drag.update(
            rayOrigin: ray.origin,
            rayDirection: ray.direction,
            screenAlong: ray.screenAlong
        )
        rotateAroundAxisDrag = drag
        let snapped = GridScale.snapRotation(raw, snapToGrid: AppSettings.shared.snapToGrid)
        setRotateAroundAxisAngle(snapped)
    }

    func endRotateAroundAxisDrag() {
        rotateAroundAxisDrag = nil
        rotateAroundAxisHandleStartDir = nil
        rotateAroundAxisDragStartPoint = nil
    }

    private func rotateAroundAxisDragRay(
        at screenPoint: CGPoint,
        handle: RevolveHandleState
    ) -> (origin: SIMD3<Double>, direction: SIMD3<Double>, screenAlong: Double) {
        let a = simd_normalize(handle.axis)
        let startPt = rotateAroundAxisDragStartPoint ?? screenPoint
        let worldPerPt = worldPerPoint
        let dx = Double(screenPoint.x - startPt.x)
        let dy = Double(screenPoint.y - startPt.y)
        let screenAlong = (dx * Double(rotateAroundAxisDragTangent.dx)
            + dy * Double(rotateAroundAxisDragTangent.dy)) * worldPerPt

        if let camera = cameraControl,
           let centerPt = camera.worldToScreenPoint(handle.center) {
            let r = simd_normalize(handle.radial - a * simd_dot(handle.radial, a))
            let t = simd_cross(a, r)
            let step = max(handle.radius, 1.0)
            if let uPt = camera.worldToScreenPoint(handle.center + r * step),
               let vPt = camera.worldToScreenPoint(handle.center + t * step) {
                let m00 = Double(uPt.x - centerPt.x)
                let m10 = Double(uPt.y - centerPt.y)
                let m01 = Double(vPt.x - centerPt.x)
                let m11 = Double(vPt.y - centerPt.y)
                let det = m00 * m11 - m01 * m10
                if abs(det) > 1.0 {
                    var x = (m11 * Double(screenPoint.x - centerPt.x) - m01 * Double(screenPoint.y - centerPt.y)) / det
                    var y = (-m10 * Double(screenPoint.x - centerPt.x) + m00 * Double(screenPoint.y - centerPt.y)) / det
                    let guess = handle.center + (r * x + t * y) * step
                    if let gPt = camera.worldToScreenPoint(guess) {
                        let ex = Double(screenPoint.x - gPt.x)
                        let ey = Double(screenPoint.y - gPt.y)
                        x += (m11 * ex - m01 * ey) / det
                        y += (-m10 * ex + m00 * ey) / det
                    }
                    let planePoint = handle.center + (r * x + t * y) * step
                    let eye = camera.cameraEyePosition ?? (handle.center + (camera.cameraSide ?? a) * 1000)
                    let dir = simd_normalize(planePoint - eye)
                    if abs(simd_dot(dir, a)) >= RevolveRingDrag.edgeOnCosine {
                        return (eye, dir, screenAlong)
                    }
                }
            }
            let perpDir = RevolveRingDrag.anyPerpendicular(to: a)
            return (handle.center - perpDir * 100, perpDir, screenAlong)
        }

        let perpDir = RevolveRingDrag.anyPerpendicular(to: a)
        return (handle.center - perpDir * 100, perpDir, dx * worldPerPt)
    }

    // MARK: - Tap & Double-Tap Routing

    func handleRotateAroundAxisTap(ray: Ray) {
        guard var state = rotateAroundAxisState else { return }
        if handleRotateAroundAxisEdgeTap(ray: ray, bodyEdgesOnly: false) {
            return
        }
        if let hit = HitTester.pickBody(ray: ray, in: rotateAroundAxisPickScene()),
           let body = rotateAroundAxisBody(with: hit.bodyID),
           !body.isHidden,
           worldFacePlane(bodyID: hit.bodyID, triangleIndex: hit.triangleIndex) != nil,
           let triangles = pickedFaceTriangles(body: body, seedTriangle: hit.triangleIndex) {
            let faceItem = MixedPick.FaceItem(
                bodyID: body.id,
                meshRevision: body.meshRevision,
                triangles: triangles
            )
            let hitPoint = SIMD3<Double>(
                Double(hit.worldPoint.x),
                Double(hit.worldPoint.y),
                Double(hit.worldPoint.z)
            )
            state.tapFace(faceItem, anchor: hitPoint)
            rotateAroundAxisState = state
        }
    }

    func handleRotateAroundAxisDoubleTap(ray: Ray) {
        guard var state = rotateAroundAxisState else { return }
        if handleRotateAroundAxisEdgeTap(ray: ray, bodyEdgesOnly: true) {
            return
        }
        if let hit = HitTester.pickBody(ray: ray, in: rotateAroundAxisPickScene()),
           let body = rotateAroundAxisBody(with: hit.bodyID),
           !body.isHidden {
            let hitPoint = SIMD3<Double>(
                Double(hit.worldPoint.x),
                Double(hit.worldPoint.y),
                Double(hit.worldPoint.z)
            )
            state.doubleTapBody(body.id, anchor: hitPoint)
            rotateAroundAxisState = state
            return
        }
        cameraControl?.fitScene()
    }

    @discardableResult
    private func handleRotateAroundAxisEdgeTap(ray: Ray, bodyEdgesOnly: Bool) -> Bool {
        guard var state = rotateAroundAxisState else { return false }

        if let hit = constructionLineHit(
            .edge,
            ray: ray,
            tolerance: constructionPickTolerance,
            includeWorldAxes: !bodyEdgesOnly,
            hidden: .visibleFirst
        ), case let .edge(start, end, at) = hit.pick {
            switch hit.source {
            case .worldAxis(let dir):
                if !bodyEdgesOnly {
                    let label = abs(dir.x) > 0.9 ? L("X axis") : (abs(dir.y) > 0.9 ? L("Y axis") : L("Z axis"))
                    state.tapAxisLine(RotateAroundAxisState.Axis(
                        source: hit.source,
                        point: .zero,
                        direction: dir,
                        edge: nil,
                        anchor: at,
                        label: label
                    ))
                    rotateAroundAxisState = state
                    return true
                }
            case .constructionAxis(let id):
                if !bodyEdgesOnly,
                   let axis = session.document.axes.first(where: { $0.id == id && !$0.isHidden }) {
                    state.tapAxisLine(RotateAroundAxisState.Axis(
                        source: hit.source,
                        point: axis.origin,
                        direction: axis.direction,
                        edge: nil,
                        anchor: at,
                        label: axis.name
                    ))
                    rotateAroundAxisState = state
                    return true
                }
            case .sketchEntity:
                if !bodyEdgesOnly, simd_length(end - start) > 1e-9 {
                    state.tapAxisLine(RotateAroundAxisState.Axis(
                        source: hit.source,
                        point: start,
                        direction: end - start,
                        edge: nil,
                        anchor: at,
                        label: L("Line")
                    ))
                    rotateAroundAxisState = state
                    return true
                }
            case .bodyEdge(let bodyID, _, _):
                if let body = rotateAroundAxisBody(with: bodyID),
                   !body.isHidden,
                   isolatedBodyIDs?.contains(bodyID) ?? true,
                   let edgeItem = rotateAroundAxisStraightEdgeItem(
                       body: body,
                       worldStart: start,
                       worldEnd: end,
                       worldAt: at
                   ) {
                    state.tapEdge(
                        edgeItem,
                        point: start,
                        direction: end - start,
                        anchor: at,
                        source: hit.source
                    )
                    rotateAroundAxisState = state
                    return true
                }
            case .bodyFace, .constructionPlane, .originPlane, .point:
                break
            }
        }

        if let hit = constructionLineHit(
            .curve,
            ray: ray,
            tolerance: constructionPickTolerance,
            includeWorldAxes: false,
            hidden: .visibleFirst
        ), case let .curve(points, at) = hit.pick,
           case let .bodyEdge(bodyID, _, _) = hit.source,
           let body = rotateAroundAxisBody(with: bodyID),
           !body.isHidden,
           isolatedBodyIDs?.contains(bodyID) ?? true {
            let pickHit = PickHit(
                bodyID: bodyID,
                distance: 0,
                worldPoint: SIMD3<Float>(Float(at.x), Float(at.y), Float(at.z)),
                triangleIndex: 0
            )
            let edgeItem: MixedPick.EdgeItem?
            if let chain = pickedEdgeChain(body: body, hit: pickHit, preferred: nil) {
                edgeItem = MixedPick.EdgeItem(
                    bodyID: bodyID,
                    meshRevision: body.meshRevision,
                    edges: chain
                )
            } else {
                edgeItem = rotateAroundAxisCurvedEdgeItem(body: body, worldPoints: points)
            }
            if let edgeItem {
                state.tapEdge(
                    edgeItem,
                    point: at,
                    direction: nil,
                    anchor: at,
                    source: hit.source
                )
                rotateAroundAxisState = state
                return true
            }
        }

        return false
    }

    // MARK: - Background Preview (Faces & Edges)

    private enum RotateAroundAxisPreviewOutcome: Sendable {
        case success([RotateAroundAxisPreviewEntry])
        case failure(String)
        case superseded
    }

    nonisolated static func shouldAdoptPreview(
        snapshotGen: UInt64,
        currentGen: UInt64,
        isOpen: Bool
    ) -> Bool {
        isOpen && snapshotGen == currentGen
    }

    func handleRotateAroundAxisStateChange(from oldValue: RotateAroundAxisState?) {
        guard let state = rotateAroundAxisState else {
            if oldValue != nil {
                rotateAroundAxisPreviewGen &+= 1
                rotateAroundAxisPreviewJobs.discardAll()
                PreviewKernelGate.revoke()
                rotateAroundAxisPreviewEntries.removeAll()
            }
            return
        }
        let itemsChanged = oldValue?.items != state.items
        let axisChanged = oldValue?.axis != state.axis
        let angleChanged = oldValue?.angleDegrees != state.angleDegrees
        guard oldValue == nil || itemsChanged || axisChanged || angleChanged else { return }

        if itemsChanged || axisChanged {
            rotateAroundAxisPreviewEntries.removeAll()
        }
        scheduleRotateAroundAxisPreview()
    }

    func scheduleRotateAroundAxisPreview() {
        rotateAroundAxisPreviewGen &+= 1
        let gen = rotateAroundAxisPreviewGen
        rotateAroundAxisPreviewJobs.discardAll()
        PreviewKernelGate.revoke()

        guard let state = rotateAroundAxisState,
              state.hasFaceOrEdgeItem,
              let axis = state.axis,
              !state.isNoChangeAngle else {
            rotateAroundAxisPreviewEntries.removeAll()
            if rotateAroundAxisState != nil {
                rotateAroundAxisState?.isComputing = false
                rotateAroundAxisState?.failureMessage = nil
            }
            return
        }

        let bodiesByID = Dictionary(
            uniqueKeysWithValues: rotateAroundAxisAvailableBodies().map { ($0.id, $0) }
        )
        let filtered = RotateAroundAxisBuild.filterRedundantItems(state.items, in: bodiesByID)
        var targetIDs: [BodyID] = []
        for id in Array(filtered.facesByBody.keys) + Array(filtered.edgesByBody.keys) {
            if !targetIDs.contains(id) { targetIDs.append(id) }
        }
        let targets: [RotateAroundAxisPreviewRequest.BodyDeformInput] = targetIDs.compactMap { id in
            guard let body = bodiesByID[id] else { return nil }
            return RotateAroundAxisPreviewRequest.BodyDeformInput(
                body: body,
                faces: filtered.facesByBody[id] ?? [],
                edges: filtered.edgesByBody[id] ?? []
            )
        }

        guard !targets.isEmpty else {
            rotateAroundAxisPreviewEntries.removeAll()
            rotateAroundAxisState?.isComputing = false
            rotateAroundAxisState?.failureMessage = nil
            return
        }

        rotateAroundAxisState?.isComputing = true
        let request = RotateAroundAxisPreviewRequest(
            generation: gen,
            targets: targets,
            axisPoint: axis.point,
            axisDirection: axis.direction,
            angleDegrees: state.angleDegrees
        )
        if let job = rotateAroundAxisPreviewJobs.submit(request) {
            startRotateAroundAxisPreviewJob(job)
        }
    }

    private func startRotateAroundAxisPreviewJob(_ job: PreviewJobQueue<RotateAroundAxisPreviewRequest>.Job) {
        let request = job.request
        let ticket = PreviewKernelGate.ticket()
        Task { [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) { () -> RotateAroundAxisPreviewOutcome in
                guard PreviewKernelGate.isCurrent(ticket) else { return .superseded }
                guard let copiedTargets: [RotateAroundAxisPreviewRequest.BodyDeformInput] = PreviewKernelGate.run(ticket, {
                    request.targets.map { target in
                        var copy = target
                        if let brep = target.body.brep, let deep = OCCTKernel.deepCopy(brep) {
                            copy.body.brep = deep
                        }
                        return copy
                    }
                }) else {
                    return .superseded
                }

                var built: [RotateAroundAxisPreviewEntry] = []
                built.reserveCapacity(copiedTargets.count)
                for target in copiedTargets {
                    guard PreviewKernelGate.isCurrent(ticket) else { return .superseded }
                    let result = RotateAroundAxisBuild.applyToBody(
                        body: target.body,
                        faces: target.faces,
                        edges: target.edges,
                        axisPoint: request.axisPoint,
                        axisDirection: request.axisDirection,
                        angleDegrees: request.angleDegrees
                    )
                    switch result {
                    case .exact(let handle, let warning):
                        var previewBody = target.body
                        previewBody.primitive = nil
                        guard previewBody.adoptBRep(handle) else {
                            return .failure(L("Could not build the rotated preview."))
                        }
                        built.append(RotateAroundAxisPreviewEntry(
                            bodyID: target.body.id,
                            transform: previewBody.transform,
                            render: previewBody.render,
                            edges: previewBody.edges,
                            revision: request.generation,
                            material: target.body.material,
                            warning: warning
                        ))
                    case .mesh(let mesh, let warning):
                        let render = EuclidBridge.renderMesh(from: mesh)
                        guard !render.positions.isEmpty, !render.indices.isEmpty else {
                            return .failure(L("Could not build the rotated preview."))
                        }
                        built.append(RotateAroundAxisPreviewEntry(
                            bodyID: target.body.id,
                            transform: target.body.transform,
                            render: render,
                            edges: FeatureEdgeExtractor.edges(from: render),
                            revision: request.generation,
                            material: target.body.material,
                            warning: warning
                        ))
                    case .failure(let message):
                        return .failure(message)
                    }
                }
                return .success(built)
            }.value
            self?.finishRotateAroundAxisPreviewJob(job, outcome: outcome)
        }
    }

    private func finishRotateAroundAxisPreviewJob(
        _ job: PreviewJobQueue<RotateAroundAxisPreviewRequest>.Job,
        outcome: RotateAroundAxisPreviewOutcome
    ) {
        let (show, next) = rotateAroundAxisPreviewJobs.finish(job.id)
        if let next { startRotateAroundAxisPreviewJob(next) }

        guard show,
              Self.shouldAdoptPreview(
                  snapshotGen: job.request.generation,
                  currentGen: rotateAroundAxisPreviewGen,
                  isOpen: isRotateAroundAxisOpen
              ) else {
            if rotateAroundAxisPreviewJobs.isIdle, isRotateAroundAxisOpen {
                rotateAroundAxisState?.isComputing = false
            }
            return
        }

        rotateAroundAxisState?.isComputing = rotateAroundAxisPreviewJobs.isBehind
        switch outcome {
        case .superseded:
            break
        case .success(let entries):
            var stamped: [BodyID: RotateAroundAxisPreviewEntry] = [:]
            for var entry in entries {
                rotateAroundAxisPreviewRevision &+= 1
                entry.revision = (1 << 54) | rotateAroundAxisPreviewRevision
                stamped[entry.bodyID] = entry
            }
            rotateAroundAxisPreviewEntries = stamped
            rotateAroundAxisState?.failureMessage = nil
        case .failure(let message):
            rotateAroundAxisPreviewEntries.removeAll()
            rotateAroundAxisState?.failureMessage = message
        }
    }

    // MARK: - Preview Drawables

    private func rotateAroundAxisPreviewID(for bodyID: BodyID) -> BodyID {
        if let existing = rotateAroundAxisPreviewIDs[bodyID] { return existing }
        let fresh = BodyID()
        rotateAroundAxisPreviewIDs[bodyID] = fresh
        return fresh
    }

    /// Half-span long enough for temporary tool reference axes to run across
    /// the viewport on both sides.
    private func referenceAxisHalfSpan(in scene: ViewportScene) -> Double {
        let sceneDiag: Double = if let bounds = scene.worldBounds {
            Double(simd_length(bounds.max - bounds.min))
        } else {
            0
        }
        return max(Self.defaultAxisLength(for: session.document) * 5.0, sceneDiag * 10.0, 2000.0)
    }

    /// Appends thin continuous 3D reference axes for tools that use a temporary
    /// axis (Revolve, Circular Pattern, Plane Through Edge at Angle).
    func appendToolReferenceAxes(into scene: inout ViewportScene) {
        let halfSpan = referenceAxisHalfSpan(in: scene)
        if let handle = revolveHandleState {
            let dir = simd_length(handle.axis) > 1e-9 ? simd_normalize(handle.axis) : nil
            if let dir {
                let mid = (handle.axisStart + handle.axisEnd) * 0.5
                scene.axes.append(AxisDrawable.reference(
                    start: SIMD3<Float>(mid - dir * halfSpan),
                    end: SIMD3<Float>(mid + dir * halfSpan)
                ))
            }
        }
        if isCircularPatternOpen,
           let state = circularPattern,
           (state.showsActiveRing || patternState?.circularRingDrag != nil),
           simd_length(state.axis) > 1e-9 {
            let dir = simd_normalize(state.axis)
            scene.axes.append(AxisDrawable.reference(
                start: SIMD3<Float>(state.center - dir * halfSpan),
                end: SIMD3<Float>(state.center + dir * halfSpan)
            ))
        }
        if let handle = planeAngleHandleState,
           simd_length(handle.axis) > 1e-9 {
            let dir = simd_normalize(handle.axis)
            scene.axes.append(AxisDrawable.reference(
                start: SIMD3<Float>(handle.center - dir * halfSpan),
                end: SIMD3<Float>(handle.center + dir * halfSpan)
            ))
        }
    }

    func appendRotateAroundAxisDrawables(into scene: inout ViewportScene) {
        guard let state = rotateAroundAxisState else { return }

        if let axis = state.axis {
            let dir = simd_normalize(axis.direction)
            if simd_length(dir) > 1e-12 {
                let center = rotateAroundAxisCenter() ?? axis.anchor
                let proj = axis.point + dir * simd_dot(center - axis.point, dir)
                let half = referenceAxisHalfSpan(in: scene)
                let isWorldAxis: Bool = {
                    if case .worldAxis = axis.source { return true }
                    return false
                }()
                scene.axes.append(AxisDrawable.reference(
                    start: SIMD3<Float>(proj - dir * half),
                    end: SIMD3<Float>(proj + dir * half),
                    lineWidthScale: isWorldAxis ? 1.4 : 1.0
                ))
            }
        }

        let showBodyPreview = state.axis != nil && !state.isNoChangeAngle && state.failureMessage == nil
        var faceTriangles: [SIMD3<Float>] = []
        var edgeSegments: [SIMD3<Float>] = []

        for item in state.items {
            switch item.target {
            case .body(let id):
                guard showBodyPreview, let axis = state.axis,
                      let body = rotateAroundAxisBody(with: id) else { continue }
                if !state.copy, let index = scene.bodies.firstIndex(where: { $0.id == id }) {
                    scene.bodies[index].isTranslucent = true
                    scene.bodies[index].isGhost = true
                }
                let rotatedTransform = RotateAroundAxisBuild.rotateTransform(
                    body.transform,
                    point: axis.point,
                    direction: axis.direction,
                    angleDegrees: state.angleDegrees
                )
                var preview = BodyDrawable(
                    id: rotateAroundAxisPreviewID(for: id),
                    renderMesh: body.render,
                    edges: body.edges,
                    meshRevision: body.meshRevision,
                    modelMatrix: rotatedTransform.matrixFloat,
                    baseColor: SIMD4(0.72, 0.74, 0.78, 1),
                    selectionState: SelectionStatePreview.rawValue,
                    material: body.material.map {
                        BodyMaterial(spec: $0, meshHasTexcoords: body.render.texcoords != nil)
                    }
                )
                preview.isPickable = false
                scene.bodies.append(preview)

            case .face(let face):
                guard let body = rotateAroundAxisBody(with: face.bodyID) else { continue }
                faceTriangles.append(contentsOf: Self.worldTriangles(of: body, triangles: face.triangles))

            case .edge(let edgeItem):
                guard let body = rotateAroundAxisBody(with: edgeItem.bodyID) else { continue }
                let matrix = body.transform.matrixFloat
                for edge in edgeItem.edges {
                    for p in [edge.start, edge.end] {
                        let w = matrix * SIMD4(p, 1)
                        edgeSegments.append(SIMD3<Float>(w.x, w.y, w.z))
                    }
                }
            }
        }

        if showBodyPreview {
            for (bodyID, entry) in rotateAroundAxisPreviewEntries {
                if let index = scene.bodies.firstIndex(where: { $0.id == bodyID }) {
                    scene.bodies[index].isTranslucent = true
                    scene.bodies[index].isGhost = true
                }
                var preview = BodyDrawable(
                    id: rotateAroundAxisPreviewID(for: bodyID),
                    renderMesh: entry.render,
                    edges: entry.edges,
                    meshRevision: entry.revision,
                    modelMatrix: entry.transform.matrixFloat,
                    baseColor: SIMD4(0.72, 0.74, 0.78, 1),
                    selectionState: SelectionStatePreview.rawValue,
                    material: entry.material.map {
                        BodyMaterial(spec: $0, meshHasTexcoords: entry.render.texcoords != nil)
                    }
                )
                preview.isPickable = false
                scene.bodies.append(preview)
            }
        }

        if !faceTriangles.isEmpty {
            scene.profileFills.append(SketchFillBatch(
                triangles: faceTriangles,
                color: SIMD4<Float>(0.50, 0.74, 1.0, 0.62)
            ))
        }
        if !edgeSegments.isEmpty {
            scene.sketchLines.append(SketchLineBatch(
                segments: edgeSegments,
                color: SIMD4<Float>(0.16, 0.55, 1.0, 1.0)
            ))
        }
    }

    // MARK: - Commit

    func applyRotateAroundAxis() {
        if let step = bodyStepEdit, case .rotateAroundAxis = step.kind {
            commitRotateAroundAxisStepEdit()
            return
        }
        guard let state = rotateAroundAxisState,
              state.hasPreview,
              !state.isNoChangeAngle,
              let axis = state.axis else {
            return
        }
        let title = L("Rotate Around Axis")
        let bodiesByID = Dictionary(
            uniqueKeysWithValues: session.document.bodies.map { ($0.id, $0) }
        )
        let filtered = RotateAroundAxisBuild.filterRedundantItems(state.items, in: bodiesByID)

        let bodySplit = TranslateToolState.splitBodies(
            filtered.bodies,
            hasProducer: { session.producer(of: $0) != nil }
        )
        let paramBodyRefs: [BodyRef] = bodySplit.parametric.compactMap { id in
            session.producer(of: id).map { BodyRef(producer: $0.id, bodyID: id) }
        }

        var deformBodyIDs: [BodyID] = []
        for id in Array(filtered.facesByBody.keys) + Array(filtered.edgesByBody.keys) {
            if !deformBodyIDs.contains(id) { deformBodyIDs.append(id) }
        }
        let deformSplit = TranslateToolState.splitBodies(
            deformBodyIDs,
            hasProducer: { session.producer(of: $0) != nil }
        )

        var paramFaceRefs: [FaceRef] = []
        var paramEdgeRefs: [EdgeRef] = []
        var paramDeformedIDs: [BodyID] = []
        for bodyID in deformSplit.parametric {
            guard let body = bodiesByID[bodyID],
                  let producer = session.producer(of: bodyID) else { continue }
            let bRef = BodyRef(producer: producer.id, bodyID: bodyID)
            let faceTable = session.lastNamingRevisions[body.id] == body.meshRevision
                ? session.lastFaceTables[body.id] : nil
            for item in filtered.facesByBody[bodyID] ?? [] {
                guard let seed = item.triangles.first,
                      let ref = rotateAroundAxisFaceRef(
                          on: body, seedTriangle: seed, bodyRef: bRef, faceTable: faceTable) else {
                    rotateAroundAxisPreviewEntries.removeAll()
                    rotateAroundAxisState?.isComputing = false
                    rotateAroundAxisState?.failureMessage = L("Could not record the selected face.")
                    return
                }
                paramFaceRefs.append(ref)
            }
            let edgeItems = filtered.edgesByBody[bodyID] ?? []
            if !edgeItems.isEmpty {
                let kernelNames = session.lastNamingRevisions[body.id] == body.meshRevision
                    ? session.lastKernelNames[body.id] : nil
                paramEdgeRefs.append(contentsOf: rotateAroundAxisEdgeRefs(
                    for: edgeItems, on: body, bodyRef: bRef, kernelNames: kernelNames))
            }
            paramDeformedIDs.append(bodyID)
        }

        let hasParametric = !paramBodyRefs.isEmpty || !paramFaceRefs.isEmpty || !paramEdgeRefs.isEmpty
        let paramCopy = state.copy && paramFaceRefs.isEmpty && paramEdgeRefs.isEmpty
        let outputIDs: [BodyID] = hasParametric
            ? (paramCopy ? paramBodyRefs.map { _ in BodyID() } : [BodyID()])
            : []

        var docForNames = session.document
        if hasParametric && paramCopy, var placeholder = docForNames.bodies.first {
            var taken = Set(docForNames.bodies.map(\.name))
            if taken.insert(title).inserted {
                placeholder.name = title
                docForNames.bodies.append(placeholder)
            }
            for outID in outputIDs {
                let paramName = docForNames.newBodyName(for: outID, taken: taken)
                taken.insert(paramName)
                placeholder.name = paramName
                docForNames.bodies.append(placeholder)
            }
        }

        var directCommands: [DocumentCommand] = []
        var directSelection: Set<BodyID> = []
        var usedMeshFallback = false

        if state.copy {
            for id in bodySplit.direct {
                guard let source = bodiesByID[id] else { continue }
                let payload = RotateAroundAxisBuild.BodyCopyPayload.make(
                    from: source,
                    copyName: docForNames.uniqueBodyName(base: source.name),
                    revision: docForNames.nextRevision(),
                    point: axis.point,
                    direction: axis.direction,
                    angleDegrees: state.angleDegrees
                )
                docForNames.bodies.append(payload.body)
                directCommands.append(AddBodyCommand(body: payload.body, title: title))
                directSelection.insert(payload.body.id)
            }
        } else {
            var beforeTransforms: [BodyID: Transform3D] = [:]
            var afterTransforms: [BodyID: Transform3D] = [:]
            for id in bodySplit.direct {
                guard let body = bodiesByID[id] else { continue }
                beforeTransforms[id] = body.transform
                afterTransforms[id] = RotateAroundAxisBuild.rotateTransform(
                    body.transform,
                    point: axis.point,
                    direction: axis.direction,
                    angleDegrees: state.angleDegrees
                )
                directSelection.insert(id)
            }
            if !afterTransforms.isEmpty {
                directCommands.append(TransformBodiesCommand(
                    title: title,
                    before: beforeTransforms,
                    after: afterTransforms
                ))
            }
        }

        if !deformBodyIDs.isEmpty {
            rotateAroundAxisPreviewGen &+= 1
            rotateAroundAxisPreviewJobs.discardAll()
            PreviewKernelGate.revokeAndDrain()

            let buildFailed: String? = PreviewKernelGate.run {
                for bodyID in deformSplit.direct {
                    guard let beforeBody = bodiesByID[bodyID] else { continue }
                    let result = RotateAroundAxisBuild.applyToBody(
                        body: beforeBody,
                        faces: filtered.facesByBody[bodyID] ?? [],
                        edges: filtered.edgesByBody[bodyID] ?? [],
                        axisPoint: axis.point,
                        axisDirection: axis.direction,
                        angleDegrees: state.angleDegrees
                    )
                    switch result {
                    case .exact(let handle, let warning):
                        if warning != nil { usedMeshFallback = true }
                        var afterBody = beforeBody
                        afterBody.primitive = nil
                        guard afterBody.adoptBRep(handle) else {
                            return L("Could not build the rotated geometry.")
                        }
                        directCommands.append(ReplaceBodyCommand(title: title, before: beforeBody, after: afterBody))
                        directSelection.insert(bodyID)
                    case .mesh(let mesh, let warning):
                        if warning != nil { usedMeshFallback = true }
                        let afterBody = Body(
                            id: beforeBody.id,
                            name: beforeBody.name,
                            transform: beforeBody.transform,
                            primitive: nil,
                            euclidMesh: mesh,
                            revision: beforeBody.meshRevision
                        ).keepingAppearance(of: beforeBody)
                        directCommands.append(ReplaceBodyCommand(title: title, before: beforeBody, after: afterBody))
                        directSelection.insert(bodyID)
                    case .failure(let message):
                        return message
                    }
                }

                for bodyID in deformSplit.parametric {
                    guard let body = bodiesByID[bodyID] else { continue }
                    var checkBody = body
                    if let brep = body.brep, let copy = OCCTKernel.deepCopy(brep) {
                        checkBody.brep = copy
                    }
                    let result = RotateAroundAxisBuild.applyToBody(
                        body: checkBody,
                        faces: filtered.facesByBody[bodyID] ?? [],
                        edges: filtered.edgesByBody[bodyID] ?? [],
                        axisPoint: axis.point,
                        axisDirection: axis.direction,
                        angleDegrees: state.angleDegrees
                    )
                    switch result {
                    case .exact(_, let warning), .mesh(_, let warning):
                        if warning != nil { usedMeshFallback = true }
                    case .failure(let message):
                        return message
                    }
                }
                return nil
            }

            if let failure = buildFailed {
                rotateAroundAxisPreviewEntries.removeAll()
                rotateAroundAxisState?.isComputing = false
                rotateAroundAxisState?.failureMessage = failure
                return
            }
        }

        clearRotateAroundAxisState()

        if hasParametric {
            let design = RotateAroundAxisDesign(
                bodies: paramBodyRefs,
                faces: paramFaceRefs,
                edges: paramEdgeRefs,
                axisPoint: axis.point,
                axisDirection: axis.direction,
                angle: Expr(value: state.angleDegrees),
                copy: paramCopy
            )
            let node = FeatureNode(
                name: title,
                kind: .rotateAroundAxis(design: design),
                outputBodyIDs: outputIDs
            )
            let paramSelection: Set<BodyID> = paramCopy
                ? Set(outputIDs)
                : Set(paramBodyRefs.map(\.bodyID)).union(paramDeformedIDs)
            let resultSelection = directSelection.union(paramSelection)
            session.recordAndRebuild([node], extra: directCommands, title: title, mode: .inline)
            selection = resultSelection
            mode = resultSelection.count == 1 ? .selected(resultSelection.first!) : .idle
            if usedMeshFallback {
                showNotice(BooleanToolText.meshWarning)
            }
            session.save()
        } else if !directCommands.isEmpty {
            session.perform(directCommands.count == 1
                ? directCommands[0]
                : CompositeCommand(title: title, commands: directCommands))
            selection = directSelection
            mode = directSelection.count == 1 ? .selected(directSelection.first!) : .idle
            if usedMeshFallback {
                showNotice(BooleanToolText.meshWarning)
            }
            session.save()
        } else {
            mode = .idle
        }
    }

    func rotateAroundAxisFaceRef(
        on source: Body,
        seedTriangle seed: Int,
        bodyRef: BodyRef,
        faceTable: FaceTable?
    ) -> FaceRef? {
        guard let face = FaceTopology.planarFace(in: source.render, seedTriangle: seed) else { return nil }
        let n = SIMD3<Double>(Double(face.normal.x), Double(face.normal.y), Double(face.normal.z))
        var area = abs(Profile.signedArea(face.outline))
        for hole in face.holes { area -= abs(Profile.signedArea(hole)) }
        let signature = FaceSignature(
            kind: .planar,
            normal: n,
            centroid: face.origin,
            area: max(area, 0),
            planeOffset: simd_dot(n, face.origin)
        )
        let role: FaceRole
        if case .primitive(let spec, _)? = session.document.features.node(bodyRef.producer)?.kind,
           case .box = spec {
            role = .boxFace(Self.boxFace(for: n))
        } else {
            role = .derived(index: 0)
        }
        let elementName = faceTable?.entries.first { $0.triangles.contains(seed) }?.elementName
        return FaceRef(
            body: bodyRef,
            creator: bodyRef.producer,
            role: role,
            signature: signature,
            elementName: elementName
        )
    }

    func rotateAroundAxisEdgeRefs(
        for items: [MixedPick.EdgeItem],
        on source: Body,
        bodyRef: BodyRef,
        kernelNames: [Int: ElementName]?
    ) -> [EdgeRef] {
        let edgeNames: [Int: EdgeName]
        let brepForNames: BRepHandle?
        let tolerance: Double
        if let brep = source.brep,
           let kernelNames, !kernelNames.isEmpty {
            edgeNames = ElementNaming.edgeNames(
                adjacency: OCCTKernel.edgeFaceAdjacency(brep),
                names: kernelNames
            )
            brepForNames = brep
            tolerance = OCCTKernel.matchTolerance(for: brep)
        } else {
            edgeNames = [:]
            brepForNames = nil
            tolerance = 0
        }

        var refs: [EdgeRef] = []
        var seenKernelEdges = Set<Int>()
        for item in items {
            for edge in item.edges {
                if let k = edge.kernelEdge, !seenKernelEdges.insert(k).inserted {
                    continue
                }
                let faceNames: EdgeName?
                if let brep = brepForNames {
                    if let k = edge.kernelEdge {
                        faceNames = edgeNames[k]
                    } else {
                        let mid = edge.midpoint
                        let idx = OCCTKernel.nearestEdgeIndex(
                            brep,
                            to: SIMD3(Double(mid.x), Double(mid.y), Double(mid.z)),
                            tolerance: tolerance
                        )
                        faceNames = idx.flatMap { edgeNames[$0] }
                    }
                } else {
                    faceNames = nil
                }
                refs.append(EdgeRef(
                    body: bodyRef,
                    signature: EdgeTopology.signature(of: edge),
                    faceNames: faceNames
                ))
            }
        }
        return refs
    }

    // MARK: - Helpers

    private func rotateAroundAxisPickScene() -> ViewportScene {
        let previewIDs = Set(rotateAroundAxisPreviewIDs.values)
        var picks = ViewportScene()
        picks.bodies = scene.bodies.filter {
            !previewIDs.contains($0.id) && $0.isPickable && !$0.isTranslucent
        }
        for id in rotateAroundAxisBodyIDs {
            if picks.bodies.contains(where: { $0.id == id }) { continue }
            guard let body = rotateAroundAxisBody(with: id),
                  !body.isHidden && (isolatedBodyIDs?.contains(body.id) ?? true) else { continue }
            picks.bodies.append(BodyDrawable(
                id: body.id,
                renderMesh: body.render,
                edges: nil,
                meshRevision: body.meshRevision,
                modelMatrix: body.transform.matrixFloat,
                baseColor: .zero
            ))
        }
        return picks
    }

    func rotateAroundAxisFaceCenter(body: Body, triangles: [Int]) -> SIMD3<Double>? {
        let mesh = body.render
        let matrix = body.transform.matrixFloat
        var sum = SIMD3<Double>.zero
        var count = 0
        for t in triangles where t >= 0 && t < mesh.triangleCount {
            for k in 0..<3 {
                let idx = Int(mesh.indices[t * 3 + k])
                guard idx < mesh.positions.count else { continue }
                let w = matrix * SIMD4(mesh.positions[idx], 1)
                sum += SIMD3<Double>(Double(w.x), Double(w.y), Double(w.z))
                count += 1
            }
        }
        return count > 0 ? sum / Double(count) : nil
    }

    func rotateAroundAxisEdgeInfo(
        body: Body,
        edgeItem: MixedPick.EdgeItem
    ) -> (anchor: SIMD3<Double>, straightLine: (point: SIMD3<Double>, direction: SIMD3<Double>)?, source: ConstructionSource)? {
        guard !edgeItem.edges.isEmpty else { return nil }
        let matrix = body.transform.matrixFloat
        func world(_ p: SIMD3<Float>) -> SIMD3<Double> {
            let w = matrix * SIMD4(p, 1)
            return SIMD3<Double>(Double(w.x), Double(w.y), Double(w.z))
        }
        var worldPoints: [SIMD3<Double>] = []
        var midpointSum = SIMD3<Double>.zero
        for edge in edgeItem.edges {
            let s = world(edge.start)
            let e = world(edge.end)
            worldPoints.append(s)
            worldPoints.append(e)
            midpointSum += (s + e) * 0.5
        }
        let anchor = midpointSum / Double(edgeItem.edges.count)
        let first = worldPoints[0]
        let endA = worldPoints.max(by: { simd_length_squared($0 - first) < simd_length_squared($1 - first) }) ?? first
        let endB = worldPoints.max(by: { simd_length_squared($0 - endA) < simd_length_squared($1 - endA) }) ?? endA
        let length = simd_length(endB - endA)
        if length > 1e-9 {
            let u = (endB - endA) / length
            let tolerance = max(1e-5, length * 1e-3)
            let isStraight = worldPoints.allSatisfy { p in
                simd_length((p - endA) - u * simd_dot(p - endA, u)) <= tolerance
            }
            if isStraight {
                let source = ConstructionSource.bodyEdge(
                    body.id,
                    points: [endA, endB],
                    meshRevision: body.meshRevision
                )
                return ((endA + endB) * 0.5, (endA, u), source)
            }
        }
        let source = ConstructionSource.bodyEdge(
            body.id,
            points: worldPoints,
            meshRevision: body.meshRevision
        )
        return (anchor, nil, source)
    }

    private func rotateAroundAxisStraightEdgeItem(
        body: Body,
        worldStart: SIMD3<Double>,
        worldEnd: SIMD3<Double>,
        worldAt: SIMD3<Double>
    ) -> MixedPick.EdgeItem? {
        let edges = EdgeTopology.selectableEdges(from: body.render)
        let inverse = simd_inverse(body.transform.matrixFloat)
        func localPoint(_ world: SIMD3<Double>) -> SIMD3<Float> {
            let w = SIMD4<Float>(Float(world.x), Float(world.y), Float(world.z), 1)
            let l = inverse * w
            return SIMD3<Float>(l.x, l.y, l.z)
        }
        let lStart = localPoint(worldStart)
        let lEnd = localPoint(worldEnd)
        let lAt = localPoint(worldAt)
        let segVec = lEnd - lStart
        let segLen = simd_length(segVec)
        guard segLen > 1e-7 else { return nil }
        let u = segVec / segLen
        let tol = max(Float(1e-4), segLen * 1e-3)

        let collinear = edges.filter { edge in
            func onSegment(_ p: SIMD3<Float>) -> Bool {
                let rel = p - lStart
                let along = simd_dot(rel, u)
                let perp = simd_length(rel - u * along)
                return perp <= tol && along >= -tol && along <= segLen + tol
            }
            return onSegment(edge.start) && onSegment(edge.end)
        }
        if !collinear.isEmpty {
            return MixedPick.EdgeItem(
                bodyID: body.id,
                meshRevision: body.meshRevision,
                edges: collinear
            )
        }
        if let nearest = edges.min(by: {
            Self.pointSegmentDistance(lAt, $0.start, $0.end) < Self.pointSegmentDistance(lAt, $1.start, $1.end)
        }) {
            var graph = ConstructionEdgeGraph(edges: edges)
            if let idx = edges.firstIndex(where: { simd_length($0.midpoint - nearest.midpoint) < 1e-5 }) {
                let run = graph.path(through: idx, in: Set(graph.chain(from: idx, maxTurnDegrees: 1)))
                let picked = run.pieces.map { edges[$0] }
                if !picked.isEmpty {
                    return MixedPick.EdgeItem(
                        bodyID: body.id,
                        meshRevision: body.meshRevision,
                        edges: picked
                    )
                }
            }
            return MixedPick.EdgeItem(
                bodyID: body.id,
                meshRevision: body.meshRevision,
                edges: [nearest]
            )
        }
        let fallback = SelectableEdge(
            start: lStart,
            end: lEnd,
            normalA: SIMD3<Float>(0, 0, 1),
            normalB: SIMD3<Float>(0, 0, 1),
            isConvex: true
        )
        return MixedPick.EdgeItem(
            bodyID: body.id,
            meshRevision: body.meshRevision,
            edges: [fallback]
        )
    }

    private func rotateAroundAxisCurvedEdgeItem(
        body: Body,
        worldPoints: [SIMD3<Double>]
    ) -> MixedPick.EdgeItem? {
        guard worldPoints.count >= 2 else { return nil }
        let inverse = simd_inverse(body.transform.matrixFloat)
        let localPoints: [SIMD3<Float>] = worldPoints.map { world in
            let w = SIMD4<Float>(Float(world.x), Float(world.y), Float(world.z), 1)
            let l = inverse * w
            return SIMD3<Float>(l.x, l.y, l.z)
        }
        let segments = zip(localPoints, localPoints.dropFirst()).map { a, b in
            SelectableEdge(
                start: a,
                end: b,
                normalA: SIMD3<Float>(0, 0, 1),
                normalB: SIMD3<Float>(0, 0, 1),
                isConvex: true
            )
        }
        return MixedPick.EdgeItem(
            bodyID: body.id,
            meshRevision: body.meshRevision,
            edges: segments
        )
    }
}
