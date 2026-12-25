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
    /// Pre-drag body snapshot to restore synchronously right before diffing and
    /// applying the final rebuild after a live sketch drag preview.
    var restoreBodiesBeforeApply: [Body]? = nil
}

/// Completes when its rebuild request has landed (or turned out a no-op).
/// Already complete when the request ran synchronously.
@MainActor
final class RebuildTicket {
    private(set) var isLanded = false
    var waiters: [CheckedContinuation<Void, Never>] = []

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
    let modelContext: ModelContext

    var document = DesignDocument()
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
    var evalCache = EvalCache()
    /// Bumped on every write to `evalCache` / `lastEvalErrors` other than the
    /// badge refresh's own adoption (rebuilds, load, empty-graph clears). A
    /// badge replay that finds it changed knows fresher state landed.
    var evalStateStamp = 0
    var badgeReplayTask: Task<Void, Never>?
    /// Id of the latest badge replay. Cancellation is cooperative, so a
    /// superseded replay can still reach `adoptRefreshResult`; it is dropped
    /// there rather than restarting the badge work the newer one is doing.
    var badgeReplayID = 0
    /// The geometry each body's row last received from `save()` this
    /// session, so an autosave encodes only bodies whose mesh, B-rep or
    /// primitive changed since (`SavedGeometry.matches`).
    var savedGeometry: [UUID: SavedGeometry] = [:]
    var lastEvalErrors: [FeatureID: FeatureError] = [:]
    /// Features that built with a warning (a loft shown as a mesh), from
    /// the same replays as `lastEvalErrors`.
    var lastEvalWarnings: [FeatureID: String] = [:]
    /// `FeatureGraph.evalInputsKey` of the state `lastEvalErrors` was
    /// computed for; nil when unknown. Undo/redo skip the badge replay when
    /// the key is unchanged: undoing a line in a sketch no feature reads
    /// replayed the whole history (6.8 s on a real model in Debug).
    var lastEvalErrorsKey: UInt64?

    /// The face tables of the most recent APPLIED rebuild — the tables whose
    /// triangle indices are valid against the documents' CURRENT renders,
    /// which is what lets a live pick read a face's `elementName` at mint
    /// time (TOPO_NAMING_HISTORY_DESIGN step 4). Deliberately NOT populated
    /// by `refreshEvalErrors()`: that replay discards its bodies, so its
    /// tables describe scratch renders, and a name minted off a misaligned
    /// table would be a WRONG name — worse than the nil a fresh load mints.
    var lastFaceTables: [BodyID: FaceTable] = [:]

    /// Per-body kernel-face name maps from the same rebuild — what edge
    /// picks mint `EdgeName`s from (step 4b).
    var lastKernelNames: [BodyID: [Int: ElementName]] = [:]

    /// The `meshRevision` each retained table/name map describes. Live tools
    /// replace bodies WITHOUT re-evaluating (ReplaceBodyCommand), so the
    /// retained maps go stale the moment one runs — and a stale map could
    /// mint a WRONG name. Mint sites must check the body's current revision
    /// against this before trusting either map.
    var lastNamingRevisions: [BodyID: UInt64] = [:]

    /// Bumped on every document mutation; the editor observes this to rebuild
    /// the viewport scene.
    var changeCount = 0

    /// IDs of persisted rows this build could not decode at `load()` — an
    /// unknown feature kind written by a newer build, a newer `MeshBlob`
    /// version, or a corrupt blob. They are absent from `document`, but
    /// `save()` MUST treat them as live: skipping a row is recoverable, while
    /// letting the save diff delete it is permanent data loss (2026-08-25
    /// review, finding C1). A preserved feature row's `orderIndex` can drift
    /// relative to renumbered live rows; a fuzzy position on later recovery
    /// beats deletion.
    var unreadableRows = UnreadableRows()

    nonisolated struct UnreadableRows: Sendable {
        var bodies: Set<UUID> = []
        var sketches: Set<UUID> = []
        var planes: Set<UUID> = []
        var axes: Set<UUID> = []
        var images: Set<UUID> = []
        var symbols: Set<UUID> = []
        var features: Set<UUID> = []
        /// Loaded feature order (readable + unreadable) so `save()` preserves
        /// unreadable rows' relative `orderIndex` instead of compacting over them.
        var featureTimeline: [FeatureTimelineSlot] = []
        /// Unreadable feature IDs that sat before the persisted `rollbackIndex`
        /// at `load()`, used to restore the exact disk marker on `save()`.
        var unreadableFeaturesBeforeMarker: Set<UUID> = []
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
    var storeIsNewerThanApp = false

    /// True when another live `DocumentSession` already holds the single-writer
    /// lock for this design; saves are skipped while read-only.
    var isReadOnly = false

    /// True only when this session previously held the writer lock and gave it
    /// up in `close()`. A session that started read-only has a stale snapshot
    /// and must stay read-only even if the owning session later closes.
    private var closedWhileOwningLock = false

    /// Key in the single-writer registry. An unsaved project's temporary
    /// `PersistentIdentifier` describes to the same constant string for every
    /// project, so a string key made all unsaved projects share one lock.
    /// Unsaved projects are keyed by object identity instead: the session
    /// retains `project` for as long as it holds the key, and an unsaved
    /// project exists only as that one model object.
    nonisolated enum WriterKey: Hashable, Sendable {
        case unsaved(ObjectIdentifier)
        case saved(PersistentIdentifier)
    }

    /// Process-wide single-writer registry keyed by `writerKey(for:)`.
    nonisolated private static let activeWritersLock = OSAllocatedUnfairLock(initialState: Set<WriterKey>())
    nonisolated static var activeWriters: Set<WriterKey> {
        activeWritersLock.withLock { $0 }
    }
    nonisolated private let heldWriterKeyLock = OSAllocatedUnfairLock<WriterKey?>(initialState: nil)

    /// One-shot user-facing warning from `load()` (newer-format store, or
    /// "N items couldn't be read"); the editor surfaces it once on open.
    var loadWarning: String?

    /// Most recent `modelContext.save()` failure, nil after a clean save.
    /// Swallowing these silently was part of review finding C1.
    var lastSaveError: String?

    /// Invoked at the start of `undoNow()` / `redoNow()` so open drags can
    /// cancel cleanly before state rolls back.
    @ObservationIgnored var onWillUndoOrRedo: (() -> Void)?

    /// Invoked after every document change, previews included.
    @ObservationIgnored var onDidChange: (() -> Void)?

    /// Whether a drag is changing the document live; nothing computed off the
    /// main actor lands until it is over (`holdDuringDrag`). Reads
    /// observable state only.
    @ObservationIgnored var isDragActive: (@MainActor () -> Bool)?

    /// The design was deleted, or replaced by one of its versions, while this
    /// session was still finishing: there is nothing left to save into.
    var projectIsGone: Bool { project.isDeleted || project.modelContext == nil }

    var saveTask: Task<Void, Never>?
    #if DEBUG
    var debugLastSaveEncodedOffMain: Bool?
    #endif

    init(project: Project, modelContext: ModelContext) {
        self.project = project
        self.modelContext = modelContext
        acquireWriterLock()
        load()
    }

    // Nonisolated: an isolated deinit on a @MainActor @Observable class
    // double-frees in TaskLocal::StopLookupScope.
    nonisolated deinit {
        releaseWriterLock()
    }

    func close() {
        saveTask?.cancel()
        saveTask = nil
        if holdsWriterLock {
            closedWhileOwningLock = true
        }
        isReadOnly = true
        releaseWriterLock()
    }

    var holdsWriterLock: Bool {
        heldWriterKeyLock.withLock { $0 != nil }
    }

    nonisolated static func writerKey(for project: Project) -> WriterKey {
        let id = project.persistentModelID
        if id.storeIdentifier == nil {
            return .unsaved(ObjectIdentifier(project))
        }
        return .saved(id)
    }

    /// Re-acquires the process-wide single-writer lock only if this session
    /// previously owned it before `close()`, does not currently hold it, and
    /// no other live session holds the key. Sessions that started read-only
    /// always stay read-only.
    func reacquireWriterLockIfNeeded() {
        guard closedWhileOwningLock, !holdsWriterLock else { return }
        acquireWriterLock()
    }

    private func acquireWriterLock() {
        let key = Self.writerKey(for: project)
        let acquired = Self.activeWritersLock.withLock { $0.insert(key).inserted }
        if acquired {
            heldWriterKeyLock.withLock { $0 = key }
            isReadOnly = false
            closedWhileOwningLock = false
        } else {
            isReadOnly = true
        }
    }

    nonisolated func releaseWriterLock() {
        let key = heldWriterKeyLock.withLock { key -> WriterKey? in
            defer { key = nil }
            return key
        }
        guard let key else { return }
        Self.activeWritersLock.withLock { _ = $0.remove(key) }
    }

    /// If `project` was unsaved at `init` (temporary `PersistentIdentifier`)
    /// and became permanent after `modelContext.save()`, migrate the held key.
    func refreshWriterLockAfterSave() {
        let newKey = Self.writerKey(for: project)
        let oldKey = heldWriterKeyLock.withLock { $0 }
        guard let oldKey, oldKey != newKey else { return }
        Self.activeWritersLock.withLock { writers in
            writers.remove(oldKey)
            writers.insert(newKey)
        }
        heldWriterKeyLock.withLock { $0 = newKey }
    }

    // MARK: - Mutations

    func perform(_ command: DocumentCommand) {
        undoStack.perform(command, on: &document)
        undoAppendCount &+= 1
        // A replacement for a step taken back below a sketch edit: that edit's
        // pending rebuild now builds on this step, so it must land above it
        // and not fold into the edit below, or undo would run out of order.
        if tookBackStepBelowEdits { undoResetGeneration &+= 1 }
        didChange()
    }

    /// Coalesce with the previous command (live drags, slider edits).
    func amend(_ command: DocumentCommand) {
        undoStack.amendLast(command, on: &document)
        undoResetGeneration &+= 1
        didChange()
    }

    /// Take back the top `count` steps with no Redo: ones the app made for a
    /// gesture that came to nothing.
    func rollBackTopSteps(_ count: Int) {
        for _ in 0..<count { undoStack.rollBack(belowTop: 0, on: &document) }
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
        enqueueRebuild(.inline, undoes: true, then: then) { [weak self] in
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

    /// Take back the step this rebuild recorded, because its result was
    /// refused: no Redo that would apply it after all, and a sketch edit made
    /// while it was computing stays. Only from the rebuild's own `then`;
    /// anywhere else, or when it recorded nothing, there is nothing to take back.
    func rollBackLandedStep() {
        guard let below = landedStepBelowTop else { return }
        landedStepBelowTop = nil
        onWillUndoOrRedo?()
        undoStack.rollBack(belowTop: below, on: &document)
        // Steps above it keep their place from the top, so a sketch edit's
        // pending rebuild can still fold into its own step (unless this
        // `then` goes on to perform a replacement, see `perform`).
        if below == 0 { undoResetGeneration &+= 1 } else { tookBackStepBelowEdits = true }
        didChange()
        refreshEvalErrors()
    }

    private func undoNow() {
        onWillUndoOrRedo?()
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
        onWillUndoOrRedo?()
        undoStack.redo(on: &document)
        undoResetGeneration &+= 1
        didChange()
        refreshEvalErrors()
    }

    func didChange(autosave: Bool = true) {
        changeCount += 1
        if autosave {
            scheduleAutosave()
        }
        onDidChange?()
    }

    // MARK: - Feature graph (Phase D, Task C1)

    /// Record a new feature node in the history as its own undoable step.
    ///
    /// Recording/undo approach: the undoable primitive is `AppendFeatureCommand`.
    /// When a feature is born alongside geometry (a primitive box, a new-body
    /// extrude), the editor bundles `AppendFeatureCommand` into the SAME
    /// `CompositeCommand` as the geometry command (`AddBodyCommand`,
    /// `CombineBodiesCommand`, …) and performs that — so one undo drops both the mesh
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

    /// Everything a feature reads, as it was just before it ran: the live
    /// bodies with their face tables, for resolving references against. Read
    /// only, like `inputBody(for:bodyID:)`.
    func stateBefore(_ featureID: FeatureID) -> EvalState? {
        var graph = document.features
        guard let index = graph.index(of: featureID) else { return nil }
        graph.rollbackIndex = index
        // Revisions no live body has, so nothing mistakes these for its own.
        var counter = Self.reserveScratchRevisions()
        var scratch = evalCache
        let result = graph.evaluate(
            sketches: document.sketches,
            planes: document.planes,
            naming: naming,
            nextRevision: { counter &+= 1; return counter },
            cache: &scratch
        )
        var state = EvalState(sketches: document.sketches, planes: document.planes, naming: naming)
        for body in result.bodies {
            state.put(body, table: result.faceTables[body.id] ?? FaceTable(entries: []))
            state.kernelNames[body.id] = result.kernelNames[body.id]
        }
        return state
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

    func editRequest(_ edit: EditFeatureCommand?) -> RebuildRequest {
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
                          mode: RebuildMode = .detached, ahead: Bool = false,
                          then: (@MainActor () -> Void)? = nil) -> RebuildTicket {
        enqueueRebuild(mode, ahead: ahead, then: then) { [weak self] in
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
    var isRebuilding = false

    // MARK: - Rebuild queue (docs/OFF_MAIN_EVAL_DESIGN.md S1b, step 6b-1)

    struct PendingRebuild {
        let mode: RebuildMode
        var build: @MainActor () -> RebuildRequest?
        let then: (@MainActor () -> Void)?
        let ticket: RebuildTicket
        /// An undo: `cancelRebuild` empties one queued right behind the
        /// request it cancels, which it was meant to take back.
        var undoes = false
        /// The rebuild of a sketch edit that is already in the document: it
        /// runs before anything else waiting.
        var editApplied = false
        /// `enqueueWork`'s snapshot; nil for a rebuild.
        var work: (@MainActor () -> @Sendable (CancelToken) -> @MainActor () -> Void)? = nil
    }

    /// Requests waiting their turn, in call order.
    @ObservationIgnored var rebuildQueue: [PendingRebuild] = []
    /// The detached request between its start and its landing.
    @ObservationIgnored var inFlightRebuild: PendingRebuild?
    @ObservationIgnored var inFlightRequest: RebuildRequest?
    @ObservationIgnored var inFlightWarmTask: Task<Void, Never>?
    @ObservationIgnored var inFlightWarmToken: Int = 0
    /// Stops the in-flight warm or work inside the kernel (`cancelRebuild`).
    @ObservationIgnored var inFlightCancelToken: CancelToken?
    /// Sketches snapshotted at `launchWarm` when `request.sketches == nil`,
    /// used to commute pure sketch edits that arrive while warming.
    @ObservationIgnored var inFlightSnapshotSketches: [Sketch]?
    @ObservationIgnored var inFlightExpectedChangeCount = 0
    @ObservationIgnored var pendingSketchEditsDuringInFlight = 0
    /// During a request's `then`: how many undo steps lie above the one its
    /// rebuild recorded (sketch edits it commuted below), nil when it recorded
    /// none. See `rollBackLandedStep`.
    @ObservationIgnored var landedStepBelowTop: Int?
    /// During a request's `then`: it took its step back from below a sketch
    /// edit, so a step it records instead must land below that edit's
    /// rebuild, not have the rebuild fold into an older step.
    @ObservationIgnored var tookBackStepBelowEdits = false
    /// Monotonic append count (`perform`) and reset generation (`amend`/undo/redo/load),
    /// so a deferred sketch rebuild folds into its exact undo step even when
    /// newer steps were pushed ahead of it.
    @ObservationIgnored var undoAppendCount = 0
    @ObservationIgnored var undoResetGeneration = 0
    /// Depth of the running request's slot (builder, apply, `then`) on the
    /// stack: an `.inline` request made from inside it runs synchronously.
    @ObservationIgnored var slotDepth = 0
    /// Bumped by `load()`: a warm that finishes after a reload is dropped.
    @ObservationIgnored var rebuildGeneration = 0
    @ObservationIgnored var settleWaiters: [CheckedContinuation<Void, Never>] = []
    /// Coalesced, non-undoable live solid follow while dragging a sketch point
    /// or body. Only one warm runs at a time; `livePreDragBodies` is restored
    /// synchronously before the final rebuild commits or when a drag cancels.
    @ObservationIgnored var liveSketchWarmTask: Task<Void, Never>?
    @ObservationIgnored var liveSketchToken = 0
    @ObservationIgnored var liveSketchNeedsRerun = false
    @ObservationIgnored var livePreDragBodies: [Body]?
    @ObservationIgnored var livePreDragEvalCache: EvalCache?

    /// True while any rebuild request is queued or in flight.
    var isRebuildPending = false

    var rebuildQueueBusy: Bool { !rebuildQueue.isEmpty || inFlightRebuild != nil }

    /// Most detached warm attempts per request before it applies on main.
    nonisolated static let maxDetachedRebuildAttempts = 3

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

    nonisolated(unsafe) static var debugWarmDelaySeconds: TimeInterval = {
        let ms = Double(ProcessInfo.processInfo.environment["M3D_DEBUG_REBUILD_WARM_DELAY_MS"] ?? "") ?? 0
        return ms > 0 ? ms / 1000.0 : 0
    }()
    #endif

    enum RebuildLandingDecision: Equatable { case apply, reevaluate, applyInline, noop }

    // MARK: - Variables (Phase D, Task B1 / spec §6.6)

    // MARK: - Persistence

    /// Where a background replay's revisions start: far above anything the
    /// document's own counter reaches, so a memo body that is never handed
    /// the document's revision (an intermediate an in-place op re-puts) can
    /// never share one with a real body and fool the GPU cache.
    nonisolated static let scratchRevisionBase: UInt64 = 1 << 62

    nonisolated static let scratchRevisionNext = OSAllocatedUnfairLock(initialState: scratchRevisionBase)

    enum BadgeAdoptDecision: Equatable { case apply, rerun, drop }

    /// What an off-main badge replay hands back to the main actor.
    nonisolated struct BadgeReplayResult: Sendable {
        var errors: [FeatureID: FeatureError]
        var warnings: [FeatureID: String] = [:]
        var key: UInt64?
        var memo: EvalCache
        var bodies: [Body]
    }

    #if DEBUG
    func debugFlushScheduledSave() async {
        await saveTask?.value
    }
    #endif

    nonisolated enum FeatureTimelineSlot: Sendable {
        case readable(UUID)
        case unreadable(UUID)
    }

    nonisolated struct SaveSnapshot: Sendable {
        let document: DesignDocument
        let savedGeometry: [UUID: SavedGeometry]
        let persistedBodyIDs: Set<UUID>
        let unreadableRows: UnreadableRows
        let changeCount: Int
    }

    nonisolated struct EncodedGeometryPayload: Sendable {
        /// `nil` = encode failed (preserve stored bytes); `.some(nil)` = intentionally nil; `.some(data)` = write data.
        let primitiveData: Data??
        let meshData: Data
        /// `nil` = encode failed (preserve stored bytes); `.some(nil)` = intentionally nil; `.some(data)` = write data.
        let brepData: Data??
        let savedGeometry: SavedGeometry
    }

    nonisolated struct EncodedBody: Sendable {
        let id: UUID
        let name: String
        let isHidden: Bool
        let transformData: Data?
        /// `nil` = encode failed (preserve stored bytes); `.some(nil)` = intentionally nil; `.some(data)` = write data.
        let materialData: Data??
        /// `nil` = encode failed (preserve stored bytes); `.some(nil)` = intentionally nil; `.some(data)` = write data.
        let faceMaterialsData: Data??
        let geometry: EncodedGeometryPayload?
    }

    nonisolated struct EncodedFeature: Sendable {
        let id: UUID
        let orderIndex: Int
        let name: String
        let suppressed: Bool
        let kindData: Data?
        let outputBodyIDData: Data?
    }

    nonisolated struct EncodedVariable: Sendable {
        let id: UUID
        let orderIndex: Int
        let name: String
        let expression: String
        let value: Double
    }

    nonisolated struct EncodedSavePayload: Sendable {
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
        let unreadableFeatureOrderIndices: [UUID: Int]
        let rollbackIndex: Int?
        let liveVariableIDs: Set<UUID>
        let variables: [EncodedVariable]
        let itemFoldersData: Data??
        let pinnedMeasurementsData: Data??
        let removedBodyNamesData: Data??
        let drawingsData: Data??
        let decalsData: Data??
        let visualizationData: Data??
        let failedFields: [String]
        let encodedOffMain: Bool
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
