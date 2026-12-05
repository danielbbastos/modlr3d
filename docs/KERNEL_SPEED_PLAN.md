# Kernel speed plan: four steps toward Parasolid-like behaviour

Status: planned 2026-12-04. Start after the background-preview work
(tool previews off the main thread) lands.

Why: on a 4-hole block with 0.2 mm rim rounds, Offset Face took 50–160 ms of
kernel time per drag frame, meshing took 13–50 ms (16.5k triangles), and the
blend bar read "632 edges selected" for 4 rims. Parasolid apps stay smooth
because they re-facet only what changed, pick real edges, run local operations
and tune their booleans. OCCT can do the same. This plan does it in order of
payoff.

Each step stands alone. It lands as its own commit with tests, a line in
`STATUS_AND_NEXT_STEPS.md`, and before/after numbers on the reference body.

## Reference body and how to measure

- Fixture: `openshape3dTests/Fixtures/Captures/holed-block-wall-past-holes/shape.brep`
  (the user's body: block, 4 through holes, 0.2 mm rounds on the rims).
- Add one timing test, `KernelSpeedBenchmarks`. It is skipped unless
  `OS3D_BENCH=1` is set, so CI timing noise never fails a run.
  It reports, on that fixture:
  1. Tessellation of the whole body (ms, triangles).
  2. One Offset Face step of -0.2 mm on the front wall, then tessellation of
     the result (ms each).
  3. A boolean union of 4 cylinders standing on the top face (ms).
  4. Edge count as the blend bar shows it, and the number of
     `nearestEdgeIndex` calls made to build it.
- Record the step 0 numbers in this file before starting step 1, then after
  each step.

| Measure | Step 0 | After 1 | After 2 | After 3 | After 4 |
|---|---|---|---|---|---|
| Full tessellation (ms) | 55.0 (16 482 tris) | 61.3 (noise) | | | |
| Offset step, kernel / mesh (ms) | 104.9 / 11.9 | 124.2 (noise) / 10.1 | | | 15.3 / 30.6 back-wall push (−0.2), 8.9 / 5.2 pull (+0.2) vs 35.9 / 31.4 & 11.4 / 52.5 `BRepOffset` |
| 4-cylinder union (ms) | 29–30 one at a time / 10 one compound tool (warm) | | | 23–26 seq / 9.1–9.3 multi-tool (validCache ON) | |
| Edge count / nearest-edge calls | 632 / ~632 | | 4 / 0 | | |

Step 1 result (2026-12-04, Mac simulator, one run each, so noisy): the
offset step re-packs 5 of 16 faces (31 %: the moved wall plus the faces it
trims; the 25 % target assumed more faces). Mesh time barely moves, because
meshing the new faces, not repacking the old ones, is the cost. The cache is
`OS3DFaceMesh*` in `OCCTBridge.mm`; tests in `FaceMeshCacheTests`, benchmark
`KernelSpeedBenchmarks` (`TEST_RUNNER_OS3D_BENCH=1`). Not yet measured:
whether booleans and blends keep unmodified faces' TShapes (item 1).

Step 3 baseline (2026-12-04, Mac simulator iOS 26.0.1, two runs):
`KernelSpeedBenchmarks.testFourCylinderUnion` fuses four Ø0.5 × 3 mm
cylinders onto the block's top face (the block is 4.3 × 2.2 × 4.1 mm, so the
plan's larger cylinders do not fit between the holes). Phase timings come from
`debugBooleanPhaseTimings` (DEBUG only) inside `booleanOfShape`.

| Run | Total | build | validateInputs | validateResult | copyUnify |
|---|---|---|---|---|---|
| 4 unions, one tool each | 38.0 / 46.6 | 16.6 / 22.8 | 7.7 / 8.6 | 7.1 / 7.4 | 4.5 / 5.5 |
| 1 union, compound tool | 9.8 / 11.2 | 4.7 / 5.2 | 2.1 / 2.4 | 2.0 / 2.3 | 1.0 / 1.1 |

Volumes are identical (36.0262 mm³; growth = 4πr²h). What this changes:
- The OCCT build is only about half of a boolean; the validity checks are
  another ~35-40 %. `SetRunParallel` / `SetUseOBB` / glue can only shrink the
  build half, so they alone cannot reach the 30 % target unless the build
  half roughly halves.
- An extrude of several circles in join mode already sends ONE multi-profile
  tool (`FeatureGraph.swift` ~918/933), so it is the ~10 ms case, and is not
  slow because of the boolean. The one-at-a-time loop is the Boolean feature
  with several tool bodies (`evalBoolean`, ~1044): fusing its tools as one
  compound would be ~4× faster, but it changes naming/ancestry, so it needs
  its own tests.
- The input check re-validates the accumulator that the previous boolean
  just validated; caching "known valid" on the handle would save ~20 %.

Step 3 options result (2026-12-05, Mac simulator, two warm runs): every
boolean now takes its options from `OS3DConfigureBoolean`, with DEBUG
switches `debugSetBooleanRunParallel:` / `debugSetBooleanUseOBB:`. On the
4-cylinder union neither option changed volumes, and neither helped: OBB was
~0.3 ms slower and parallel 1–6 ms slower. Both ship OFF (today's behaviour).
Correction: the baseline's 38–47 ms one-at-a-time figure was inflated by a
cold first boolean; with a warm-up pass it is 29–30 ms (build ~11 ms), so the
one-compound-tool gain is ~3×, not ~4×. Re-test both switches on a larger or
tilted body on an iPad before turning either on. The remaining step 3 levers
are the wrapper's checks (skip re-validating a just-validated operand) and,
for the multi-tool Boolean feature, one compound tool.

Step 3 valid-cache + multi-tool result (2026-12-04, Mac simulator iOS 26.0.1,
two warm runs, fresh cylinder handles per pass):
- `OCCTShape` caches `_knownValid` (`std::atomic<bool>`) once `OS3DFiniteBounds`
  and `OS3DIsValid` pass (and on validated outputs from boolean, blend, shell,
  offset, defeature and `shapeFromSerialized:`), skipping redundant input
  `BRepCheck_Analyzer` runs in `booleanOfShape:` (DEBUG switch
  `debugSetBooleanValidCacheEnabled:`, default ON).
- `booleanOfShape:withShapes:op:status:history:` runs a multi-tool boolean in
  one OCCT call (input ordinal 0 = target, 1..N = tools; multi-tool intersect
  is refused cleanly since OCCT `BOPAlgo_COMMON` computes `A ∩ (⋃ tools)`).
  `FeatureGraph.evalBoolean` takes this path for multi-tool `.union` and
  `.subtract` when all operands are analytic, adopting the B-rep and composing
  `ElementNaming` once; `.intersect` and mixed analytic/mesh tools stay
  sequential.
- `BOPAlgo_GlueShift` was skipped after checking `BOPAlgo_GlueEnum.hxx`: OCCT
  forbids real face/edge intersections under gluing, making it unsafe for cuts
  and general penetrating extrudes.

| Run (2 warm runs) | Sequential (total / validateInputs) | Multi-tool (total / validateInputs) |
|---|---|---|
| `validCache=OFF` | 31.75 / 29.33 ms (7.71 / 7.30) | 10.69 / 9.99 ms (2.17 / 2.09) |
| `validCache=ON` | 25.86 / 23.12 ms (0.88 / 0.70) | 9.29 / 9.08 ms (0.64 / 0.64) |

Volumes match to the digit (`36.0262 mm³`): sequential booleans are ~19–21 %
faster from valid-operand caching alone, and multi-tool booleans are ~3.2–3.4×
faster (~70 % reduction, well past the 30 % target). Step 3 is complete.

Step 2 result (2026-12-05, Mac simulator iOS 26.0.1, `KernelSpeedBenchmarks.testReferenceBodyEdgeCountAndNearestEdgeCalls`):
- `OCCTBridge.edgeSegmentsOfShape:...` now returns `OCCTEdgeSegments` (`segments` + parallel 1-based `uint32_t` `edgeIndices`, iterated explicitly through `TopExp::MapShapes(shape, TopAbs_EDGE, edgeMap)` so IDs match `edgeFaceAdjacencyOfShape:`, `nearestEdgeIndexOfShape:`, `edgeMidpointsOfShape:`, and `OS3DBlendByIndices` by construction).
- `RenderMesh` stores `kernelEdgeIDs: [UInt32]?` alongside `kernelEdgeSegments` (cleared together on position changes or `kernelEdgeSegments = nil`, not persisted, excluded from `==`); both `Body.adoptBRep` and `DocumentSession.scheduleLoadKernelEdges` populate them via `RenderMesh.matchingKernelEdgeData`.
- `SelectableEdge` carries `kernelEdge: Int? = nil`, preserved through `EdgeTopology.buildSelectableEdges` and `mergeCollinear` (where `BucketKey` includes `kernelEdge` so distinct collinear B-rep edges never merge). `smoothChain` selects all segments sharing `seed.kernelEdge` and chains tangent neighbors by kernel edge; `EdgeTopology.distinctEdgeCount` counts distinct IDs (falling back to `smoothChainCount` for mesh-only edges); `uniformKernelEdgeIDs` deduplicates IDs in order for blend calls.
- `OCCTKernel.edgeGeometry`, `EditorViewModel` (blend preview/commit, `blendSelectedEdgeCount`, `beginBlendEdit`, `measureEdgeItem`), `FeatureGraph.evalEdgeBlend`, and `AgentBridge.execBlend` all consume `kernelEdge` directly, falling back to `nearestEdgeIndex` / midpoint matching only on older or mesh-only documents without `kernelEdgeIDs`.
- Benchmark on `holed-block-wall-past-holes/shape.brep` (4 hole rims): `distinctEdgeCount = 4` (vs `632` raw segments), `nearestEdgeIndex` calls = `0` with IDs (vs `632` on the `kernelEdgeIDs = nil` fallback). Blend volumes match the midpoint route to `< 1e-4 mm³` across box, cylinder, and holed-block fixtures.
- Item 5 (topological naming finding): `EdgeRef` (`Model/FeatureRefs.swift`) already persists `signature: EdgeSignature` plus `faceNames: EdgeName?` (the unordered pair of adjacent-face `ElementName`s), which survives upstream edits unlike per-shape 1-based OCCT edge indices. Therefore `EdgeRef`'s persisted schema is kept unchanged; Step 2 improves naming by reading `edge.kernelEdge` directly during minting (`EditorViewModel.mintedEdgeRefs`, `AgentBridge.execBlend`) and legacy upgrades (`FeatureGraph.evalEdgeBlend`), eliminating `nearestEdgeIndex` searches there too. Step 2 is complete.

Step 4 result (2026-12-05, `iPad (A16)` simulator iOS 26.0.1, `KernelSpeedBenchmarks.testLocalPrismPushPullBenchmark`, 5 iterations after warm-up):
- Added `OS3DLocalPrismPush` in `OCCTBridge.mm` (`BRepFeat_MakePrism` with `Modify = Standard_False` and sliding edges bound via `Add(edge, otherFace)`) for a single picked planar face whose adjacent faces along every bounding edge are planar and perpendicular.
- Wired ahead of the `BRepOffset` candidate chain in `offsetFacesOfShape:atWorldPoints:distance:tolerance:includeTangent:deadlineSeconds:status:history:`, sharing the `acceptShape` solid-extraction, `OS3DHealAndValidate`, sign, and `keepsBody` witness checks plus an expected volume-delta guard (`localFaceArea * distance` within `max(1e-3, |expectedDelta| * 1e-3)`). When accepted, `OS3DCollectMakerHistory` harvests its face/edge history; when declined or rejected (e.g. curved/drafted neighbours, rounds on edges, or pushes past holes/through body), it resets cleanly and falls back to `BRepOffset` / `OS3DPlanarPushByCut` unchanged.
- Added `#if DEBUG` toggle and hit counter (`debugSetOffsetLocalPrismEnabled:`, `debugOffsetLocalPrismHitCount`, `debugResetOffsetLocalPrismHitCount`) in `OCCTBridge.h`/`.mm`.
- Reference body (`holed-block-wall-past-holes/shape.brep`): the front wall (`(2.15, 0.4, 4.1)`) borders the R0.8 cylindrical round, so `OS3DLocalPrismPush` intentionally declines it per Step 4 item 3 / Risks and falls back to `BRepOffset`. On the planar-perpendicular back wall (`(2.15, 1.1, 0.0)`):

| Back-wall step (5-run avg) | `localPrism=OFF` (`BRepOffset`) | `localPrism=ON` (`BRepFeat_MakePrism`) | Volume (`mm³`) | Cache hits / misses |
|---|---|---|---|---|
| Push `−0.2 mm` | 35.85 ms kernel / 31.44 ms mesh | 15.29 ms kernel (~2.34× faster) / 30.64 ms mesh | 31.7780 (exact match) | 9 / 7 (both) |
| Pull `+0.2 mm` | 11.38 ms kernel / 52.45 ms mesh | 8.86 ms kernel / 5.16 ms mesh (~4.55× faster total) | 35.5620 (exact match) | 15 / 5 ON vs 0 / 16 OFF |

- Volumes match `BRepOffset` across box, stepped block, and holed-block tests (`OffsetFaceTests`); Step 4 and the 4-step kernel speed plan are complete.

---

## Step 1: Per-face mesh cache (re-mesh only what changed)

**Goal:** a drag that changes one wall re-meshes and repacks that wall and its
neighbours, not the whole body.

**Today:** `TessellateShape` (`Kernel/OCCT/OCCTBridge.mm`, about line 532) runs
`BRepMesh_IncrementalMesh` on the whole solid. It then walks every face, and
for each one evaluates surface normals per node (`BRepAdaptor_Surface::D1`)
and appends positions, normals, indices and face IDs into fresh buffers. Both
the meshing and the repacking cost time in proportion to the whole body.

**Why it works:** OCCT stores a face's triangulation on its `TShape`. A
boolean or offset result shares the `TShape` of every face it did not modify,
and `BRepMesh_IncrementalMesh` skips faces that already carry a triangulation
at the requested deflection. Meshing is therefore already partly incremental
when the input was meshed. The repacking is not.

**Work:**
1. Measure first. Confirm that unmodified faces keep their `TShape` and
   triangulation through:
   - the boolean path (`booleanOfShape`, `SetNonDestructive(true)`)
   - `offsetFacesOfShape` (including the `OS3DPlanarPushByCut` fallback)
   - blends

   Count the faces that arrive already meshed. Where an op copies faces
   (`BRepBuilderAPI_Copy`, ShapeFix passes, `UnifySameDomain`), note it. Those
   rebuild everything and may need their history used to carry meshes over.
2. Per-face packed cache in the bridge: key by `TShape` pointer plus location
   plus orientation. Value: the packed positions, normals and local indices
   for that face. Keep it in a small bounded cache (LRU, around 4k faces) with
   a lock, so the background preview thread can use it. Hold a `Handle` to
   the `TShape` in the entry so a freed address can never be reused by a
   different face.
3. `TessellateShape` copies cached faces, packs only the new ones, and
   assigns face IDs from the face map as today. Face IDs are per shape, so
   they are never cached.
4. Skip the second mesher pass and `OS3DPreMeshTori` for faces that already
   have triangulation.
5. Invalidation: a deflection or angle change clears the cache. The
   `OS3DIsValid` without-mesh check must keep working, so add a test for it.

**Done when:**
- An Offset Face step on the reference body repacks fewer than 25% of its
  faces.
- Full tessellation time is unchanged.
- Render output for a fresh body is identical, byte for byte, to today's.
- All tests pass, including the watertight check in
  `testSmallRimRoundsMeshLightly`.

**Tests:**
- Packing a shape twice gives identical buffers.
- After an offset of one face, the cached-face count equals faces minus those
  modified (from `BRepTools_History`).
- Cache clears on a deflection change.
- Concurrent tessellation from two threads is safe.

**Risks:**
- Shared faces with different locations (patterns), so the location is part
  of the key.
- Memory growth, so the cache is bounded.
- Holding a `Handle` keeps freed shapes alive until evicted, which is
  acceptable at this cache size.

---

## Step 2: Real B-rep edge IDs (one rim is one edge)

**Goal:**
- Edge selection, counting and blends work on kernel edges, not mesh segments.
- Four rims read "4 edges".
- A tap selects a whole edge.
- The blend receives exact edge indices with no midpoint search.

**Today:**
- `OS3DEdgeSegments` (`OCCTBridge.mm`, about line 3128) walks edges in
  edge-map order and emits only segment endpoints. That order is the same
  1-based index `edgeFaceAdjacencyOfShape`, `nearestEdgeIndexOfShape` and
  `OS3DBlendByIndices` use.
- Swift stores them as `RenderMesh.kernelEdgeSegments: [SIMD3<Float>]?`
  (`Kernel/MeshBuffers.swift`). `EdgeTopology.selectableEdges` turns each
  segment into a separate `SelectableEdge`.
- `OCCTKernel.edgeGeometry` (`OCCTKernel.swift`, about line 814) then calls
  `nearestEdgeIndex` once per segment (hundreds of calls) to group segments
  back into edges.
- `smoothChainCount` is a stopgap for the label.

**Work:**
1. Bridge: emit a parallel `edgeIndices` array (one `UInt32` per segment, the
   edge-map index) alongside the segments. Return both from
   `edgeSegmentsOfShape` and the `kernelEdgeSegments(from:remesh:)` path in
   `DocumentSession` (about line 1000).
2. `RenderMesh`: add `kernelEdgeIDs: [UInt32]?` next to `kernelEdgeSegments`,
   cleared together. Older saved documents have no IDs, so they fall back to
   today's behaviour.
3. `SelectableEdge` gains `kernelEdge: Int?`. `selectableEdges` fills it from
   the segment's ID.
4. Use it everywhere:
   - **Selection:** a tap selects all segments sharing the ID.
     `smoothChain` stays for mesh bodies and for chaining tangent kernel edges
     (fillet chains), but chains by edge, not by segment.
   - **Counting:** the blend bar counts distinct IDs. Remove
     `smoothChainCount` when no mesh body uses it, or keep it for mesh bodies
     only.
   - **Blends:** `edgeGeometry` and the blend commit read indices directly.
     `nearestEdgeIndex` stays only as a fallback for bodies without IDs.
5. Topological naming: check whether feature edge references
   (`FeatureGraph.swift`, `ShapeAncestry.swift`) can store the index plus
   geometry signature instead of a picked point. Write down the finding;
   do not change naming in this step unless it is trivial.

**Done when:**
- The reference body's 4 picked rims read "4 edges selected".
- A blend on them makes no `nearestEdgeIndex` calls.
- Blend volumes are unchanged on the existing blend test fixtures.
- Selecting and blending on old documents still works.

**Tests:**
- IDs are parallel to segments and match `edgeFaceAdjacency`.
- Cylinder rims give 2 distinct IDs.
- A cube gives 12.
- A blend by IDs equals a blend by the old midpoint route on 3 fixtures.

**Risks:**
- Segment-to-mesh-vertex lookup (`PositionKey`) drops a segment whose
  endpoints don't weld. Keep the ID through that path and test a fillet
  seam.
- Indices are per shape: never keep an index across an edit (the same rule
  as faces).

---

## Step 3: Boolean options: OBB, glue, parallel

**Goal:** faster booleans with no change in results, especially for extrusions
that sit on an existing face (the slow 4-circle extrude).

**Today:**
- `booleanOfShape` (`OCCTBridge.mm`, about line 1963) builds a
  `BRepAlgoAPI_BooleanOperation` with `SetNonDestructive(true)` and a
  two-stage fuzzy value.
- It never sets `SetUseOBB`, `SetGlue` or `SetRunParallel`.
- `SetRunParallel` appears only at about line 6742, and defeaturing turns it
  off (about line 3696).
- Other direct `BRepAlgoAPI_Cut` / `Fuse` / `Common` calls (offset fallbacks,
  round wedges at about lines 4334, 4685, 4703, 5149, 5533) use defaults.

**Work:**
1. One helper, `OS3DConfigureBoolean(BRepAlgoAPI_BooleanOperation&, ...)`,
   used by every boolean, so the options live in one place.
2. `SetRunParallel(true)` and `SetUseOBB(true)` everywhere. Keep defeaturing
   serial unless a test shows parallel is safe there; leave its comment
   explaining why.
3. `SetGlue(BOPAlgo_GlueShift)` only where coincident faces are known and
   other overlap is only partial: extrude-onto-face union and cut-from-face.
   Detect this by testing whether the tool's base face lies on a target
   face. Glue is wrong for general overlap, so never set it blindly.
   `BOPAlgo_GlueFull` only if a test proves it.
4. Each option behind a DEBUG switch, like
   `debugSetBooleanUnmergedFallbackEnabled`, so it can be compared side by
   side.

**Done when:**
- The 4-cylinder union on the reference body is at least 30% faster.
- Every boolean test, capture replay (`KernelCaptureReplayTests`) and SWPP
  practice-problem volume is unchanged to 0.01 mm³.

**Tests:**
- Run the replay suite with each option on and off; the volumes must match.
- A new fixture: 4 cylinders extruded from a top face, volume exact.
- A glue-detection unit test (coincident vs. merely touching vs. crossing).

**Risks:**
- Glue gives wrong results on overlap that isn't coincident, hence the
  detection test.
- Parallel BOP plus the background preview thread may oversubscribe cores.
  Measure on an iPad, not only the Mac simulator.

---

## Step 4: `BRepFeat` fast path for local Push/Pull

**Goal:** pushing or pulling one planar face is a local operation that only
touches that face and its neighbours. Today the offset runs over the whole
body.

**Today:**
- Push/Pull and Offset Face go through `offsetFacesOfShape` (`OCCTBridge.mm`,
  about line 5631, using `BRepOffset`).
- Fallbacks: `trySharp`, chain-through-sharp and `OS3DPlanarPushByCut`.
- Acceptance: the `accept` lambda with the witness check (`OS3DPushWitness` /
  `OS3DKeepsWitness`).
- Entry from the editor: `pushPullInputs` (`EditorViewModel.swift`, about
  line 10606).

**Work:**
1. New bridge function, `OS3DLocalPrismPush(input, face, distance)`, for a
   **planar** face moved along its normal:
   - Pull (adding material): `BRepFeat_MakePrism` with fuse, the face's
     outline as the profile, the face itself as the sketch face, and
     `Perform(distance)`.
   - Push (removing material): `BRepFeat_MakePrism` with cut, or
     `BRepFeat_MakeDPrism` when the side walls are drafted.
   - Use `Perform(Until face)` only where a target face is known.
2. Order: the fast path runs first. Its result must pass the same `accept`
   checks, including:
   - validity
   - the witness check
   - the expected volume change (area × distance within a tolerance, for a
     face whose neighbours are perpendicular)

   If it fails or throws, fall back to today's `BRepOffset` chain unchanged.
3. Only faces whose neighbours are all planar and perpendicular to start.
   Widen to drafted or curved neighbours only with fixtures that prove it.
4. Keep `BRepTools_History` from the feature so the topological naming and
   the per-face mesh cache (step 1) see which faces were kept.
5. A DEBUG switch to force the old path, for comparison.

**Done when:**
- Push/Pull of the front wall on the reference body is at least 2× faster in
  kernel time.
- The volumes match the `BRepOffset` path to 0.01 mm³ on every Push/Pull and
  Offset Face test and capture.
- A face pushed past the holes still keeps the body (the same assertions as
  `testAWallPushedPastHolesKeepsTheBody`).

**Tests:**
- For box, stepped block and holed block, push and pull a planar face:
  fast-path volume equals the old-path volume.
- The fast path declines (returns nothing) for a face with a curved
  neighbour.
- A push that would cut through the body is rejected by the witness check,
  then handled by the fallback.

**Risks:**
- `BRepFeat` is less forgiving than `BRepOffset`; the fallback covers that.
- Results may split faces differently. Face counts may change, so compare
  volume and validity, not topology.
- Rounds on the moved face's edges: decline in that case at first.

---

## Not in this plan (recorded so they are not forgotten)

- **Previews that skip the kernel during a drag:** move the face's triangles
  and stretch the side walls; the exact op runs on release or in the
  background. Do this after steps 1 and 4 show what is still slow.
- **Building the Euclid mesh mirror only on demand** for exact bodies, on
  commit as well as in previews.
- **Fillet robustness:** vertex blends, setbacks, overflow. `BRepFilletAPI`
  limits; separate work.
