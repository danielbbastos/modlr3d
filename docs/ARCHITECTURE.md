# Architecture & Structuring Rules

This document defines the target repository layout, file-size guardrails, and
linting conventions for `modlr3d`.

`modlr3d.xcodeproj` uses Xcode 16 `PBXFileSystemSynchronizedRootGroup`, so
moving source or test files into subfolders does **not** require editing
`project.pbxproj`.

## 1. Target Folder Structure

Organize by **layer at the top**, and by **feature / domain inside each layer**:

```text
modlr3d/
├── App/                  # Entrypoint, settings, version store, HID
├── Agent/                # Local MCP/HTTP bridge & execution
├── Assistant/            # In-app LLM providers & sessions
├── Diagnostics/          # Latency logging & recording
├── Kernel/
│   ├── Core/             # GeometryTypes, AccuracyKit, ExpressionEvaluator, KernelOps, TransformAxis
│   ├── OCCT/             # OCCTBridge split by domain + OCCTKernel, ShapeAncestry, ShapeHealth
│   ├── ConstraintSolver/ # 2D sketch solver & linear algebra
│   ├── Sketch/           # SketchTypes, Connectivity, Offset, Mirror, Transform, Spline, Profile*, Text
│   ├── SolidOps/         # Extrude*, OffsetFace, ReplaceFace, DeleteFace, Shell, Split, Pattern, Imprint, Wrap, SweepLoft, Sweep* and Loft* (design, exact solid), ApproximateRevolve, ApproximateSweep, ApproximateLoft, RevolveValidity
│   ├── Construction/     # Planes, Axes, Projection, Section*, Measure*
│   ├── Drawing/          # DrawingSheet, Views, Annotations, Projection, Export, SymbolKit
│   ├── IO/               # STEP, STL, OBJ, 3MF, GLB, USDZ, SVG, DXF, Blend, FreeCAD, Slicer, MeshImport
│   └── Appearance/       # Materials, Decals, Visualization, DeviationPreview, ExportAppearance
├── Model/
│   ├── Document/         # DesignDocument, DocumentSession, PersistenceModels, ProjectArchive, EvalCache
│   ├── FeatureGraph/     # FeatureGraph, FeatureRefs, Commands, RebuildPlanner, UndoStack
│   ├── Naming/           # ElementNaming, TopoNaming, BlendFaceLookup
│   └── Workspace/        # ItemFolders, ProjectFolder, ProjectMergeKit, Variables, SavedDrawing, PinnedMeasurement
├── Editor/
│   ├── ViewModel/        # EditorViewModel.swift (stored state + init) + EditorViewModel+<Domain>.swift
│   ├── Commands/         # CommandRegistry, Availability, Dispatch, KeyboardShortcuts, Clipboard
│   ├── Preview/          # ApproximatePreview*, PreviewJobQueue
│   ├── Sketch/           # AutoConstraintEngine, RectangleConstruction, Sketch*Layout, PlaneNavigation, Tessellator
│   └── Tools/            # BooleanToolState, DecalEditing, DrawingTitleBlockEditing, GridScale, MirrorToolState, RevolveAxisPicker, RevolveLiftDrag, RevolveRingDrag, ScaleToolState, SnapEngine
├── Interaction/          # Hit testing, gizmo controllers, gesture/touch/SpaceMouse trackers
├── Rendering/            # Metal renderer, camera, caches, pipelines
├── Shaders/              # Metal shaders & shared header
└── UI/
    ├── Workspace/        # EditorView, ViewportView, AdaptiveBar, ToolPaletteView, EditorChromeControls
    ├── Gallery/          # ProjectGalleryView, ProjectVersionsView, WelcomeView, TutorialOverlay
    ├── Panels/           # History, Items, Variables, Measure, Visualization, Assistant, CommandSearch
    ├── Sheets/           # Material, Settings, TextTool, AccuracyReport, MeshUnitPrompt, FieldOfView, Shortcuts
    ├── Overlays/         # Extrude/Revolve/Sweep/Loft/Move/Rotation/Scale gizmos, Sketch*Overlays, BooleanBadgeOverlay, MirrorBadgeOverlay, SnapChip, PinnedMeasurements
    ├── Forms/            # ToolOptions* (the settings float in ToolOptionsWindow), BodyToolOptionsForm, ExpressionValueField, Numeric*
    ├── Drawing/          # DrawingSheetView, DrawingLogoImage
    └── Shared/           # Icons, DismissibleSheet, RailOverflow, ActivityShareSheet, MacWindowTitle
```

Test targets mirror the same top-level domains:
- `modlr3dTests/`: `Agent/`, `Drawing/`, `Editor/`, `Fixtures/` (kept in place for `project.pbxproj` exceptions), `IO/`, `Kernel/`, `Model/`, `Sketch/`, `SolidOps/`
- `modlr3dUITests/`: `Gallery/`, `IO/`, `Sketch/`, `SolidOps/`, `Workspace/`

## 2. File-Size Guardrails

| Language / Area | Warning | Error / Review Trigger |
| --- | ---: | ---: |
| Swift (`modlr3d/`) | 400 lines | 800 lines |
| Swift tests (`modlr3dTests/`, `modlr3dUITests/`) | 400 lines | 800 lines (split by scenario) |
| Obj-C++ / C (`OCCTBridge*.mm`) | 600 lines | 1,000 lines |
| Python (`scripts/`) | 400 lines | 600 lines |

Keep one primary responsibility per file:
- `FooView.swift` holds `FooView` and small private subviews.
- Large type extensions live in `TypeName+Domain.swift` (for example `EditorViewModel+BodyTools.swift`).
- Avoid mixing data models, heavy orchestration, and SwiftUI layout in one file.

## 3. Splitting Large Types

When breaking up `EditorViewModel.swift` and other monoliths:
1. **Mechanical split first:** move cohesive `// MARK:` sections into `EditorViewModel+<Domain>.swift`, keeping stored properties in the main file so behavior is unchanged and diffs are easy to review.
2. **Architectural extraction next:** as a domain is actively modified, move its private state and helpers into a dedicated `@Observable` / controller type owned by `EditorViewModel`.

For `OCCTBridge.mm`, split by domain (`OCCTBridge+Primitives.mm`, `OCCTBridge+Booleans.mm`, `OCCTBridge+Fillet.mm`, `OCCTBridge+IO.mm`, etc.) sharing an internal header `OCCTBridgeInternal.h` while keeping `OCCTBridge.h` stable for Swift callers.

## 4. Linting & Formatting (Ratchet Mode)

Config files in the repo root:
- `.editorconfig` — indentation, UTF-8, LF line endings
- `.swiftlint.yml` — SwiftLint rules and size thresholds
- `.swift-format` — Xcode's built-in `xcrun swift-format` config
- `.clang-format` — C / C++ / Objective-C++ / Metal formatting
- `pyproject.toml` — `ruff` lint & format rules for `scripts/`

Use ratchet mode during refactoring: check files you touch rather than running
repo-wide auto-format commits while feature branches are active.

```bash
# Lint specific Swift files
swiftlint lint modlr3d/Editor/EditorViewModel+BodyTools.swift

# Format / check Swift files with Xcode's built-in swift-format
xcrun swift-format lint --configuration .swift-format path/to/File.swift

# Format C/C++/Obj-C++ (when clang-format is installed)
clang-format -i modlr3d/Kernel/OCCT/OCCTBridge.mm

# Lint / format Python scripts (when ruff is installed)
ruff check scripts/
```

## 5. Phased Cleanup Roadmap

- **Phase 0 (done):** Baseline branch, lint/format configs, architecture rules.
- **Phase 1 (done):** Pure folder reorganization (`git mv`, zero logic changes) across `modlr3d/` + 2 pre-existing test fixes.
- **Phase 2a (done):** Split `EditorViewModel.swift` (26,475 → 7,145 lines) into 20 domain extension files.
- **Phase 2b (done):** Split `OCCTBridge.mm` (9,890 → 8,061 lines) behind `OCCTBridgeInternal.h` into `+IO.mm`, `+Diagnostics.mm`, `+Measure.mm`.
- **Phase 2c (done):** Split `FeatureGraph.swift` (3,203 → 976), `DocumentSession.swift` (2,433 → 745), and `EditorView.swift` (2,940 → 370).
- **Phase 3 (done):** Grouped `modlr3dTests/` (300 files) and `modlr3dUITests/` (91 files) into domain subfolders; updated 24 `#filePath` fixture/source lookups.
- **Phase 4 (in progress):** Whitespace cleanup on extracted files, CI changed-files SwiftLint ratchet (`.github/workflows/lint.yml`). Remaining follow-ups: split large `scripts/scan_to_cad/` modules when a `numpy` environment is available to run `test_scan_to_cad.py`, and gradually extract domain controllers from `EditorViewModel.swift`.
