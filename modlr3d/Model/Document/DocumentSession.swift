//
//  DocumentSession.swift
//  modlr3d
//
//  Owns the in-memory DesignDocument for one open project, routes commands
//  through the undo stack, and mirrors changes back to SwiftData with a
//  debounced autosave.
//

import Foundation
import SwiftData
import Observation
import os
import simd

/// How a rebuild request runs (see `DocumentSession.enqueueRebuild`).
enum RebuildMode: Equatable, Sendable {
    /// Synchronous on main when idle or inside a slot, else queued.
    case inline
    /// Memo warmed off the main actor, then applied on main.
    case detached
}

/// What `performRebuild` takes: the graph to replay, the commands that ride
/// first in the composite, its title, and an optional sketch override.
struct RebuildRequest {
    var editedGraph: FeatureGraph
    var leadingCommands: [DocumentCommand]
    var title: String
    var sketches: [Sketch]? = nil
    /// When set and `resetGeneration == undoResetGeneration`, non-empty diff
    /// commands fold into the already-performed undo step at
    /// `undoCommands.count - 1 - (undoAppendCount - appendCount)` (eviction
    /// from `UndoStack.limit` shifts remaining indices left in lockstep with
    /// `undoAppendCount`, preserving the top-relative offset until evicted
    /// at `targetIndex < 0`).
    var amendUndoStep: (command: DocumentCommand, appendCount: Int, resetGeneration: Int)? = nil
}

/// Completes when its rebuild request has landed (or turned out a no-op).
/// Already complete when the request ran synchronously.
@MainActor
final class RebuildTicket {
    private(set) var isLanded = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    // Not isolated: an isolated deinit (hopping to the main executor) of a
    // ticket released from a synchronous main-actor caller crashed the
    // runtime in TaskLocal::StopLookupScope. Nothing here needs isolation.
    nonisolated deinit {}

    func landed() async {
        guard !isLanded else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func markLanded() {
        guard !isLanded else { return }
        isLanded = true
        let pending = waiters
        waiters = []
        pending.forEach { $0.resume() }
    }
}

@MainActor
@Observable
final class DocumentSession {
    let project: Project
    private let modelContext: ModelContext

    private(set) var document = DesignDocument()
    let undoStack = UndoStack()

    /// Topological-naming strategy used when replaying the feature graph
    /// (labels faces, propagates labels through booleans/push-pull, re-resolves
    /// persisted `FaceRef`s against rebuilt geometry). Phase D, Task C1.
    let naming: TopoNaming = SignatureNaming()

    /// Per-node errors from the most recent `rebuildFrom` evaluation, surfaced
    /// to the editor/history panel (broken-ref / empty-geometry / kernel-failure
    /// badges). Empty when the last rebuild was clean.
    /// The replay memo (docs/INCREMENTAL_EVAL_DESIGN.md): per feature node, the
    /// fingerprint of its inputs and the delta it produced last time, so a
    /// rebuild re-runs only what changed. Threaded through `performRebuild`
    /// and adopted to the document's bodies after each apply; the read-only
    /// replays (`refreshEvalErrors`, `inputBody`) use a discarded copy.
    private var evalCache = EvalCache()
    /// Bumped on every write to `evalCache` / `lastEvalErrors` other than the
    /// badge refresh's own adoption (rebuilds, load, empty-graph clears). A
    /// badge replay that finds it changed knows fresher state landed.
    private var evalStateStamp = 0
    private var badgeReplayTask: Task<Void, Never>?
    /// Id of the latest badge replay. Cancellation is cooperative, so a
    /// superseded replay can still reach `adoptRefreshResult`; it is dropped
    /// there rather than restarting the badge work the newer one is doing.
    private var badgeReplayID = 0
    /// The geometry each body's row last received from `save()` this
    /// session, so an autosave encodes only bodies whose mesh, B-rep or
    /// primitive changed since (`SavedGeometry.matches`).
    private var savedGeometry: [UUID: SavedGeometry] = [:]
    private(set) var lastEvalErrors: [FeatureID: FeatureError] = [:]
    /// `FeatureGraph.evalInputsKey` of the state `lastEvalErrors` was
    /// computed for; nil when unknown. Undo/redo skip the badge replay when
    /// the key is unchanged: undoing a line in a sketch no feature reads
    /// replayed the whole history (6.8 s on a real model in Debug).
    private var lastEvalErrorsKey: UInt64?

    /// The face tables of the most recent APPLIED rebuild — the tables whose
    /// triangle indices are valid against the documents' CURRENT renders,
    /// which is what lets a live pick read a face's `elementName` at mint
    /// time (TOPO_NAMING_HISTORY_DESIGN step 4). Deliberately NOT populated
    /// by `refreshEvalErrors()`: that replay discards its bodies, so its
    /// tables describe scratch renders, and a name minted off a misaligned
    /// table would be a WRONG name — worse than the nil a fresh load mints.
    private(set) var lastFaceTables: [BodyID: FaceTable] = [:]

    /// Per-body kernel-face name maps from the same rebuild — what edge
    /// picks mint `EdgeName`s from (step 4b).
    private(set) var lastKernelNames: [BodyID: [Int: ElementName]] = [:]

    /// The `meshRevision` each retained table/name map describes. Live tools
    /// replace bodies WITHOUT re-evaluating (ReplaceBodyCommand), so the
    /// retained maps go stale the moment one runs — and a stale map could
    /// mint a WRONG name. Mint sites must check the body's current revision
    /// against this before trusting either map.
    private(set) var lastNamingRevisions: [BodyID: UInt64] = [:]

    /// Bumped on every document mutation; the editor observes this to rebuild
    /// the viewport scene.
    private(set) var changeCount = 0

    /// IDs of persisted rows this build could not decode at `load()` — an
    /// unknown feature kind written by a newer build, a newer `MeshBlob`
    /// version, or a corrupt blob. They are absent from `document`, but
    /// `save()` MUST treat them as live: skipping a row is recoverable, while
    /// letting the save diff delete it is permanent data loss (2026-08-25
    /// review, finding C1). A preserved feature row's `orderIndex` can drift
    /// relative to renumbered live rows; a fuzzy position on later recovery
    /// beats deletion.
    private var unreadableRows = UnreadableRows()

    private nonisolated struct UnreadableRows: Sendable {
        var bodies: Set<UUID> = []
        var sketches: Set<UUID> = []
        var planes: Set<UUID> = []
        var axes: Set<UUID> = []
        var images: Set<UUID> = []
        var symbols: Set<UUID> = []
        var features: Set<UUID> = []
        /// Bodies whose row decoded but one COLUMN did not — the column's
        /// blob must not be overwritten by the nil we decoded to.
        var bodyPrimitive: Set<UUID> = []
        var bodyMaterial: Set<UUID> = []
        var bodyFaceMaterials: Set<UUID> = []
        var bodyBrep: Set<UUID> = []
        /// The Items-folder blob failed to decode — leave the column alone.
        var itemFolders = false
        /// The pinned-measurements blob failed to decode — leave the column alone.
        var pinnedMeasurements = false
        /// The drawings blob failed to decode — leave the column alone.
        var drawings = false
        /// The visualization blob failed to decode — leave the column alone.
        var visualization = false
        /// The decals blob failed to decode — leave the column alone.
        var decals = false
        /// Whole rows that could not be decoded (absent from the document).
        var rowCount: Int {
            bodies.count + sketches.count + planes.count + axes.count
                + images.count + symbols.count + features.count
        }
        /// Bodies present in the document but missing some detail.
        var partialBodyCount: Int {
            bodyPrimitive.union(bodyMaterial).union(bodyFaceMaterials).union(bodyBrep).count
        }
        var count: Int { rowCount + partialBodyCount }
    }

    /// True when the store's `formatVersion` is newer than this build writes.
    /// The document still opens for viewing, but `save()` refuses to run —
    /// an older app must never rewrite a newer store.
    private(set) var storeIsNewerThanApp = false

    /// One-shot user-facing warning from `load()` (newer-format store, or
    /// "N items couldn't be read"); the editor surfaces it once on open.
    private(set) var loadWarning: String?

    /// Most recent `modelContext.save()` failure, nil after a clean save.
    /// Swallowing these silently was part of review finding C1.
    private(set) var lastSaveError: String?

    private var saveTask: Task<Void, Never>?
    #if DEBUG
    private(set) var debugLastSaveEncodedOffMain: Bool?
    #endif

    init(project: Project, modelContext: ModelContext) {
        self.project = project
        self.modelContext = modelContext
        load()
    }

    // MARK: - Mutations

    func perform(_ command: DocumentCommand) {
        undoStack.perform(command, on: &document)
        undoAppendCount &+= 1
        didChange()
    }

    /// Coalesce with the previous command (live drags, slider edits).
    func amend(_ command: DocumentCommand) {
        undoStack.amendLast(command, on: &document)
        undoResetGeneration &+= 1
        didChange()
    }

    /// Transient (non-undoable) document update, e.g. live transform during a
    /// drag before the final command is pushed on gesture end.
    func preview(_ mutate: (inout DesignDocument) -> Void) {
        mutate(&document)
        didChange(autosave: false)
    }

    /// While a rebuild is queued or in flight, undo/redo take a slot at the
    /// tail so they undo what the user perceives as the last action; idle
    /// or inside a slot they run synchronously as before.
    func undo(then: (@MainActor () -> Void)? = nil) {
        enqueueRebuild(.inline, then: then) { [weak self] in
            self?.undoNow()
            return nil
        }
    }

    func redo(then: (@MainActor () -> Void)? = nil) {
        enqueueRebuild(.inline, then: then) { [weak self] in
            self?.redoNow()
            return nil
        }
    }

    private func undoNow() {
        undoStack.undo(on: &document)
        undoResetGeneration &+= 1
        // A rebuild's errors were computed for the state being undone;
        // recompute for the restored state so badges track the document
        // rather than the last live edit (review S6 residual).
        didChange()
        // After didChange so the replay's generation is the post-undo count.
        refreshEvalErrors()
    }

    private func redoNow() {
        undoStack.redo(on: &document)
        undoResetGeneration &+= 1
        didChange()
        refreshEvalErrors()
    }

    private func didChange(autosave: Bool = true) {
        changeCount += 1
        if autosave {
            scheduleAutosave()
        }
    }

    // MARK: - Feature graph (Phase D, Task C1)

    /// Record a new feature node in the history as its own undoable step.
    ///
    /// Recording/undo approach: the undoable primitive is `AppendFeatureCommand`.
    /// When a feature is born alongside geometry (a primitive box, a new-body
    /// extrude), the editor bundles `AppendFeatureCommand` into the SAME
    /// `CompositeCommand` as the geometry command (`AddBodyCommand`,
    /// `BooleanCommand`, …) and performs that — so one undo drops both the mesh
    /// and the node. `record(_:)` is the standalone convenience for a node that
    /// has no paired geometry command; routing it through `perform` keeps it
    /// undoable and never leaves an orphan node behind on undo.
    func record(_ node: FeatureNode) {
        perform(AppendFeatureCommand(node: node))
    }

    /// Re-evaluate the feature graph and commit the resulting mesh changes as a
    /// single undo step, optionally applying a pending parameter edit first.
    ///
    /// Flow: apply `edit` to a graph copy so `evaluate` sees the new parameters →
    /// replay → diff the produced bodies against the current feature-owned bodies
    /// → build `ReplaceBody` (changed) / `AddBody` (new) / `DeleteBodies`
    /// (consumed) commands → bundle them with `edit` into one
    /// `CompositeCommand("Edit Feature")` and `perform` it, so a single undo
    /// reverts BOTH the parameter change and every downstream mesh.
    ///
    /// Non-feature bodies (imported meshes, copies) are untouched — only IDs a
    /// node minted (`FeatureNode.outputBodyIDs`, reused across rebuilds) are
    /// diffed. User-owned metadata evaluate doesn't model (name, transform,
    /// visibility, material) is carried forward onto rebuilt bodies so a param
    /// edit doesn't clobber a rename / gizmo move / hide / material.
    ///
    /// The `id` names the edited node for callers/telemetry; the replay itself is
    /// whole-graph (tranche 1 has no partial/rollback replay). Any evaluation
    /// errors are stored in `lastEvalErrors`; the good bodies are still applied.
    /// The body a feature CONSUMES, as it was before that feature ran.
    ///
    /// Read-only: replays a copy of the graph truncated just before `featureID`
    /// and hands back the requested body from that state. Nothing is committed
    /// and the document's revision counter is untouched — a local counter feeds
    /// the replay, because the result is a transient source for a preview and
    /// must not consume revisions the real document will hand out later.
    ///
    /// Needed because a blend REPLACES its body in place: by the time the user
    /// asks to edit the feature, the body under that `BodyID` already has the
    /// blend on it, and re-picking edges against it would pick the edges of the
    /// result rather than of the input.
    func inputBody(for featureID: FeatureID, bodyID: BodyID) -> Body? {
        var graph = document.features
        guard let index = graph.index(of: featureID) else { return nil }
        graph.rollbackIndex = index
        var counter: UInt64 = 1
        var scratch = evalCache   // read-only use of the memo; discarded
        let result = graph.evaluate(
            sketches: document.sketches,
            planes: document.planes,
            naming: naming,
            nextRevision: { counter &+= 1; return counter },
            cache: &scratch
        )
        return result.bodies.first { $0.id == bodyID }
    }

    /// The bodies the history would produce with feature `id` changed to
    /// `kind`, without touching the document or the memo: the live preview of
    /// editing a feature that later features build on, so a chamfer made
    /// after a fillet stays on screen while the fillet is resized. Against a
    /// copy of the memo, so everything before `id` is free. Nil when `id` or
    /// any later feature fails with the edit (the caller falls back).
    func previewBodies(editing id: FeatureID, to kind: FeatureKind) -> [Body]? {
        var graph = document.features
        guard let index = graph.index(of: id) else { return nil }
        graph.nodes[index].kind = kind
        var counter = Self.reserveScratchRevisions()
        var scratch = evalCache
        let result = graph.evaluate(
            sketches: document.sketches,
            planes: document.planes,
            naming: naming,
            nextRevision: { counter &+= 1; return counter },
            cache: &scratch
        )
        let affected = Set(graph.nodes[index...].map(\.id))
        guard !result.errors.keys.contains(where: affected.contains) else { return nil }
        return result.bodies
    }

    @discardableResult
    func rebuildFrom(_ id: FeatureID, edit: EditFeatureCommand? = nil,
                     mode: RebuildMode = .detached,
                     then: (@MainActor () -> Void)? = nil) -> RebuildTicket {
        enqueueRebuild(mode, then: then) { [weak self] in
            self?.editRequest(edit)
        }
    }

    private func editRequest(_ edit: EditFeatureCommand?) -> RebuildRequest {
        // Graph with the pending parameter edit applied, so replay sees the new
        // parameters without mutating the live document yet.
        var editedGraph = document.features
        if let edit, let index = editedGraph.index(of: edit.featureID) {
            editedGraph.nodes[index].kind = edit.after
        }
        let leading: [DocumentCommand] = edit.map { [$0] } ?? []
        return RebuildRequest(editedGraph: editedGraph, leadingCommands: leading,
                              title: L("Edit Feature"))
    }

    /// Append feature nodes and rebuild in ONE undo step (the appends ride as
    /// the composite's leading commands, so a single undo removes the nodes
    /// and reverts every body they moved or made). The interactive transform
    /// tools commit through here: a gizmo move becomes a `.transform` node,
    /// and from then on the graph owns the placement — `RebuildPlanner`
    /// deliberately resets document-level transforms on every replay.
    ///
    /// `extra` rides in the same composite after the appends — the sketch
    /// auto-hides a committing create tool owes (spec §11), so one undo
    /// also brings the sketch back.
    @discardableResult
    func recordAndRebuild(_ nodes: [FeatureNode], extra: [DocumentCommand] = [], title: String,
                          mode: RebuildMode = .detached,
                          then: (@MainActor () -> Void)? = nil) -> RebuildTicket {
        enqueueRebuild(mode, then: then) { [weak self] in
            guard let self, !nodes.isEmpty else { return nil }
            var editedGraph = self.document.features
            editedGraph.nodes.append(contentsOf: nodes)
            let appends: [DocumentCommand] = nodes.map { AppendFeatureCommand(node: $0, title: title) }
            return RebuildRequest(editedGraph: editedGraph, leadingCommands: appends + extra, title: title)
        }
    }

    /// Suppress / un-suppress a node and rebuild everything downstream in one
    /// undo step (History panel eye toggle). No-op if the flag is unchanged.
    @discardableResult
    func setSuppressed(_ id: FeatureID, _ value: Bool,
                       mode: RebuildMode = .detached,
                       then: (@MainActor () -> Void)? = nil) -> RebuildTicket {
        enqueueRebuild(mode, then: then) { [weak self] in
            guard let self, let node = self.document.features.node(id), node.suppressed != value
            else { return nil }
            var edited = self.document.features
            if let index = edited.index(of: id) { edited.nodes[index].suppressed = value }
            let cmd = SetFeatureSuppressedCommand(featureID: id, before: node.suppressed, after: value)
            return RebuildRequest(editedGraph: edited, leadingCommands: [cmd], title: cmd.title)
        }
    }

    /// Move (or clear, `nil`) the feature-graph rollback marker and rebuild
    /// everything downstream in one undo step (History panel roll-back). Nodes
    /// at/after the marker are no longer replayed, so their bodies are removed by
    /// the diff; returning to `nil` (latest) replays and restores them. Mirrors
    /// `setSuppressed`: no-op if the marker is unchanged.
    @discardableResult
    func setRollback(_ newIndex: Int?, mode: RebuildMode = .detached,
                     then: (@MainActor () -> Void)? = nil) -> RebuildTicket {
        enqueueRebuild(mode, then: then) { [weak self] in
            guard let self, self.document.features.rollbackIndex != newIndex else { return nil }
            var edited = self.document.features
            edited.rollbackIndex = newIndex
            let cmd = SetRollbackCommand(before: self.document.features.rollbackIndex, after: newIndex)
            return RebuildRequest(editedGraph: edited, leadingCommands: [cmd], title: cmd.title)
        }
    }

    /// Delete a node from the history and rebuild everything downstream in one
    /// undo step (History panel delete). The node's exclusively-owned bodies are
    /// removed; bodies still produced by surviving nodes are replaced.
    @discardableResult
    func deleteFeature(_ id: FeatureID, mode: RebuildMode = .detached,
                       then: (@MainActor () -> Void)? = nil) -> RebuildTicket {
        enqueueRebuild(mode, then: then) { [weak self] in
            self?.deleteFeatureRequest(id)
        }
    }

    private func deleteFeatureRequest(_ id: FeatureID) -> RebuildRequest? {
        guard let node = document.features.node(id),
              let index = document.features.index(of: id) else { return nil }
        let beforeRollback = document.features.rollbackIndex
        var edited = document.features
        edited.nodes.removeAll { $0.id == id }
        // Keep the evaluation graph's marker consistent with what
        // RemoveFeatureCommand.apply will set the live marker to: deleting an
        // ACTIVE node shortens the active prefix. Without this, `evaluate`'s
        // `prefix(rollbackIndex)` would pull a rolled-back node into the active
        // set and spuriously re-add its body while the real marker drops.
        if let cut = beforeRollback, index < cut { edited.rollbackIndex = cut - 1 }
        let cmd = RemoveFeatureCommand(index: index, node: node, beforeRollback: beforeRollback)
        return RebuildRequest(editedGraph: edited, leadingCommands: [cmd], title: cmd.title)
    }

    /// Delete bodies as ONE undo step, `with` riding first (the sketch
    /// entities a mixed Select-tool pick also deletes, `sketchIDs` naming
    /// their sketches).
    ///
    /// A body the history produced cannot just leave the document: every
    /// rebuild replays the history and adds back whatever it produces that
    /// is missing — a deleted solid reappeared the moment a new sketch was
    /// extruded (2026-12-03). Those bodies get a `.deleteBody` node instead,
    /// and the rebuild that records it removes them. Bodies no node made
    /// (imports, copies) are deleted from the document as before.
    @discardableResult
    func deleteBodies(_ ids: Set<BodyID>, with leading: DocumentCommand? = nil,
                      sketchIDs: Set<SketchID> = [], title: String = L("Delete"),
                      mode: RebuildMode = .detached,
                      then: (@MainActor () -> Void)? = nil) -> RebuildTicket {
        enqueueRebuild(mode, then: then) { [weak self] in
            self?.deleteBodiesRequest(ids, with: leading, sketchIDs: sketchIDs, title: title)
        }
    }

    /// Runs inside a rebuild slot: the loose-body path performs right here
    /// and returns nil; the node path (or loose-body + dependent sketch edit)
    /// returns the rebuild request.
    private func deleteBodiesRequest(_ ids: Set<BodyID>, with leading: DocumentCommand?,
                                     sketchIDs: Set<SketchID>, title: String) -> RebuildRequest? {
        // Mid-rebuild no node can be recorded (`performRebuild` would refuse
        // the nested replay), so every body is deleted from the document
        // alone, as before this fix, rather than the request being dropped.
        let refs: [BodyRef] = isRebuilding ? [] : document.bodies.compactMap { body in
            guard ids.contains(body.id),
                  let producer = document.features.nodes.last(where: {
                      $0.outputBodyIDs.contains(body.id)
                  }) else { return nil }
            return BodyRef(producer: producer.id, bodyID: body.id)
        }
        let loose = ids.subtracting(refs.map(\.bodyID))
            .filter { document.body(with: $0) != nil }
        var commands: [DocumentCommand] = leading.map { [$0] } ?? []
        if !loose.isEmpty { commands.append(DeleteBodiesCommand(ids: loose, document: document)) }

        guard !refs.isEmpty else {
            guard !commands.isEmpty else { return nil }
            if leading != nil, !sketchIDs.isEmpty,
               !isRebuilding,
               document.features.nodes.contains(where: {
                   !$0.referencedSketchIDs.isDisjoint(with: sketchIDs)
               }) {
                var preview = document
                for command in commands { command.apply(to: &preview) }
                return RebuildRequest(editedGraph: preview.features, leadingCommands: commands,
                                      title: title, sketches: preview.sketches)
            }
            let command = commands.count == 1
                ? commands[0] : CompositeCommand(title: title, commands: commands)
            perform(command)
            return nil
        }
        let node = FeatureNode(name: title, kind: .deleteBody(bodies: refs), outputBodyIDs: [])
        commands.insert(AppendFeatureCommand(node: node, title: title), at: 0)
        // Evaluate exactly what the commands leave behind: the new node at
        // the rollback point when there is one, and the sketches after any
        // removal riding along (a folder's sketches included), so the replay
        // and its eval errors describe the post-delete document.
        var preview = document
        for command in commands { command.apply(to: &preview) }
        return RebuildRequest(editedGraph: preview.features, leadingCommands: commands, title: title,
                              sketches: preview.sketches)
    }

    /// Reorder a node to `newIndex` and rebuild everything downstream in one undo
    /// step (History panel drag-to-reorder). `evaluate` replays nodes in array
    /// order, so moving a node before one it references breaks that reference and
    /// surfaces a `.brokenRef` error on the dependent node (the
    /// reorder is allowed, the error is shown). The rollback marker is a positional
    /// count and is left unchanged. No-op if the position doesn't actually change.
    @discardableResult
    func moveFeature(_ id: FeatureID, to newIndex: Int,
                     mode: RebuildMode = .detached,
                     then: (@MainActor () -> Void)? = nil) -> RebuildTicket {
        enqueueRebuild(mode, then: then) { [weak self] in
            guard let self, let from = self.document.features.index(of: id) else { return nil }
            var edited = self.document.features
            let node = edited.nodes.remove(at: from)
            let clamped = min(max(newIndex, 0), edited.nodes.count)
            guard clamped != from else { return nil }
            edited.nodes.insert(node, at: clamped)
            let cmd = MoveFeatureCommand(featureID: id, from: from, to: clamped)
            return RebuildRequest(editedGraph: edited, leadingCommands: [cmd], title: cmd.title)
        }
    }

    /// Guards `performRebuild` against re-entrancy. `performRebuild` ends by
    /// `perform`ing one internal `CompositeCommand`; that document mutation must
    /// never start a nested replay (e.g. via a sketch-driven rebuild). Set for
    /// the duration of `performRebuild`'s body (see the `defer` there).
    private var isRebuilding = false

    // MARK: - Rebuild queue (docs/OFF_MAIN_EVAL_DESIGN.md S1b, step 6b-1)

    private struct PendingRebuild {
        let mode: RebuildMode
        let build: @MainActor () -> RebuildRequest?
        let then: (@MainActor () -> Void)?
        let ticket: RebuildTicket
    }

    /// Requests waiting their turn, in call order.
    @ObservationIgnored private var rebuildQueue: [PendingRebuild] = []
    /// The detached request between its start and its landing.
    @ObservationIgnored private var inFlightRebuild: PendingRebuild?
    @ObservationIgnored private var inFlightRequest: RebuildRequest?
    @ObservationIgnored private var inFlightWarmTask: Task<Void, Never>?
    @ObservationIgnored private var inFlightWarmToken: Int = 0
    /// Sketches snapshotted at `launchWarm` when `request.sketches == nil`,
    /// used to commute pure sketch edits that arrive while warming.
    @ObservationIgnored private var inFlightSnapshotSketches: [Sketch]?
    @ObservationIgnored private var inFlightExpectedChangeCount = 0
    @ObservationIgnored private var pendingSketchEditsDuringInFlight = 0
    /// Monotonic append count (`perform`) and reset generation (`amend`/undo/redo/load),
    /// so a deferred sketch rebuild folds into its exact undo step even when
    /// newer steps were pushed ahead of it.
    @ObservationIgnored private var undoAppendCount = 0
    @ObservationIgnored private var undoResetGeneration = 0
    /// Depth of the running request's slot (builder, apply, `then`) on the
    /// stack: an `.inline` request made from inside it runs synchronously.
    @ObservationIgnored private var slotDepth = 0
    /// Bumped by `load()`: a warm that finishes after a reload is dropped.
    @ObservationIgnored private var rebuildGeneration = 0
    @ObservationIgnored private var settleWaiters: [CheckedContinuation<Void, Never>] = []

    /// True while any rebuild request is queued or in flight.
    private(set) var isRebuildPending = false

    private var rebuildQueueBusy: Bool { !rebuildQueue.isEmpty || inFlightRebuild != nil }

    /// Most detached warm attempts per request before it applies on main.
    nonisolated static let maxDetachedRebuildAttempts = 3

    /// The one door every rebuild goes through. `build` runs on main when the
    /// request STARTS (so guards and `before` values read the document as it
    /// is then); nil means no-op. Requests run one at a time in call order;
    /// `then` runs right after its request lands, inside its slot.
    ///
    /// `.inline` runs synchronously when the queue is idle or when called
    /// from inside a slot; otherwise it queues. `.detached` warms the memo
    /// off the main actor first (`warmRebuild`) and then applies on main,
    /// where every node is a cache hit.
    @discardableResult
    func enqueueRebuild(_ mode: RebuildMode, then: (@MainActor () -> Void)? = nil,
                        _ build: @escaping @MainActor () -> RebuildRequest?) -> RebuildTicket {
        let ticket = RebuildTicket()
        if mode == .inline, slotDepth > 0 || !rebuildQueueBusy {
            runInlineSlot(PendingRebuild(mode: mode, build: build, then: then, ticket: ticket))
            return ticket
        }
        rebuildQueue.append(PendingRebuild(mode: mode, build: build, then: then, ticket: ticket))
        isRebuildPending = true
        pumpRebuildQueue()
        return ticket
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

    #if DEBUG
    @ObservationIgnored var debugBeforeLandWarm: (@MainActor (_ attempt: Int) -> Void)?

    func debugInjectEvalCacheEntry(for id: FeatureID, fingerprint: UInt64,
                                   alternateFingerprint: UInt64? = nil) {
        evalCache.entries[id] = EvalCacheEntry(fingerprint: fingerprint, delta: EvalNodeDelta())
        if let alternateFingerprint {
            evalCache.alternates[id] = [EvalCacheEntry(fingerprint: alternateFingerprint,
                                                       delta: EvalNodeDelta())]
        }
        evalStateStamp &+= 1
    }

    func debugEvalCacheAlternateFingerprints(for id: FeatureID) -> [UInt64] {
        evalCache.alternates[id]?.map(\.fingerprint) ?? []
    }

    nonisolated static let debugWarmDelaySeconds: TimeInterval = {
        let ms = Double(ProcessInfo.processInfo.environment["M3D_DEBUG_REBUILD_WARM_DELAY_MS"] ?? "") ?? 0
        return ms > 0 ? ms / 1000.0 : 0
    }()
    #endif

    private func runInlineSlot(_ pending: PendingRebuild) {
        slotDepth += 1
        if let request = pending.build() { performRebuild(request) }
        pending.then?()
        slotDepth -= 1
        pending.ticket.markLanded()
        if slotDepth == 0 { pumpRebuildQueue() }
    }

    private func pumpRebuildQueue() {
        guard slotDepth == 0, inFlightRebuild == nil else { return }
        guard !rebuildQueue.isEmpty else {
            isRebuildPending = false
            let waiters = settleWaiters
            settleWaiters = []
            waiters.forEach { $0.resume() }
            return
        }
        let next = rebuildQueue.removeFirst()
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

    private func launchWarm(_ request: RebuildRequest, attempt: Int) {
        inFlightWarmTask?.cancel()
        inFlightWarmToken &+= 1
        let token = inFlightWarmToken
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
            let warmed = Self.warmRebuild(graph: graph, sketches: sketches, planes: planes,
                                          naming: naming, cache: cache,
                                          isCancelled: { Task.isCancelled })
            await self?.landWarm(warmed, changeCountAtSnapshot: count, evaluatedKey: key,
                                 generation: generation, attempt: attempt, token: token)
        }
    }

    private func landWarm(_ warmed: EvalCache, changeCountAtSnapshot: Int, evaluatedKey: UInt64?,
                          generation: Int, attempt: Int, token: Int) {
        guard !Task.isCancelled,
              generation == rebuildGeneration,
              token == inFlightWarmToken,
              let pending = inFlightRebuild else { return }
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

    private func finishDetached(applying request: RebuildRequest?, commuteBelowTopCount: Int = 0) {
        guard let pending = inFlightRebuild else { return }
        slotDepth += 1
        if let request { performRebuild(request, commuteBelowTopCount: commuteBelowTopCount) }
        pending.then?()
        slotDepth -= 1
        inFlightRebuild = nil
        inFlightRequest = nil
        inFlightWarmTask = nil
        inFlightWarmToken &+= 1
        inFlightSnapshotSketches = nil
        inFlightExpectedChangeCount = 0
        pendingSketchEditsDuringInFlight = 0
        pending.ticket.markLanded()
        if slotDepth == 0 { pumpRebuildQueue() }
    }

    /// `load()`: forget every pending request (their tickets complete so
    /// nobody awaits forever) and drop any warm still running.
    private func resetRebuildQueue() {
        rebuildGeneration &+= 1
        undoResetGeneration &+= 1
        inFlightWarmTask?.cancel()
        inFlightWarmTask = nil
        inFlightWarmToken &+= 1
        let dropped = rebuildQueue.map(\.ticket) + [inFlightRebuild?.ticket].compactMap { $0 }
        rebuildQueue = []
        inFlightRebuild = nil
        inFlightRequest = nil
        inFlightSnapshotSketches = nil
        inFlightExpectedChangeCount = 0
        pendingSketchEditsDuringInFlight = 0
        isRebuildPending = false
        dropped.forEach { $0.markLanded() }
        let waiters = settleWaiters
        settleWaiters = []
        waiters.forEach { $0.resume() }
    }

    enum RebuildLandingDecision: Equatable { case apply, reevaluate, applyInline, noop }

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
    private func rebuildForSketchChange(sketchIDs: Set<SketchID>,
                                        mode: RebuildMode = .detached,
                                        then: (@MainActor () -> Void)? = nil) -> RebuildTicket {
        enqueueRebuild(mode, then: then) { [weak self] in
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
        return enqueueRebuild(mode, then: then) { [weak self] in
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

    /// Core of every graph-driven rebuild: replay `editedGraph`, diff the
    /// produced bodies against the current feature-owned bodies, and commit the
    /// mesh changes plus `leadingCommands` (the graph mutation itself) as ONE
    /// undoable `CompositeCommand`. Shared by `rebuildFrom`, `setSuppressed`, and
    /// `deleteFeature` so all three stay a single undo step.
    private func performRebuild(_ request: RebuildRequest, commuteBelowTopCount: Int = 0) {
        performRebuild(request.editedGraph, leadingCommands: request.leadingCommands,
                       title: request.title, sketches: request.sketches,
                       amendUndoStep: request.amendUndoStep,
                       commuteBelowTopCount: commuteBelowTopCount)
    }

    private func performRebuild(
        _ editedGraph: FeatureGraph, leadingCommands: [DocumentCommand], title: String,
        sketches: [Sketch]? = nil,
        amendUndoStep: (command: DocumentCommand, appendCount: Int, resetGeneration: Int)? = nil,
        commuteBelowTopCount: Int = 0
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

        // The pure core (RebuildPlanner, docs/OFF_MAIN_EVAL_DESIGN.md slice 0):
        // replay against `evalCache` (memoised — unchanged nodes are spliced),
        // diff against the live bodies, produce the commands. `nextRevision`
        // advances the REAL document counter so every emitted revision is
        // globally unique (added bodies keep theirs; replaced bodies get a
        // fresh one again in ReplaceBodyCommand.apply). `sketches` override:
        // performWithSketchRebuild evaluates against a preview that already
        // contains its (not-yet-performed) sketch edit.
        let plan = RebuildPlanner.plan(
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
            didChange()
        } else {
            perform(CompositeCommand(title: title, commands: plan.commands))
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
    private func adoptCachedBodies() {
        evalCache.adopt(Dictionary(uniqueKeysWithValues: document.bodies.map { ($0.id, $0) }),
                        order: document.features.nodes.map(\.id))
    }

    /// Stamp which body revisions `lastFaceTables`/`lastKernelNames`
    /// describe, from the DOCUMENT's post-apply state.
    private func captureNamingRevisions<S: Sequence>(for ids: S) where S.Element == BodyID {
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

    /// Edit a pattern feature's `PatternSpec` and rebuild everything downstream in
    /// one undo step. Unlike `editFeature`, a pattern edit can change how many
    /// instance bodies the node owns (its `count`), so this resizes the node's
    /// `outputBodyIDs` alongside the spec:
    ///
    /// - `desiredCopies = max(0, spec.count - 1)` (the original is the source body,
    ///   not an emitted copy — see `evalPattern`, which emits ids `1..<count`).
    /// - GROW: append fresh `BodyID()`s to the node's current `outputBodyIDs` until
    ///   it holds `desiredCopies`. The extra ids aren't in the live graph's owned
    ///   set, so `performRebuild`'s diff sees them only in the produced bodies →
    ///   `AddBody`.
    /// - SHRINK: `prefix(desiredCopies)` the current ids; the dropped tail ids stay
    ///   in the live node's `outputBodyIDs`, so `performRebuild` unions them into
    ///   `ownedIDs`, finds the replay no longer produces them → `DeleteBodies`.
    ///
    /// The `EditFeatureOutputsCommand` (swapping BOTH kind and outputBodyIDs) rides
    /// the SAME `performRebuild` as the mesh diff — so one undo reverts the spec,
    /// the ownership change, and every instance mesh. The graph copy handed to
    /// `performRebuild` has both the new spec and the resized ids, so `evaluate`
    /// has exactly enough ids to emit `desiredCopies` instances. No-op unless the
    /// node exists and is a `.pattern`.
    @discardableResult
    func editPatternFeature(_ id: FeatureID, spec: PatternSpec, mode: RebuildMode = .detached,
                            then: (@MainActor () -> Void)? = nil) -> RebuildTicket {
        enqueueRebuild(mode, then: then) { [weak self] in
            self?.patternEditRequest(id, spec: spec)
        }
    }

    private func patternEditRequest(_ id: FeatureID, spec: PatternSpec) -> RebuildRequest? {
        guard let node = document.features.node(id),
              case let .pattern(bodyRef, _) = node.kind else { return nil }

        let desiredCopies = max(0, spec.count - 1)
        var afterOutputs = node.outputBodyIDs
        if afterOutputs.count > desiredCopies {
            afterOutputs = Array(afterOutputs.prefix(desiredCopies))
        } else {
            while afterOutputs.count < desiredCopies { afterOutputs.append(BodyID()) }
        }

        let afterKind = FeatureKind.pattern(body: bodyRef, spec: spec)
        let cmd = EditFeatureOutputsCommand(
            featureID: id,
            beforeKind: node.kind,
            afterKind: afterKind,
            beforeOutputs: node.outputBodyIDs,
            afterOutputs: afterOutputs
        )

        // Graph copy with the new spec AND resized ids so `evaluate` sees the new
        // parameters and has exactly enough ids to emit `desiredCopies` copies —
        // mirroring `rebuildFrom`'s edited-graph pattern.
        var editedGraph = document.features
        if let index = editedGraph.index(of: id) {
            editedGraph.nodes[index].kind = afterKind
            editedGraph.nodes[index].outputBodyIDs = afterOutputs
        }
        return RebuildRequest(editedGraph: editedGraph, leadingCommands: [cmd], title: cmd.title)
    }

    // MARK: - Variables (Phase D, Task B1 / spec §6.6)

    /// The current `[name: value]` map of successfully-resolved document
    /// variables (creation-order rule; failed/forward refs are absent). Feature
    /// `Expr` formulas and sketch `SketchDimension` formulas evaluate against this.
    func variableValues() -> [String: Double] {
        VariableTable.resolve(document.variables).values
    }

    /// Re-evaluate every formula-bearing `Expr` on `kind` against `values`,
    /// returning a new kind if ANY of its values changed, or `nil` when nothing
    /// changed (so callers only emit an edit for genuinely affected nodes).
    /// `FeatureKind` is not Equatable, so change detection is per-`Expr` value.
    /// The `formula` is always preserved on the rebuilt `Expr`.
    static func reevaluatedKind(
        _ kind: FeatureKind, with values: [String: Double]
    ) -> FeatureKind? {
        func updated(_ expr: Expr) -> Expr? {
            guard let formula = expr.formula else { return nil }  // not variable-driven
            // A formula that no longer resolves — its variable was deleted or
            // renamed — errors to 0 (spec §6.6). Propagate the 0 so the breakage
            // surfaces (the step goes empty/errored) rather than silently keeping
            // the last resolved value with a now-dangling formula.
            let v = ExpressionEvaluator.evaluate(formula, variables: values) ?? 0
            guard v != expr.value else { return nil }
            return Expr(value: v, formula: formula)
        }
        switch kind {
        case let .extrude(profile, plane, distance, symmetric, boolean, extras):
            guard let d = updated(distance) else { return nil }
            return .extrude(
                profile: profile, plane: plane, distance: d,
                symmetric: symmetric, boolean: boolean, extraProfiles: extras)
        case let .revolve(profile, plane, axis, angle, boolean):
            guard let a = updated(angle) else { return nil }
            return .revolve(profile: profile, plane: plane, axis: axis, angle: a, boolean: boolean)
        case let .pushPull(face, distance, mode):
            guard let d = updated(distance) else { return nil }
            return .pushPull(face: face, distance: d, mode: mode)
        case let .scaleFace(face, factor):
            guard let f = updated(factor) else { return nil }
            return .scaleFace(face: face, factor: f)
        case let .rotateFace(face, angle, axis):
            guard let a = updated(angle) else { return nil }
            return .rotateFace(face: face, angle: a, axis: axis)
        default:
            return nil
        }
    }

    /// The variable formulas a node's parameters are driven by (empty when
    /// every value was typed). The same parameters `reevaluatedKind` revisits.
    static func formulas(of kind: FeatureKind) -> [String] {
        let exprs: [Expr]
        switch kind {
        case let .extrude(_, _, distance, _, _, _): exprs = [distance]
        case let .revolve(_, _, _, angle, _): exprs = [angle]
        case let .pushPull(_, distance, _): exprs = [distance]
        case let .scaleFace(_, factor): exprs = [factor]
        case let .rotateFace(_, angle, _): exprs = [angle]
        default: exprs = []
        }
        return exprs.compactMap(\.formula)
    }

    /// Pre-resolve feature `Expr` formulas against the current variable values,
    /// writing the fresh `.value` into `document.features` IN PLACE. Optional hook
    /// for a rebuild triggered by means OTHER than a variable edit (so it still
    /// honours current variable values): `evaluate()` reads `Expr.value`, never
    /// `.formula`, so the graph must already hold the resolved values before any
    /// `performRebuild`. Not undoable — `.value` is a derived cache of `.formula`.
    func resolveExprFormulas() {
        let values = variableValues()
        for index in document.features.nodes.indices {
            if let newKind = Self.reevaluatedKind(document.features.nodes[index].kind, with: values) {
                document.features.nodes[index].kind = newKind
            }
        }
    }

    /// Fan-out after any variable add/edit/delete (the VM performs the mutating
    /// command, then calls this):
    ///
    /// (a) Re-resolve `document.variables` (creation-order rule) and write the
    ///     resolved `.value` back into each variable — a derived cache, updated in
    ///     place (not a separate undo step; undoing the triggering command restores
    ///     the prior snapshots).
    /// (b) FEATURE fan-out: recompute every feature `Expr` that carries a `formula`;
    ///     the changed nodes' `EditFeatureCommand`s ride the SAME `performRebuild`
    ///     as the downstream mesh diff, so one undo reverts the whole feature
    ///     rebuild. The edited graph is pre-resolved so `evaluate()` reads the new
    ///     `.value`.
    /// (c) SKETCH fan-out: recompute every `SketchDimension` that carries a
    ///     `formula`; each affected sketch re-solves (SketchSolverBridge) and
    ///     rebuilds its dependents via `rebuildForSketchChange` — as its OWN undo
    ///     step, SEPARATE from the feature rebuild (atomic bundling is a later
    ///     tranche).
    ///
    /// Steps (a)–(c) and the dependent feature/sketch rebuilds are deferred
    /// through the rebuild queue so an in-flight rebuild settles before
    /// variables or sketches mutate. Guarded by `isRebuilding` so a rebuild
    /// already in flight never re-enters.
    @discardableResult
    func variablesDidChange(mode: RebuildMode = .detached,
                            then: (@MainActor () -> Void)? = nil) -> RebuildTicket {
        guard !isRebuilding else {
            then?()
            let ticket = RebuildTicket()
            ticket.markLanded()
            return ticket
        }

        var didPrepare = false
        var touchedSketchIDs: Set<SketchID> = []

        @MainActor
        func prepareIfNeeded(_ session: DocumentSession) {
            guard !didPrepare else { return }
            didPrepare = true

            // (a) Resolve + cache values back into the variables.
            let resolved = VariableTable.resolve(session.document.variables)
            let values = resolved.values
            for index in session.document.variables.indices where index < resolved.resolved.count {
                session.document.variables[index].value = resolved.resolved[index].value
            }
            session.didChange()

            // (c) Sketch dimension formulas -> one re-solve step per sketch.
            for sketchIndex in session.document.sketches.indices {
                let sketch = session.document.sketches[sketchIndex]
                var proposed = sketch
                var dimCommands: [DocumentCommand] = []
                for dimIndex in sketch.dimensions.indices {
                    let before = sketch.dimensions[dimIndex]
                    guard let formula = before.formula else { continue }
                    // Broken formula (deleted/renamed variable) errors to 0 — surface
                    // it rather than silently keeping the stale dimension value.
                    let v = ExpressionEvaluator.evaluate(formula, variables: values) ?? 0
                    guard v != before.value else { continue }
                    var after = before
                    after.value = v
                    proposed.dimensions[dimIndex] = after
                    dimCommands.append(UpdateSketchDimensionCommand(
                        sketchID: sketch.id, before: before, after: after))
                }
                guard !dimCommands.isEmpty else { continue }

                let outcome = SketchSolverBridge.solveOutcome(
                    proposed, movingEntity: nil, dragTarget: nil)
                var commands = dimCommands
                // Same gate as the drag path (R2-3): if the new dimension values
                // make the system CONFLICTING, the dimensions still update (they
                // are what the user's variable edit means) but the solver's
                // best-fit compromise is NOT written over the geometry.
                if outcome.structuralResidual <= 1e-3 {
                    for (before, after) in zip(sketch.entities, outcome.entities) where before != after {
                        commands.append(UpdateSketchEntityCommand(
                            sketchID: sketch.id, before: before, after: after))
                    }
                }
                session.perform(CompositeCommand(title: L("Variables"), commands: commands))
                touchedSketchIDs.insert(sketch.id)
            }
        }

        enqueueRebuild(mode, then: nil) { [weak self] in
            guard let self, !self.isRebuilding else { return nil }
            prepareIfNeeded(self)
            let resolved = VariableTable.resolve(self.document.variables)
            let currentValues = resolved.values
            var editedGraph = self.document.features
            var editCommands: [DocumentCommand] = []
            for (index, node) in self.document.features.nodes.enumerated() {
                guard let newKind = Self.reevaluatedKind(node.kind, with: currentValues) else { continue }
                editCommands.append(EditFeatureCommand(
                    featureID: node.id, before: node.kind, after: newKind))
                editedGraph.nodes[index].kind = newKind
            }
            guard !editCommands.isEmpty else { return nil }
            return RebuildRequest(editedGraph: editedGraph, leadingCommands: editCommands,
                                  title: L("Variables"))
        }

        return enqueueRebuild(mode, then: then) { [weak self] in
            guard let self, !self.isRebuilding else { return nil }
            prepareIfNeeded(self)
            guard !touchedSketchIDs.isEmpty,
                  self.document.features.nodes.contains(where: {
                      !$0.referencedSketchIDs.isDisjoint(with: touchedSketchIDs)
                  }) else { return nil }
            return RebuildRequest(editedGraph: self.document.features, leadingCommands: [],
                                  title: L("Update Sketch"))
        }
    }

    // MARK: - Persistence

    private func load() {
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
        for (position, persisted) in project.features
            .sorted(by: { $0.orderIndex < $1.orderIndex }).enumerated() {
            if let node = decodeFeature(persisted) {
                loaded.features.nodes.append(node)
            } else {
                unreadableRows.features.insert(persisted.featureID)
                if let marker = savedMarker, position < marker {
                    skippedBeforeMarker += 1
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
    private func scheduleLoadKernelEdges() {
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
    private func adoptLoadKernelEdges(_ found: [(BodyID, BRepHandle, (segments: [SIMD3<Float>], ids: [UInt32]))]) {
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
    private func scheduleLoadEvalRefresh() {
        guard !document.features.nodes.isEmpty else {
            evalStateStamp &+= 1
            lastEvalErrors = [:]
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
            await self?.adoptLoadEvalResult(result.errors, memo: scratch, bodies: result.bodies,
                                             key: key, generation: generation)
        }
    }

    /// Where a background replay's revisions start: far above anything the
    /// document's own counter reaches, so a memo body that is never handed
    /// the document's revision (an intermediate an in-place op re-puts) can
    /// never share one with a real body and fool the GPU cache.
    nonisolated static let scratchRevisionBase: UInt64 = 1 << 62

    private nonisolated static let scratchRevisionNext = OSAllocatedUnfairLock(initialState: scratchRevisionBase)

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

    enum BadgeAdoptDecision: Equatable { case apply, rerun, drop }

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
    private func adoptLoadEvalResult(_ errors: [FeatureID: FeatureError], memo: EvalCache, bodies: [Body],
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
        lastEvalErrorsKey = key
        guard stillCurrent, evalCache.entries.isEmpty,
              Self.replayMatchesDocument(bodies, document.bodies) else { return }
        evalCache = memo
        adoptCachedBodies()
    }

    /// What an off-main badge replay hands back to the main actor.
    nonisolated struct BadgeReplayResult: Sendable {
        var errors: [FeatureID: FeatureError]
        var key: UInt64?
        var memo: EvalCache
        var bodies: [Body]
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
        return BadgeReplayResult(errors: result.errors, key: key, memo: scratch, bodies: result.bodies)
    }

    /// Recompute `lastEvalErrors` WITHOUT touching any body, off the main
    /// actor (undo/redo froze the UI 715 ms: the inputs key plus the replay).
    /// Value copies are snapshotted here; the result lands in
    /// `adoptRefreshResult`, which drops, re-runs or applies it. Called
    /// after undo/redo (R4-N6 / S6); `lastEvalErrors` is `@Observable`, so
    /// the late write refreshes the views that read it.
    private func refreshEvalErrors() {
        badgeReplayTask?.cancel()
        guard !document.features.nodes.isEmpty else {
            evalStateStamp &+= 1
            lastEvalErrors = [:]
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
    private func adoptRefreshResult(_ result: BadgeReplayResult, replayID: Int, generation: Int, stamp: Int) {
        guard replayID == badgeReplayID else { return }
        switch Self.badgeAdoptDecision(stampAtSnapshot: stamp, stampNow: evalStateStamp,
                                       generation: generation, changeCountNow: changeCount) {
        case .drop: return
        case .rerun: refreshEvalErrors(); return
        case .apply: break
        }
        lastEvalErrors = result.errors
        lastEvalErrorsKey = result.key
        guard Self.replayMatchesDocument(result.bodies, document.bodies) else { return }
        evalCache = result.memo
        adoptCachedBodies()
    }

    private func scheduleAutosave() {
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

    #if DEBUG
    func debugFlushScheduledSave() async {
        await saveTask?.value
    }
    #endif

    func save() {
        saveTask?.cancel()
        saveTask = nil

        // A store written by a NEWER format must never be rewritten by this
        // build — the diffs below would delete every row it couldn't decode.
        // The user was warned at load (`loadWarning`).
        guard !storeIsNewerThanApp else { return }
        let payload = Self.encodeSavePayload(makeSaveSnapshot())
        applyEncodedSave(payload)
    }

    private nonisolated struct SaveSnapshot: Sendable {
        let document: DesignDocument
        let savedGeometry: [UUID: SavedGeometry]
        let persistedBodyIDs: Set<UUID>
        let unreadableRows: UnreadableRows
        let changeCount: Int
    }

    private nonisolated struct EncodedGeometryPayload: Sendable {
        let primitiveData: Data?
        let meshData: Data
        let brepData: Data?
        let savedGeometry: SavedGeometry
    }

    private nonisolated struct EncodedBody: Sendable {
        let id: UUID
        let name: String
        let isHidden: Bool
        let transformData: Data
        let materialData: Data?
        let faceMaterialsData: Data?
        let geometry: EncodedGeometryPayload?
    }

    private nonisolated struct EncodedFeature: Sendable {
        let id: UUID
        let orderIndex: Int
        let name: String
        let suppressed: Bool
        let kindData: Data
        let outputBodyIDData: Data
    }

    private nonisolated struct EncodedVariable: Sendable {
        let id: UUID
        let orderIndex: Int
        let name: String
        let expression: String
        let value: Double
    }

    private nonisolated struct EncodedSavePayload: Sendable {
        let liveBodyIDs: Set<UUID>
        let bodies: [EncodedBody]
        let liveSketchIDs: Set<UUID>
        let sketches: [(id: UUID, data: Data)]
        let livePlaneIDs: Set<UUID>
        let planes: [(id: UUID, data: Data)]
        let liveAxisIDs: Set<UUID>
        let axes: [(id: UUID, data: Data)]
        let liveImageIDs: Set<UUID>
        let images: [(id: UUID, infoData: Data, imageData: Data)]
        let liveSymbolIDs: Set<UUID>
        let symbols: [(id: UUID, data: Data)]
        let liveFeatureIDs: Set<UUID>
        let features: [EncodedFeature]
        let rollbackIndex: Int?
        let liveVariableIDs: Set<UUID>
        let variables: [EncodedVariable]
        let itemFoldersData: Data??
        let pinnedMeasurementsData: Data??
        let drawingsData: Data??
        let decalsData: Data??
        let visualizationData: Data??
        let encodedOffMain: Bool
    }

    private func makeSaveSnapshotIfWritable() -> SaveSnapshot? {
        storeIsNewerThanApp ? nil : makeSaveSnapshot()
    }

    private func makeSaveSnapshot() -> SaveSnapshot {
        SaveSnapshot(
            document: document,
            savedGeometry: savedGeometry,
            persistedBodyIDs: Set(project.bodies.map(\.bodyID)),
            unreadableRows: unreadableRows,
            changeCount: changeCount
        )
    }

    private nonisolated static func encodeSavePayload(_ snapshot: SaveSnapshot) -> EncodedSavePayload {
        let document = snapshot.document
        let encoder = JSONEncoder()

        var liveBodyIDs = Set<UUID>()
        var encodedBodies = [EncodedBody]()
        encodedBodies.reserveCapacity(document.bodies.count)
        for body in document.bodies {
            liveBodyIDs.insert(body.id.raw)
            guard let transformData = try? encoder.encode(body.transform) else { continue }
            let materialData = body.material.flatMap { try? encoder.encode($0) }
            let faceMaterialsData = body.faceMaterials.isEmpty ? nil : try? encoder.encode(body.faceMaterials)
            let geometry: EncodedGeometryPayload?
            if snapshot.persistedBodyIDs.contains(body.id.raw),
               snapshot.savedGeometry[body.id.raw]?.matches(body) == true {
                geometry = nil
            } else {
                let primitiveData = body.primitive.flatMap { try? encoder.encode($0) }
                let meshData = MeshBlob.encode(body.render)
                let brepData = body.brep.flatMap { OCCTKernel.serialize($0) }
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
            guard let data = try? encoder.encode(sketch) else { continue }
            encodedSketches.append((sketch.id.raw, data))
        }

        var livePlaneIDs = Set<UUID>()
        var encodedPlanes = [(id: UUID, data: Data)]()
        for plane in document.planes {
            livePlaneIDs.insert(plane.id.raw)
            guard let data = try? encoder.encode(plane) else { continue }
            encodedPlanes.append((plane.id.raw, data))
        }

        var liveAxisIDs = Set<UUID>()
        var encodedAxes = [(id: UUID, data: Data)]()
        for axis in document.axes {
            liveAxisIDs.insert(axis.id.raw)
            guard let data = try? encoder.encode(axis) else { continue }
            encodedAxes.append((axis.id.raw, data))
        }

        var liveImageIDs = Set<UUID>()
        var encodedImages = [(id: UUID, infoData: Data, imageData: Data)]()
        for image in document.images {
            liveImageIDs.insert(image.id.raw)
            // Blob lives in the externalStorage column; strip it from the JSON.
            var info = image
            info.imageData = Data()
            guard let infoData = try? encoder.encode(info) else { continue }
            encodedImages.append((image.id.raw, infoData, image.imageData))
        }

        var liveSymbolIDs = Set<UUID>()
        var encodedSymbols = [(id: UUID, data: Data)]()
        for symbol in document.symbols {
            liveSymbolIDs.insert(symbol.id.raw)
            guard let data = try? encoder.encode(symbol) else { continue }
            encodedSymbols.append((symbol.id.raw, data))
        }

        var liveFeatureIDs = Set<UUID>()
        var encodedFeatures = [EncodedFeature]()
        encodedFeatures.reserveCapacity(document.features.nodes.count)
        for (index, node) in document.features.nodes.enumerated() {
            liveFeatureIDs.insert(node.id.raw)
            encodedFeatures.append(EncodedFeature(
                id: node.id.raw,
                orderIndex: index,
                name: node.name,
                suppressed: node.suppressed,
                kindData: encodeFeatureKind(node.kind),
                outputBodyIDData: encodeBodyIDs(node.outputBodyIDs)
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
            itemFoldersData = .some(folders.isEmpty ? nil : try? encoder.encode(folders))
        } else {
            itemFoldersData = nil
        }

        let pinnedMeasurementsData: Data??
        if !snapshot.unreadableRows.pinnedMeasurements {
            let pins = document.pinnedMeasurements
            pinnedMeasurementsData = .some(pins.isEmpty ? nil : try? encoder.encode(pins))
        } else {
            pinnedMeasurementsData = nil
        }

        let drawingsData: Data??
        if !snapshot.unreadableRows.drawings {
            let drawings = document.drawings
            drawingsData = .some(drawings.isEmpty ? nil : try? encoder.encode(drawings))
        } else {
            drawingsData = nil
        }

        let decalsData: Data??
        if !snapshot.unreadableRows.decals {
            let decals = document.decals
            decalsData = .some(decals.isEmpty ? nil : try? encoder.encode(decals))
        } else {
            decalsData = nil
        }

        let visualizationData: Data??
        if !snapshot.unreadableRows.visualization {
            let environment = document.visualization
            visualizationData = .some(environment == VisualizationEnvironment() ? nil : try? encoder.encode(environment))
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
            rollbackIndex: document.features.rollbackIndex,
            liveVariableIDs: liveVariableIDs,
            variables: encodedVariables,
            itemFoldersData: itemFoldersData,
            pinnedMeasurementsData: pinnedMeasurementsData,
            drawingsData: drawingsData,
            decalsData: decalsData,
            visualizationData: visualizationData,
            encodedOffMain: !Thread.isMainThread
        )
    }

    private func applyEncodedSave(_ payload: EncodedSavePayload) {
        guard !storeIsNewerThanApp else { return }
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
                    persisted.transformData = body.transformData
                    persisted.isHidden = body.isHidden
                    if !(body.materialData == nil && unreadableRows.bodyMaterial.contains(id)) {
                        persisted.materialData = body.materialData
                    }
                    if !(body.faceMaterialsData == nil && unreadableRows.bodyFaceMaterials.contains(id)) {
                        persisted.faceMaterialsData = body.faceMaterialsData
                    }
                }
                continue
            }
            defer { savedGeometry[id] = geo.savedGeometry }

            if let persisted = persistedByID[id] {
                func preserve(_ unreadable: Set<UUID>, _ encoded: Data?) -> Bool {
                    encoded == nil && unreadable.contains(id)
                }
                let preservesGeometry = unreadableRows.bodyPrimitive.contains(id)
                    || unreadableRows.bodyBrep.contains(id)
                // Only faults in the stored blob for the rare preserved rows.
                let meshUnchanged = preservesGeometry
                    && MeshBlob.sameEncodedGeometry(persisted.meshData, geo.meshData)

                persisted.name = body.name
                persisted.transformData = body.transformData
                if !(preserve(unreadableRows.bodyPrimitive, geo.primitiveData) && meshUnchanged) {
                    persisted.primitiveData = geo.primitiveData
                }
                persisted.meshData = geo.meshData
                persisted.isHidden = body.isHidden
                // Material is independent of geometry — no mesh condition.
                if !preserve(unreadableRows.bodyMaterial, body.materialData) {
                    persisted.materialData = body.materialData
                }
                if !preserve(unreadableRows.bodyFaceMaterials, body.faceMaterialsData) {
                    persisted.faceMaterialsData = body.faceMaterialsData
                }
                if !(preserve(unreadableRows.bodyBrep, geo.brepData) && meshUnchanged) {
                    persisted.brepData = geo.brepData
                }
            } else {
                let persisted = PersistedBody(
                    bodyID: id,
                    name: body.name,
                    transformData: body.transformData,
                    primitiveData: geo.primitiveData,
                    meshData: geo.meshData
                )
                persisted.isHidden = body.isHidden
                persisted.materialData = body.materialData
                persisted.faceMaterialsData = body.faceMaterialsData
                persisted.brepData = geo.brepData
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
                persisted.kindData = f.kindData
                persisted.outputBodyIDData = f.outputBodyIDData
            } else {
                let persisted = PersistedFeature(
                    featureID: f.id,
                    orderIndex: f.orderIndex,
                    name: f.name,
                    suppressed: f.suppressed,
                    kindData: f.kindData,
                    outputBodyIDData: f.outputBodyIDData
                )
                persisted.project = project
                modelContext.insert(persisted)
            }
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
        do {
            try modelContext.save()
            lastSaveError = nil
        } catch {
            // Silent save failures were review finding C1 — record them so
            // the editor can tell the user their work isn't reaching disk.
            lastSaveError = error.localizedDescription
        }
    }
}

/// A body's geometry as `DocumentSession.save()` last wrote it. Holding the
/// values costs nothing extra (the arrays share storage until the body
/// changes), and comparing an unchanged mesh is a storage-identity check.
nonisolated struct SavedGeometry {
    let render: RenderMesh
    let brep: BRepHandle?
    let primitive: PrimitiveSpec?

    init(_ body: Body) {
        render = body.render
        brep = body.brep
        primitive = body.primitive
    }

    func matches(_ body: Body) -> Bool {
        body.brep === brep && body.primitive == primitive && body.render == render
    }
}
