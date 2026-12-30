# Modlr 3D

A free, open-source direct-modeling CAD app for iPad, iPhone, and Apple silicon Macs.
Built with SwiftUI, a custom Metal renderer, and [OpenCASCADE](https://github.com/Open-Cascade-SAS/OCCT) (OCCT) for exact B-rep solids alongside [Euclid](https://github.com/nicklockwood/Euclid) for mesh fallback and CSG utilities.

![Platform](https://img.shields.io/badge/platform-iPadOS%20%7C%20iOS%20%7C%20macOS%20(Catalyst)-blue)
![Swift](https://img.shields.io/badge/Swift-5-orange)
![License](https://img.shields.io/badge/license-MIT-green)

## Highlights

- **Direct modeling:** sketch on any plane or body face, pull profiles into solids, push/pull faces with automatic booleans, and blend edges with fillet or chamfer.
- **Parametric history & variables:** every operation is recorded in an editable History; tweak or reorder an earlier step and the model rebuilds, with named Variables and inline expressions.
- **2D sketching & constraints:** a pure-Swift variational constraint solver with auto-constraints, driving dimensions, live DOF feedback, splines, offset, text, and edge projection.
- **Exact solid modeling:** extrude, revolve (flat or rising into a coil), sweep, loft, fillet, chamfer, shell, draft, offset/replace/delete face, imprint, wrap, booleans, patterns, mirror, and split.
- **2D drawings:** standard, section, and detail views with dimensions, tolerances, annotations, title blocks, and logos — exported to PDF, SVG, or DXF.
- **Visualization & inspection:** PBR-style materials, textures, decals, environment/lighting controls, ground shadows, AR Quick Look, section views, curvature/zebra analysis, and scan-to-CAD Accuracy Reports.
- **Broad file exchange:** exact B-rep import/export for STEP, IGES, and FreeCAD (`.FCStd`); mesh and 2D formats including STL, 3MF, OBJ, DXF, plus GLB, USDZ, and SVG export and Blender (`.blend`) import.
- **AI assistant & Mac MCP server:** an in-app assistant (bring your own Claude, OpenAI, or Gemini key) plus an opt-in local MCP server on Mac so Claude Desktop and other MCP clients can build parts directly in the open design.
- **Free & open source:** no subscription, no account, no in-app purchases.

## Screenshots

Captured on iPad from the current `main` build (adapts automatically to light and dark mode).

<p align="center">
  <picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/dark/ipad-hero.jpg"><img src="docs/screenshots/ipad-hero.jpg" width="760" alt="Multi-material flanged bearing housing in the iPad viewport"></picture>
</p>

| Sketching | Visualization & materials |
| :---: | :---: |
| <picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/dark/ipad-sketch.jpg"><img src="docs/screenshots/ipad-sketch.jpg" width="380" alt="Top-down flange layout sketch with bolt circle and construction geometry"></picture> | <picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/dark/ipad-visualization.jpg"><img src="docs/screenshots/ipad-visualization.jpg" width="380" alt="Visualization panel and materials on the bearing housing"></picture> |

| Live section view | Project gallery |
| :---: | :---: |
| <picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/dark/ipad-section.jpg"><img src="docs/screenshots/ipad-section.jpg" width="380" alt="Live section view clipping a solid"></picture> | <picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/dark/ipad-gallery.jpg"><img src="docs/screenshots/ipad-gallery.jpg" width="380" alt="Project gallery with thumbnails and folders"></picture> |

## What You Can Do

### Sketching & 2D Constraints

- **Sketch planes:** world planes (XY/YZ/ZX), any planar body face, or offset construction planes.
- **Construction planes and axes:** seven ways to define a plane and six for an axis, from faces, edges, sketch curves, points, and existing planes and axes, including the axis of any cylinder or cone. Drag a plane's distance, angle or point, or an axis's points, on the model, or type the distance or angle.
- **Tools:** Line (with chain continuation), Rectangle, Circle, Arc, Ellipse, Polygon, Spline, Text (extrudable glyph outlines), and Project (flatten body edges onto the active sketch plane).
- **Editing:** drag endpoints or bodies with one coalesced undo step, Trim between intersections, Sketch Offset, Mirror, Pattern, move/rotate gizmo, construction geometry toggle, and reusable Symbols.
- **Constraint solver:** pure-Swift 2D variational solver (no C++ dependency) with geometric constraints (coincident, horizontal/vertical, parallel, perpendicular, equal, concentric, midpoint, symmetric, tangent, colinear, lock), auto-constraints, driving dimensions with inline arithmetic (e.g. `25.4/2`), live drag solving, and conflict rejection.

### Solid Modeling & Direct Edits

- **Profile operations:** Extrude (single or multi-profile, holes, symmetric, boolean mode), Revolve (with an elevation, or pitch and turns, for coils and springs), Sweep, and Loft (through sketch profiles or flat body faces, picked one by one or as several profiles tapped before starting it, holes included, with tangent or normal ends and a periodic option that closes it into a ring).
- **Direct face & edge edits:** Face Push/Pull with automatic booleans (union away, subtract into), Fillet, Chamfer, Shell, Draft, Offset Face, Replace Face, Delete Face, Imprint, and Wrap.
- **Body operations:** Union, Subtract, Intersect (any number of bodies, live preview, optional copies that keep the originals), Split Body, Linear and Circular Patterns (for bodies or sketch profiles).
- **Transforms:** Move/Rotate gizmo with XYZ arrows, plane tiles, rotation rings, and Copy chip; Scale, Mirror, point-to-point Translate (snap dots, live preview with ghost, dashed vector arrow, and Copy toggle), Rotate Around Axis (bodies, planar faces, and edges with exact ruled walls, badges, angle handle, ghost preview, Copy toggle, and frozen world-line history step), and Align.

### Parametric History & Variables

- **History panel:** inspect, edit, and reorder earlier modeling steps; downstream geometry rebuilds automatically. Each action is one line with its tool's icon, what it worked on and its main value. Tapping an extrude, revolve, sweep, loft, fillet, chamfer, shell, offset-face, delete-face, boolean, move, translate, rotate, scale, mirror or pattern step reopens it in its tool on the model.
- **Variables panel:** define named parameters and use them in expressions throughout dimensions and features.
- **Versions:** built-in design version snapshots via the gallery's version history view.

### 2D Drawings

- Create drawing sheets directly from 3D bodies with standard, section, and detail views.
- Add dimensions, tolerances, annotations, title blocks, and logos.
- Supports both light and dark sheet appearance and exports to **PDF**, **SVG**, and **DXF**.

### Views, Selection, Display & Inspection

- **Display modes:** Shaded, Shaded (No Edges), Wireframe (hidden-line depth prepass), X-Ray, and optional hidden edges.
- **Analysis & inspection:** live Section View with draggable cut plane and flip control, Isolate, Zebra and Curvature display modes, two-point Measure with X/Y/Z deltas, pinned measurements, and **Accuracy Report** (comparing a modeled part against an imported 3D scan).
- **Selection:** window/crossing marquee selection, Bodies/Sketches filters, and long-press Select Through depth picker.

### Visualization & Materials

- **Visualization panel:** material presets (metals, plastics, rubber, wood, and more), custom color, metallic/roughness sliders, texture mapping, decals, and optional ground shadows.
- **Reference images:** insert PNG/JPEG images onto any plane with adjustable size and opacity.
- **AR preview:** export USDZ and preview directly in AR Quick Look.

### Navigation, Shortcuts & Workspace

- **Touch & pointer:** direct orbit, pan, and zoom, orientation cube, six standard views + isometric, orthographic toggle, field-of-view control, and SpaceMouse support.
- **Productivity:** **Command Search** palette, customizable keyboard shortcuts, Items panel with nested folders, visibility toggles, and inline rename.
- **Onboarding & languages:** Welcome screen with sample designs (`modlr3d/Demos/`) and an interactive tutorial. Localized into English, German, Spanish, French, Japanese, Korean, and Simplified Chinese (machine-translated; native-speaker corrections welcome — see [docs/LOCALIZATION.md](docs/LOCALIZATION.md)).

## Import & Export

| Format | Import | Export | Notes |
| --- | :---: | :---: | --- |
| **STEP (AP214)** | Yes | Yes | Exact B-rep solids; preserves body names and face/body colors |
| **IGES** | Yes | Yes | Exact B-rep solids |
| **FreeCAD (`.FCStd`)** | Yes | Yes | Exact B-rep exchange |
| **STL** | Yes | Yes | Binary & ASCII; imported meshes weld into solids |
| **3MF** | Yes | Yes | Preserves object names and colors |
| **OBJ** | Yes | Yes | Export writes `.mtl` materials; optional per-body files |
| **GLB** | — | Yes | Carries names & materials; optional per-body files |
| **USDZ** | — | Yes | Carries names & materials; supports AR Quick Look |
| **DXF** | Yes | Yes | Imports to a sketch; exports sketches and 2D drawings |
| **SVG** | — | Yes | 2D drawing sheet export |
| **PDF** | — | Yes | 2D drawing sheet export |
| **Blender (`.blend`)** | Yes | — | 2.6x–5.x (compressed or uncompressed) with Principled BSDF materials |
| **PNG / JPEG** | Reference image | Screenshot | Configurable resolution, transparent background, and grid |

## AI Assistant

- **In the app (iPad, iPhone, Mac):** open **Assistant** in the top bar, choose Claude, ChatGPT (OpenAI), or Gemini, paste your own API key, and describe what you want. Actions execute directly in the open design as undoable steps. Requests go straight from your device to the provider you selected under your key. Details: [docs/BUILT_IN_ASSISTANT.md](docs/BUILT_IN_ASSISTANT.md).
- **From Claude Desktop / MCP clients (Mac):** enable the local MCP server in **Settings ▸ AI Assistant** and click **Add to Claude Desktop…** to model parts, inspect geometry, check Accuracy Reports, and export STL without an API key.
  - Step-by-step tutorial: [docs/CLAUDE_DESKTOP_TUTORIAL.md](docs/CLAUDE_DESKTOP_TUTORIAL.md)
  - Developers & other MCP clients: [docs/AI_MODELING_SETUP.md](docs/AI_MODELING_SETUP.md)
  - Scan-to-CAD workflow: [docs/SCAN_TO_CAD.md](docs/SCAN_TO_CAD.md)

## Getting Started & Building

### Prerequisites

- **Xcode 26+** on macOS (current marketing version: `1.6`, Mac Catalyst enabled, Swift 5).
- **[Git LFS](https://git-lfs.com)** installed before cloning — the prebuilt `ThirdParty/OCCT.xcframework` (**~577 MB**, containing `ios-arm64`, `ios-arm64-simulator`, and `ios-arm64-maccatalyst` slices) is stored via Git LFS (see [.gitattributes](.gitattributes)).

```sh
brew install git-lfs      # once per machine
git lfs install
git clone git@github.com:danielbbastos/modlr3d.git
```

If you cloned without LFS and Xcode reports missing libraries or tiny text pointer files inside `ThirdParty/OCCT.xcframework`, run:

```sh
git lfs install && git lfs pull
```

Open `modlr3d.xcodeproj` and run the `modlr3d` scheme on iPad, iPhone, or Mac Catalyst. The Euclid Swift package resolves automatically. On first launch, choose **Add Sample Designs** from the Welcome screen (or the gallery `…` menu) to load the mounting plate and plate cam demos.

### Running Tests

Run tests in Xcode (`⌘U`) or from the command line:

```sh
xcodebuild test -project modlr3d.xcodeproj -scheme modlr3d \
  -destination 'platform=iOS Simulator,name=iPad Pro 13-inch (M5)'
```

Unit tests (`modlr3dTests/`) and UI tests (`modlr3dUITests/`) are organized by domain.

## Architecture & Kernel

Modlr 3D is layered into `App/`, `Agent/`, `Assistant/`, `Diagnostics/`, `Kernel/`, `Model/`, `Editor/`, `Interaction/`, `Rendering/`, `Shaders/`, and `UI/`. Full folder layout, file-size guardrails, and linting rules live in [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

- **Geometry kernel:** `OCCT` (8.0.1 + 419 MitCAD geometry patches and 2 local patches) is the primary exact B-rep kernel behind `OCCTBridge` and `OCCTKernel`. `Euclid` remains alongside it as the mesh CSG fallback and helper path. See [docs/OCCT_BREP_PORT_DESIGN.md](docs/OCCT_BREP_PORT_DESIGN.md).
- **Licensing & relinking:** Modlr 3D's own code is MIT. OCCT is LGPL 2.1 with the Open CASCADE exception and can be rebuilt/relinked from source via `scripts/build_occt_ios.sh`. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for full notices and patchset details.

## Roadmap

Shipped highlights include the OCCT B-rep kernel, parametric history and variables, 2D drawings, the Visualization workspace, Mac Catalyst support, keyboard shortcuts and Command Search, and the built-in AI assistant / Mac MCP server.

Next up:

- Cloud sync, backup, and collaboration
- Assemblies (joints and mates)
- Ray-traced / image-based rendering and HDR environments
- Variable-radius and G2 fillets; expanded spline editing

## Contributing

Bug reports and feature requests are welcome as issues. Pull requests are not merged — everything that ships is written and reviewed inside the project. See [CONTRIBUTING.md](CONTRIBUTING.md).

## License

MIT. Modlr 3D is a fork of [openshape3d](https://github.com/laanlabs/openshape3d) by Laan Labs and is an independent project: it is not affiliated with, endorsed by, or derived from any other CAD application. Product names mentioned in this repository are trademarks of their respective owners and are used only for factual comparison.
