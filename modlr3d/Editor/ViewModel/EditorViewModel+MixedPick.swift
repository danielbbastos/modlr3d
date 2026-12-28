//
//  EditorViewModel+MixedPick.swift
//  modlr3d
//
//  Selecting several edges, faces and bodies together: the passive pick,
//  the taps that extend it, and where it settles after each change.
//

import Foundation
import simd

/// Edges and faces picked on named bodies while no tool is armed on them.
/// Body-local geometry, so it is only good for the mesh it was picked on.
nonisolated struct MixedPick: Equatable, Sendable {
    /// One tap's edge: the whole tangent chain it picks.
    struct EdgeItem: Equatable, Sendable {
        var bodyID: BodyID
        var meshRevision: UInt64
        var edges: [SelectableEdge]
    }

    /// One tap's face: its triangles in the body's render mesh.
    struct FaceItem: Equatable, Sendable {
        var bodyID: BodyID
        var meshRevision: UInt64
        var triangles: [Int]
    }

    var edges: [EdgeItem] = []
    var faces: [FaceItem] = []

    var isEmpty: Bool { edges.isEmpty && faces.isEmpty }

    /// Bodies with something picked on them.
    var bodyIDs: Set<BodyID> { Set(edges.map(\.bodyID)).union(faces.map(\.bodyID)) }

    /// Edges as a person counts them, body by body: a hole rim is one edge.
    var edgeCount: Int {
        Dictionary(grouping: edges, by: \.bodyID).values.reduce(0) {
            $0 + EdgeTopology.distinctEdgeCount($1.flatMap(\.edges))
        }
    }

    var faceCount: Int { faces.count }

    /// Picked twice, an edge leaves; else it joins.
    mutating func toggle(_ item: EdgeItem) {
        if let index = edges.firstIndex(where: { $0.bodyID == item.bodyID && Self.overlaps($0.edges, item.edges) }) {
            edges.remove(at: index)
        } else {
            edges.append(item)
        }
    }

    mutating func toggle(_ item: FaceItem) {
        let picked = Set(item.triangles)
        if let index = faces.firstIndex(where: { $0.bodyID == item.bodyID && Set($0.triangles) == picked }) {
            faces.remove(at: index)
        } else {
            faces.append(item)
        }
    }

    /// Without the items whose body changed or is gone: `revisions` holds
    /// each live body's mesh revision.
    func pruned(revisions: [BodyID: UInt64]) -> MixedPick {
        MixedPick(edges: edges.filter { revisions[$0.bodyID] == $0.meshRevision },
                  faces: faces.filter { revisions[$0.bodyID] == $0.meshRevision })
    }

    static func overlaps(_ a: [SelectableEdge], _ b: [SelectableEdge]) -> Bool {
        a.contains { e in b.contains { simd_length($0.midpoint - e.midpoint) < 1e-4 } }
    }
}

extension EditorMode {
    /// The modes a passive pick lives in: nothing armed.
    var holdsMixedPick: Bool {
        switch self {
        case .idle, .selected, .editingPrimitive: true
        default: false
        }
    }
}

extension EditorViewModel {
    /// The picked edges, without those whose body changed.
    var pickedEdges: [MixedPick.EdgeItem] { livePick.edges }
    var pickedFaces: [MixedPick.FaceItem] { livePick.faces }

    /// `mixedPick` less the items whose body changed (meshRevision) or is gone.
    var livePick: MixedPick {
        guard !mixedPick.isEmpty else { return mixedPick }
        let ids = mixedPick.bodyIDs
        var revisions: [BodyID: UInt64] = [:]
        for body in session.document.bodies where ids.contains(body.id) {
            revisions[body.id] = body.meshRevision
        }
        return mixedPick.pruned(revisions: revisions)
    }

    func pruneMixedPick() {
        let live = livePick
        if live != mixedPick { mixedPick = live }
    }

    /// The rail's count under Cancel selection while nothing is armed:
    /// "1 plane, 2 edges, 1 body". Nil with nothing picked.
    var selectionCountText: String? {
        guard mode.holdsMixedPick else { return nil }
        let pick = livePick
        return SelectionCountText.text(
            planes: selectedPlane != nil ? 1 : 0,
            shapes: modelSketchEntityCount,
            edges: pick.edgeCount,
            faces: pick.faceCount,
            bodies: selection.count
        )
    }

    /// Subtitle under Cancel selection on the selection rail: shows the
    /// single selected body's name when it is the only selection, otherwise
    /// falls back to the mixed count text.
    var selectionRailSubtitle: String? {
        let shapeCount: Int = {
            if modelSketchEntityCount > 0 { return modelSketchEntityCount }
            if case .rotatingAroundAxis = mode, let baselines = rotateAxisState?.sketchBaselines {
                return baselines.reduce(0) { $0 + $1.ids.count }
            }
            return 0
        }()
        let planeCount = (selectedPlane != nil || translatePlaneID != nil || rotateAxisState?.planeBaseline != nil) ? 1 : 0
        if selection.count == 1, planeCount == 0, shapeCount == 0,
           livePick.isEmpty, let id = selection.first {
            return session.document.body(with: id)?.name ?? L("1 body")
        }
        return SelectionCountText.text(
            planes: planeCount,
            shapes: shapeCount,
            edges: livePick.edgeCount,
            faces: livePick.faceCount,
            bodies: selection.count
        )
    }

    /// Keeps `selectionOrder` in step, and drops the passive pick when the
    /// selection is replaced or cleared from anywhere but the pick itself.
    func selectionChanged(from old: Set<BodyID>) {
        let kept = selectionOrder.filter { selection.contains($0) }
        var known = Set(kept)
        var order = kept
        for body in session.document.bodies where selection.contains(body.id) && !known.contains(body.id) {
            order.append(body.id)
            known.insert(body.id)
        }
        order += selection.subtracting(known).sorted { $0.raw.uuidString < $1.raw.uuidString }
        if order != selectionOrder { selectionOrder = order }
        if !mixedPickWriting, !mixedPick.isEmpty, !selection.isStrictSuperset(of: old) {
            mixedPick = MixedPick()
        }
    }

    // MARK: - What is picked, armed tools included

    /// The whole bodies and the edges and faces picked, counting what an
    /// edge or face tool armed at zero holds. Nil while anything else owns
    /// the taps, or an armed tool has a size pending.
    func currentMixedState() -> (bodies: Set<BodyID>, pick: MixedPick)? {
        switch mode {
        case .idle, .selected, .editingPrimitive:
            return (selection, livePick)
        case .faceSelected(let id):
            // An open History step's faces are on its body as it was before it.
            guard let context = toolContext, context.stepEdit == nil,
                  !isComputingFaceCommit, extrudeDragAnchor == nil,
                  abs(context.distance ?? 0) <= 1e-4, context.angle == nil,
                  !faceMoveActive, !faceScaleActive, !faceRotateActive,
                  let body = session.document.body(with: id) else { return nil }
            let sets = context.offsetTargets.isEmpty ? [context.faceTriangles] : context.offsetTargets.map(\.triangles)
            var pick = MixedPick()
            for triangles in sets where !triangles.isEmpty {
                pick.faces.append(.init(bodyID: id, meshRevision: body.meshRevision, triangles: triangles))
            }
            return pick.isEmpty ? nil : ([], pick)
        case .pickingBlendEdges:
            guard blendEditingFeature == nil, blendKindOpen, abs(blendValue) < 1e-9,
                  !isComputingBlendCommit, !isDraggingBlendSize, !isSettlingBlendDrag,
                  let id = blendBodyID, !blendSelectedEdges.isEmpty,
                  let body = session.document.body(with: id) else { return nil }
            var pick = MixedPick()
            var remaining = blendSelectedEdges
            while let seed = remaining.first {
                var chain = EdgeTopology.smoothChain(containing: seed, in: blendSelectedEdges)
                if !chain.contains(where: { simd_length($0.midpoint - seed.midpoint) < 1e-4 }) { chain.append(seed) }
                remaining.removeAll { e in chain.contains { simd_length($0.midpoint - e.midpoint) < 1e-4 } }
                pick.edges.append(.init(bodyID: id, meshRevision: body.meshRevision, edges: chain))
            }
            return ([], pick)
        default:
            return nil
        }
    }

    // MARK: - Taps

    /// An extending tap (Selection Extension, or a Pencil or finger tap
    /// once something is picked): add or take away a body, an edge or a
    /// face. False when the tap means what it meant before.
    func handleMixedPickTap(ray: Ray) -> Bool {
        guard !visualizeActive, !fingerTapIgnored else { return false }
        pruneMixedPick()
        guard let state = currentMixedState() else { return false }
        let armed = !mode.holdsMixedPick
        let hasParts = !state.pick.isEmpty
        let touch = tapInput != .pointer
        let settingExtends = AppSettings.shared.selectionExtension.extends(shift: tapShiftHeld)
        guard settingExtends || (touch && (hasParts || !state.bodies.isEmpty || selectedPlane != nil)) else { return false }

        let onBody = HitTester.pickBody(ray: ray, in: scene)
        // Sketch lines, fills and images in front keep their taps.
        let depth = onBody?.distance ?? .infinity
        if sketchOutlineHit(ray: ray, occluderDepth: depth) != nil { return false }
        if let fill = profileHit(ray: ray), fill.distance <= depth * 1.001 + 1e-2 { return false }
        if let image = imageHit(ray: ray), image.distance < depth { return false }
        if mode.holdsMixedPick,
           let planeHit = PlanePicking.pick(ray: ray, tiles: constructionPlaneTiles),
           let planeID = planeHit.tile.planeID,
           planeHit.distance < depth - 1e-3 {
            selectedPlaneID = selectedPlaneID == planeID ? nil : planeID
            return true
        }

        // The armed blend keeps every tap beside a body as today: one beside
        // an unpicked edge of its body adds it, any other ends the tool.
        if case .pickingBlendEdges = mode, onBody == nil { return false }
        let beside = onBody == nil ? edgeBesideBody(ray: ray) : nil
        if beside != nil, bodyToExtendBeside(ray: ray) == nil { return false }
        guard let hit = onBody ?? beside?.hit,
              let body = session.document.body(with: hit.bodyID) else { return false }

        // Whole bodies only.
        if !hasParts && !armed {
            // The setting's taps toggle bodies as they always have.
            if settingExtends { mixedPickBeforeTap = state; return false }
            var bodies = state.bodies
            if bodies.contains(hit.bodyID) {
                // The only one: drill in to its face or edge.
                guard bodies.count > 1 else { return false }
                bodies.remove(hit.bodyID)
            } else {
                bodies.insert(hit.bodyID)
            }
            mixedPickBeforeTap = state
            settleMixedPick(bodies: bodies, pick: state.pick, anchor: hit.bodyID)
            return true
        }

        mixedPickBeforeTap = state
        // The armed blend's own body: a face takes its edges, an edge toggles.
        if case .pickingBlendEdges = mode, hit.bodyID == blendBodyID { return false }
        // Armed Offset Face: another face of its body joins it.
        if case .faceSelected(let id) = mode, id == hit.bodyID, onBody != nil,
           !tapIsNearBodyEdge(hit: hit, body: body), toggleOffsetFace(hit: hit) {
            return true
        }

        var pick = state.pick
        if onBody == nil || tapIsNearBodyEdge(hit: hit, body: body) {
            guard let chain = pickedEdgeChain(body: body, hit: hit, preferred: beside?.edge) else {
                mixedPickBeforeTap = nil
                return false
            }
            pick.toggle(MixedPick.EdgeItem(bodyID: body.id, meshRevision: body.meshRevision, edges: chain))
        } else if let triangles = pickedFaceTriangles(body: body, seedTriangle: hit.triangleIndex) {
            pick.toggle(MixedPick.FaceItem(bodyID: body.id, meshRevision: body.meshRevision, triangles: triangles))
        } else {
            mixedPickBeforeTap = nil
            return false
        }
        settleMixedPick(bodies: state.bodies, pick: pick, anchor: nil)
        return true
    }

    /// An extending double-tap (Pencil, or the mouse with the setting): the
    /// whole body under it joins or leaves, the rest of the pick stays as it
    /// was before the double-tap's first tap. No camera move.
    func handleMixedPickDoubleTap(ray: Ray) -> Bool {
        guard tapInput != .finger, let before = mixedPickBeforeTap else { return false }
        mixedPickBeforeTap = nil
        guard let hit = HitTester.pickBody(ray: ray, in: scene) else { return false }
        var bodies = before.bodies
        if bodies.contains(hit.bodyID) { bodies.remove(hit.bodyID) } else { bodies.insert(hit.bodyID) }
        // Items whose body changed since cannot come back.
        var revisions: [BodyID: UInt64] = [:]
        for body in session.document.bodies { revisions[body.id] = body.meshRevision }
        settleMixedPick(bodies: bodies, pick: before.pick.pruned(revisions: revisions), anchor: hit.bodyID)
        return true
    }

    // MARK: - Settling

    /// Point the editor at a pick: nothing → idle; bodies only → selected;
    /// edges of one body only → the blend armed as an edge tap leaves it;
    /// faces of one body only → Offset Face on them all; else passive.
    func settleMixedPick(bodies: Set<BodyID>, pick: MixedPick, anchor: BodyID?) {
        mixedPickWriting = true
        defer { mixedPickWriting = false }
        if case .pickingBlendEdges = mode { resetBlendState() }
        cancelTool()
        let pickBodies = pick.bodyIDs
        if pick.isEmpty {
            mixedPick = MixedPick()
            selection = bodies
            updateModeForSelection(anchor: anchor)
            return
        }
        if bodies.isEmpty, pickBodies.count == 1, let id = pickBodies.first,
           let body = session.document.body(with: id) {
            if pick.faces.isEmpty {
                mixedPick = MixedPick()
                selection = [id]
                beginBlend(.fillet)
                blendBodyID = id
                blendSelectedEdges = pick.edges.flatMap(\.edges)
                blendSelectionBRepID = body.brep.map(ObjectIdentifier.init)
                blendKindOpen = true
                blendValue = 0
                updateBlendPreview()
                return
            }
            if pick.edges.isEmpty, armOffsetFace(body: body, faces: pick.faces) {
                mixedPick = MixedPick()
                return
            }
        }
        mixedPick = pick
        selection = bodies
        if let first = anchor.flatMap({ bodies.contains($0) ? $0 : nil }) ?? selectionOrder.first {
            mode = .selected(first)
        } else {
            mode = .idle
        }
    }

    /// Offset Face armed on every face given. False for a body without
    /// surfaces to offset.
    private func armOffsetFace(body: Body, faces: [MixedPick.FaceItem]) -> Bool {
        guard let seed = faces.first?.triangles.first,
              let context = offsetFaceContext(body: body, seedTriangle: seed) else { return false }
        selection = [body.id]
        toolContext = context
        faceMoveActive = false
        faceScaleActive = false
        faceRotateActive = false
        mode = .faceSelected(body.id)
        for face in faces.dropFirst() {
            guard let triangle = face.triangles.first else { continue }
            _ = toggleOffsetFace(hit: PickHit(bodyID: body.id, distance: 0, worldPoint: .zero,
                                              triangleIndex: triangle))
        }
        return true
    }

    // MARK: - What a tap picks

    /// The tangent chain of the edge nearest the tap, body-local.
    func pickedEdgeChain(body: Body, hit: PickHit, preferred: SelectableEdge?) -> [SelectableEdge]? {
        let edges = EdgeTopology.selectableEdges(from: body.render)
        let inverse = simd_inverse(body.transform.matrixFloat)
        let local4 = inverse * SIMD4(hit.worldPoint, 1)
        let local = SIMD3<Float>(local4.x, local4.y, local4.z)
        guard let nearest = preferred ?? edges.min(by: {
            Self.pointSegmentDistance(local, $0.start, $0.end) < Self.pointSegmentDistance(local, $1.start, $1.end)
        }) else { return nil }
        let chain = EdgeTopology.smoothChain(containing: nearest, in: edges)
        return chain.isEmpty ? [nearest] : chain
    }

    /// The face a tap picks, as Offset Face takes it, else the smooth curved
    /// region or the flat face under it.
    func pickedFaceTriangles(body: Body, seedTriangle: Int) -> [Int]? {
        if OCCTKernel.useOCCTAsSourceOfTruth, body.brep != nil,
           let target = OffsetFaceKit.target(in: body.render, seedTriangle: seedTriangle) {
            return target.triangles
        }
        let planar = FaceTopology.planarFace(in: body.render, seedTriangle: seedTriangle)
        if let smooth = FaceTopology.smoothRegion(in: body.render, seedTriangle: seedTriangle), smooth.isCurved,
           planar.map({ $0.triangles.count < smooth.triangles.count }) ?? true {
            return smooth.triangles
        }
        return planar?.triangles
    }

    // MARK: - Drawing

    /// The passive pick, drawn as the armed tools draw theirs: faces in the
    /// selected-face blue, edges as vivid blue lines.
    func appendMixedPickHighlights(to scene: inout ViewportScene) {
        guard mode.holdsMixedPick else { return }
        let pick = livePick
        guard !pick.isEmpty else { return }
        var triangles: [SIMD3<Float>] = []
        var segments: [SIMD3<Float>] = []
        for face in pick.faces {
            guard let body = session.document.body(with: face.bodyID) else { continue }
            let mesh = body.render
            let matrix = body.transform.matrixFloat
            for t in face.triangles where t < mesh.triangleCount {
                for k in 0..<3 {
                    let w = matrix * SIMD4(mesh.positions[Int(mesh.indices[t * 3 + k])], 1)
                    triangles.append(SIMD3(w.x, w.y, w.z))
                }
            }
        }
        for item in pick.edges {
            guard let body = session.document.body(with: item.bodyID) else { continue }
            let matrix = body.transform.matrixFloat
            for edge in item.edges {
                for p in [edge.start, edge.end] {
                    let w = matrix * SIMD4(p, 1)
                    segments.append(SIMD3(w.x, w.y, w.z))
                }
            }
        }
        if !triangles.isEmpty {
            scene.profileFills.append(SketchFillBatch(triangles: triangles, color: SIMD4(0.50, 0.74, 1.0, 0.62)))
        }
        if !segments.isEmpty {
            scene.sketchLines.append(SketchLineBatch(segments: segments, color: SIMD4(0.16, 0.55, 1.0, 1)))
        }
    }
}
