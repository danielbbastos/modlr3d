# Code Review Style Guide

This is a direct-modeling CAD app for iPad, iPhone, and Mac built with Swift, SwiftUI, a custom Metal renderer, Euclid mesh CSG, OpenCASCADE (OCCT) B-rep via Obj-C++ (`OCCTBridge.mm`), and a parametric feature graph.

## Review Focus (in priority order)

1. **Correctness & kernel integrity** — Logic errors, inverted conditions, off-by-one/boundary bugs, OCCT B-rep validity/healing/tolerance-loosening bugs, mutating shared `TopoDS_Shape`/`TShape` operands in place (missing `SetNonDestructive` or copying before `ShapeUpgrade_UnifySameDomain`), broken topological naming/ancestry (`ShapeAncestry`, `ElementNaming`), and Euclid vs OCCT fallback mismatches.
2. **Crash risk & C++/Obj-C++ safety** — Force unwraps (`!`) on optionals that can realistically be nil, force-unwrapped `try!`, unchecked array indexing, unguarded OCCT C++ exceptions/signals (missing `OS3D_GUARDED` or `try`/`catch` in `OCCTBridge.mm`), and null `TopoDS_Shape` dereferences.
3. **Architecture seams, undo & persistence** — Geometry bypassing `KernelOps`/`OCCTKernel`; model mutations bypassing undoable `DocumentCommand`; editor state bypassing `EditorViewModel`; undo/redo, `FeatureGraph` replay, or SwiftData persistence breakage.
4. **Concurrency & MainActor isolation** — Actor-isolation errors, non-`Sendable` types crossing boundaries, data races between background preview work and OCCT/shared caches (`PreviewKernelGate`, static globals/caches in `OCCTBridge.mm`), and blocking `@MainActor` with heavy kernel or Euclid work.
5. **Silent failures** — `try?` or catch blocks that swallow user-facing errors, or silently degrading an analytic B-rep body to mesh-only when OCCT owned the operation and failed.
6. **Tests** — Non-trivial logic or kernel behavior added/changed without unit tests; unit tests instantiating `DocumentSession` or `ModelContainer` (tests should treat geometry as pure values); `DEBUG` global switches left dirty without `tearDown`/`defer` reset; force unwraps in tests where `XCTUnwrap` belongs.
7. **Localization & local-only files** — User-facing strings bypassing `L("...")`; accidental commits to local-only files (`openshape3d.xcodeproj/project.pbxproj`, `openshape3d/Localizable.xcstrings`, `openshape3d.xcodeproj/xcshareddata/`).
8. **Dead code & Release build parity** — Unused symbols or `#if DEBUG`-only declarations referenced unconditionally.

## Output Style

- Report only real defects and actionable issues (skip style nits and visual layout/padding/color comments).
- Keep comments concise: state what is wrong and its consequence.
- Do not include preamble, praise, or long summaries of what the PR does.
- Group summary findings only under applicable categories: Bugs / Logic Errors, Best Practices, Performance, Security.
