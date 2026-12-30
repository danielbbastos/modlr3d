//
//  EditorViewModel+TranslateTool.swift
//  modlr3d
//
//  Interactive Translate tool runtime: point-to-point picking with see-through
//  snap dots, face-hint revealing, live placement preview with translucent
//  original ghost, and single-undo parametric/direct commits.
//

import Foundation
import simd

extension EditorViewModel {
    nonisolated static let maxTranslateDotsPerBody = 300

    // MARK: - Lifecycle

    func beginTranslatePick() {
        if selection.isEmpty, let plane = selectedPlane {
            let planeID = plane.id
            cancelTransientPicks()
            cancelTool()
            axisEntryPart = nil
            scaleEntryActive = false
            translateTool = TranslateToolState(planeID: planeID)
            mode = .translating
            return
        }
        guard !selection.isEmpty else { return }
        let kept = selectionOrder.filter(selection.contains)
        let remaining = selection.filter { !kept.contains($0) }
            .sorted { $0.raw.uuidString < $1.raw.uuidString }
        let ordered = kept + remaining
        cancelTransientPicks()
        cancelTool()
        axisEntryPart = nil
        scaleEntryActive = false
        translateTool = TranslateToolState(bodies: ordered)
        selection = Set(ordered)
        warmTranslateDots(for: ordered)
        mode = .translating
    }

    func beginFaceTranslate(bodyID: BodyID) {
        translateTool = TranslateToolState(faceBodyID: bodyID)
        translateRevealedFace = nil
        translatePreviewIDs.removeAll()
        translateBodyDotsCache.removeAll()
        if let triangle = toolContext?.faceTriangles.first,
           let body = translateBody(bodyID) {
            translateFaceHost = constructionHost(body: body, triangle: triangle)
        } else {
            translateFaceHost = nil
        }
    }

    func endFaceTranslateCleanup() {
        restoreFaceMovePreview()
        if translateTool?.isFaceTarget == true {
            translateTool = nil
            translateFaceHost = nil
            translateRevealedFace = nil
            translatePreviewIDs.removeAll()
            translateBodyDotsCache.removeAll()
        }
    }

    func syncFaceTranslatePreview() {
        guard let state = translateTool, state.isFaceTarget else { return }
        if state.hasPreview, let delta = state.delta {
            if faceMoveSession == nil {
                guard beginFaceMove() else { return }
            }
            applyFaceMovePreview(delta: SIMD3<Float>(Float(delta.x), Float(delta.y), Float(delta.z)))
        } else {
            restoreFaceMovePreview()
        }
    }

    func cancelTranslate() {
        if isFaceTranslateActive {
            faceMoveActive = false
            cancelTool()
            return
        }
        if let step = bodyStepEdit, case .translate = step.kind {
            cancelBodyStepEdit()
            return
        }
        let restorePlaneID = translateTool?.planeID
        translateTool = nil
        translateFaceHost = nil
        translateRevealedFace = nil
        translatePreviewIDs.removeAll()
        translateBodyDotsCache.removeAll()
        if case .translating = mode {
            mode = .idle
            if let restorePlaneID { selectedPlaneID = restorePlaneID }
        }
    }

    func translateBody(_ id: BodyID) -> Body? {
        if let s = faceMoveSession, s.bodyID == id {
            return s.source
        }
        if let step = bodyStepEdit, case .translate = step.kind {
            return step.edit.before.bodies[id]
        }
        return sceneBodies.first(where: { $0.id == id })
    }

    // MARK: - Options & pruning

    func setTranslateActiveSlot(_ slot: TranslateToolState.Slot) {
        guard var state = translateTool else { return }
        state.activate(slot)
        translateTool = state
    }

    func toggleTranslateCopy() {
        guard var state = translateTool else { return }
        state.toggleCopy()
        translateTool = state
    }

    func setTranslateCopy(_ copy: Bool) {
        guard var state = translateTool else { return }
        state.setCopy(copy)
        translateTool = state
    }

    func removeTranslateBody(_ id: BodyID) {
        guard var state = translateTool else { return }
        state.removeBody(id)
        translateTool = state
        if bodyStepEdit == nil {
            selection = Set(state.bodies)
        }
    }

    func clearTranslatePoint(_ slot: TranslateToolState.Slot) {
        guard var state = translateTool else { return }
        state.clearPoint(slot)
        translateTool = state
        syncFaceTranslatePreview()
    }

    func translateToolBodyNames(_ ids: [BodyID]) -> [String] {
        ids.map { id in
            translateBody(id)?.name ?? L("Body")
        }
    }

    func pruneTranslateTool(live: Set<BodyID>) {
        guard let state = translateTool else { return }
        if let faceBodyID = state.faceBodyID {
            if !live.contains(faceBodyID) {
                cancelTranslate()
            }
            return
        }
        if let planeID = state.planeID {
            if !session.document.planes.contains(where: { $0.id == planeID }) {
                cancelTranslate()
            }
            return
        }
        let before: [BodyID: Body]
        if let step = bodyStepEdit, case .translate = step.kind {
            before = step.edit.before.bodies
        } else {
            before = [:]
        }
        let pruned = state.pruned(keeping: live.union(before.keys))
        if pruned.bodies.isEmpty {
            cancelTranslate()
            return
        }
        if pruned != state {
            translateTool = pruned
            if bodyStepEdit == nil {
                selection = Set(pruned.bodies)
            }
        }
        warmTranslateDots(for: pruned.bodies)
    }

    // MARK: - Snap dots & caching

    nonisolated static func cylinderCenter(
        of cyl: FaceTopology.CylindricalFace,
        transform: Transform3D
    ) -> SIMD3<Double> {
        transform.applying(to: cyl.baseCenter + cyl.axisDir * (cyl.height * 0.5))
    }

    func translateFlatFaceCenters(of body: Body) -> [SIMD3<Double>] {
        if let cached = translateFlatFaceCenterCache[body.id],
           cached.revision == body.meshRevision,
           cached.transform == body.transform {
            return cached.points
        }
        let faces = FaceTopology.enumerateFaces(in: body.render)
        var centers = faces.planar.map { face in
            Self.bodyFaceReference(context: faceContext(body: body, face: face), body: body).origin
        }
        for cyl in faces.cylindrical {
            centers.append(Self.cylinderCenter(of: cyl, transform: body.transform))
        }
        translateFlatFaceCenterCache[body.id] = (body.meshRevision, body.transform, centers)
        return centers
    }

    func translateDots(for body: Body) -> [SIMD3<Double>] {
        if let cached = translateBodyDotsCache[body.id],
           cached.revision == body.meshRevision,
           cached.transform == body.transform {
            return cached.points
        }
        let notable = notablePoints(of: body)
        var points: [SIMD3<Double>] = []
        var buckets: [SIMD3<Int64>: [SIMD3<Double>]] = [:]
        func appendUnique(_ candidate: SIMD3<Double>) -> Bool {
            let key = SIMD3<Int64>(
                MeshQuantize.key64(candidate.x, inverseQuantum: 1e3),
                MeshQuantize.key64(candidate.y, inverseQuantum: 1e3),
                MeshQuantize.key64(candidate.z, inverseQuantum: 1e3)
            )
            for dx in Int64(-1)...1 {
                for dy in Int64(-1)...1 {
                    for dz in Int64(-1)...1 {
                        if let list = buckets[key &+ SIMD3(dx, dy, dz)],
                           list.contains(where: { simd_length($0 - candidate) <= 1e-3 }) {
                            return true
                        }
                    }
                }
            }
            points.append(candidate)
            if points.count > Self.maxTranslateDotsPerBody {
                return false
            }
            buckets[key, default: []].append(candidate)
            return true
        }
        for p in notable where !appendUnique(p) {
            translateBodyDotsCache[body.id] = (body.meshRevision, body.transform, [])
            return []
        }
        for p in translateFlatFaceCenters(of: body) where !appendUnique(p) {
            translateBodyDotsCache[body.id] = (body.meshRevision, body.transform, [])
            return []
        }
        translateBodyDotsCache[body.id] = (body.meshRevision, body.transform, points)
        return points
    }

    func warmTranslateDots(for ids: [BodyID]) {
        for id in ids {
            guard let body = translateBody(id) else { continue }
            _ = translateDots(for: body)
        }
    }

    func isTranslateHostCurrent(_ host: ConstructionPointHost) -> Bool {
        guard let body = translateBody(host.bodyID) else { return false }
        return !body.isHidden && body.meshRevision == host.meshRevision
    }

    var translatePointMarkers: [PointMarker] {
        guard let state = translateTool else { return [] }
        var hints: [SIMD3<Double>] = []
        if state.isFaceTarget {
            if let host = translateFaceHost, isTranslateHostCurrent(host) {
                hints.append(contentsOf: host.hints)
            }
        } else {
            for id in state.bodies {
                guard let body = translateBody(id), !body.isHidden else { continue }
                hints.append(contentsOf: translateDots(for: body))
            }
        }
        if let revealed = translateRevealedFace, isTranslateHostCurrent(revealed) {
            hints.append(contentsOf: revealed.hints)
        }
        let picked = [state.start, state.end].compactMap { $0 }
        return Self.hintMarkers(hints, clearOf: picked, showsThrough: true)
            + picked.map { PointMarker(position: $0, style: .picked, onTop: true) }
    }

    // MARK: - Picking & taps

    func translatePickScene(_ state: TranslateToolState) -> ViewportScene {
        var own = Set(state.bodies).union(translatePreviewIDs.values)
        if let faceBodyID = state.faceBodyID { own.insert(faceBodyID) }
        var picks = ViewportScene()
        picks.bodies = scene.bodies.filter { !own.contains($0.id) && $0.isPickable && !$0.isTranslucent }
        let ownedIDs = state.faceBodyID.map { [$0] } ?? state.bodies
        for id in ownedIDs {
            guard let body = translateBody(id),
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

    func translateEditRefusal(_ id: BodyID) -> String? {
        guard let step = bodyStepEdit, case .translate = step.kind else { return nil }
        let featureID = step.edit.featureID
        if booleanProducer(of: id, before: featureID) != nil { return nil }
        if featureNode(owning: id) != nil {
            return L("Pick a body created before this Translate in the history.")
        }
        return L("Only a body created by a feature can be in this Translate — this one is an import or copy.")
    }

    private func translateGroundGridPoint(to ray: Ray) -> SIMD3<Double>? {
        let plane = workPlane ?? gridPosition.plane
        guard let t = ray.intersect(planePoint: SIMD3<Float>(plane.origin),
                                    planeNormal: SIMD3<Float>(plane.normal)) else {
            return nil
        }
        let world = ray.point(at: t)
        let local = plane.toLocal(SIMD3<Double>(world))
        let g = gridSpacingMM
        let snappedLocal = SIMD2<Double>(
            GridScale.snap(local.x, step: g),
            GridScale.snap(local.y, step: g)
        )
        return plane.toWorld(snappedLocal)
    }

    private func translateRevealedHost(body: Body, triangle: Int) -> ConstructionPointHost {
        var host = constructionHost(body: body, triangle: triangle)
        if let cyl = FaceTopology.cylindricalFace(in: body.render, seedTriangle: triangle) {
            let center = Self.cylinderCenter(of: cyl, transform: body.transform)
            if !host.hints.contains(where: { simd_length($0 - center) <= 1e-3 }),
               host.hints.count < Self.maximumConstructionHints {
                host.hints.append(center)
            }
        }
        return host
    }

    nonisolated static func translateNearestPoint<T>(
        ray: Ray,
        reach: Double,
        candidates: [(value: T, point: SIMD3<Double>)]
    ) -> T? {
        let origin = SIMD3<Double>(ray.origin)
        let direction = simd_normalize(SIMD3<Double>(ray.direction))
        var best: (value: T, distance: Double, depth: Double)?
        for candidate in candidates {
            let p = candidate.point
            let t = simd_dot(p - origin, direction)
            guard t > 0 else { continue }
            let d = simd_length(p - origin - direction * t)
            guard d <= reach else { continue }
            if let current = best {
                let closer = d < current.distance - 1e-6
                let tiedButNearer = abs(d - current.distance) <= 1e-6 && t < current.depth
                guard closer || tiedButNearer else { continue }
            }
            best = (candidate.value, d, t)
        }
        return best?.value
    }

    private func translateCandidateDots(for state: TranslateToolState) -> [SIMD3<Double>] {
        var dots: [SIMD3<Double>] = []
        if state.isFaceTarget {
            if let host = translateFaceHost, isTranslateHostCurrent(host) {
                dots.append(contentsOf: host.hints)
            }
        } else {
            for id in state.bodies {
                guard let body = translateBody(id), !body.isHidden else { continue }
                dots.append(contentsOf: translateDots(for: body))
            }
        }
        if let revealed = translateRevealedFace, isTranslateHostCurrent(revealed) {
            dots.append(contentsOf: revealed.hints)
        }
        for sketch in session.document.sketches where !sketch.isHidden {
            for local in SnapEngine.snapPoints(of: sketch) {
                dots.append(sketch.plane.toWorld(local))
            }
        }
        return dots
    }

    func handleTranslateToolTap(ray: Ray) {
        guard var state = translateTool else { return }
        let pickScene = translatePickScene(state)
        let bodyHit = HitTester.pickBody(ray: ray, in: pickScene)
        let reach = Self.constructionTapSnapReach * worldPerPoint

        // Picked Start/End dots always toggle off before slot rules run.
        var pickedCandidates: [(TranslateToolState.Slot, SIMD3<Double>)] = []
        if let start = state.start { pickedCandidates.append((.start, start)) }
        if let end = state.end { pickedCandidates.append((.end, end)) }
        if let tappedSlot = Self.translateNearestPoint(
            ray: ray, reach: reach, candidates: pickedCandidates
        ) {
            state.tapPickedPoint(tappedSlot)
            translateTool = state
            syncFaceTranslatePreview()
            return
        }

        if state.active == .bodies {
            if let bodyHit {
                let wasPresent = state.bodies.contains(bodyHit.bodyID)
                if !wasPresent, let refusal = translateEditRefusal(bodyHit.bodyID) {
                    errorMessage = refusal
                    return
                }
                state.toggleBody(bodyHit.bodyID)
                if !wasPresent {
                    warmTranslateDots(for: [bodyHit.bodyID])
                }
                translateTool = state
                if bodyStepEdit == nil {
                    selection = Set(state.bodies)
                }
            }
            return
        }

        let dotCandidates = translateCandidateDots(for: state).map { (value: $0, point: $0) }
        if let dot = Self.translateNearestPoint(
            ray: ray, reach: reach, candidates: dotCandidates
        ) {
            if state.active == .start || state.active == .end {
                state.setPoint(dot)
                translateTool = state
                syncFaceTranslatePreview()
            }
            return
        }

        if let bodyHit {
            if let body = translateBody(bodyHit.bodyID) {
                translateRevealedFace = translateRevealedHost(body: body, triangle: bodyHit.triangleIndex)
            }
            return
        }

        switch state.active {
        case .start:
            if state.planeID != nil, let gridPt = translateGroundGridPoint(to: ray) {
                state.setPoint(gridPt)
                translateTool = state
                syncFaceTranslatePreview()
            }
        case .end:
            if state.end == nil, let gridPt = translateGroundGridPoint(to: ray) {
                state.setPoint(gridPt)
                translateTool = state
                syncFaceTranslatePreview()
            }
        case .none:
            if state.canApply {
                applyTranslateTool()
            }
        case .bodies:
            break
        }
    }

    func handleTranslateToolDoubleTap(ray: Ray) {
        guard var state = translateTool else { return }
        let pickScene = translatePickScene(state)
        if let bodyHit = HitTester.pickBody(ray: ray, in: pickScene) {
            if state.planeID == nil && !state.isFaceTarget {
                let wasPresent = state.bodies.contains(bodyHit.bodyID)
                if !wasPresent, let refusal = translateEditRefusal(bodyHit.bodyID) {
                    errorMessage = refusal
                    return
                }
                state.toggleBody(bodyHit.bodyID)
                if !wasPresent {
                    warmTranslateDots(for: [bodyHit.bodyID])
                }
                translateTool = state
                if bodyStepEdit == nil {
                    selection = Set(state.bodies)
                }
            }
        } else {
            cameraControl?.fitScene()
        }
    }

    // MARK: - Preview drawables

    private func translatePreviewID(for bodyID: BodyID) -> BodyID {
        if let existing = translatePreviewIDs[bodyID] { return existing }
        let fresh = BodyID()
        translatePreviewIDs[bodyID] = fresh
        return fresh
    }

    func appendTranslateToolDrawables(to scene: inout ViewportScene) {
        guard let state = translateTool else { return }
        if let revealed = translateRevealedFace,
           isTranslateHostCurrent(revealed),
           let body = translateBody(revealed.bodyID) {
            appendFaceHintFill(body: body, triangles: revealed.triangles, into: &scene)
        }
        if state.isFaceTarget { return }
        guard state.hasPreview, let delta = state.delta else { return }
        if let planeID = state.planeID,
           let cp = session.document.planes.first(where: { $0.id == planeID }) {
            var moved = cp.plane
            moved.origin += delta
            appendPlaneQuad(
                moved, size: cp.size,
                fill: SIMD4(0.0, 0.52, 1.0, 0.22),
                border: SIMD4(0.0, 0.52, 1.0, 1),
                into: &scene
            )
            return
        }
        for id in state.bodies {
            if !state.copy, let index = scene.bodies.firstIndex(where: { $0.id == id }) {
                scene.bodies[index].isTranslucent = true
                scene.bodies[index].isGhost = true
            }
            guard let body = translateBody(id) else { continue }
            var placed = body.transform
            placed.translation += delta
            var drawable = BodyDrawable(
                id: translatePreviewID(for: id),
                renderMesh: body.render,
                edges: body.edges,
                meshRevision: body.meshRevision,
                modelMatrix: placed.matrixFloat,
                baseColor: SIMD4(0.72, 0.74, 0.78, 1),
                selectionState: SelectionStatePreview.rawValue
            )
            drawable.isPickable = false
            scene.bodies.append(drawable)
        }
    }

    // MARK: - Commit

    func applyTranslateTool() {
        if let step = bodyStepEdit, case .translate = step.kind {
            commitTranslateStepEdit()
            return
        }
        guard let state = translateTool,
              state.canApply,
              let start = state.start,
              let end = state.end,
              let delta = state.delta
        else { return }

        if state.isFaceTarget {
            if faceMoveSession == nil, !beginFaceMove() {
                var updated = state
                updated.failureMessage = L("Couldn't move that face")
                translateTool = updated
                return
            }
            let outcome = commitFaceMove(
                worldDelta: delta,
                warnOnMeshFallback: true,
                keepToolOpen: false,
                minDistance: TranslateToolState.equalPointTolerance
            )
            if outcome == .failed || outcome == .negligible {
                var updated = state
                updated.failureMessage = L("Couldn't move the face to that point")
                translateTool = updated
            }
            return
        }

        translateTool = nil
        translateRevealedFace = nil
        translatePreviewIDs.removeAll()
        translateBodyDotsCache.removeAll()
        mode = .idle

        let title = state.copy ? L("Translate Copy") : L("Translate")

        if let planeID = state.planeID,
           let before = session.document.planes.first(where: { $0.id == planeID }) {
            var moved = before.plane
            moved.origin += delta
            if state.copy {
                let clone = ConstructionPlane(plane: moved, size: before.size)
                session.perform(AddConstructionPlaneCommand(plane: clone, title: title))
                selectedPlaneID = clone.id
            } else {
                var after = before
                after.plane = moved
                session.perform(UpdateConstructionPlaneCommand(
                    title: title, id: planeID, before: before, after: after))
                selectedPlaneID = planeID
            }
            session.save()
            return
        }

        let split = TranslateToolState.splitBodies(state.bodies, hasProducer: { session.producer(of: $0) != nil })
        let refs: [BodyRef] = split.parametric.compactMap { id in
            session.producer(of: id).map { BodyRef(producer: $0.id, bodyID: id) }
        }
        let outputIDs: [BodyID] = !refs.isEmpty ? (state.copy ? refs.map { _ in BodyID() } : [BodyID()]) : []

        var docForNames = session.document
        if !refs.isEmpty && state.copy, var placeholder = docForNames.bodies.first {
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

        var extra: [DocumentCommand] = []
        var directSelection: Set<BodyID> = []

        if state.copy {
            for id in split.direct {
                guard let body = session.document.body(with: id) else { continue }
                var placed = body.transform
                placed.translation += delta
                var clone = Body(
                    id: BodyID(),
                    name: docForNames.uniqueBodyName(base: body.name),
                    transform: placed,
                    render: body.render,
                    edges: body.edges,
                    revision: docForNames.nextRevision()
                )
                clone.primitive = body.primitive
                clone.euclid = body.euclid
                clone.brep = body.brep
                clone.material = body.material
                clone.faceMaterials = body.faceMaterials
                docForNames.bodies.append(clone)
                extra.append(AddBodyCommand(body: clone, title: title))
                directSelection.insert(clone.id)
            }
        } else {
            var before: [BodyID: Transform3D] = [:]
            var after: [BodyID: Transform3D] = [:]
            for id in split.direct {
                guard let body = session.document.body(with: id) else { continue }
                before[id] = body.transform
                var placed = body.transform
                placed.translation += delta
                after[id] = placed
                directSelection.insert(id)
            }
            if !after.isEmpty {
                extra.append(TransformBodiesCommand(title: title, before: before, after: after))
            }
        }

        if !refs.isEmpty {
            let design = TranslateDesign(bodies: refs, start: start, end: end, copy: state.copy)
            let node = FeatureNode(name: title, kind: .translate(design: design), outputBodyIDs: outputIDs)
            let paramSelection: Set<BodyID> = state.copy ? Set(outputIDs) : Set(refs.map(\.bodyID))
            let resultSelection = directSelection.union(paramSelection)
            session.recordAndRebuild([node], extra: extra, title: title, mode: .inline)
            selection = resultSelection
            mode = resultSelection.count == 1 ? .selected(resultSelection.first!) : .idle
            session.save()
        } else if !extra.isEmpty {
            session.perform(extra.count == 1 ? extra[0] : CompositeCommand(title: title, commands: extra))
            selection = directSelection
            mode = directSelection.count == 1 ? .selected(directSelection.first!) : .idle
            session.save()
        }
    }
}
