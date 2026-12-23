# Off-main evaluation (S1) — design note

Status: **DESIGN + SLICE 0 LANDED (2026-09-02).** Slice 0 = the rebuild
planner extracted from `performRebuild` as a pure function
(`RebuildPlanner.plan`, `modlr3d/Model/RebuildPlanner.swift`) with
`RebuildPlannerTests` pinning the diff semantics as values: fresh-document
adds, unchanged rebuild → no commands, edit → one replace, removed node →
delete, consumed tool never reaches the document, metadata preserved,
leading commands first. Verbatim extraction, zero behaviour change; suite
1146/1146.

**Slice 1 + 2 LANDED across "6b-1" and "6b-2" (2026-12-14)** — see "Rebuild queue
(6b-1)" and "Remaining entry points + cancellation (6b-2)" at the end. Still
open: `sample` timing on the 20-feature model.

## Why now

`INCREMENTAL_EVAL_DESIGN.md` removed the *recompute-everything* cost: an
unchanged node is spliced, not run. What is left on the main thread is the
kernel work of the nodes that DID change — and a single heavy node still
blocks the UI for its own duration (the 60M mm³ wheel's union takes seconds;
a fillet on a complex body likewise). Memoisation made this tractable: 

- `FeatureGraph.evaluate(sketches:planes:naming:nextRevision:cache:)` is a
  pure function of **value-type inputs** — `FeatureGraph`, `[Sketch]`,
  `[ConstructionPlane]`, `SignatureNaming` (a struct), `EvalCache` (a struct)
  — and returns a value (`EvalResult`) plus the rewritten cache. It has no
  main-actor dependency except the `nextRevision` closure.
- So a rebuild can be: **snapshot on main → evaluate detached → apply on
  main.** The kernel never touches the document; the document never touches
  the kernel mid-flight.

## What must stay on the main actor

`DocumentSession` is `@MainActor`. These stay there:

1. **The snapshot**: copying `document.features` (with the pending edit
   applied), `document.sketches`, `document.planes`, `naming`, `evalCache`.
   Value copies; cheap (copy-on-write).
2. **Applying the result**: `performRebuild`'s diff → `ReplaceBody` /
   `AddBody` / `DeleteBodies` / upgrade `EditFeature` commands → one
   `CompositeCommand` → `perform`. Unchanged.
3. **Revision minting.** `DesignDocument.nextRevision()` is a `mutating`
   counter on the document. Off-main, evaluate mints from a **local counter
   seeded at the snapshot** (`base = document.revisionCounter`, mints
   `base+1…base+k`), and the apply step first **reserves** the document's
   counter past `base+k` (`document.reserveRevisions(through:)`) before any
   command applies — so every revision stays globally unique.
   `ReplaceBodyCommand.apply` re-mints from the document anyway; spliced
   bodies carry adopted document revisions and are skipped, as today.

## Staleness and cancellation

Edits can arrive faster than a heavy node evaluates.

- Each rebuild request increments a `rebuildGeneration`; the detached task
  carries the generation it was computed for. On completion, **apply only
  if it is still the latest**; otherwise drop the result.
- A newer request **cancels** the in-flight task. The replay loop gets an
  `isCancelled: () -> Bool` hook checked between nodes (a node's own kernel
  call is not interruptible — OCCT has no cancellation — so the granularity
  is one node; the memo keeps the redo cheap).
- The cache returned by a stale or cancelled run is still **safe to keep as
  the starting cache** for the next request: entries are content-keyed
  (fingerprint → delta), so any node unchanged between the stale run and the
  current one hits. Its bodies carry snapshot-minted revisions that never
  reached the document, so they compare unequal on apply and get replaced
  once — correct, one extra replace. Adoption (`EvalCache.adopt`) happens
  only on a real apply, as today.
- **Interaction lock**: while a rebuild is in flight, tools that would
  start ANOTHER rebuild queue behind it (the existing `isRebuilding`
  re-entrancy guard becomes an async gate), and the History panel shows the
  rebuilding node. This is also what keeps the C4 path-dependence caveat
  honest: no command applies against a document mid-rebuild.

## The real cost: the synchronous contract

Today `performRebuild` returns with the document already updated, and its
callers rely on that:

- In `DocumentSession`: `rebuildFrom`, `setSuppressed`, `deleteFeature`,
  `rebuildForSketchChange`, `performWithSketchRebuild` (the atomic
  sketch-edit + rebuild step, S6).
- Above them: the editor's tool commits (`commitToolResult` and the feature-
  edit panel), the History panel toggles, and the agent's `/v1/exec`, which
  **returns the post-op state in its HTTP response** — the rebuild scripts
  read `producedBodyIDs` and `/v1/state` volumes immediately after.

Making rebuild async means every one of those either `await`s it or is
rewritten to observe completion. Surveyed 2026-09-02: `performRebuild` has
**9 callers inside `DocumentSession`** (feature edit, suppress, delete,
reorder, sketch-change rebuild, the atomic sketch-edit step, variables) and
those have **17 call sites in 3 files** outside it (`AgentBridge`,
`EditorViewModel`, `HistoryPanelView`). That ripple — not the evaluation —
is the size of S1. Two ways to slice it:

- **S1a — off-main with a synchronous facade. REJECTED on reflection
  (2026-09-02).** A `@MainActor` method cannot "await and yet return
  synchronously": the only way a synchronous caller keeps its contract while
  the kernel runs elsewhere is a nested run loop (`RunLoop.main.run(mode:
  before:)` spun until the task lands). That does process touches and
  redraws, but nested run loops under SwiftUI are the classic fragility —
  re-entrant actions, transactions and animations mid-loop — and the
  `isRebuilding` guard would turn a user's second tap into a silent no-op.
  Not a foundation to build on.
- **S1b — true async contract. The path.** `performRebuild` becomes
  `async`; the 9 session callers become `async`; the 17 external call sites
  either `await` (the agent's `/v1/exec` must — it returns the post-op
  state) or become fire-and-forget `Task { await … }` where nothing reads
  the result synchronously afterwards (UI toggles, whose views observe the
  document anyway). Sliced so each step gates on the unit suite:
  1. Session: `reserveRevisions(through:)`, snapshot → detached evaluate →
     apply, `isRebuilding` as an async gate, in-session callers `async`.
  2. External sites, audited one by one for synchronous result reads
     (see the audit below); the agent awaits, UI callers wrap.
  3. Cancellation + coalescing (generation tag, between-node cancel hook,
     stale-cache reuse) and the responsiveness UI test.
  Full UI suite at the end (46.5 min).

### Call-site audit (2026-09-02)

What follows each of the 17 external calls decides its migration:

- **Must `await` (reads the rebuilt document right after):** the agent's
  two sites (`rebuildForSketchChange` → `execOK` response; `rebuildFrom` →
  `producedBodyIDs`/`changedBodyIDs`); the editor's feature edits
  (`editFeature` → `save()`, and one selects the produced body), `delete
  Feature`/`setSuppressed` → `sanitizeAfterHistoryChange()` (reads the
  document for ghost picks), and every `performWithSketchRebuild` followed
  by `save()`. That is nearly all of them — "fire-and-forget" applies only
  to the History panel closures and the two `rebuildForSketchChange` calls
  that just reset `mode`.
- **The sketch-edit split.** `performWithSketchRebuild` is one atomic undo
  step (S6): the sketch command and the body rebuild. With an async rebuild
  the sketch command must still apply **synchronously** (drawing feedback
  cannot wait for a kernel), and the body commands are **amended into the
  same undo step** when the eval lands (`undoStack.amendLast` exists for
  live drags). Undo of that step then reverts both, as today.
- **Verification gap.** `DocumentSession` is never instantiated in unit
  tests (SwiftData), so today an async `performRebuild` could only be
  verified by the 46-minute UI suite or the live app — too weak a net for
  a concurrency change on the central mutation path.

### Revised slicing (supersedes the list above)

0. **Extract the rebuild planner as a pure function — first, and unit-test
   it now.** `performRebuild` is snapshot → evaluate → diff (skip-unchanged
   replace, add, delete, upgrade edits) → one `CompositeCommand` → adopt.
   Everything before `perform` is a pure function of values:
   `RebuildPlanner.plan(graph, sketches, planes, naming, cache, liveBodies,
   ownedIDs, title) -> (commands, cache, errors, faceTables, kernelNames,
   resultBodies)`. `performRebuild` becomes `plan` + `perform` + adopt.
   Zero behaviour change; the diff logic (which today is only exercised by
   UI tests) gets pure-value tests: skip-unchanged, add, delete-consumed,
   upgrade edits, adoption. This is the seam the detached evaluate needs.
1. Session: `reserveRevisions(through:)`; `plan` runs detached with a
   snapshot; `performRebuild` async; in-session callers async.
2. External sites per the audit (agent first — its scripts verify the
   post-op contract end to end — then the editor, then History).
3. Cancellation + coalescing + the responsiveness UI test; full UI suite.

Out of scope here: **live tool previews** (drag-to-extrude recomputing per
gesture frame) — the "/preview service" half of S1 in the old backlog. They
do not go through `performRebuild`; separate note when they are next.

## Acceptance (for S1a)

1. Main thread never blocks longer than one frame during a rebuild: a DEBUG
   main-thread watchdog (or `os_signpost` around `performRebuild`) shows the
   kernel time on a background thread and the apply step under 16 ms.
2. During the heavy wheel union, a tap on a palette button registers within
   100 ms (UI test), and the orbit gesture keeps animating.
3. Rapid edits coalesce: N feature edits in quick succession → at most N
   evaluations, exactly the last one applied, no stale result ever applied.
4. Results are identical to the synchronous path body-for-body (the memo
   tests already pin cached == uncached; add a detached == sync case).
5. `/v1/exec` keeps its contract: the response carries the post-op state.

## Sequencing

S1a after the memo's UI-suite gate is green. It touches `performRebuild`
(snapshot / detached evaluate / reserve revisions / apply), the replay
loop's cancellation hook, and `isRebuilding` becoming an async gate. No
kernel changes, no caller changes.

## Rebuild queue (6b-1, 2026-12-14)

What landed differs from the S1b sketch above in one way: instead of making
every caller `async`, every rebuild entry point goes through one serial
queue in `DocumentSession` (`enqueueRebuild(_:then:_:)`) and returns a
`RebuildTicket` that callers may `await`.

- **Lazy requests.** Each entry point's body is a builder that runs on main
  when the request STARTS, not when it is called, so its guards, indices and
  `before` values read the document as it is then. nil = no-op.
- **Serial, with slots.** Requests run one at a time in call order. A
  request's optional `then` runs right after it lands, inside its slot,
  before the next request starts; a call made from inside a slot (e.g. a
  tool commit's `then` undoing a failed replay) runs synchronously.
- **`.detached`** (tool commits via `recordAndRebuild`, `editFeature`,
  `editPatternFeature`, `rebuildFrom`): snapshot on main → `warmRebuild`
  (pure, `Task.detached`, scratch revision block) warms a copy of the memo
  → on main, `evalCache = warmed` and the ordinary synchronous
  `performRebuild`, in which every node is a cache hit. If the document
  changed meanwhile the builder re-runs; if its inputs key no longer equals
  the evaluated one the warm runs again, at most 3 times, after which it
  applies on main as before (`rebuildLandingDecision`, unit-tested).
- **`.inline`** (History panel toggles, delete, reorder, rollback, sketch
  rebuilds, variables, `deleteBodies`): synchronous exactly as before when
  the queue is idle; queued behind pending work otherwise.
- **Undo/redo** take a slot at the tail while anything is queued or in
  flight, so they undo what the person perceives as the last action.
- **Sketch edits while busy** (`performWithSketchRebuild` outside a slot):
  the sketch command applies at once as its own undo step and the dependent
  rebuild queues. Known residual (pinned in `RebuildQueueTests`): the
  in-flight request sees the document move, re-evaluates against the edited
  sketch and carries the dependent bodies' rebuild in its own undo step, so
  undoing that step alone leaves those bodies out of step with the sketch
  until the sketch edit is undone too or anything rebuilds.
- **Memo merge.** A landing warm merges into the live memo
  (`mergedMemo`: warmed entries win, live-only nodes and displaced entries
  are kept as alternates) rather than overwriting what a load warm-up or a
  badge replay adopted meanwhile.
- **Agent.** `AgentBridge.handle` is `async`, serialised (one request at a
  time), waits for `rebuildsSettled()` before routing and before every exec
  reply, so `/v1/exec` keeps returning the post-op state.
- **Editor.** Code that read the rebuilt document right after a detached
  call (eval errors, produced-body selection, the tool commit's mesh
  fallback, `sanitizeAfterHistoryChange`, `save`) moved into `then`. A
  second tool commit while one is outstanding is ignored.
- `load()` drops pending requests (their tickets complete) and any warm
  still running.

Verification: `AsyncRebuildTests` (warmed plan == cold plan body for body
with 0 nodes run, for a new feature and for an edit; warm does not mutate
its input; landing-decision table; concurrent warms use disjoint revision
blocks; memo merge). `RebuildQueueTests` drive a real session: call order
and `then` order, undo behind a detached commit, sketch edit while busy,
idle inline stays synchronous. VM tests that assert right after a commit
or edit now await `rebuildsSettled()`. Not yet measured with `sample` on the 20-feature model.

## Remaining entry points + cancellation (6b-2, 2026-12-14)

- **All graph rebuild entry points `.detached` by default:** `setSuppressed`,
  `setRollback`, `deleteFeature`, `moveFeature`, `deleteBodies`,
  `rebuildForSketchChange`, `performWithSketchRebuild`, and `variablesDidChange`
  all default to `.detached` (passing `mode: .inline` keeps synchronous
  behaviour where needed). In `EditorViewModel`, trailing `session.save()` calls
  moved into `then:`.
- **Atomic sketch edits + busy-queue commute:** `performWithSketchRebuild`
  applies the sketch command at once via `perform(command)` (so drawing
  feedback and immediate sketch reads never wait), records its undo append
  position (`undoAppendCount`, `undoResetGeneration`) and touched sketch
  snapshots, and enqueues the dependent rebuild with `amendUndoStep`. When it
  lands, `performRebuild` applies the body diff directly to `document` and folds
  it into its original undo entry by offset from top
  (`UndoStack.replaceWithoutApplying(at:with:)`), even when a second sketch
  edit landed while warming or queued back-to-back. If pure sketch edits arrive
  while an earlier detached request (`sketches == nil`) is warming, `landWarm`
  applies that request against its snapshotted sketches and inserts its
  `CompositeCommand` below those top sketch edits (`UndoStack.insertBeforeTop`),
  so each sketch edit's subsequent rebuild still amends its own step
  atomically and one undo reverts both the sketch edit and its rebuilt bodies. `deleteBodiesRequest` builds a pure `RebuildRequest` for dependent
  sketch deletions too, and `variablesDidChange` defers variable resolution,
  2D sketch dimension re-solve, and dependent feature/sketch rebuilds through
  the rebuild queue.
- **Between-node cancellation:** `FeatureGraph.evaluate(..., cache:isCancelled:)`
  checks `isCancelled()` before each node; on cancellation it merges only the
  nodes that finished into `cache` (preserving untouched downstream entries) and
  sets `EvalResult.wasCancelled = true`. `DocumentSession` tracks and cancels
  `inFlightWarmTask` on `load()` (`resetRebuildQueue`) and passes
  `isCancelled: { Task.isCancelled }` from `launchWarm` and `refreshEvalErrors`
  (`badgeReplay` returns `nil` when cancelled).
- **Tool commit fallback fix:** `commitToolResult`'s `meshFallback()` re-fetches
  each target body from `session.document` (recomputing `worldTarget` if
  `meshRevision` moved) so `ReplaceBodyCommand.before` stays current after an
  async replay + undo.
- **Agent `evalErrors` sync after undo:** `DocumentSession.evalErrorsSettled()`
  awaits any in-flight `badgeReplayTask`; `AgentBridge` calls it right after
  `rebuildsSettled()` in `handle`, `handleNow(.runCommand)`, and `execOK` so
  `/v1/state` and exec replies never lag an undo's badge replay.
- **Live-session race/retry, test hygiene & responsiveness UI tests:**
  `RebuildQueueTests` verifies `mergedMemo` preserving live-only/adopted memo
  entries while warming, `.reevaluate` → `.applyInline` after
  `maxDetachedRebuildAttempts`, and `evalErrorsSettled()`. `AppSettings.resetToDefaults()`
  resets `AppSettings.shared` on test-host launch (`modlr3dApp.init()`).
  `RebuildResponsivenessUITests` verifies `ViewsMenu` opens while a 5.0 s
  `warmRebuild` (`M3D_DEBUG_REBUILD_WARM_DELAY_MS`) runs off-main.

## Done's search for touched bodies (2026-12-22)

Before a profile tool's commit is recorded, Done has to know which bodies the
tool meets. Extrude, Revolve, Sweep and Loft share one search for that
(`TouchSearch`, `EditorViewModel+TouchSearch.swift`), run detached under the
"Computing…" panel:

- **Kernel first:** distance, then common, then cut, against the tool's exact
  solid. A mesh intersection runs only when the kernel can't answer (a
  mesh-only body, a loft whose sections have holes). With no body near on Auto
  there is nothing to find and Done commits at once.
- **Contact, for an explicit Union:** a shared face joins, an edge or a corner
  doesn't. The kernel's union tells them apart by its number of solids, not
  the displayed meshes, whose rounding opens gaps and overlaps there. Extrude
  asks it of the prism without its pad, which past an end would turn an edge
  into a face.
- **Same choices as the old scan:** Extrude searches with the padded prism the
  mesh cut uses (`KernelOps.overlapExtrudeRange`), so a sketch on a face pulled
  away still joins its body on Auto; one body pushed into still makes Auto a
  cut of every body met; an explicit Union still accepts flush contact.
- **Dropped, never applied late:** Cancel, closing or switching the tool, or a
  change to the document discards the result. Cancel and a document change
  leave the tool up.

Main-actor time of Done against a coil (iPad simulator, Debug): 3.5 s at 14k
triangles and 10 s at 46k before; under 5 ms after, for all three tools.

## Done after the search: the replay and the mesh boolean (2026-12-23)

`commitToolResult` and `addStandaloneToolBody` land through the rebuild queue,
and the "Computing…" card stays up until they do (`EditorViewModel.toolCommit`
holds the ticket of the stage now queued or running).

- **Exact replay first.** A cut through several bodies that history owns is
  replayed first by every tool, as only Revolve did; the meshes are made only
  if the replay fails. Bodies without history still need theirs up front.
- **Mesh booleans off the main actor.** `ToolMeshCommit` is a pure value: the
  targets as they are live, the tool's mesh and, for Extrude, its prism. It runs
  through `DocumentSession.enqueueWork`: a snapshot on main in the queue's turn,
  the work detached, the landing on main inside the slot. Asked for from a
  request's `then` (the fallback after a failed replay) it goes to the front, so
  an Undo tapped meanwhile waits behind it. A target that moved or changed while
  its boolean ran is computed again, never overwritten with a stale mesh.
- **Undo order.** A sketch edit, a drag included, is in the document at once and
  its rebuild waits (`editApplied`). Those rebuilds run before anything else
  waiting, and a request whose landing finds one waiting gives way to it: work
  keeps its result and lands after, a replay is evaluated again (or, when only
  sketches changed, lands below the edit as it was). So an edit's
  solids stay in the edit's own steps, never in the Done's, whether it was made
  before or after an Undo tapped meanwhile.
- **Drags.** No queued result lands while a drag, or the open Rotate around Axis
  tool, is changing the document (`EditorViewModel.isDraggingDocument`): the
  drag amends the top undo step on every move, and a live preview puts the
  bodies back at its end. The landing waits for that (`holdDuringDrag`). An Undo
  tapped while that tool holds a Done closes the tool.
- **Cancel** works through every stage: the search, the replay and the mesh
  boolean. `cancelRebuild` drops the request, stops the kernel through its
  cancel token and records nothing. A stopped warm-up never joins the memo,
  because its nodes failed only for having been stopped. The tool and its
  preview stay, so Done can be pressed again. An Undo queued right behind the
  cancelled Done was meant for it and undoes nothing.
- **Leaving the tool.** The tool's own Cancel, and switching the same tool to
  something else (a path, axis or section pick, back to Extrude), stop its Done
  too. A tool closed because the person moved on keeps it, as before.
- **Leaving the design.** The design is saved at once. While a Done is still
  computing, the editor lives on without its screen (`EditorViewModel.closing`),
  keeps the writer lock, saves the result and a version when it lands, and only
  then gives the design up. Opening the design again meanwhile picks up that
  same editor. Deleting it, or restoring one of its versions, drops the result.
  An open Rotate around Axis closes on leaving, so an angle never applied is
  neither saved nor cut against.
- The card fades in after a quarter of a second, so a Done that lands at once
  never flashes it.

Subtract against a coil, Debug build, iPad simulator on a busy Mac. "Blocked" is
the main actor's longest stall, "no card" the time with nothing on screen:

| Subtract | Tool | Blocked before | No card before | Now, card up throughout |
|---|---|---|---|---|
| Swallows a 3-turn coil (replay fails) | Extrude | 0.02 s | 0.05 s | 0.2 s |
| | Sweep | 2.53 s | 2.57 s | 2.6 s |
| | Loft | 2.52 s | 2.55 s | 2.7 s |
| Through two 3-turn coils | Extrude | 3.76 s | 14.98 s | 13.8 s |
| | Sweep | 7.71 s | 18.65 s | 11.5 s |
| | Loft | 7.38 s | 18.20 s | 11.4 s |
| Through one 10-turn coil | Sweep | 0.00 s | 15.42 s | 17.3 s |

Now no stall and no gap without the card reaches 0.02 s in any of them. The two
coils are quicker for Sweep and Loft because their meshes are no longer made.

In the app, against a 25-turn coil, the longest main-thread pass from Done to
the result was 71 ms for Loft and 78 ms for Revolve (`/v1/latency`).

Still open:

- Checking that a replay which left a mesh-only body didn't tear it open
  (`replayIsSound`) runs on the main actor. Bodies with an exact solid skip it.
- A Done still computing when the system ends the app is lost.
- After leaving during a Done, the design's picture in the gallery shows it
  without the result until it is opened again: nothing draws without a screen.
  For the same reason it can show a rotation dropped on leaving.
- A cut through bodies with and without history makes the meshes, then replays.
  A body without history moved during that replay is put back where it was cut.

## Sweep's live preview (2026-12-23)

The Sweep tool works as Revolve does: a light mesh at once on the main actor,
the exact solid off it.

- **Mesh** (`ApproximateSweep`): sections along the path from `SweepLayout`,
  which the exact solid is built from too, so both agree on where the profile
  sits, how it turns at corners and where it starts. While the twist arrow is
  dragged it has half the fineness and a cap of 60k triangles, and no kernel
  job starts; a pause validates the twist once.
- **Exact solid** (`SweepSolidKit`): one job at a time through
  `PreviewJobQueue` under `PreviewKernelGate`, cancelled by a newer value or by
  closing the tool. It replaces the mesh only if path and settings still match.
  A refusal keeps the last good solid on screen and says why.
- **Done** reuses the exact solid, or waits for it under the "Computing…"
  panel, then looks for touched bodies with it (the search above).
- **Edges and facets:** a twisted flat side is split across its width, since
  the display edges are creases over 20° and one wide facet per section would
  draw as lines. A committed new body shows this light mesh.
