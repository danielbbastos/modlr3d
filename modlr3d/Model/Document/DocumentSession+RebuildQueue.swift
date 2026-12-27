//
//  DocumentSession+RebuildQueue.swift
//  modlr3d
//
//  Extracted from DocumentSession.swift: Rebuild queue.
//

import Foundation
import SwiftData
import Observation
import os
import simd
import Euclid

extension DocumentSession {
    /// The one door every rebuild goes through. `build` runs on main when the
    /// request STARTS (so guards and `before` values read the document as it
    /// is then); nil means no-op. Requests run one at a time in call order;
    /// `then` runs right after its request lands, inside its slot.
    ///
    /// `.inline` runs synchronously when the queue is idle or when called
    /// from inside a slot; otherwise it queues. `.detached` warms the memo
    /// off the main actor first (`warmRebuild`) and then applies on main,
    /// where every node is a cache hit.
    ///
    /// `ahead`, from inside a slot: queue it before whatever was asked for
    /// meanwhile (a step the running request's `then` decided on). `undoes`
    /// marks an undo (see `cancelRebuild`), `editApplied` the rebuild of a
    /// sketch edit already in the document, which always goes first: anything
    /// evaluated before it would record its changes in the wrong undo step.
    @discardableResult
    func enqueueRebuild(_ mode: RebuildMode, ahead: Bool = false, undoes: Bool = false,
                        editApplied: Bool = false,
                        then: (@MainActor () -> Void)? = nil,
                        _ build: @escaping @MainActor () -> RebuildRequest?) -> RebuildTicket {
        let ticket = RebuildTicket()
        let pending = PendingRebuild(mode: mode, build: build, then: then, ticket: ticket, undoes: undoes,
                                     editApplied: editApplied)
        if mode == .inline, slotDepth > 0 || !rebuildQueueBusy {
            runInlineSlot(pending)
            return ticket
        }
        queue(pending, ahead: ahead)
        return ticket
    }

    /// Something computed off the main actor in the queue's turn, that then
    /// changes the document itself. `snapshot` runs on main inside the slot
    /// when its turn comes and returns the work; the work runs detached,
    /// under the kernel's cancel token, and returns the landing, which runs
    /// on main inside the slot. Requests made meanwhile (undo among them)
    /// wait behind it. From inside a slot it goes first, so a fallback a
    /// request's `then` decides on runs before whatever was asked for since.
    @discardableResult
    func enqueueWork(
        _ snapshot: @escaping @MainActor () -> @Sendable (CancelToken) -> @MainActor () -> Void
    ) -> RebuildTicket {
        let ticket = RebuildTicket()
        queue(PendingRebuild(mode: .detached, build: { nil }, then: nil, ticket: ticket, work: snapshot),
              ahead: true)
        return ticket
    }

    private func queue(_ pending: PendingRebuild, ahead: Bool) {
        if ahead, slotDepth > 0 {
            rebuildQueue.insert(pending, at: 0)
        } else {
            rebuildQueue.append(pending)
        }
        isRebuildPending = true
        pumpRebuildQueue()
    }

    /// Stop a request that has not landed: nothing it would record is
    /// recorded and its `then` never runs. An undo queued right behind it was
    /// meant to take it back, so it takes back nothing instead (its `then`
    /// still runs) — otherwise it would undo the step before.
    func cancelRebuild(_ ticket: RebuildTicket) {
        guard slotDepth == 0, !ticket.isLanded else { return }
        let after: Int
        if let index = rebuildQueue.firstIndex(where: { $0.ticket === ticket }) {
            rebuildQueue.remove(at: index)
            after = index
        } else if inFlightRebuild?.ticket === ticket {
            clearInFlight(cancelling: true)
            after = 0
        } else {
            return
        }
        if rebuildQueue.indices.contains(after), rebuildQueue[after].undoes {
            rebuildQueue[after].build = { nil }
        }
        ticket.markLanded()
        pumpRebuildQueue()
    }

    /// Returns once nothing is queued or in flight.
    func rebuildsSettled() async {
        guard rebuildQueueBusy else { return }
        await withCheckedContinuation { settleWaiters.append($0) }
    }

    /// Waits for any in-flight undo/redo badge replay to finish so
    /// `lastEvalErrors` reflects the restored state.
    func evalErrorsSettled() async {
        while let task = badgeReplayTask {
            let id = badgeReplayID
            await task.value
            if badgeReplayID == id {
                badgeReplayTask = nil
                break
            }
        }
    }

    func runInlineSlot(_ pending: PendingRebuild) {
        slotDepth += 1
        landedStepBelowTop = nil
        if let request = pending.build() { performRebuild(request) }
        pending.then?()
        landedStepBelowTop = nil
        tookBackStepBelowEdits = false
        slotDepth -= 1
        pending.ticket.markLanded()
        if slotDepth == 0 { pumpRebuildQueue() }
    }

    func pumpRebuildQueue() {
        guard slotDepth == 0, inFlightRebuild == nil else { return }
        guard !rebuildQueue.isEmpty else {
            isRebuildPending = false
            let waiters = settleWaiters
            settleWaiters = []
            waiters.forEach { $0.resume() }
            return
        }
        let next = rebuildQueue.remove(at: rebuildQueue.firstIndex(where: \.editApplied) ?? 0)
        if let snapshot = next.work {
            inFlightRebuild = next
            slotDepth += 1
            let work = snapshot()
            slotDepth -= 1
            launchWork(work)
            return
        }
        switch next.mode {
        case .inline:
            runInlineSlot(next)
        case .detached:
            inFlightRebuild = next
            slotDepth += 1
            let request = next.build()
            slotDepth -= 1
            guard let request else {
                finishDetached(applying: nil)
                return
            }
            inFlightRequest = request
            launchWarm(request, attempt: 1)
        }
    }

    func launchWork(_ work: @escaping @Sendable (CancelToken) -> @MainActor () -> Void) {
        inFlightWarmToken &+= 1
        let token = inFlightWarmToken
        let generation = rebuildGeneration
        let cancel = CancelToken()
        inFlightCancelToken = cancel
        inFlightWarmTask = Task.detached(priority: .userInitiated) { [weak self] in
            let land = OCCTKernel.withCancelToken(cancel.occtToken) { work(cancel) }
            await self?.landWork(land, generation: generation, token: token, cancel: cancel)
        }
    }

    /// A drag is changing the document live, one amended undo step or a
    /// preview at a time: a step recorded now would be overwritten by the
    /// drag's next move or put back at its end. `land` is called again once
    /// the drag's state changes.
    private func holdDuringDrag(_ land: @escaping @MainActor () -> Void) -> Bool {
        guard let isDragActive, isDragActive() else { return false }
        _ = withObservationTracking({ isDragActive() }, onChange: {
            Task { @MainActor in land() }
        })
        return true
    }

    /// Give the in-flight request its turn again, behind the rebuilds of
    /// sketch edits made since it started (the pump takes those first).
    private func requeueInFlight(_ pending: PendingRebuild) {
        clearInFlight()
        rebuildQueue.insert(pending, at: 0)
        pumpRebuildQueue()
    }

    func landWork(_ land: @escaping @MainActor () -> Void, generation: Int, token: Int, cancel: CancelToken) {
        guard !Task.isCancelled, !cancel.isCancelled,
              generation == rebuildGeneration,
              token == inFlightWarmToken,
              var pending = inFlightRebuild else { return }
        if holdDuringDrag({ [weak self] in
            self?.landWork(land, generation: generation, token: token, cancel: cancel)
        }) { return }
        if rebuildQueue.contains(where: \.editApplied) {
            // Already computed: only its landing waits for the edits.
            pending.work = { { _ in land } }
            requeueInFlight(pending)
            return
        }
        slotDepth += 1
        landedStepBelowTop = nil
        land()
        landedStepBelowTop = nil
        tookBackStepBelowEdits = false
        slotDepth -= 1
        clearInFlight()
        pending.ticket.markLanded()
        if slotDepth == 0 { pumpRebuildQueue() }
    }

    func launchWarm(_ request: RebuildRequest, attempt: Int) {
        inFlightWarmTask?.cancel()
        inFlightCancelToken?.isCancelled = true
        inFlightWarmToken &+= 1
        let token = inFlightWarmToken
        let cancel = CancelToken()
        inFlightCancelToken = cancel
        let graph = request.editedGraph
        let sketches = request.sketches ?? document.sketches
        let planes = document.planes
        let naming = naming
        let cache = evalCache
        let count = changeCount
        let key = graph.evalInputsKey(sketches: sketches, planes: planes)
        let generation = rebuildGeneration
        if request.sketches == nil {
            inFlightSnapshotSketches = sketches
            inFlightExpectedChangeCount = count
        } else {
            inFlightSnapshotSketches = nil
            inFlightExpectedChangeCount = 0
        }
        pendingSketchEditsDuringInFlight = 0
        inFlightWarmTask = Task.detached(priority: .userInitiated) { [weak self] in
            let warmed = OCCTKernel.withCancelToken(cancel.occtToken) {
                Self.warmRebuild(graph: graph, sketches: sketches, planes: planes,
                                 naming: naming, cache: cache,
                                 isCancelled: { Task.isCancelled || cancel.isCancelled })
            }
            await self?.landWarm(warmed, changeCountAtSnapshot: count, evaluatedKey: key,
                                 generation: generation, attempt: attempt, token: token)
        }
    }

    func landWarm(_ warmed: EvalCache, changeCountAtSnapshot: Int, evaluatedKey: UInt64?,
                          generation: Int, attempt: Int, token: Int) {
        // A cancelled warm never merges: its nodes failed only because the
        // kernel was stopped (`cancelRebuild` moves the token on).
        guard !Task.isCancelled,
              generation == rebuildGeneration,
              token == inFlightWarmToken,
              let pending = inFlightRebuild else { return }
        if holdDuringDrag({ [weak self] in
            self?.landWarm(warmed, changeCountAtSnapshot: changeCountAtSnapshot, evaluatedKey: evaluatedKey,
                           generation: generation, attempt: attempt, token: token)
        }) { return }
        inFlightWarmTask = nil
        #if DEBUG
        debugBeforeLandWarm?(attempt)
        #endif
        // Merge, not overwrite: a load or badge replay may have adopted a
        // memo while the warm ran.
        evalCache = Self.mergedMemo(warmed: warmed, live: evalCache)
        evalStateStamp &+= 1
        if pendingSketchEditsDuringInFlight > 0,
           changeCount == inFlightExpectedChangeCount,
           let baseRequest = inFlightRequest,
           let snapshotSketches = inFlightSnapshotSketches {
            var commuted = baseRequest
            commuted.sketches = snapshotSketches
            finishDetached(applying: commuted, commuteBelowTopCount: pendingSketchEditsDuringInFlight)
            return
        }
        let moved = changeCount != changeCountAtSnapshot
        if moved, !pending.editApplied, rebuildQueue.contains(where: \.editApplied) {
            requeueInFlight(pending)
            return
        }
        var request = inFlightRequest
        if moved {
            slotDepth += 1
            request = pending.build()
            slotDepth -= 1
        }
        let currentKey = request.flatMap {
            $0.editedGraph.evalInputsKey(sketches: $0.sketches ?? document.sketches,
                                         planes: document.planes)
        }
        switch Self.rebuildLandingDecision(builderReturnedNil: request == nil,
                                           changeCountMoved: moved,
                                           evaluatedKey: evaluatedKey, currentKey: currentKey,
                                           attempt: attempt) {
        case .noop:
            finishDetached(applying: nil)
        case .apply, .applyInline:
            finishDetached(applying: request)
        case .reevaluate:
            guard let request else { finishDetached(applying: nil); return }
            inFlightRequest = request
            launchWarm(request, attempt: attempt + 1)
        }
    }

    func finishDetached(applying request: RebuildRequest?, commuteBelowTopCount: Int = 0) {
        guard let pending = inFlightRebuild else { return }
        slotDepth += 1
        landedStepBelowTop = nil
        if let request { performRebuild(request, commuteBelowTopCount: commuteBelowTopCount) }
        pending.then?()
        landedStepBelowTop = nil
        tookBackStepBelowEdits = false
        slotDepth -= 1
        clearInFlight()
        pending.ticket.markLanded()
        if slotDepth == 0 { pumpRebuildQueue() }
    }

    /// Forget the in-flight request; `cancelling` also stops its task.
    func clearInFlight(cancelling: Bool = false) {
        if cancelling {
            inFlightWarmTask?.cancel()
            inFlightCancelToken?.isCancelled = true
        }
        inFlightRebuild = nil
        inFlightRequest = nil
        inFlightWarmTask = nil
        inFlightWarmToken &+= 1
        inFlightCancelToken = nil
        inFlightSnapshotSketches = nil
        inFlightExpectedChangeCount = 0
        pendingSketchEditsDuringInFlight = 0
    }

    /// `load()`: forget every pending request (their tickets complete so
    /// nobody awaits forever) and drop any warm still running.
    func resetRebuildQueue() {
        cancelLiveSketchRebuild()
        rebuildGeneration &+= 1
        undoResetGeneration &+= 1
        let dropped = rebuildQueue.map(\.ticket) + [inFlightRebuild?.ticket].compactMap { $0 }
        rebuildQueue = []
        clearInFlight(cancelling: true)
        isRebuildPending = false
        dropped.forEach { $0.markLanded() }
        let waiters = settleWaiters
        settleWaiters = []
        waiters.forEach { $0.resume() }
    }

    /// Pure landing decision for a warmed detached request: the builder
    /// re-ran and found nothing to do → noop; nothing changed since the
    /// snapshot, or the rebuilt request's inputs key equals the evaluated
    /// one → apply (every node a cache hit); else warm again, or after
    /// `maxAttempts` detached attempts apply on main as before.
    nonisolated static func rebuildLandingDecision(
        builderReturnedNil: Bool, changeCountMoved: Bool,
        evaluatedKey: UInt64?, currentKey: UInt64?,
        attempt: Int, maxAttempts: Int = maxDetachedRebuildAttempts
    ) -> RebuildLandingDecision {
        if builderReturnedNil { return .noop }
        if !changeCountMoved { return .apply }
        if let evaluatedKey, evaluatedKey == currentKey { return .apply }
        return attempt >= maxAttempts ? .applyInline : .reevaluate
    }

    /// A warmed memo combined with the live one it was copied from: warmed
    /// entries win; a node only the live memo knows keeps its entry and
    /// alternates; for a node in both, the live entry (when different) and
    /// the live alternates join warmed's alternates, de-duplicated by
    /// fingerprint, never repeating the current entry, capped.
    nonisolated static func mergedMemo(warmed: EvalCache, live: EvalCache) -> EvalCache {
        var merged = warmed
        for (id, liveEntry) in live.entries {
            guard let current = merged.entries[id] else {
                merged.entries[id] = liveEntry
                if let alts = live.alternates[id] { merged.alternates[id] = alts }
                continue
            }
            var seen: Set<UInt64> = [current.fingerprint]
            var alts: [EvalCacheEntry] = []
            for candidate in (warmed.alternates[id] ?? []) + [liveEntry] + (live.alternates[id] ?? [])
            where alts.count < EvalCache.maxAlternatesPerNode && !seen.contains(candidate.fingerprint) {
                seen.insert(candidate.fingerprint)
                alts.append(candidate)
            }
            merged.alternates[id] = alts.isEmpty ? nil : alts
        }
        return merged
    }

    /// The pure off-main half of a detached rebuild: replay `graph` against a
    /// COPY of `cache` with a scratch revision block and return the warmed
    /// memo. The replay's bodies are discarded; the apply on main reuses the
    /// memo, so every node it evaluates is a hit.
    nonisolated static func warmRebuild(graph: FeatureGraph, sketches: [Sketch],
                                        planes: [ConstructionPlane], naming: TopoNaming,
                                        cache: EvalCache,
                                        isCancelled: () -> Bool = { false }) -> EvalCache {
        #if DEBUG
        if debugWarmDelaySeconds > 0, !isCancelled() {
            Thread.sleep(forTimeInterval: debugWarmDelaySeconds)
        }
        #endif
        var counter = reserveScratchRevisions()
        var scratch = cache
        _ = graph.evaluate(sketches: sketches, planes: planes, naming: naming,
                           nextRevision: { counter &+= 1; return counter }, cache: &scratch,
                           isCancelled: isCancelled)
        return scratch
    }

    /// Sketch-edit hook: after a sketch-mutating command has already run (so
    /// `document.sketches` holds the NEW geometry), replay the feature graph if —
    /// and only if — some node references `sketchID`. A node's
    /// `referencedSketchIDs` union covers its profile / extra-profile / loft-section
    /// / plane / revolve-axis references, so this fires exactly when the edited
    /// sketch feeds a downstream feature.
    ///
    /// Because `performRebuild` evaluates against the current (already-mutated)
    /// `document.sketches`, the replay picks up the new geometry with NO graph
    /// edit and `leadingCommands` is empty. Skips entirely when nothing depends on
    /// the sketch (no undo noise) and when a rebuild is already in flight.
    ///
    /// This DOES land as its own undo step, so it is now only for paths that
    /// can't compose: live entity drags (the move command was amended per
    /// tick) and finishSketch's belt-and-suspenders pass. Everything else
    /// goes through `performWithSketchRebuild` for one atomic step (S6).
    @discardableResult
    func rebuildForSketchChange(_ sketchID: SketchID,
                                mode: RebuildMode = .detached,
                                then: (@MainActor () -> Void)? = nil) -> RebuildTicket {
        rebuildForSketchChange(sketchIDs: [sketchID], mode: mode, then: then)
    }

    @discardableResult
    func rebuildForSketchChange(sketchIDs: Set<SketchID>,
                                        mode: RebuildMode = .detached,
                                        then: (@MainActor () -> Void)? = nil) -> RebuildTicket {
        enqueueRebuild(mode, editApplied: true, then: then) { [weak self] in
            guard let self, !self.isRebuilding else { return nil }
            guard self.document.features.nodes.contains(where: {
                !$0.referencedSketchIDs.isDisjoint(with: sketchIDs)
            }) else { return nil }
            return RebuildRequest(editedGraph: self.document.features, leadingCommands: [],
                                  title: L("Update Sketch"))
        }
    }

    /// Perform a sketch-mutating command AND the downstream feature rebuild as
    /// ONE undo step (2026-08-25 review, S6 — as separate steps, one undo
    /// reverted only the rebuild, leaving new sketch geometry with old solids,
    /// permanently desynced once the redo stack cleared). The sketch command
    /// performs at once (drawing feedback and immediate sketch reads never wait),
    /// and the dependent rebuild warms per `mode` and folds its body diff back
    /// into that top undo step when it lands. Falls back to a plain `perform`
    /// when no feature references any of the touched sketches.
    @discardableResult
    func performWithSketchRebuild(_ command: DocumentCommand, sketchIDs: Set<SketchID>,
                                  mode: RebuildMode = .detached,
                                  then: (@MainActor () -> Void)? = nil) -> RebuildTicket {
        let trackCommute = inFlightRebuild != nil && slotDepth == 0
            && inFlightSnapshotSketches != nil
            && changeCount == inFlightExpectedChangeCount
        let featuresBefore: FeatureGraph? = trackCommute ? document.features : nil
        perform(command)
        let appendCount = undoAppendCount
        let resetGen = undoResetGeneration
        let sketchesSnapshot = document.sketches
        if trackCommute,
           let featuresBefore,
           document.features.sharesStorage(with: featuresBefore),
           changeCount == inFlightExpectedChangeCount + 1 {
            inFlightExpectedChangeCount = changeCount
            pendingSketchEditsDuringInFlight += 1
        }
        guard !isRebuilding,
              document.features.nodes.contains(where: {
                  !$0.referencedSketchIDs.isDisjoint(with: sketchIDs)
              })
        else {
            then?()
            let ticket = RebuildTicket()
            ticket.markLanded()
            return ticket
        }
        return enqueueRebuild(mode, editApplied: true, then: then) { [weak self] in
            guard let self, !self.isRebuilding else { return nil }
            guard self.document.features.nodes.contains(where: {
                !$0.referencedSketchIDs.isDisjoint(with: sketchIDs)
            }) else { return nil }
            var snapshots: [Sketch]?
            if self.undoResetGeneration == resetGen && self.undoAppendCount > appendCount {
                let liveIDs = Set(self.document.sketches.map(\.id))
                snapshots = sketchesSnapshot.filter { liveIDs.contains($0.id) }
            }
            return RebuildRequest(
                editedGraph: self.document.features,
                leadingCommands: [],
                title: command.title,
                sketches: snapshots,
                amendUndoStep: (command: command, appendCount: appendCount, resetGeneration: resetGen)
            )
        }
    }

    @discardableResult
    func performWithSketchRebuild(_ command: DocumentCommand, sketchID: SketchID,
                                  mode: RebuildMode = .detached,
                                  then: (@MainActor () -> Void)? = nil) -> RebuildTicket {
        performWithSketchRebuild(command, sketchIDs: [sketchID], mode: mode, then: then)
    }

    /// Transient, non-undoable live solid follow during an active sketch drag.
    /// Coalesces to at most one in-flight detached `warmRebuild` (latest-wins);
    /// applies body diffs through `preview` (`autosave: false`) so the drag's
    /// undo step is never polluted or flickered by `amend`.
    func scheduleLiveSketchRebuild(sketchID: SketchID) {
        guard !isRebuilding,
              document.features.nodes.contains(where: {
                  !$0.referencedSketchIDs.isDisjoint(with: [sketchID])
              })
        else { return }
        if liveSketchWarmTask != nil {
            liveSketchNeedsRerun = true
            return
        }
        liveSketchNeedsRerun = false
        liveSketchToken &+= 1
        let token = liveSketchToken
        let generation = rebuildGeneration
        let graph = document.features
        let sketches = document.sketches
        let planes = document.planes
        let naming = naming
        let cache = evalCache
        liveSketchWarmTask = Task.detached(priority: .userInitiated) { [weak self] in
            let warmed = Self.warmRebuild(graph: graph, sketches: sketches, planes: planes,
                                          naming: naming, cache: cache,
                                          isCancelled: { Task.isCancelled })
            await self?.landLiveSketchWarm(warmed, sketches: sketches,
                                           token: token, generation: generation,
                                           sketchID: sketchID)
        }
    }

    func landLiveSketchWarm(_ warmed: EvalCache, sketches warmedSketches: [Sketch],
                            token: Int, generation: Int, sketchID: SketchID) {
        guard !Task.isCancelled, token == liveSketchToken, generation == rebuildGeneration else { return }
        liveSketchWarmTask = nil
        let cacheBefore = evalCache
        evalCache = Self.mergedMemo(warmed: warmed, live: evalCache)
        evalStateStamp &+= 1
        if !isRebuilding {
            let plan = RebuildPlanner.plan(
                editedGraph: document.features,
                previousGraph: document.features,
                document: document,
                sketches: warmedSketches,
                planes: document.planes,
                naming: naming,
                cache: &evalCache,
                nextRevision: { self.document.nextRevision() },
                leadingCommands: [],
                title: L("Update Sketch")
            )
            if !plan.commands.isEmpty {
                if livePreDragBodies == nil {
                    livePreDragBodies = document.bodies
                    livePreDragEvalCache = cacheBefore
                }
                preview { doc in
                    for command in plan.commands { command.apply(to: &doc) }
                }
                captureNamingRevisions(for: plan.resultBodyIDs)
                adoptCachedBodies()
                evalStateStamp &+= 1
            }
        }
        if liveSketchNeedsRerun {
            liveSketchNeedsRerun = false
            scheduleLiveSketchRebuild(sketchID: sketchID)
        }
    }

    /// Finish a live sketch drag: stop any in-flight preview warm, keep the
    /// live-previewed bodies on screen while the final rebuild warms, and
    /// restore the pre-drag snapshot synchronously right before the final
    /// `performRebuild` commits so undo records the exact `preDrag -> final` diff.
    @discardableResult
    func finishLiveSketchRebuild(sketchID: SketchID,
                                 mode: RebuildMode = .detached,
                                 then: (@MainActor () -> Void)? = nil) -> RebuildTicket {
        liveSketchToken &+= 1
        liveSketchWarmTask?.cancel()
        liveSketchWarmTask = nil
        liveSketchNeedsRerun = false
        let preDrag = livePreDragBodies
        let preDragCache = livePreDragEvalCache
        guard document.features.nodes.contains(where: {
            !$0.referencedSketchIDs.isDisjoint(with: [sketchID])
        }) else {
            livePreDragBodies = nil
            livePreDragEvalCache = nil
            if let preDrag {
                preview { $0.bodies = preDrag }
                if let preDragCache { evalCache = preDragCache }
            }
            then?()
            let ticket = RebuildTicket()
            ticket.markLanded()
            return ticket
        }
        return enqueueRebuild(mode, editApplied: true, then: then) { [weak self] in
            guard let self else { return nil }
            guard !self.isRebuilding,
                  self.document.features.nodes.contains(where: {
                      !$0.referencedSketchIDs.isDisjoint(with: [sketchID])
                  })
            else {
                self.livePreDragBodies = nil
                self.livePreDragEvalCache = nil
                if let preDrag {
                    self.preview { $0.bodies = preDrag }
                    if let preDragCache { self.evalCache = preDragCache }
                }
                return nil
            }
            return RebuildRequest(
                editedGraph: self.document.features,
                leadingCommands: [],
                title: L("Update Sketch"),
                restoreBodiesBeforeApply: preDrag
            )
        }
    }

    /// Cancel any in-flight live sketch preview and restore pre-drag bodies.
    func cancelLiveSketchRebuild() {
        liveSketchToken &+= 1
        liveSketchWarmTask?.cancel()
        liveSketchWarmTask = nil
        liveSketchNeedsRerun = false
        if let preDrag = livePreDragBodies {
            let preDragCache = livePreDragEvalCache
            livePreDragBodies = nil
            livePreDragEvalCache = nil
            preview { $0.bodies = preDrag }
            if let preDragCache { evalCache = preDragCache }
        } else {
            livePreDragEvalCache = nil
        }
    }

    /// Core of every graph-driven rebuild: replay `editedGraph`, diff the
    /// produced bodies against the current feature-owned bodies, and commit the
    /// mesh changes plus `leadingCommands` (the graph mutation itself) as ONE
    /// undoable `CompositeCommand`. Shared by `rebuildFrom`, `setSuppressed`, and
    /// `deleteFeature` so all three stay a single undo step.
    func performRebuild(_ request: RebuildRequest, commuteBelowTopCount: Int = 0) {
        performRebuild(request.editedGraph, leadingCommands: request.leadingCommands,
                       title: request.title, sketches: request.sketches,
                       amendUndoStep: request.amendUndoStep,
                       commuteBelowTopCount: commuteBelowTopCount,
                       restoreBodiesBeforeApply: request.restoreBodiesBeforeApply)
    }

    func performRebuild(
        _ editedGraph: FeatureGraph, leadingCommands: [DocumentCommand], title: String,
        sketches: [Sketch]? = nil,
        amendUndoStep: (command: DocumentCommand, appendCount: Int, resetGeneration: Int)? = nil,
        commuteBelowTopCount: Int = 0,
        restoreBodiesBeforeApply: [Body]? = nil
    ) {
        // Re-entrancy guard: this method ends by `perform`ing one internal
        // `CompositeCommand`; if that mutation ever routes back into a rebuild
        // (e.g. a sketch-change hook observing the change), we must NOT start a
        // nested replay. Normal callers — rebuildFrom / setSuppressed /
        // deleteFeature / rebuildForSketchChange — are unaffected: the flag is
        // false on entry, so each performs exactly as before; the guard only
        // short-circuits a RE-ENTRANT (nested) call.
        guard !isRebuilding else { return }
        isRebuilding = true
        defer { isRebuilding = false }
        if let restoreBodiesBeforeApply {
            document.bodies = restoreBodiesBeforeApply
            livePreDragBodies = nil
            livePreDragEvalCache = nil
        }

        // The pure core (RebuildPlanner, docs/OFF_MAIN_EVAL_DESIGN.md slice 0):
        // replay against `evalCache` (memoised — unchanged nodes are spliced),
        // diff against the live bodies, produce the commands. `nextRevision`
        // advances the REAL document counter so every emitted revision is
        // globally unique (added bodies keep theirs; replaced bodies get a
        // fresh one again in ReplaceBodyCommand.apply). `sketches` override:
        // performWithSketchRebuild evaluates against a preview that already
        // contains its (not-yet-performed) sketch edit.
        var plan = RebuildPlanner.plan(
            editedGraph: editedGraph,
            previousGraph: document.features,
            document: document,
            sketches: sketches ?? document.sketches,
            planes: document.planes,
            naming: naming,
            cache: &evalCache,
            nextRevision: { self.document.nextRevision() },
            leadingCommands: leadingCommands,
            title: title
        )
        evalStateStamp &+= 1
        lastEvalErrors = plan.errors
        lastEvalWarnings = plan.warnings
        lastEvalErrorsKey = editedGraph.evalInputsKey(
            sketches: sketches ?? document.sketches, planes: document.planes)
        lastFaceTables = plan.faceTables
        lastKernelNames = plan.kernelNames

        guard !plan.commands.isEmpty else {
            captureNamingRevisions(for: plan.resultBodyIDs)
            adoptCachedBodies()
            evalStateStamp &+= 1
            return
        }
        plan.commands += plan.ownershipEdits
        if let amend = amendUndoStep,
           amend.resetGeneration == undoResetGeneration,
           undoAppendCount >= amend.appendCount,
           case let targetIndex = undoStack.undoCommands.count - 1 - (undoAppendCount - amend.appendCount),
           undoStack.undoCommands.indices.contains(targetIndex) {
            let bodyDiff = CompositeCommand(title: amend.command.title, commands: plan.commands)
            bodyDiff.apply(to: &document)
            undoStack.replaceWithoutApplying(
                at: targetIndex,
                with: CompositeCommand(title: amend.command.title, commands: [amend.command] + plan.commands))
            didChange()
        } else if commuteBelowTopCount > 0, commuteBelowTopCount <= undoStack.undoCommands.count {
            let composite = CompositeCommand(title: title, commands: plan.commands)
            composite.apply(to: &document)
            undoStack.insertBeforeTop(count: commuteBelowTopCount, command: composite)
            landedStepBelowTop = commuteBelowTopCount
            didChange()
        } else {
            perform(CompositeCommand(title: title, commands: plan.commands))
            landedStepBelowTop = 0
        }
        // AFTER the commands: ReplaceBodyCommand.apply re-mints meshRevision,
        // so revisions captured from the replay's bodies would mark every
        // replace-path rebuild stale and silently disable name minting (found
        // live: the guard tripped right after a successful exec fillet). The
        // retained tables/names describe these bodies exactly — the replay
        // built them — only the revision stamps had moved.
        captureNamingRevisions(for: plan.resultBodyIDs)
        adoptCachedBodies()
        evalStateStamp &+= 1
    }

    /// The memo's bodies take the DOCUMENT's post-apply geometry and revision
    /// (shared storage, the re-minted stamp), so the next replay's splices
    /// compare equal to what is live and the memo does not double the
    /// geometry it remembers — see `EvalCache.adopt`.
    func adoptCachedBodies() {
        evalCache.adopt(Dictionary(uniqueKeysWithValues: document.bodies.map { ($0.id, $0) }),
                        order: document.features.nodes.map(\.id))
    }

    /// Stamp which body revisions `lastFaceTables`/`lastKernelNames`
    /// describe, from the DOCUMENT's post-apply state.
    func captureNamingRevisions<S: Sequence>(for ids: S) where S.Element == BodyID {
        let wanted = Set(ids)
        lastNamingRevisions = Dictionary(uniqueKeysWithValues:
            document.bodies.filter { wanted.contains($0.id) }
                .map { ($0.id, $0.meshRevision) })
    }

    /// Convenience for the editor/VM: change a feature node's parameters and
    /// rebuild everything downstream in one undo step. Builds the
    /// `EditFeatureCommand` (capturing the current kind as `before`) and defers
    /// to `rebuildFrom`. No-op if the node is gone.
    @discardableResult
    func editFeature(_ id: FeatureID, to newKind: FeatureKind, mode: RebuildMode = .detached,
                     then: (@MainActor () -> Void)? = nil) -> RebuildTicket {
        enqueueRebuild(mode, then: then) { [weak self] in
            guard let self, let node = self.document.features.node(id) else { return nil }
            let edit = EditFeatureCommand(featureID: id, before: node.kind, after: newKind)
            return self.editRequest(edit)
        }
    }

    /// `editFeature` for an edit that may also change which bodies the step
    /// owns: kind and outputs swap in the rebuild's own undo step.
    @discardableResult
    func editFeature(_ id: FeatureID, to newKind: FeatureKind, outputs: [BodyID],
                     mode: RebuildMode = .detached, then: (@MainActor () -> Void)? = nil) -> RebuildTicket {
        enqueueRebuild(mode, then: then) { [weak self] in
            guard let self, let node = self.document.features.node(id) else { return nil }
            guard outputs != node.outputBodyIDs else {
                return self.editRequest(EditFeatureCommand(featureID: id, before: node.kind, after: newKind))
            }
            return self.outputsEditRequest(node, to: newKind, outputs: outputs)
        }
    }

    /// Edit a pattern feature's `PatternSpec` and rebuild everything downstream in
    /// one undo step. Unlike `editFeature`, a pattern edit can change how many
    /// instance bodies the node owns (its `count`), so this resizes the node's
    /// `outputBodyIDs` alongside the spec:
    ///
    /// - Ids come from `PatternKit.remappedOutputIDs`: every copy is keyed by
    ///   (source body, grid position), a surviving key keeps its id, a new key
    ///   gets a fresh `BodyID()` (seen only in the produced bodies → `AddBody`).
    /// - Dropped ids stay in the live node's `outputBodyIDs`, so `performRebuild`
    ///   unions them into `ownedIDs`, finds the replay no longer produces them →
    ///   `DeleteBodies`.
    ///
    /// The `EditFeatureOutputsCommand` (swapping BOTH kind and outputBodyIDs) rides
    /// the SAME `performRebuild` as the mesh diff — so one undo reverts the spec,
    /// the ownership change, and every instance mesh. The graph copy handed to
    /// `performRebuild` has both the new spec and the resized ids, so `evaluate`
    /// has exactly enough ids for every instance. No-op unless the
    /// node exists and is a `.pattern`.
    @discardableResult
    func editPatternFeature(_ id: FeatureID, spec: PatternSpec, sources: [BodyRef]? = nil,
                            replacing: BodyID? = nil, result: PatternResultEdit = .keep,
                            mode: RebuildMode = .detached,
                            then: (@MainActor () -> Void)? = nil) -> RebuildTicket {
        enqueueRebuild(mode, then: then) { [weak self] in
            self?.patternEditRequest(id, spec: spec, sources: sources, replacing: replacing, result: result)
        }
    }

    /// `sources` (body, then extras) replaces the step's bodies when given.
    /// Ids are remapped by (source, grid position) so a surviving copy keeps
    /// its id; the rebuild diff deletes ids no longer produced. `replacing` is
    /// the old source the first of `sources` stands in for: its copies pass
    /// their ids on, so later steps, names and materials follow the new body.
    /// A body that was already a source keeps its own copies' ids instead.
    func patternEditRequest(_ id: FeatureID, spec: PatternSpec, sources: [BodyRef]? = nil,
                            replacing: BodyID? = nil, result: PatternResultEdit = .keep) -> RebuildRequest? {
        guard let node = document.features.node(id),
              case let .pattern(bodyRef, oldSpec, oldExtras, oldResult) = node.kind else { return nil }
        let oldSources = [bodyRef] + (oldExtras ?? [])
        let newSources = (sources?.isEmpty == false) ? sources! : oldSources
        let recorded = PatternBuild.normalised(oldResult)
        let newResult: BooleanIntent?
        switch result {
        case .keep: newResult = recorded
        case let .set(intent): newResult = PatternBuild.normalised(intent)
        }
        let afterOutputs = PatternBuild.editedOutputs(
            oldSpec: oldSpec, oldSources: oldSources.map(\.bodyID), oldOutputs: node.outputBodyIDs,
            oldResult: recorded, newSpec: spec, newSources: newSources.map(\.bodyID), newResult: newResult,
            replacing: replacing)
        let extras = Array(newSources.dropFirst())
        let kind = FeatureKind.pattern(body: newSources[0], spec: spec, extraBodies: extras.isEmpty ? nil : extras,
                                       result: newResult)
        return outputsEditRequest(node, to: kind, outputs: afterOutputs)
    }

    /// What an edit does to a pattern step's result.
    enum PatternResultEdit {
        case keep
        /// Nil is New Body.
        case set(BooleanIntent?)
    }

    private func outputsEditRequest(_ node: FeatureNode, to newKind: FeatureKind, outputs: [BodyID]) -> RebuildRequest {
        let cmd = EditFeatureOutputsCommand(
            featureID: node.id, beforeKind: node.kind, afterKind: newKind,
            beforeOutputs: node.outputBodyIDs, afterOutputs: outputs)
        // Graph copy with the new kind AND ids, so `evaluate` sees the new
        // parameters and has exactly enough ids for what the step emits —
        // mirroring `rebuildFrom`'s edited-graph pattern.
        var editedGraph = document.features
        if let index = editedGraph.index(of: node.id) {
            editedGraph.nodes[index].kind = newKind
            editedGraph.nodes[index].outputBodyIDs = outputs
        }
        return RebuildRequest(editedGraph: editedGraph, leadingCommands: [cmd], title: cmd.title)
    }
}
