//
//  DocumentSession+Persistence.swift
//  modlr3d
//
//  Extracted from DocumentSession.swift: Persistence.
//

import Foundation
import SwiftData
import Observation
import os
import simd
import Euclid

extension DocumentSession {
    func load() {
        resetRebuildQueue()
        storeIsNewerThanApp = project.formatVersion > Project.currentFormatVersion
        #if DEBUG
        OpenTiming.mark("load start")
        #endif
        var loaded = DesignDocument()
        for persisted in project.bodies {
            guard let render = try? MeshBlob.decode(persisted.meshData),
                  let transform = try? JSONDecoder().decode(Transform3D.self, from: persisted.transformData)
            else {
                unreadableRows.bodies.insert(persisted.bodyID)
                continue
            }
            // Per-COLUMN decode failures need the same protection as whole
            // rows: the row itself is fine, so it isn't in `unreadableRows`,
            // and save() would happily write the decoded `nil` back over a
            // blob it merely failed to read — losing an analytic brep, a
            // material or a primitive spec permanently (2026-08-25 review
            // round 2). Record them so save() leaves those columns alone.
            let primitive = persisted.primitiveData.flatMap { data -> PrimitiveSpec? in
                let decoded = try? JSONDecoder().decode(PrimitiveSpec.self, from: data)
                if decoded == nil { unreadableRows.bodyPrimitive.insert(persisted.bodyID) }
                return decoded
            }
            var body = Body(
                id: BodyID(raw: persisted.bodyID),
                name: persisted.name,
                transform: transform,
                primitive: primitive,
                render: render,
                revision: loaded.nextRevision()
            )
            body.isHidden = persisted.isHidden
            body.material = persisted.materialData.flatMap { data -> BodyMaterialSpec? in
                let decoded = try? JSONDecoder().decode(BodyMaterialSpec.self, from: data)
                if decoded == nil { unreadableRows.bodyMaterial.insert(persisted.bodyID) }
                return decoded
            }
            if let data = persisted.faceMaterialsData {
                if let decoded = try? JSONDecoder().decode([FaceMaterial].self, from: data) {
                    body.faceMaterials = decoded
                } else {
                    unreadableRows.bodyFaceMaterials.insert(persisted.bodyID)
                }
            }
            // Restore the analytic B-rep so a reloaded cylinder stays round and
            // can still compose booleans. An unreadable blob (truncated, or
            // written by a newer OCCT) leaves the body Euclid-only for this
            // session — the persisted render mesh is already correct — but the
            // stored blob is PRESERVED rather than overwritten with nil.
            body.brep = persisted.brepData.flatMap { data -> BRepHandle? in
                let decoded = OCCTKernel.deserialize(data)
                if decoded == nil { unreadableRows.bodyBrep.insert(persisted.bodyID) }
                return decoded
            }
            loaded.bodies.append(body)
        }
        #if DEBUG
        OpenTiming.mark("\(loaded.bodies.count) bodies decoded (mesh, brep)")
        #endif
        for persisted in project.sketches {
            if let sketch = try? JSONDecoder().decode(Sketch.self, from: persisted.sketchData) {
                loaded.sketches.append(sketch)
            } else {
                unreadableRows.sketches.insert(persisted.sketchID)
            }
        }
        #if DEBUG
        OpenTiming.mark("\(loaded.sketches.count) sketches decoded")
        #endif
        for persisted in project.planes {
            if let plane = try? JSONDecoder().decode(ConstructionPlane.self, from: persisted.planeData) {
                loaded.planes.append(plane)
            } else {
                unreadableRows.planes.insert(persisted.planeID)
            }
        }
        for persisted in project.axes {
            if let axis = try? JSONDecoder().decode(ConstructionAxis.self, from: persisted.axisData) {
                loaded.axes.append(axis)
            } else {
                unreadableRows.axes.insert(persisted.axisID)
            }
        }
        for persisted in project.images {
            if var image = try? JSONDecoder().decode(InsertedImage.self, from: persisted.infoData) {
                image.imageData = persisted.imageData
                loaded.images.append(image)
            } else {
                unreadableRows.images.insert(persisted.imageID)
            }
        }
        for persisted in project.symbols {
            if let symbol = try? JSONDecoder().decode(Symbol.self, from: persisted.symbolData) {
                loaded.symbols.append(symbol)
            } else {
                unreadableRows.symbols.insert(persisted.symbolID)
            }
        }
        // Items Manager folders (spec §11): one JSON column, absent for
        // documents that never made a folder.
        if let data = project.itemFoldersData {
            if let folders = try? JSONDecoder().decode([ItemFolder].self, from: data) {
                loaded.itemFolders = folders
            } else {
                unreadableRows.itemFolders = true
            }
        }
        // Only names: ones that don't decode are numbered afresh.
        if let data = project.removedBodyNamesData,
           let names = try? JSONDecoder().decode([String: String].self, from: data) {
            for (id, name) in names {
                if let id = UUID(uuidString: id) { loaded.removedBodyNames[BodyID(raw: id)] = name }
            }
        }
        if let data = project.pinnedMeasurementsData {
            if let pins = try? JSONDecoder().decode([PinnedMeasurement].self, from: data) {
                loaded.pinnedMeasurements = pins
            } else {
                unreadableRows.pinnedMeasurements = true
            }
        }
        if let data = project.drawingsData {
            if let drawings = try? JSONDecoder().decode([SavedDrawing].self, from: data) {
                loaded.drawings = drawings
            } else {
                unreadableRows.drawings = true
            }
        }
        if let data = project.decalsData {
            if let decals = try? JSONDecoder().decode([Decal].self, from: data) {
                loaded.decals = decals
            } else {
                unreadableRows.decals = true
            }
        }
        if let data = project.visualizationData {
            if let environment = try? JSONDecoder().decode(VisualizationEnvironment.self, from: data) {
                loaded.visualization = environment
            } else {
                unreadableRows.visualization = true
            }
        }
        // Phase D feature graph: replay order is `orderIndex` (SwiftData
        // relationships are unordered). A node whose kind blob won't decode is
        // skipped (decodeFeature -> nil), not fatal. Pre-Phase-D projects have no
        // PersistedFeature rows -> empty graph, and render from their baked
        // PersistedBody meshes until the first parametric edit.
        // The rollback marker is a positional count of active leading nodes. If a
        // node that sat BEFORE the marker fails to decode and is skipped, the
        // active prefix shrinks, so shift the marker down by the number of such
        // skips to keep it on the same logical boundary.
        #if DEBUG
        OpenTiming.mark("planes/axes/images/symbols decoded")
        #endif
        let savedMarker = project.rollbackIndex
        var skippedBeforeMarker = 0
        unreadableRows.featureTimeline = []
        unreadableRows.unreadableFeaturesBeforeMarker = []
        for (position, persisted) in project.features
            .sorted(by: { $0.orderIndex < $1.orderIndex }).enumerated() {
            if let node = decodeFeature(persisted) {
                loaded.features.nodes.append(node)
                unreadableRows.featureTimeline.append(.readable(persisted.featureID))
            } else {
                unreadableRows.features.insert(persisted.featureID)
                unreadableRows.featureTimeline.append(.unreadable(persisted.featureID))
                if let marker = savedMarker, position < marker {
                    skippedBeforeMarker += 1
                    unreadableRows.unreadableFeaturesBeforeMarker.insert(persisted.featureID)
                }
            }
        }
        // Phase D (Tranche 5) rollback marker: a scalar column on Project. Pre-
        // rollback stores have `rollbackIndex == nil` (all nodes active).
        loaded.features.rollbackIndex = savedMarker.map {
            max(0, min($0 - skippedBeforeMarker, loaded.features.nodes.count))
        }
        // Phase D variables (spec §6.6): ordered by `orderIndex` (SwiftData
        // relationships are unordered) so the creation-order resolution rule
        // survives the round-trip. Pre-tranche-3 projects have no PersistedVariable
        // rows -> empty list. `try?`-per-item is defensive symmetry with the other
        // decode loops (decodeVariable itself is non-throwing).
        for persisted in project.variables.sorted(by: { $0.orderIndex < $1.orderIndex }) {
            loaded.variables.append(decodeVariable(persisted))
        }
        document = loaded
        evalCache = EvalCache()   // a fresh memo for a freshly loaded document
        evalStateStamp &+= 1
        badgeReplayTask?.cancel()
        savedGeometry = [:]   // rows hold what was loaded, not what this session wrote
        #if DEBUG
        OpenTiming.mark("\(loaded.features.nodes.count) features decoded, load done")
        #endif
        if storeIsNewerThanApp {
            loadWarning = L("""
            This project was saved by a newer version of the app. It opens \
            read-only here — changes will not be saved. Update the app to \
            edit it.
            """)
        } else {
            // Both conditions can hold at once — report each, rather than
            // letting the row message hide which shapes lost detail.
            var parts: [String] = []
            if unreadableRows.rowCount > 0 {
                parts.append(L("""
                \(unreadableRows.rowCount) item(s) in this project couldn't be \
                read by this version of the app. They stay safely stored and \
                are hidden from the editor; nothing has been deleted.
                """))
            }
            if unreadableRows.partialBodyCount > 0 {
                parts.append(L("""
                \(unreadableRows.partialBodyCount) shape(s) opened without some \
                detail this version couldn't read. The stored data is kept \
                untouched, so nothing is lost.
                """))
            }
            loadWarning = parts.isEmpty ? nil : parts.joined(separator: "\n\n")
        }
        changeCount += 1
        // A document saved with broken refs used to reopen with NO badges,
        // because errors only existed after the first live rebuild (review
        // R4-N6). Surface them without holding the open: see below.
        scheduleLoadEvalRefresh()
        scheduleLoadKernelEdges()
    }

    /// A reopened B-rep body has its stored mesh but no kernel edges (they
    /// are not persisted, and the stored B-rep has no triangulation to read
    /// them from), so until something rebuilt it, it drew and picked crease
    /// edges: no fillet tangent edges, stray lines on curved faces. Read them
    /// off a mesh-free copy, tessellated with the same settings, off the open
    /// path; a body whose stored mesh the copy does not match keeps creases.
    func scheduleLoadKernelEdges() {
        let pending = document.bodies.compactMap { body -> (BodyID, BRepHandle, RenderMesh)? in
            guard let brep = body.brep, body.render.kernelEdgeSegments == nil else { return nil }
            return (body.id, brep, body.render)
        }
        guard !pending.isEmpty else { return }
        Task.detached(priority: .utility) { [weak self] in
            var found: [(BodyID, BRepHandle, (segments: [SIMD3<Float>], ids: [UInt32]))] = []
            for (id, brep, render) in pending {
                let data = OCCTKernel.kernelEdgeData(from: brep, remesh: true)
                if let matched = RenderMesh.matchingKernelEdgeData(data, on: render) {
                    found.append((id, brep, matched))
                }
            }
            guard !found.isEmpty else { return }
            await self?.adoptLoadKernelEdges(found)
        }
    }

    /// The main-actor half of `scheduleLoadKernelEdges`: only bodies still
    /// holding the same B-rep and a mesh the edges lie on. A new revision
    /// makes the renderer upload the new lines; the eval memo is handed the
    /// updated bodies so it still matches the document.
    func adoptLoadKernelEdges(_ found: [(BodyID, BRepHandle, (segments: [SIMD3<Float>], ids: [UInt32]))]) {
        var changed = false
        for (id, brep, data) in found {
            guard let i = document.bodies.firstIndex(where: { $0.id == id }),
                  document.bodies[i].brep === brep,
                  document.bodies[i].render.kernelEdgeSegments == nil,
                  let matched = RenderMesh.matchingKernelEdgeData(data, on: document.bodies[i].render)
            else { continue }
            document.bodies[i].render.kernelEdgeSegments = matched.segments
            document.bodies[i].render.kernelEdgeIDs = matched.ids
            document.bodies[i].edges = FeatureEdgeExtractor.edges(from: document.bodies[i].render)
            document.bodies[i].meshRevision = document.nextRevision()
            changed = true
        }
        guard changed else { return }
        // No `evalStateStamp` bump: edge data changes neither the errors nor
        // what a replay reads, so a pending badge replay stays valid, and its
        // own `adoptCachedBodies()` re-adopts these bodies (a bump would drop
        // it and leave the undo's badges stale).
        if !evalCache.entries.isEmpty { adoptCachedBodies() }
    }

    /// The load-time badge refresh, off the open path. It is the whole graph
    /// replayed against an EMPTY memo — 5.7 s of a 6.2 s open for a
    /// 13-feature document on an iPad Pro in Debug (2026-09-13, "any drawing
    /// takes a second or two to open") — so it runs detached on value copies,
    /// as the boolean CSG does, and only its error map comes back, and only
    /// if the document has not changed meanwhile (an edit's own rebuild has
    /// fresher errors). Its memo is adopted too (`adoptLoadEvalResult`), so
    /// the first feature edit or undo after opening reruns only what changed
    /// instead of the whole history. Its revision stamps come from a scratch
    /// counter started far above any the document mints, so they never
    /// collide; adoption hands the document's own revisions to every body
    /// the document holds.
    func scheduleLoadEvalRefresh() {
        guard !document.features.nodes.isEmpty else {
            evalStateStamp &+= 1
            lastEvalErrors = [:]
            lastEvalWarnings = [:]
            lastEvalErrorsKey = nil
            return
        }
        let features = document.features
        let key = features.evalInputsKey(sketches: document.sketches, planes: document.planes)
        let sketches = document.sketches
        let planes = document.planes
        let naming = naming
        let generation = changeCount
        Task.detached(priority: .utility) { [weak self] in
            var counter = Self.reserveScratchRevisions()
            var scratch = EvalCache()
            let result = features.evaluate(
                sketches: sketches,
                planes: planes,
                naming: naming,
                nextRevision: { counter &+= 1; return counter },
                cache: &scratch
            )
            await self?.adoptLoadEvalResult(result.errors, warnings: result.warnings, memo: scratch,
                                             bodies: result.bodies, key: key, generation: generation)
        }
    }

    /// Hands each scratch replay its own disjoint block of revisions
    /// (process-wide), so two replays never mint the same revision for
    /// different content now that their memos are adopted or kept.
    nonisolated static func reserveScratchRevisions(_ count: UInt64 = 1 << 32) -> UInt64 {
        scratchRevisionNext.withLock { next in
            let start = next
            next &+= count
            return start
        }
    }

    /// Pure adopt decision for a finished badge replay: a rebuild/load wrote
    /// the eval state since the snapshot (stamp moved) -> drop; an edit
    /// without such a write (generation moved) -> recompute; else apply.
    nonisolated static func badgeAdoptDecision(stampAtSnapshot: Int, stampNow: Int,
                                               generation: Int, changeCountNow: Int) -> BadgeAdoptDecision {
        if stampAtSnapshot != stampNow { return .drop }
        if changeCountNow != generation { return .rerun }
        return .apply
    }

    /// The open-time replay's memo may stand in for the one the first live
    /// rebuild would build, but only when it describes the document as it
    /// is: no live rebuild has warmed the memo since, every input a replay
    /// reads is unchanged, and every body it produced matches the stored
    /// one (same triangles and bounds). A document saved by an older build
    /// whose stored meshes differ from what a replay makes keeps today's
    /// behaviour: the first live rebuild replays everything and fixes them.
    nonisolated static func replayMatchesDocument(_ replayed: [Body], _ live: [Body]) -> Bool {
        let byID = Dictionary(live.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for body in replayed {
            guard let doc = byID[body.id],
                  doc.render.triangleCount == body.render.triangleCount,
                  doc.render.positions.count == body.render.positions.count else { return false }
            let a = doc.render.localAABB, b = body.render.localAABB
            let tolerance: Float = 1e-3
            guard simd_reduce_max(simd_abs(a.min - b.min)) <= tolerance,
                  simd_reduce_max(simd_abs(a.max - b.max)) <= tolerance else { return false }
        }
        return true
    }

    /// The main-actor half of `scheduleLoadEvalRefresh`: keep the replay's
    /// errors only if no edit has happened since it was scheduled.
    func adoptLoadEvalResult(_ errors: [FeatureID: FeatureError], warnings: [FeatureID: String] = [:],
                             memo: EvalCache, bodies: [Body],
                                     key: UInt64?, generation: Int) {
        // An edit since may still leave everything a replay reads as it was
        // (a sketch line no feature uses): the errors are then still right,
        // and dropping them made the first undo replay the whole history.
        let stillCurrent = key != nil
            && key == document.features.evalInputsKey(sketches: document.sketches,
                                                      planes: document.planes)
        guard changeCount == generation || stillCurrent else { return }
        evalStateStamp &+= 1
        lastEvalErrors = errors
        lastEvalWarnings = warnings
        lastEvalErrorsKey = key
        guard stillCurrent, evalCache.entries.isEmpty,
              Self.replayMatchesDocument(bodies, document.bodies) else { return }
        evalCache = memo
        adoptCachedBodies()
    }

    /// The pure off-main half of `refreshEvalErrors`: nil when the inputs key
    /// equals `knownKey` (the badges already describe this state), else a
    /// replay against a COPY of the memo with a scratch revision counter.
    nonisolated static func badgeReplay(
        features: FeatureGraph, sketches: [Sketch], planes: [ConstructionPlane],
        naming: TopoNaming, cache: EvalCache, knownKey: UInt64?,
        isCancelled: () -> Bool = { false }
    ) -> BadgeReplayResult? {
        let key = features.evalInputsKey(sketches: sketches, planes: planes)
        if let key, key == knownKey { return nil }
        var counter = reserveScratchRevisions()
        var scratch = cache
        let result = features.evaluate(
            sketches: sketches, planes: planes, naming: naming,
            nextRevision: { counter &+= 1; return counter }, cache: &scratch,
            isCancelled: isCancelled)
        if result.wasCancelled || isCancelled() { return nil }
        return BadgeReplayResult(errors: result.errors, warnings: result.warnings, key: key,
                                 memo: scratch, bodies: result.bodies)
    }

    /// Recompute `lastEvalErrors` WITHOUT touching any body, off the main
    /// actor (undo/redo froze the UI 715 ms: the inputs key plus the replay).
    /// Value copies are snapshotted here; the result lands in
    /// `adoptRefreshResult`, which drops, re-runs or applies it. Called
    /// after undo/redo (R4-N6 / S6); `lastEvalErrors` is `@Observable`, so
    /// the late write refreshes the views that read it.
    func refreshEvalErrors() {
        badgeReplayTask?.cancel()
        guard !document.features.nodes.isEmpty else {
            evalStateStamp &+= 1
            lastEvalErrors = [:]
            lastEvalWarnings = [:]
            lastEvalErrorsKey = nil
            return
        }
        let features = document.features
        let sketches = document.sketches
        let planes = document.planes
        let naming = naming
        let cache = evalCache
        let knownKey = lastEvalErrorsKey
        let generation = changeCount
        let stamp = evalStateStamp
        badgeReplayID &+= 1
        let replayID = badgeReplayID
        badgeReplayTask = Task.detached(priority: .userInitiated) { [weak self] in
            if Task.isCancelled { return }
            guard let result = Self.badgeReplay(features: features, sketches: sketches, planes: planes,
                                                naming: naming, cache: cache, knownKey: knownKey,
                                                isCancelled: { Task.isCancelled })
            else { return }
            if Task.isCancelled { return }
            await self?.adoptRefreshResult(result, replayID: replayID, generation: generation, stamp: stamp)
        }
    }

    /// Main-actor half of `refreshEvalErrors`. A superseded replay is
    /// dropped. Otherwise `badgeAdoptDecision`: a rebuild or load wrote
    /// fresher eval state (stamp moved) → drop; another edit happened
    /// (generation moved) → replay again; else apply. The replay's memo
    /// replaces the live one only when its bodies match the document, so the
    /// next rebuild splices the restored state.
    func adoptRefreshResult(_ result: BadgeReplayResult, replayID: Int, generation: Int, stamp: Int) {
        guard replayID == badgeReplayID else { return }
        switch Self.badgeAdoptDecision(stampAtSnapshot: stamp, stampNow: evalStateStamp,
                                       generation: generation, changeCountNow: changeCount) {
        case .drop: return
        case .rerun: refreshEvalErrors(); return
        case .apply: break
        }
        lastEvalErrors = result.errors
        lastEvalWarnings = result.warnings
        lastEvalErrorsKey = result.key
        guard Self.replayMatchesDocument(result.bodies, document.bodies) else { return }
        evalCache = result.memo
        adoptCachedBodies()
    }

    func scheduleAutosave() {
        scheduleSave(delay: .seconds(2))
    }

    /// Schedule a short-debounce save off a commit's UI frame. Calling `save()`
    /// directly flushes any pending task immediately.
    func scheduleSave(delay: Duration = .milliseconds(350)) {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            while !Task.isCancelled {
                guard let snapshot = self?.makeSaveSnapshotIfWritable() else { return }
                let payload = await Task.detached(priority: .utility) {
                    Self.encodeSavePayload(snapshot)
                }.value
                guard !Task.isCancelled, let self else { return }
                if self.changeCount == snapshot.changeCount {
                    self.applyEncodedSave(payload)
                    self.saveTask = nil
                    return
                }
                if delay > .zero {
                    try? await Task.sleep(for: delay)
                }
            }
        }
    }

    func save() {
        saveTask?.cancel()
        saveTask = nil

        // A store written by a NEWER format, or opened read-only because
        // another live session holds the writer lock, must never be rewritten.
        guard !storeIsNewerThanApp, !isReadOnly, !projectIsGone else { return }
        let payload = Self.encodeSavePayload(makeSaveSnapshot())
        applyEncodedSave(payload)
    }

    func makeSaveSnapshotIfWritable() -> SaveSnapshot? {
        (storeIsNewerThanApp || isReadOnly || projectIsGone) ? nil : makeSaveSnapshot()
    }

    func makeSaveSnapshot() -> SaveSnapshot {
        SaveSnapshot(
            document: document,
            savedGeometry: savedGeometry,
            persistedBodyIDs: Set(project.bodies.map(\.bodyID)),
            unreadableRows: unreadableRows,
            changeCount: changeCount
        )
    }

    nonisolated static func mergeFeatureOrder(
        timeline: [FeatureTimelineSlot],
        unreadableBeforeMarker: Set<UUID>,
        nodes: [FeatureNode],
        rollbackIndex: Int?
    ) -> (liveOrderIndices: [Int], unreadableOrderIndices: [UUID: Int], rollbackIndex: Int?) {
        guard timeline.contains(where: {
            if case .unreadable = $0 { return true }
            return false
        }) else {
            return (Array(0..<nodes.count), [:], rollbackIndex)
        }
        let liveIDs = Set(nodes.map { $0.id.raw })
        var leadingUnreadable: [UUID] = []
        var unreadableAfter: [UUID: [UUID]] = [:]
        var lastLiveAnchor: UUID? = nil
        for slot in timeline {
            switch slot {
            case .readable(let id):
                if liveIDs.contains(id) {
                    lastLiveAnchor = id
                }
            case .unreadable(let id):
                if let anchor = lastLiveAnchor {
                    unreadableAfter[anchor, default: []].append(id)
                } else {
                    leadingUnreadable.append(id)
                }
            }
        }

        enum MergedItem {
            case live(Int)
            case unreadable(UUID)
        }
        var merged: [MergedItem] = []
        merged.reserveCapacity(nodes.count + leadingUnreadable.count)
        for id in leadingUnreadable {
            merged.append(.unreadable(id))
        }
        for (nodeIndex, node) in nodes.enumerated() {
            merged.append(.live(nodeIndex))
            for id in unreadableAfter[node.id.raw] ?? [] {
                merged.append(.unreadable(id))
            }
        }

        var liveOrderIndices = Array(repeating: 0, count: nodes.count)
        var unreadableOrderIndices: [UUID: Int] = [:]
        for (diskIndex, item) in merged.enumerated() {
            switch item {
            case .live(let nodeIndex): liveOrderIndices[nodeIndex] = diskIndex
            case .unreadable(let id): unreadableOrderIndices[id] = diskIndex
            }
        }

        let persistedRollback: Int? = rollbackIndex.map { memMarker in
            let clamped = max(0, min(memMarker, nodes.count))
            var cut = clamped == 0 ? 0 : liveOrderIndices[clamped - 1] + 1
            while cut < merged.count,
                  case .unreadable(let id) = merged[cut],
                  unreadableBeforeMarker.contains(id) {
                cut += 1
            }
            return cut
        }

        return (liveOrderIndices, unreadableOrderIndices, persistedRollback)
    }

    nonisolated static func encodeSavePayload(_ snapshot: SaveSnapshot) -> EncodedSavePayload {
        let document = snapshot.document
        let encoder = JSONEncoder()
        var failedFields: [String] = []
        func recordFailure(_ field: String) {
            if !failedFields.contains(field) {
                failedFields.append(field)
            }
        }
        func encodeOptional<T: Encodable>(_ value: T?, field: String) -> Data?? {
            guard let value else { return .some(nil) }
            do {
                return .some(try encoder.encode(value))
            } catch {
                recordFailure(field)
                return nil
            }
        }

        var liveBodyIDs = Set<UUID>()
        var encodedBodies = [EncodedBody]()
        encodedBodies.reserveCapacity(document.bodies.count)
        for body in document.bodies {
            liveBodyIDs.insert(body.id.raw)
            let transformData: Data?
            do {
                transformData = try encoder.encode(body.transform)
            } catch {
                recordFailure("body.transform")
                transformData = nil
            }
            let materialData = encodeOptional(body.material, field: "body.material")
            let faceMaterialsData = encodeOptional(
                body.faceMaterials.isEmpty ? nil : body.faceMaterials,
                field: "body.faceMaterials"
            )
            let geometry: EncodedGeometryPayload?
            if snapshot.persistedBodyIDs.contains(body.id.raw),
               snapshot.savedGeometry[body.id.raw]?.matches(body) == true {
                geometry = nil
            } else {
                let primitiveData = encodeOptional(body.primitive, field: "body.primitive")
                let meshData = MeshBlob.encode(body.render)
                let brepData: Data??
                if let brep = body.brep {
                    if let serialized = OCCTKernel.serialize(brep) {
                        brepData = .some(serialized)
                    } else {
                        recordFailure("body.brep")
                        brepData = nil
                    }
                } else {
                    brepData = .some(nil)
                }
                geometry = EncodedGeometryPayload(
                    primitiveData: primitiveData,
                    meshData: meshData,
                    brepData: brepData,
                    savedGeometry: SavedGeometry(body)
                )
            }
            encodedBodies.append(EncodedBody(
                id: body.id.raw,
                name: body.name,
                isHidden: body.isHidden,
                transformData: transformData,
                materialData: materialData,
                faceMaterialsData: faceMaterialsData,
                geometry: geometry
            ))
        }

        var liveSketchIDs = Set<UUID>()
        var encodedSketches = [(id: UUID, data: Data)]()
        for sketch in document.sketches {
            liveSketchIDs.insert(sketch.id.raw)
            guard let data = try? encoder.encode(sketch) else {
                recordFailure("sketch")
                continue
            }
            encodedSketches.append((sketch.id.raw, data))
        }

        var livePlaneIDs = Set<UUID>()
        var encodedPlanes = [(id: UUID, data: Data)]()
        for plane in document.planes {
            livePlaneIDs.insert(plane.id.raw)
            guard let data = try? encoder.encode(plane) else {
                recordFailure("plane")
                continue
            }
            encodedPlanes.append((plane.id.raw, data))
        }

        var liveAxisIDs = Set<UUID>()
        var encodedAxes = [(id: UUID, data: Data)]()
        for axis in document.axes {
            liveAxisIDs.insert(axis.id.raw)
            guard let data = try? encoder.encode(axis) else {
                recordFailure("axis")
                continue
            }
            encodedAxes.append((axis.id.raw, data))
        }

        var liveImageIDs = Set<UUID>()
        var encodedImages = [(id: UUID, infoData: Data, imageData: Data)]()
        for image in document.images {
            liveImageIDs.insert(image.id.raw)
            // Blob lives in the externalStorage column; strip it from the JSON.
            var info = image
            info.imageData = Data()
            guard let infoData = try? encoder.encode(info) else {
                recordFailure("image.info")
                continue
            }
            encodedImages.append((image.id.raw, infoData, image.imageData))
        }

        var liveSymbolIDs = Set<UUID>()
        var encodedSymbols = [(id: UUID, data: Data)]()
        for symbol in document.symbols {
            liveSymbolIDs.insert(symbol.id.raw)
            guard let data = try? encoder.encode(symbol) else {
                recordFailure("symbol")
                continue
            }
            encodedSymbols.append((symbol.id.raw, data))
        }

        let featureOrder = mergeFeatureOrder(
            timeline: snapshot.unreadableRows.featureTimeline,
            unreadableBeforeMarker: snapshot.unreadableRows.unreadableFeaturesBeforeMarker,
            nodes: document.features.nodes,
            rollbackIndex: document.features.rollbackIndex
        )
        var liveFeatureIDs = Set<UUID>()
        var encodedFeatures = [EncodedFeature]()
        encodedFeatures.reserveCapacity(document.features.nodes.count)
        for (index, node) in document.features.nodes.enumerated() {
            liveFeatureIDs.insert(node.id.raw)
            let kindData = encodeFeatureKind(node.kind)
            if kindData == nil { recordFailure("feature.kind") }
            let outputBodyIDData = encodeBodyIDs(node.outputBodyIDs)
            if outputBodyIDData == nil { recordFailure("feature.outputBodyIDs") }
            encodedFeatures.append(EncodedFeature(
                id: node.id.raw,
                orderIndex: featureOrder.liveOrderIndices[index],
                name: node.name,
                suppressed: node.suppressed,
                kindData: kindData,
                outputBodyIDData: outputBodyIDData
            ))
        }

        var liveVariableIDs = Set<UUID>()
        var encodedVariables = [EncodedVariable]()
        encodedVariables.reserveCapacity(document.variables.count)
        for (index, variable) in document.variables.enumerated() {
            liveVariableIDs.insert(variable.id.raw)
            encodedVariables.append(EncodedVariable(
                id: variable.id.raw,
                orderIndex: index,
                name: variable.name,
                expression: variable.expression,
                value: variable.value
            ))
        }

        let itemFoldersData: Data??
        if !snapshot.unreadableRows.itemFolders {
            let folders = ItemFolderTree(document.itemFolders).pruned(to: document.itemKeys)
            itemFoldersData = encodeOptional(folders.isEmpty ? nil : folders, field: "itemFolders")
        } else {
            itemFoldersData = nil
        }

        let pinnedMeasurementsData: Data??
        if !snapshot.unreadableRows.pinnedMeasurements {
            let pins = document.pinnedMeasurements
            pinnedMeasurementsData = encodeOptional(pins.isEmpty ? nil : pins, field: "pinnedMeasurements")
        } else {
            pinnedMeasurementsData = nil
        }

        // Keyed by the id's text, which an archive's id remap rewrites.
        let returningNames = Dictionary(uniqueKeysWithValues:
            document.returningBodyNames.map { ($0.key.raw.uuidString, $0.value) })
        let removedBodyNamesData = encodeOptional(
            returningNames.isEmpty ? nil : returningNames, field: "removedBodyNames")

        let drawingsData: Data??
        if !snapshot.unreadableRows.drawings {
            let drawings = document.drawings
            drawingsData = encodeOptional(drawings.isEmpty ? nil : drawings, field: "drawings")
        } else {
            drawingsData = nil
        }

        let decalsData: Data??
        if !snapshot.unreadableRows.decals {
            let decals = document.decals
            decalsData = encodeOptional(decals.isEmpty ? nil : decals, field: "decals")
        } else {
            decalsData = nil
        }

        let visualizationData: Data??
        if !snapshot.unreadableRows.visualization {
            let environment = document.visualization
            visualizationData = encodeOptional(
                environment == VisualizationEnvironment() ? nil : environment,
                field: "visualization"
            )
        } else {
            visualizationData = nil
        }

        return EncodedSavePayload(
            liveBodyIDs: liveBodyIDs,
            bodies: encodedBodies,
            liveSketchIDs: liveSketchIDs,
            sketches: encodedSketches,
            livePlaneIDs: livePlaneIDs,
            planes: encodedPlanes,
            liveAxisIDs: liveAxisIDs,
            axes: encodedAxes,
            liveImageIDs: liveImageIDs,
            images: encodedImages,
            liveSymbolIDs: liveSymbolIDs,
            symbols: encodedSymbols,
            liveFeatureIDs: liveFeatureIDs,
            features: encodedFeatures,
            unreadableFeatureOrderIndices: featureOrder.unreadableOrderIndices,
            rollbackIndex: featureOrder.rollbackIndex,
            liveVariableIDs: liveVariableIDs,
            variables: encodedVariables,
            itemFoldersData: itemFoldersData,
            pinnedMeasurementsData: pinnedMeasurementsData,
            removedBodyNamesData: removedBodyNamesData,
            drawingsData: drawingsData,
            decalsData: decalsData,
            visualizationData: visualizationData,
            failedFields: failedFields,
            encodedOffMain: !Thread.isMainThread
        )
    }

    nonisolated static func readableEncodeFieldName(_ field: String) -> String {
        switch field {
        case "body.transform": return "body transform"
        case "body.material": return "body material"
        case "body.faceMaterials": return "face materials"
        case "body.primitive": return "body primitive"
        case "body.brep": return "body geometry"
        case "sketch": return "sketch"
        case "plane": return "construction plane"
        case "axis": return "construction axis"
        case "image.info": return "image metadata"
        case "symbol": return "symbol"
        case "feature.kind": return "feature parameters"
        case "feature.outputBodyIDs": return "feature outputs"
        case "itemFolders": return "item folders"
        case "pinnedMeasurements": return "pinned measurements"
        case "drawings": return "drawings"
        case "decals": return "decals"
        case "visualization": return "visualization"
        default: return field
        }
    }

    func applyEncodedSave(_ payload: EncodedSavePayload) {
        guard !storeIsNewerThanApp, !isReadOnly, !projectIsGone else { return }
        #if DEBUG
        debugLastSaveEncodedOffMain = payload.encodedOffMain
        #endif

        // Diff by ID against the persisted objects. Every deletion loop
        // excludes `unreadableRows` — rows load() couldn't decode are not in
        // `document`, but deleting them would turn a recoverable skip into
        // permanent data loss. Encode failures likewise skip the row update
        // (keeping the old blob) rather than writing empty Data; the ID is
        // recorded as live FIRST so the row survives the deletion diff.
        var persistedByID = [UUID: PersistedBody]()
        for persisted in project.bodies {
            persistedByID[persisted.bodyID] = persisted
        }

        for body in payload.bodies {
            let id = body.id
            // Geometry this session already wrote to the row is not encoded
            // again: re-encoding every mesh and B-rep on every autosave held
            // the main thread for seconds on a large model, after any edit
            // at all — a sketch line, an undo.
            guard let geo = body.geometry else {
                if let persisted = persistedByID[id] {
                    persisted.name = body.name
                    if let transformData = body.transformData {
                        persisted.transformData = transformData
                    }
                    persisted.isHidden = body.isHidden
                    if let materialData = body.materialData,
                       !(materialData == nil && unreadableRows.bodyMaterial.contains(id)) {
                        persisted.materialData = materialData
                    }
                    if let faceMaterialsData = body.faceMaterialsData,
                       !(faceMaterialsData == nil && unreadableRows.bodyFaceMaterials.contains(id)) {
                        persisted.faceMaterialsData = faceMaterialsData
                    }
                }
                continue
            }
            defer {
                if geo.primitiveData != nil && geo.brepData != nil {
                    savedGeometry[id] = geo.savedGeometry
                }
            }

            if let persisted = persistedByID[id] {
                func preserve(_ unreadable: Set<UUID>, _ encoded: Data??) -> Bool {
                    guard let value = encoded else { return true }
                    return value == nil && unreadable.contains(id)
                }
                let preservesGeometry = unreadableRows.bodyPrimitive.contains(id)
                    || unreadableRows.bodyBrep.contains(id)
                // Only faults in the stored blob for the rare preserved rows.
                let meshUnchanged = preservesGeometry
                    && MeshBlob.sameEncodedGeometry(persisted.meshData, geo.meshData)

                persisted.name = body.name
                if let transformData = body.transformData {
                    persisted.transformData = transformData
                }
                if let primitiveData = geo.primitiveData,
                   !(preserve(unreadableRows.bodyPrimitive, geo.primitiveData) && meshUnchanged) {
                    persisted.primitiveData = primitiveData
                }
                persisted.meshData = geo.meshData
                persisted.isHidden = body.isHidden
                // Material is independent of geometry — no mesh condition.
                if let materialData = body.materialData,
                   !preserve(unreadableRows.bodyMaterial, body.materialData) {
                    persisted.materialData = materialData
                }
                if let faceMaterialsData = body.faceMaterialsData,
                   !preserve(unreadableRows.bodyFaceMaterials, body.faceMaterialsData) {
                    persisted.faceMaterialsData = faceMaterialsData
                }
                if let brepData = geo.brepData,
                   !(preserve(unreadableRows.bodyBrep, geo.brepData) && meshUnchanged) {
                    persisted.brepData = brepData
                }
            } else if let transformData = body.transformData {
                let persisted = PersistedBody(
                    bodyID: id,
                    name: body.name,
                    transformData: transformData,
                    primitiveData: geo.primitiveData ?? nil,
                    meshData: geo.meshData
                )
                persisted.isHidden = body.isHidden
                persisted.materialData = body.materialData ?? nil
                persisted.faceMaterialsData = body.faceMaterialsData ?? nil
                persisted.brepData = geo.brepData ?? nil
                persisted.project = project
                modelContext.insert(persisted)
            }
        }
        for persisted in project.bodies
        where !payload.liveBodyIDs.contains(persisted.bodyID)
            && !unreadableRows.bodies.contains(persisted.bodyID) {
            savedGeometry.removeValue(forKey: persisted.bodyID)
            modelContext.delete(persisted)
        }

        var persistedSketchByID = [UUID: PersistedSketch]()
        for persisted in project.sketches {
            persistedSketchByID[persisted.sketchID] = persisted
        }
        for (sketchID, data) in payload.sketches {
            if let persisted = persistedSketchByID[sketchID] {
                persisted.sketchData = data
            } else {
                let persisted = PersistedSketch(sketchID: sketchID, sketchData: data)
                persisted.project = project
                modelContext.insert(persisted)
            }
        }
        for persisted in project.sketches
        where !payload.liveSketchIDs.contains(persisted.sketchID)
            && !unreadableRows.sketches.contains(persisted.sketchID) {
            modelContext.delete(persisted)
        }

        var persistedPlaneByID = [UUID: PersistedPlane]()
        for persisted in project.planes {
            persistedPlaneByID[persisted.planeID] = persisted
        }
        for (planeID, data) in payload.planes {
            if let persisted = persistedPlaneByID[planeID] {
                persisted.planeData = data
            } else {
                let persisted = PersistedPlane(planeID: planeID, planeData: data)
                persisted.project = project
                modelContext.insert(persisted)
            }
        }
        for persisted in project.planes
        where !payload.livePlaneIDs.contains(persisted.planeID)
            && !unreadableRows.planes.contains(persisted.planeID) {
            modelContext.delete(persisted)
        }

        var persistedAxisByID = [UUID: PersistedAxis]()
        for persisted in project.axes {
            persistedAxisByID[persisted.axisID] = persisted
        }
        for (axisID, data) in payload.axes {
            if let persisted = persistedAxisByID[axisID] {
                persisted.axisData = data
            } else {
                let persisted = PersistedAxis(axisID: axisID, axisData: data)
                persisted.project = project
                modelContext.insert(persisted)
            }
        }
        for persisted in project.axes
        where !payload.liveAxisIDs.contains(persisted.axisID)
            && !unreadableRows.axes.contains(persisted.axisID) {
            modelContext.delete(persisted)
        }

        var persistedImageByID = [UUID: PersistedImage]()
        for persisted in project.images {
            persistedImageByID[persisted.imageID] = persisted
        }
        for (imageID, infoData, imageData) in payload.images {
            if let persisted = persistedImageByID[imageID] {
                persisted.infoData = infoData
                persisted.imageData = imageData
            } else {
                let persisted = PersistedImage(
                    imageID: imageID, infoData: infoData, imageData: imageData
                )
                persisted.project = project
                modelContext.insert(persisted)
            }
        }
        for persisted in project.images
        where !payload.liveImageIDs.contains(persisted.imageID)
            && !unreadableRows.images.contains(persisted.imageID) {
            modelContext.delete(persisted)
        }

        var persistedSymbolByID = [UUID: PersistedSymbol]()
        for persisted in project.symbols {
            persistedSymbolByID[persisted.symbolID] = persisted
        }
        for (symbolID, data) in payload.symbols {
            if let persisted = persistedSymbolByID[symbolID] {
                persisted.symbolData = data
            } else {
                let persisted = PersistedSymbol(symbolID: symbolID, symbolData: data)
                persisted.project = project
                modelContext.insert(persisted)
            }
        }
        for persisted in project.symbols
        where !payload.liveSymbolIDs.contains(persisted.symbolID)
            && !unreadableRows.symbols.contains(persisted.symbolID) {
            modelContext.delete(persisted)
        }

        // Phase D feature graph: diff by featureID, mirroring the PersistedBody
        // block. `orderIndex` is the node's array position so replay order
        // survives the round-trip; kind/outputBodyIDs go through the A4 helpers.
        var persistedFeatureByID = [UUID: PersistedFeature]()
        for persisted in project.features {
            persistedFeatureByID[persisted.featureID] = persisted
        }
        for f in payload.features {
            if let persisted = persistedFeatureByID[f.id] {
                persisted.orderIndex = f.orderIndex
                persisted.name = f.name
                persisted.suppressed = f.suppressed
                if let kindData = f.kindData {
                    persisted.kindData = kindData
                }
                if let outputBodyIDData = f.outputBodyIDData {
                    persisted.outputBodyIDData = outputBodyIDData
                }
            } else if let kindData = f.kindData, let outputBodyIDData = f.outputBodyIDData {
                let persisted = PersistedFeature(
                    featureID: f.id,
                    orderIndex: f.orderIndex,
                    name: f.name,
                    suppressed: f.suppressed,
                    kindData: kindData,
                    outputBodyIDData: outputBodyIDData
                )
                persisted.project = project
                modelContext.insert(persisted)
            }
        }
        for (id, orderIndex) in payload.unreadableFeatureOrderIndices {
            persistedFeatureByID[id]?.orderIndex = orderIndex
        }
        for persisted in project.features
        where !payload.liveFeatureIDs.contains(persisted.featureID)
            && !unreadableRows.features.contains(persisted.featureID) {
            modelContext.delete(persisted)
        }
        // Phase D (Tranche 5) rollback marker: mirror the in-memory graph's marker
        // onto the Project scalar column (nil = all nodes active).
        project.rollbackIndex = payload.rollbackIndex

        // Phase D variables (spec §6.6): diff by variableID, mirroring the
        // PersistedFeature block. `orderIndex` is the variable's array position so
        // creation order survives the round-trip; name/expression/value map per
        // column via the A2 helpers.
        var persistedVariableByID = [UUID: PersistedVariable]()
        for persisted in project.variables {
            persistedVariableByID[persisted.variableID] = persisted
        }
        for v in payload.variables {
            if let persisted = persistedVariableByID[v.id] {
                persisted.orderIndex = v.orderIndex
                persisted.name = v.name
                persisted.expression = v.expression
                persisted.value = v.value
            } else {
                let persisted = PersistedVariable(
                    variableID: v.id,
                    orderIndex: v.orderIndex,
                    name: v.name,
                    expression: v.expression,
                    value: v.value
                )
                persisted.project = project
                modelContext.insert(persisted)
            }
        }
        for persisted in project.variables where !payload.liveVariableIDs.contains(persisted.variableID) {
            modelContext.delete(persisted)
        }

        // Items Manager folders: members whose item is gone stay in memory
        // (undo of a delete puts the item back in its folder) but are pruned
        // on the way to disk. A blob load() couldn't decode is left alone.
        if let data = payload.itemFoldersData {
            if project.itemFoldersData != data { project.itemFoldersData = data }
        }
        if let data = payload.removedBodyNamesData {
            if project.removedBodyNamesData != data { project.removedBodyNamesData = data }
        }
        if let data = payload.pinnedMeasurementsData {
            if project.pinnedMeasurementsData != data { project.pinnedMeasurementsData = data }
        }
        if let data = payload.drawingsData {
            if project.drawingsData != data { project.drawingsData = data }
        }
        if let data = payload.decalsData {
            if project.decalsData != data { project.decalsData = data }
        }
        if let data = payload.visualizationData {
            if project.visualizationData != data { project.visualizationData = data }
        }

        project.modifiedAt = Date()
        project.formatVersion = Project.currentFormatVersion
        let encodeFailureMessage: String?
        if payload.failedFields.isEmpty {
            encodeFailureMessage = nil
        } else {
            let readableFields = payload.failedFields
                .map(Self.readableEncodeFieldName)
                .joined(separator: ", ")
            encodeFailureMessage = L("Failed to encode:") + " " + readableFields
        }
        do {
            try modelContext.save()
            refreshWriterLockAfterSave()
            refreshFeatureTimelineAfterSave()
            lastSaveError = encodeFailureMessage
        } catch {
            // Silent save failures were review finding C1 — record them so
            // the editor can tell the user their work isn't reaching disk.
            if let encodeFailureMessage {
                lastSaveError = "\(encodeFailureMessage); \(error.localizedDescription)"
            } else {
                lastSaveError = error.localizedDescription
            }
        }
    }

    /// Refreshes the in-memory feature timeline from the saved `orderIndex`
    /// layout so subsequent saves keep unreadable rows anchored to the latest
    /// surviving order rather than the initial load-time snapshot.
    private func refreshFeatureTimelineAfterSave() {
        guard !unreadableRows.features.isEmpty else {
            unreadableRows.featureTimeline = []
            return
        }
        let sorted = project.features.sorted { $0.orderIndex < $1.orderIndex }
        unreadableRows.featureTimeline = sorted.map { row in
            unreadableRows.features.contains(row.featureID)
                ? .unreadable(row.featureID)
                : .readable(row.featureID)
        }
    }
}
