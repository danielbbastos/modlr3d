//
//  EditorViewModel+CircularPattern.swift
//  modlr3d
//
//  Pattern – Circular on bodies: one or more sources copied around a draggable
//  3D pivot centre and axis (one of three orthogonal rings, a construction
//  axis or a recorded line), with on-canvas badges for Angle Type, Angle,
//  Quantity and Orientation, plus optional boolean Result. The values and
//  rules are `CircularPatternState`; this file opens the tool, previews it,
//  routes taps and drags to it, and writes the result (a new step, or the
//  reopened step edited in place).
//

import Foundation
import simd
import Euclid

/// A drag on one of Circular Pattern's curved ring arrows.
struct CircularPatternRingDrag {
    var ringIndex: Int?
    var drag: RevolveRingDrag
}

/// A circular badge value being typed: angle or quantity.
enum CircularPatternField: Equatable {
    case angle
    case quantity
}

extension EditorViewModel {

    // MARK: State

    var circularPattern: CircularPatternState? {
        get { patternState?.circular }
        set { patternState?.circular = newValue }
    }

    var isCircularPatternOpen: Bool {
        if case .patterning = mode, patternState?.circular != nil { return true }
        return false
    }

    /// A source as the tool copies it: a reopened step's as before it,
    /// else the document's.
    func circularPatternBody(_ id: BodyID) -> Body? {
        patternState?.circularBefore[id] ?? session.document.body(with: id)
    }

    /// A source's name as the document has it now, which a step's earlier
    /// bodies may not carry.
    func circularPatternBodyName(_ id: BodyID) -> String {
        session.document.body(with: id)?.name ?? circularPatternBody(id)?.name ?? L("Body")
    }

    /// The combined world bounds centre of the sources (the default pivot and
    /// Uniform-orientation reference point).
    var circularPatternSourcesCentre: SIMD3<Double>? {
        guard let state = circularPattern else { return nil }
        let bodies = state.sources.compactMap(circularPatternBody)
        guard !bodies.isEmpty else { return nil }
        return PatternBuild.worldCenter(of: bodies)
    }

    // MARK: Open

    /// Pattern – Circular on the selected bodies: pivot at their combined
    /// centre, Total 0°, 1×, Rotated, with three orthogonal rings ready to
    /// drag. The camera stays put.
    func beginCircularPattern() {
        let bodies = session.document.bodies.filter { selection.contains($0.id) }
        guard !bodies.isEmpty else { return }
        cancelTool()
        let centre = PatternBuild.worldCenter(of: bodies)
        var state = PatternState()
        state.kind = .circular
        state.bodyID = bodies[0].id
        let circular = CircularPatternState.opening(sources: bodies.map(\.id), center: centre)
        state.circular = circular
        state.circularOpened = circular
        patternState = state
        mode = .patterning
    }

    /// A circular step reopened from History: filled from what it recorded.
    func beginCircularPatternStepEdit(_ id: FeatureID, refs: [BodyRef], spec: PatternSpec,
                                      result: BooleanIntent? = nil, before: EvalState) -> Bool {
        var bodies: [BodyID: Body] = [:]
        for ref in refs + (result?.resolvedTargets ?? []) {
            guard let body = before.bodies[ref.bodyID] else { return false }
            bodies[ref.bodyID] = body
        }
        guard let first = refs.first, let source = bodies[first.bodyID] else { return false }
        closeForStepEdit()
        var state = PatternState()
        state.kind = .circular
        state.bodyID = first.bodyID
        var circular = CircularPatternState.from(spec: spec, sources: refs.map(\.bodyID), result: result)
        if case let .construction(axisID) = patternAxisChoice(for: spec) {
            circular.constructionAxisID = axisID
            circular.activeRing = nil
        }
        state.circular = circular
        state.circularOpened = circular
        state.circularBefore = bodies
        bodyStepEdit = BodyStepEdit(
            edit: bodyHistoryStepEdit(id, before: before,
                                      operands: (refs + (result?.resolvedTargets ?? [])).map(\.bodyID)),
            body: first,
            source: source,
            kind: .pattern(PatternStepState(axis: .y, constructionAxisID: circular.constructionAxisID,
                                            degrees: circular.angleDegrees)))
        patternState = state
        mode = .patterning
        showToolOptions = true
        return true
    }

    // MARK: Preview

    /// The copies, and the result once it lands. Mirrors `appendLinearPatternGhosts`.
    func appendCircularPatternGhosts(to scene: inout ViewportScene) {
        guard let state = circularPattern else { return }
        let landed = currentLinearResult
        for (index, body) in (landed?.bodies ?? []).enumerated() {
            let source = session.document.body(with: body.id) ?? circularPatternBody(body.id)
            scene.bodies.append(BodyDrawable(
                id: state.op == .union ? linearGhostID(for: body.id) : body.id,
                renderMesh: body.render, edges: body.edges,
                meshRevision: (1 << 52) | ((landed?.revision ?? 0) << 8) | UInt64(index & 0xFF),
                modelMatrix: body.transform.matrixFloat, baseColor: SIMD4(0.72, 0.74, 0.78, 1),
                selectionState: state.op != .union && state.sources.contains(body.id)
                    ? SelectionStateSelected.rawValue : SelectionStateNone.rawValue,
                material: source?.material.map {
                    BodyMaterial(spec: $0, meshHasTexcoords: body.render.texcoords != nil)
                }))
        }
        switch state.op {
        case .newBody:
            scene.bodies += circularPatternCopyDrawables(state)
        case .union:
            if landed?.bodies == nil { scene.bodies += circularPatternCopyDrawables(state) }
        case .subtract, .intersect:
            scene.bodies += circularPatternCopyDrawables(state, tint: Self.booleanSecondaryTint)
            guard state.op == .intersect, landed?.bodies != nil else { break }
            for body in state.sources.filter(state.targets.contains).compactMap(circularPatternBody) {
                scene.bodies.append(linearPatternDrawable(body, at: body.transform, tint: Self.booleanPrimaryTint))
            }
        }
    }

    private func circularPatternCopyDrawables(_ state: CircularPatternState,
                                              tint: SIMD4<Float>? = nil) -> [BodyDrawable] {
        let sourceBodies = state.sources.compactMap(circularPatternBody)
        let refPoint = PatternBuild.worldCenter(of: sourceBodies)
        let transforms = PatternKit.transforms(for: state.spec, referencePoint: refPoint).dropFirst()
        return sourceBodies.flatMap { body in
            transforms.map {
                linearPatternDrawable(body, at: Self.composedPatternTransform($0, base: body.transform), tint: tint)
            }
        }
    }

    /// The targets, once the result that stands in for them has landed.
    var circularPatternHiddenBodyIDs: Set<BodyID> {
        guard isCircularPatternOpen, let state = circularPattern, state.hasResult,
              let landed = currentLinearResult, landed.bodies != nil else { return [] }
        return Set(state.targets).subtracting(landed.kept)
    }

    // MARK: Taps

    /// While picking a center, a tap on a construction axis or body/grid point
    /// places the pivot; otherwise a tap toggles sources/targets (ignoring
    /// preview copies) and empty space applies when ready.
    func handleCircularPatternTap(ray: Ray) {
        guard var state = circularPattern else { return }
        patternState?.circularEditing = nil
        if state.pickingCenter {
            if let axis = pickCircularConstructionAxis(ray: ray) {
                state.setAxis(axis.direction, center: axis.origin, constructionAxisID: axis.id)
                state.pickingCenter = false
                circularPattern = state
                return
            }
            if let snapped = circularPatternCenterPlacement(ray: ray, reachPoints: Self.constructionTapSnapReach) {
                state.setCenter(snapped)
                circularPattern = state
            }
            return
        }
        let pickScene = state.hasResult ? circularPatternPickScene(state) : scene
        if HitTester.previewIsNearest(ray: ray, in: pickScene) { return }
        guard let hit = HitTester.pickBody(ray: ray, in: pickScene) else {
            if canApplyCircularPattern { commitPattern() }
            return
        }
        let id = hit.bodyID
        if !state.sources.contains(id), !state.targets.contains(id) || !state.hasResult {
            if let refusal = linearPatternEditRefusal(id) {
                errorMessage = refusal
                return
            }
            if let step = bodyStepEdit, let before = step.edit.before.bodies[id] {
                patternState?.circularBefore[id] = before
            }
        }
        state.tap(id)
        circularPattern = state
    }

    private func pickCircularConstructionAxis(ray: Ray) -> ConstructionAxis? {
        guard !session.document.axes.isEmpty else { return nil }
        let origin = SIMD3<Double>(Double(ray.origin.x), Double(ray.origin.y), Double(ray.origin.z))
        let dir = SIMD3<Double>(Double(ray.direction.x), Double(ray.direction.y), Double(ray.direction.z))
        let tol = Double(cameraControl?.gizmoWorldScale(at: SIMD3<Float>(circularPattern?.center ?? .zero)) ?? 1) * 0.25
        var best: (axis: ConstructionAxis, distance: Double)?
        for axis in session.document.axes where !axis.isHidden {
            let half = max(axis.length / 2, 1)
            let unit = simd_normalize(axis.direction)
            let a = axis.origin - unit * half
            let b = axis.origin + unit * half
            if let hit = RevolveAxisPicker.rayDistance(origin: origin, direction: dir,
                                                       start: a, end: b, bounded: true),
               hit.distance <= tol {
                if best == nil || hit.distance < best!.distance { best = (axis, hit.distance) }
            }
        }
        return best?.axis
    }

    private func circularPatternPickScene(_ state: CircularPatternState) -> ViewportScene {
        let picked = state.sources + state.targets.filter { !state.sources.contains($0) }
        let own = Set(picked).union(linearGhostIDs.values)
        var picks = ViewportScene()
        picks.bodies = scene.bodies.filter { !own.contains($0.id) && $0.isPickable && !$0.isTranslucent }
        for body in picked.compactMap(circularPatternBody) {
            picks.bodies.append(BodyDrawable(id: body.id, renderMesh: body.render, edges: nil,
                                             meshRevision: body.meshRevision,
                                             modelMatrix: body.transform.matrixFloat, baseColor: .zero))
        }
        picks.bodies += circularPatternCopyDrawables(state)
        return picks
    }

    /// The Result choice. Leaving New Body fills the targets with the shown
    /// bodies the originals touch.
    func setCircularPatternResult(_ op: BooleanIntent.Op) {
        guard var state = circularPattern, op != state.op else { return }
        var touching: [BodyID] = []
        if state.op == .newBody, state.targets.isEmpty,
           let box = Self.combinedBounds(state.sources.compactMap(circularPatternBody)) {
            let bounds = Euclid.Bounds(min: Vector(box.min.x, box.min.y, box.min.z),
                                       max: Vector(box.max.x, box.max.y, box.max.z))
            touching = sceneBodies.filter { body in
                !body.isHidden && (isolatedBodyIDs?.contains(body.id) ?? true)
                    && !state.sources.contains(body.id) && linearPatternEditRefusal(body.id) == nil
                    && Self.worldBounds(of: body).intersects(bounds)
            }.map(\.id)
            if let step = bodyStepEdit {
                for id in touching { patternState?.circularBefore[id] = step.edit.before.bodies[id] }
            }
        }
        state.setOp(op, touching: touching)
        circularPattern = state
    }

    func setCircularPatternPickingTargets(_ targets: Bool) {
        circularPattern?.pickingTargets = targets
    }

    func removeCircularPatternTarget(_ id: BodyID) {
        circularPattern?.targets.removeAll { $0 == id }
    }

    func setCircularPatternPickingCenter(_ picking: Bool) {
        circularPattern?.pickingCenter = picking
    }

    func resetCircularPatternCenter() {
        guard let centre = circularPatternSourcesCentre else { return }
        circularPattern?.setCenter(centre)
    }

    func pruneCircularPattern(live: Set<BodyID>) {
        guard var state = circularPattern else { return }
        let before = patternState?.circularBefore ?? [:]
        state.keepSources { live.contains($0) || before[$0] != nil }
        if state.sources.isEmpty {
            cancelPattern()
        } else if state != circularPattern {
            circularPattern = state
        } else {
            syncLinearPatternResult()
        }
    }

    /// Constrained 3D placement for the circular pattern pivot:
    /// 1. Key snap points on visible solids, faces, edges, and sketches
    ///    (corners, midpoints, circle/face centres).
    /// 2. Visible construction axes and world axes (X, Y, Z), snapped along
    ///    the axis to the grid step (and to the world origin near 0).
    /// 3. Surfaces of visible solids or construction planes.
    /// 4. The current visible grid plane (`scene.gridPlane ?? .ground`),
    ///    snapped to `gridSpacingMM` when grid snapping is on.
    /// Returns nil when `ray` misses all of the above (never floats freely in
    /// empty 3D space).
    func circularPatternCenterPlacement(ray: Ray, reachPoints: Double) -> SIMD3<Double>? {
        let surfaceHit = constructionPointHit(ray: ray, reachPoints: reachPoints)
        // 1. Key snap points on solids/sketches take highest priority.
        if let hit = surfaceHit, hit.snapped {
            return hit.point
        }

        let origin = SIMD3<Double>(ray.origin)
        let dir = simd_normalize(SIMD3<Double>(ray.direction))
        let reach = reachPoints * worldPerPoint
        let occlusionDepth: Double? = surfaceHit.map { simd_dot($0.point - origin, dir) }

        // 1b. Combined sources' centre (lets dragging back onto the body snap cleanly to its centre).
        if let bodyCentre = circularPatternSourcesCentre {
            let t = simd_dot(bodyCentre - origin, dir)
            if t > 0, simd_length(bodyCentre - origin - dir * t) <= reach {
                return bodyCentre
            }
        }

        // 2. Construction axes & world axes (X, Y, Z through origin).
        var bestAxis: (point: SIMD3<Double>, distance: Double)?
        func considerAxis(axisOrigin: SIMD3<Double>, axisDir rawDir: SIMD3<Double>,
                          halfLength: Double?, bounded: Bool) {
            guard simd_length(rawDir) > 1e-12 else { return }
            let u = simd_normalize(rawDir)
            let a = bounded ? axisOrigin - u * (halfLength ?? 1) : axisOrigin
            let b = bounded ? axisOrigin + u * (halfLength ?? 1) : axisOrigin + u
            guard let hit = RevolveAxisPicker.rayDistance(origin: origin, direction: dir,
                                                          start: a, end: b, bounded: bounded),
                  hit.distance <= reach else { return }
            if let depth = occlusionDepth, hit.rayT > depth + max(reach, 1e-3 * max(depth, 1)) { return }
            let rayPoint = origin + dir * hit.rayT
            var along = simd_dot(rayPoint - axisOrigin, u)
            if abs(along) <= reach * 0.6 {
                along = 0
            } else if AppSettings.shared.snapToGrid {
                along = GridScale.snap(along, step: gridSpacingMM)
            }
            let snapped = axisOrigin + u * along
            if bestAxis == nil || hit.distance < bestAxis!.distance {
                bestAxis = (snapped, hit.distance)
            }
        }
        for axis in session.document.axes where !axis.isHidden {
            considerAxis(axisOrigin: axis.origin, axisDir: axis.direction,
                         halfLength: max(axis.length / 2, 1), bounded: true)
        }
        for worldAxis in CircularPatternState.worldAxes {
            considerAxis(axisOrigin: .zero, axisDir: worldAxis, halfLength: nil, bounded: false)
        }
        if let bestAxis { return bestAxis.point }

        // 3. Solid or construction-plane surface hit.
        if let hit = surfaceHit {
            return hit.point
        }

        // 4. Current visible grid plane (never free 3D camera-plane floating).
        let gridPlane = scene.gridPlane ?? .worldXY
        let n = simd_normalize(gridPlane.normal)
        let denom = simd_dot(dir, n)
        guard abs(denom) > 0.05 else { return nil }
        let t = simd_dot(gridPlane.origin - origin, n) / denom
        guard t > 0, t.isFinite else { return nil }
        let rawWorld = origin + dir * t
        var local = gridPlane.toLocal(rawWorld)
        if AppSettings.shared.snapToGrid {
            let step = gridSpacingMM
            local.x = GridScale.snap(local.x, step: step)
            local.y = GridScale.snap(local.y, step: step)
        }
        return gridPlane.toWorld(local)
    }

    // MARK: Ring Layout & Drag

    /// One idle orthogonal ring handle around `state.center`.
    struct CircularIdleRing {
        var index: Int
        var handle: RevolveHandleState
    }

    /// Cosine threshold below which an idle ring plane counts as edge-on and
    /// hides until the camera orbits out of the plane.
    private static let idleRingEdgeOnCosine: Double = 0.14

    /// The three orthogonal ring handles shown around the pivot before a ring
    /// is activated (`!state.showsActiveRing`), placed in the camera-facing
    /// octant so they accompany the camera as it orbits.
    func circularPatternIdleRings(unit: Double, eye: SIMD3<Double>?) -> [CircularIdleRing] {
        guard let state = circularPattern, unit > 0 else { return [] }
        let radius = Double(GizmoScreenLayout.ringLocal) * unit
        let toEye = eye.map { $0 - state.center }
        let unitToEye = toEye.flatMap { simd_length($0) > 1e-9 ? simd_normalize($0) : nil }
        return CircularPatternState.worldAxes.enumerated().compactMap { index, axis in
            if let unitToEye, abs(simd_dot(unitToEye, axis)) < Self.idleRingEdgeOnCosine {
                return nil
            }
            let radial = CircularPatternState.facingRadial(forWorldAxis: index, eye: eye, center: state.center)
            return CircularIdleRing(
                index: index,
                handle: RevolveHandleState(
                    center: state.center, axis: axis, radial: radial, radius: radius,
                    angle: 0, isValid: true,
                    axisStart: state.center - axis * radius,
                    axisEnd: state.center + axis * radius))
        }
    }

    /// The active ring handle state (dashed orbit circle + curved arrow + badges).
    func circularPatternActiveRing(unit: Double, eye: SIMD3<Double>?) -> RevolveHandleState? {
        guard let state = circularPattern, unit > 0 else { return nil }
        let a = simd_normalize(state.axis)
        let minRadius = Double(GizmoScreenLayout.ringLocal) * unit
        let ref = circularPatternSourcesCentre ?? state.center
        let raw = ref - state.center
        let perp = raw - a * simd_dot(raw, a)
        let dist = simd_length(perp)
        let radial: SIMD3<Double>
        if let activeDrag = patternState?.circularRingDrag {
            radial = activeDrag.drag.radial
        } else if dist > 1e-6 {
            radial = perp / dist
        } else if let idx = CircularPatternState.matchingWorldAxis(a) {
            radial = CircularPatternState.facingRadial(forWorldAxis: idx, eye: eye, center: state.center)
        } else {
            radial = RevolveRingDrag.anyPerpendicular(to: a)
        }
        let radius = max(dist, minRadius)
        return RevolveHandleState(
            center: state.center, axis: a, radial: radial, radius: radius,
            angle: state.angleDegrees, isValid: true,
            axisStart: state.center - a * radius,
            axisEnd: state.center + a * radius)
    }

    /// Begin dragging either one of the 3 idle rings (`ringIndex: 0/1/2`) or
    /// the currently active ring (`ringIndex: nil`).
    func beginCircularPatternRingDrag(_ ringIndex: Int?, ray: Ray, unit: Double, eye: SIMD3<Double>?) -> Bool {
        guard var state = circularPattern, unit > 0 else { return false }
        patternState?.circularEditing = nil
        state.beginRingDrag(ringIndex)
        circularPattern = state
        guard let ring = circularPatternActiveRing(unit: unit, eye: eye) else { return false }
        let origin = SIMD3<Double>(Double(ray.origin.x), Double(ray.origin.y), Double(ray.origin.z))
        let dir = SIMD3<Double>(Double(ray.direction.x), Double(ray.direction.y), Double(ray.direction.z))
        let drag = RevolveRingDrag(
            center: ring.center, axis: ring.axis, radial: ring.radial, radius: ring.radius,
            startValue: state.angleDegrees, grabOrigin: origin, grabDirection: dir,
            snapToGrid: AppSettings.shared.snapToGrid, limit: 360)
        patternState?.circularRingDrag = CircularPatternRingDrag(ringIndex: ringIndex, drag: drag)
        return true
    }

    func updateCircularPatternRingDrag(ray: Ray, screenAlong: Double) {
        guard var drag = patternState?.circularRingDrag else { return }
        let origin = SIMD3<Double>(Double(ray.origin.x), Double(ray.origin.y), Double(ray.origin.z))
        let dir = SIMD3<Double>(Double(ray.direction.x), Double(ray.direction.y), Double(ray.direction.z))
        let value = drag.drag.update(rayOrigin: origin, rayDirection: dir, screenAlong: screenAlong)
        patternState?.circularRingDrag = drag
        guard value != circularPattern?.angleDegrees else { return }
        circularPattern?.setAngle(value, dragging: true)
    }

    func endCircularPatternRingDrag() {
        patternState?.circularRingDrag = nil
        circularPattern?.resetToIdleRing()
    }

    // MARK: Center Drag

    func beginCircularPatternCenterDrag() -> Bool {
        guard circularPattern != nil else { return false }
        patternState?.circularEditing = nil
        patternState?.circularCenterDrag = true
        return true
    }

    func updateCircularPatternCenterDrag(ray: Ray) {
        guard patternState?.circularCenterDrag == true,
              let point = circularPatternCenterPlacement(ray: ray, reachPoints: Self.constructionDragSnapReach),
              point != circularPattern?.center else { return }
        circularPattern?.setCenter(point)
    }

    func endCircularPatternCenterDrag() {
        patternState?.circularCenterDrag = false
    }

    // MARK: Values (badges and options)

    func setCircularPatternAngle(_ degrees: Double) { circularPattern?.setAngle(degrees) }
    func setCircularPatternCount(_ n: Int) { circularPattern?.setCount(n) }
    func setCircularPatternAngleType(_ type: PatternDirection.DistanceType) {
        circularPattern?.setAngleType(type)
    }
    func setCircularPatternRotateInstances(_ rotate: Bool) {
        circularPattern?.setRotateInstances(rotate)
    }

    func setCircularPatternWorldAxis(_ index: Int) {
        circularPattern?.setWorldAxis(index)
    }

    func setCircularPatternConstructionAxis(_ id: ConstructionAxisID) {
        guard let axis = session.document.axes.first(where: { $0.id == id }) else { return }
        circularPattern?.setAxis(axis.direction, center: axis.origin, constructionAxisID: id)
    }

    func stepCircularPatternAngle(up: Bool) {
        guard let angle = circularPattern?.angleDegrees else { return }
        let step = GridScale.rotationStepDegrees
        let next = GridScale.snap(angle + (up ? step : -step), step: step)
        circularPattern?.setAngle(max(-360, min(360, next)))
    }

    func stepCircularPatternCount(up: Bool) {
        guard let count = circularPattern?.count else { return }
        circularPattern?.setCount(count + (up ? 1 : -1))
    }

    func beginCircularPatternFieldEdit(_ field: CircularPatternField) {
        patternState?.circularEditing = field
    }

    func commitCircularPatternField(_ text: String) {
        guard let field = patternState?.circularEditing else { return }
        patternState?.circularEditing = nil
        guard let typed = ExpressionEvaluator.evaluate(text), typed.isFinite else {
            errorMessage = L("Couldn't read \"\(text)\" as a number.")
            return
        }
        switch field {
        case .angle:
            setCircularPatternAngle(max(-360, min(360, typed)))
        case .quantity:
            setCircularPatternCount(PatternKit.quantity(typed))
        }
    }

    // MARK: Status

    var canApplyCircularPattern: Bool {
        guard let state = circularPattern, state.canApply else { return false }
        guard state.hasResult else { return true }
        if let result = currentLinearResult { return result.bodies != nil }
        return linearResultToken != nil
    }

    var circularPatternResultStatus: BodyToolText.Status? {
        guard let state = circularPattern, state.hasResult, state.canApply else { return nil }
        guard let landed = currentLinearResult else {
            return state.op == .union && linearResultToken != nil
                ? BodyToolText.Status(text: L("Computing…"), isFailure: false) : nil
        }
        if let failure = landed.failure { return BodyToolText.Status(text: failure, isFailure: true) }
        return CircularPatternText.status(.ready(bodies: (landed.bodies?.count ?? 0) + landed.kept.count))
    }

    var circularPatternStatus: BodyToolText.Status? {
        guard let state = circularPattern else { return nil }
        if let status = circularPatternResultStatus { return status }
        return state.op == .union && state.canApply ? nil : CircularPatternText.status(state.status)
    }

    // MARK: Commit

    func commitCircularPattern() {
        guard let state = circularPattern, state.canApply else { return }
        if state.hasResult {
            guard let landed = currentLinearResult else {
                if linearResultToken != nil { isComputingLinearPattern = true }
                return
            }
            guard let bodies = landed.bodies else { return }
            if bodyStepEdit == nil {
                commitBodyPatternResult(sources: state.sources, targets: state.targets, spec: state.spec,
                                        result: state.result, landed: landed, bodies: bodies)
                return
            }
        }
        if bodyStepEdit != nil {
            commitCircularPatternStepEdit(state)
            return
        }
        let sourceBodies = state.sources.compactMap { session.document.body(with: $0) }
        let refPoint = PatternBuild.worldCenter(of: sourceBodies)
        let transforms = PatternKit.transforms(for: state.spec, referencePoint: refPoint).dropFirst()
        let (owned, _) = LinearPatternState.partition(state.sources) { featureNode(owning: $0) != nil }
        var document = session.document
        var commands: [DocumentCommand] = []
        var ids = Set(state.sources)
        var outputs: [BodyID] = []
        for id in state.sources {
            guard let body = document.body(with: id) else { continue }
            for transform in transforms {
                var copy = Body(
                    id: BodyID(), name: document.uniqueBodyName(base: body.name),
                    transform: Self.composedPatternTransform(transform, base: body.transform),
                    primitive: body.primitive, render: body.render, revision: document.nextRevision())
                copy.euclid = body.euclid
                copy.brep = body.brep
                document.bodies.append(copy)
                commands.append(AddBodyCommand(body: copy, title: L("Pattern")))
                ids.insert(copy.id)
                if owned.contains(id) { outputs.append(copy.id) }
            }
        }
        guard !commands.isEmpty else { return }
        let refs = owned.compactMap { id in featureNode(owning: id).map { BodyRef(producer: $0.id, bodyID: id) } }
        if let first = refs.first {
            let extras = Array(refs.dropFirst())
            commands.append(AppendFeatureCommand(node: FeatureNode(
                name: L("Pattern"),
                kind: .pattern(body: first, spec: state.spec, extraBodies: extras.isEmpty ? nil : extras),
                outputBodyIDs: outputs)))
        }
        session.perform(CompositeCommand(title: L("Pattern"), commands: commands))
        patternState = nil
        selection = ids
        mode = .idle
        session.save()
    }

    private func commitCircularPatternStepEdit(_ applied: CircularPatternState) {
        guard let step = bodyStepEdit,
              case let .pattern(body, recordedSpec, extras, recordedResult)? =
                session.document.features.node(step.edit.featureID)?.kind
        else {
            cancelPattern()
            return
        }
        let id = step.edit.featureID
        let opened = patternState?.circularOpened
        var state = applied
        if let opened {
            state.sources = PatternBuild.recordedOrder(applied.sources, opened.sources)
            state.targets = PatternBuild.recordedOrder(applied.targets, opened.targets)
        }
        let meshLost = currentLinearResult?.meshLost ?? false
        let recorded = [body] + (extras ?? []) + (recordedResult?.resolvedTargets ?? [])
        let ref = { (source: BodyID) -> BodyRef? in
            if let ref = recorded.first(where: { $0.bodyID == source }) { return ref }
            return self.booleanProducer(of: source, before: id).map { BodyRef(producer: $0, bodyID: source) }
        }
        let refs = state.sources.compactMap(ref)
        let result = state.result(ref: ref)
        cancelPattern()
        let unchanged = opened.map {
            $0.sources == state.sources && $0.center == state.center && $0.axis == state.axis
                && $0.angleType == state.angleType && $0.angleDegrees == state.angleDegrees
                && $0.count == state.count && $0.rotateInstances == state.rotateInstances
                && $0.op == state.op && (state.op == .newBody || $0.targets == state.targets)
        } ?? false
        guard !unchanged, !refs.isEmpty else { return }
        if let result, result.resolvedTargets.count != state.targets.count { return }
        var spec = state.spec
        // Keep exact recorded radians when the angle itself was untouched.
        if let opened, state.angleDegrees == opened.angleDegrees, state.angleType == opened.angleType {
            spec.totalAngle = recordedSpec.totalAngle
        }
        if meshLost { showNotice(BooleanToolText.meshWarning) }
        prepareForHistoryChange()
        session.editPatternFeature(id, spec: spec, sources: refs, result: .set(result)) { [weak self] in
            self?.session.save()
        }
    }
}
