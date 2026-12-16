//
//  EditorView.swift
//  modlr3d
//

import SwiftUI
import SwiftData
import UniformTypeIdentifiers
import CoreTransferable
import PhotosUI

/// Minimal FileDocument wrapper so `.fileExporter` can save any export
/// payload (STL/OBJ/3MF/GLB/DXF/USDZ/PNG); the concrete type travels with
/// the data.
struct ExportDocument: FileDocument {
    static let stlType = UTType(filenameExtension: "stl") ?? .data
    static let objType = UTType("public.geometry-definition-format")
        ?? UTType(filenameExtension: "obj") ?? .data
    static let threeMFType = UTType("org.3mf.model")
        ?? UTType(filenameExtension: "3mf") ?? .data
    static let glbType = UTType(filenameExtension: "glb") ?? .data
    static let dxfType = UTType(filenameExtension: "dxf") ?? .data
    /// STEP AP214. iOS declares no UTI for STEP, so this resolves to a
    /// DYNAMIC type (`dyn.…`) unless something on the device has declared
    /// one. Good enough to STAMP an exported file, but a document picker
    /// filtered to a dynamic type matches nothing — see
    /// `ImportRequest.contentTypes`, which pairs it with `.data`.
    /// Declaring the type properly needs an `UTImportedTypeDeclarations`
    /// block, which needs the app off `GENERATE_INFOPLIST_FILE` (that setting
    /// makes Xcode ignore `INFOPLIST_FILE` outright) — its own change.
    static let stepType = UTType("org.iso.step")
        ?? UTType(filenameExtension: "step") ?? .data
    /// IGES 5.3: like STEP, no system UTI (dynamic, paired with `.data`).
    static let igesType = UTType(filenameExtension: "igs") ?? .data
    /// FreeCAD document: no system UTI either (dynamic, paired with `.data`).
    static let freeCADType = UTType(filenameExtension: FreeCADKit.fileExtension) ?? .data
    static let usdzType = UTType.usdz
    /// The .mdlr project archive (Phase F, spec §13).
    static let mdlrType = UTType(filenameExtension: "mdlr") ?? .data
    static var readableContentTypes: [UTType] {
        [stlType, objType, threeMFType, glbType, dxfType, stepType, igesType,
         usdzType, mdlrType, .png, .data]
    }

    var data: Data
    var contentType: UTType
    /// File extension for the default filename ("stl", "obj", …).
    var fileExtension: String

    init(data: Data, contentType: UTType, fileExtension: String) {
        self.data = data
        self.contentType = contentType
        self.fileExtension = fileExtension
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
        contentType = .data
        fileExtension = "dat"
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// Transferable wrapper so `.fileExporter(items:)` writes each per-body
/// temp file under its own name (plan §B14 "Separate File per Body").
struct ExportFileItem: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .item) { item in
            SentTransferredFile(item.url)
        }
    }
}

/// Export options for the mesh formats where a per-body split is supported
/// (plan §B14): OBJ and GLB can emit one file per body.
struct MeshExportOptionsSheet: View {
    /// User-facing format name ("OBJ" / "GLB") for the title.
    let formatName: String
    /// A line under the switch, when there is something to say about what
    /// will be written.
    var note: String? = nil
    /// Called with the per-body choice when Export is confirmed.
    let onExport: (Bool) -> Void

    @State private var perBodyFiles = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Separate File per Body", isOn: $perBodyFiles)
                        .accessibilityIdentifier("ExportPerBodyToggle")
                } footer: {
                    if let note {
                        Text(note).accessibilityIdentifier("MeshExportNote")
                    }
                }
            }
            .navigationTitle("\(formatName) Export")
            .onDisappear { MacWindowTitle.restore() }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .accessibilityIdentifier("MeshExportCancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Export") {
                        onExport(perBodyFiles)
                        dismiss()
                    }
                    .accessibilityIdentifier("MeshExportConfirm")
                }
            }
        }
        .presentationDetents([.medium])
    }
}

/// Screenshot options sheet (spec §12.2): resolution, transparency, grid.
struct ScreenshotOptionsSheet: View {
    /// Multiplier of the 1024×768 base size (1x / 2x / 4x).
    @State private var resolutionScale = 1
    @State private var transparentBackground: Bool
    @State private var showGrid: Bool

    @Environment(\.dismiss) private var dismiss
    let onExport: (Int, Int, Bool, Bool) -> Void

    /// `visualizing`: Capture from the Visualization workspace — no grid,
    /// and a transparent background when the environment asks for one.
    init(visualizing: Bool = false, transparent: Bool = false,
         onExport: @escaping (Int, Int, Bool, Bool) -> Void) {
        _transparentBackground = State(initialValue: transparent)
        _showGrid = State(initialValue: !visualizing)
        self.onExport = onExport
    }

    private static let baseSize = (width: 1024, height: 768)

    var body: some View {
        NavigationStack {
            Form {
                Picker("Resolution", selection: $resolutionScale) {
                    ForEach([1, 2, 4], id: \.self) { scale in
                        Text("\(Self.baseSize.width * scale) × \(Self.baseSize.height * scale)")
                            .tag(scale)
                    }
                }
                .accessibilityIdentifier("ScreenshotResolution")
                Toggle("Transparent Background", isOn: $transparentBackground)
                    .accessibilityIdentifier("ScreenshotTransparent")
                Toggle("Show Grid", isOn: $showGrid)
                    .accessibilityIdentifier("ScreenshotGrid")
            }
            .navigationTitle("Screenshot")
            .onDisappear { MacWindowTitle.restore() }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .accessibilityIdentifier("ScreenshotCancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Export") {
                        onExport(
                            Self.baseSize.width * resolutionScale,
                            Self.baseSize.height * resolutionScale,
                            transparentBackground,
                            showGrid
                        )
                        dismiss()
                    }
                    .accessibilityIdentifier("ScreenshotExport")
                }
            }
        }
        .presentationDetents([.medium])
    }
}

/// User-facing labels for the Display menu (spec §16.4: "active shader
/// labeled") — UI naming stays out of the render contract.
extension DisplayMode {
    var displayLabel: String {
        switch self {
        case .shaded: return L("Shaded")
        case .shadedNoEdges: return L("Shaded (No Edges)")
        case .wireframe: return L("Wireframe")
        case .xray: return L("X-Ray")
        }
    }
}

/// Modeling editor: full-bleed Metal viewport with floating tool chrome.
struct EditorView: View {
    let project: Project

    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @State private var viewModel: EditorViewModel?
    /// The top bar's Home/title group, in window space, and how far the
    /// trailing icons reach in from the right edge: the sketch hint hangs
    /// between them. Zero until laid out.
    @State private var toolbarLeadingFrame: CGRect = .zero
    @State private var toolbarTrailingReach: CGFloat = 0
    /// The sketch hint's one-line width, to tell whether it fits centred.
    @State private var sketchHintIdealWidth: CGFloat = 0
    /// The top tool pill's three segments, one line wide each.
    @State private var toolPillWidths = ToolPillWidths()
    @State private var exportDocument: ExportDocument?
    @State private var showItemsPanel = false
    /// The built-in assistant (#119): its conversation, and whether its
    /// panel is open. The panel takes the Items panel's place while shown.
    @State private var assistant = AssistantSession()
    @State private var showAssistantPanel = false
    @Environment(\.dismiss) private var dismiss
    /// The toolbar's View & Appearance panel, and its last tab.
    @State private var showViewPanel = false
    @AppStorage("viewPopoverTab") private var viewPanelTab: ViewPanelTab = .view
    /// Rename from the title beside the Home button.
    @State private var showRenameDesign = false
    @State private var renameDesignDraft = ""
    /// Export ▸ Open on the Web… (WebHandoffSheet).
    @State private var showWebHandoff = false
    /// Export to Slicer on iPad: the 3MF waiting in the share sheet.
    @State private var slicerShare: SlicerShare?
    @State private var pendingMeshImport: MeshImportProbe?
    @State private var didHandleDebugImport = false
    @State private var showSettings = false
    /// The visible bottom bar content's frame (global coordinates), measured
    /// on the bar views themselves, not their full-width container.
    @State private var bottomBarFrame: CGRect?
    /// The Offset Edge bar's distance field (focused by the arrow label).
    @FocusState private var sketchOffsetFieldFocused: Bool
    /// The viewport's safe-area bottom edge (global y), measured in `chromeSideStage`.
    @State private var safeAreaBottomY: CGFloat = 0
    /// The corner clusters' resting frames (global); only their x-extent is
    /// used, which lifting does not change — so no feedback loop.
    @State private var leftClusterFrame: CGRect?
    @State private var rightClusterFrame: CGRect?
    /// How far the top of the bottom bar sits above the safe-area bottom edge
    /// (0 when no bar shows). The palette and the corner chips inset above
    /// it — see `bottomBarInset`.
    private var bottomBarHeight: CGFloat {
        guard bottomBarShowing, let bar = bottomBarFrame else { return 0 }
        return max(0, safeAreaBottomY - bar.minY)
    }
    /// The tool palette's frame (global coordinates), measured for the
    /// viewport's phone safe area — see `ViewportSafeArea`.
    @State private var paletteFrame: CGRect?
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    /// App-wide preferences; reads in body are Observation-tracked so unit /
    /// palette-side changes re-render live.
    private var settings: AppSettings { AppSettings.shared }

    /// How far the tool palette and the bottom corner chips must sit above the
    /// bottom edge to clear the bars. 96pt is the historical iPad value and
    /// stays the floor so nothing moves on iPad; a taller compact bar pushes
    /// them further up instead of being overlapped by them.
    private var bottomBarInset: CGFloat { max(96, bottomBarHeight + 16) }

    /// Side panel widths the person dragged (see `ResizableSidePanel`).
    @AppStorage("historyPanelWidth") private var historyPanelWidth: Double = 290
    @AppStorage("itemsPanelWidth") private var itemsPanelWidth: Double = 290
    @AppStorage("visualizationPanelWidth") private var visualizationPanelWidth: Double =
        Double(VisualizationPanelView.baseWidth)
    /// The viewport's width, for the side panels' upper clamp.
    @State private var viewportWidth: CGFloat = 0
    @State private var viewportHeight: CGFloat = 0

    /// A bottom bar (numeric input, pickers) is actually showing.
    private var bottomBarShowing: Bool { (bottomBarFrame?.height ?? 0) > 1 }
    /// The bottom bar stack's bottom padding inside the safe area: 14pt off
    /// the screen's own edge, like the corner clusters (reaching into the
    /// home-indicator strip). Compact (iPhone) keeps clear of the home
    /// indicator: never below the safe area.
    private var bottomBarPadding: CGFloat {
        let fromEdge = 14 - bottomSafeInset
        return horizontalSizeClass == .compact ? max(0, fromEdge) : fromEdge
    }
    /// The bottom safe area (home-indicator strip), measured in `chromeSideStage`.
    @State private var bottomSafeInset: CGFloat = 0
    /// The corner clusters' (and side panels') bottom padding inside the safe
    /// area: 14pt off the screen's own edge, like the side margin — the home
    /// indicator sits mid-edge, so the corners may reach into its strip
    /// (hence the negative padding) — or on top of a bottom bar that shows.
    /// Each corner lifts only when the visible bar reaches into it
    /// (`CornerLift.lifts`), then sits 8pt above the bar.
    private func cornerClusterBottom(lifts: Bool) -> CGFloat {
        lifts ? bottomBarHeight + 8 : 14 - bottomSafeInset
    }
    private var leftClusterBottom: CGFloat {
        cornerClusterBottom(lifts: CornerLift.lifts(
            barFrame: bottomBarShowing ? bottomBarFrame : nil,
            clusterFrame: leftClusterFrame, side: .leading))
    }
    private var rightClusterRestingBottom: CGFloat {
        cornerClusterBottom(lifts: CornerLift.lifts(
            barFrame: bottomBarShowing ? bottomBarFrame : nil,
            clusterFrame: rightClusterFrame, side: .trailing))
    }
    /// Chrome stacked above either corner clears the higher of the two.
    private var cornerClusterBottom: CGFloat { max(leftClusterBottom, rightClusterRestingBottom) }
    /// The right cluster also clears the bottom-trailing gizmo badges
    /// (`chromeBottomStage`) while they are up.
    private func rightClusterBottom(_ viewModel: EditorViewModel) -> CGFloat {
        viewModel.gizmoOrigin != nil ? bottomBarInset + 52 : rightClusterRestingBottom
    }
    /// Height of the taller corner cluster (History over Undo|Redo).
    private static let cornerClusterHeight: CGFloat = 96
    /// The tool palette's clear space under the top bar and above the
    /// corner cluster.
    private static let paletteTopMargin: CGFloat = 24
    private static let paletteBottomMargin: CGFloat = 16
    /// Bottom inset for chrome that must clear a corner cluster.
    private var aboveCornerCluster: CGFloat { cornerClusterBottom + Self.cornerClusterHeight + 8 }
    /// One motion for a side panel and everything it pushes.
    private static let panelAnimation: Animation = .snappy(duration: 0.3)

    private var shownHistoryWidth: CGFloat {
        ResizablePanelWidth.clamped(historyPanelWidth, available: viewportWidth)
    }
    private var shownItemsWidth: CGFloat {
        ResizablePanelWidth.clamped(itemsPanelWidth, available: viewportWidth)
    }
    /// What the left side's chrome is pushed in by: the History panel plus
    /// its margins, or the bare margin.
    private func leftInset(_ viewModel: EditorViewModel) -> CGFloat {
        viewModel.showHistoryPanel ? shownHistoryWidth + 28 : 14
    }
    /// The same on the right: Assistant (320 + margins) or Items.
    private func rightInset(_ viewModel: EditorViewModel) -> CGFloat {
        if viewModel.visualizeActive { return 14 }
        return showAssistantPanel ? 348 : showItemsPanel ? shownItemsWidth + 28 : 14
    }
    /// Which file the Import menu asked for. There is exactly ONE
    /// `.fileImporter` in this view because stacking several on one view
    /// silently leaves only the LAST one live — the STL and DXF entries did
    /// nothing at all for as long as they had importers ahead of the image
    /// one in the chain (found 2026-08-29 while wiring STEP: "Image from
    /// Files…" presented, the three above it did not).
    private enum ImportRequest: Equatable {
        case stl, dxf, step, iges, freecad, mesh, image, decal

        var contentTypes: [UTType] {
            switch self {
            case .stl: [ExportDocument.stlType]
            // STEP and DXF have no system-declared UTI, so these resolve to
            // DYNAMIC types (`dyn.…`) that match no file in the picker.
            // `.data` is what makes the files selectable — the same escape
            // hatch the `.mdlr` archive importer already uses.
            case .dxf: [ExportDocument.dxfType, .data]
            case .step: [ExportDocument.stepType, .data]
            case .iges: [ExportDocument.igesType, .data]
            case .freecad: [ExportDocument.freeCADType, .data]
            // glTF/GLB, USDZ, OBJ (+MTL/textures) and zips of them. `.data`
            // again: .glb/.gltf/.obj have no system UTI worth trusting.
            case .mesh: [ExportDocument.usdzType, .zip, .data]
            case .image, .decal: [.png, .jpeg, .image]
            }
        }
    }
    @State private var importRequest: ImportRequest = .stl
    @State private var showImporter = false
    @State private var showScreenshotOptions = false
    /// Insert Image (plan §B10): Photos picker + image file importer.
    @State private var showPhotoPicker = false
    @State private var photoPickerItem: PhotosPickerItem?
    /// The Photos picker is choosing a decal (Visualize ▸ Decals), not an image to insert.
    @State private var photoPickerForDecal = false
    /// Screenshot captured by the options sheet; promoted to `exportDocument`
    /// once the sheet has dismissed (two presentations can't overlap).
    @State private var pendingScreenshot: Data?

    /// Mesh export options (plan §B14): which format's sheet is up.
    private enum MeshExportFormat: String, Identifiable {
        case obj = "OBJ"
        case glb = "GLB"
        var id: String { rawValue }
    }
    @State private var meshExportFormat: MeshExportFormat?
    /// Payloads produced inside the mesh options sheet; promoted once the
    /// sheet has dismissed (two presentations can't overlap), single-file
    /// into `exportDocument`, per-body into `exportItems`.
    @State private var pendingExport: ExportDocument?
    @State private var pendingExportItems: [ExportFileItem]?
    /// Per-body temp files currently offered by `.fileExporter(items:)`.
    @State private var exportItems: [ExportFileItem]?

    /// Draft name for the Make Symbol prompt (plan §B16).
    @State private var symbolNameDraft = ""
    @State private var sketchNameDraft = ""
    /// Export ▸ Save Version…: the name being typed, and the notice after.
    @State private var showSaveVersion = false
    @State private var versionNameDraft = ""
    @State private var versionSavedNotice: String?
    /// Temp USDZ shown by the AR preview sheet (plan §B14).
    @State private var arPreviewURL: URL?
    /// Project Versions (spec §13.3): the session's change count when the
    /// design was last kept as a version, and when.
    @State private var versionedChangeCount: Int?
    @State private var lastVersionAt = Date()

    var body: some View {
        Group {
            if let viewModel {
                editorContent(viewModel)
            } else {
                Color(.systemGroupedBackground).ignoresSafeArea()
            }
        }
        .task {
            #if DEBUG
            OpenTiming.mark("editor task start")
            #endif
            if viewModel == nil {
                viewModel = EditorViewModel(project: project, modelContext: modelContext)
                viewModel?.debugSeedIfRequested()
                #if DEBUG
                OpenTiming.mark("view model built")
                #endif
            }
            // Hand the live editor to the agent bridge. Costs nothing unless
            // the control channel is on — until something asks, this is one
            // weak reference. Deliberately outside the `viewModel == nil` guard
            // so returning to an already-built document re-attaches too.
            if let viewModel { AgentBridge.shared.register(viewModel, documentName: project.name) }
            // Versions: a first one for a design that has none (once the
            // viewport has drawn, for its thumbnail), then one at most every
            // ten minutes while it is being changed.
            if versionedChangeCount == nil {
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled else { return }
            }
            if let viewModel, versionedChangeCount == nil {
                if project.versionsKey.map({ ProjectVersionStore.shared.versions($0).isEmpty }) ?? true,
                   !viewModel.session.document.bodies.isEmpty || !viewModel.session.document.sketches.isEmpty {
                    recordVersion(viewModel, force: true)
                }
                versionedChangeCount = viewModel.session.changeCount
            }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                if let viewModel, Date().timeIntervalSince(lastVersionAt) >= ProjectVersionStore.interval {
                    recordVersion(viewModel)
                }
            }
        }
        .navigationTitle(project.name)
        .onAppear {
            MacWindowTitle.want(project.name)
            // Settings ▸ Start With ▸ Last Opened Design finds it by this.
            AppSettings.shared.lastOpenedDesign = project.createdAt
        }
        .onChange(of: project.name) { _, name in MacWindowTitle.want(name) }
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear {
            viewModel?.saveThumbnail()
            viewModel?.session.save()
            if let viewModel {
                recordVersion(viewModel)
                AgentBridge.shared.unregister(viewModel)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background || phase == .inactive {
                viewModel?.saveThumbnail()
                viewModel?.session.save()
                if phase == .background, let viewModel { recordVersion(viewModel) }
            }
        }
    }

    /// Keep the design as a version (spec §13.3) if it changed since the
    /// last one (`force`: whatever the change count). The store skips a
    /// snapshot identical to the latest version.
    @discardableResult
    private func recordVersion(_ viewModel: EditorViewModel, force: Bool = false,
                               name: String? = nil) -> ProjectVersionStore.Version? {
        let changes = viewModel.session.changeCount
        guard force || changes != versionedChangeCount else { return nil }
        let key = project.versionsKey ?? UUID()
        if project.versionsKey == nil { project.versionsKey = key }
        // The archive is read from the saved rows, thumbnail and all.
        viewModel.saveThumbnail()
        viewModel.session.save()
        let version = ProjectVersionStore.shared.record(ProjectArchive.archive(from: project), key: key, name: name)
        versionedChangeCount = changes
        lastVersionAt = Date()
        return version
    }

    /// Save Version…'s "Save": the design as it is, named.
    private func saveNamedVersion(_ viewModel: EditorViewModel) {
        let name = ProjectVersionStore.cleaned(versionNameDraft)
        if let version = recordVersion(viewModel, force: true, name: name) {
            versionSavedNotice = L("Saved as “\(version.name ?? "Version \(version.number)")”")
        } else {
            viewModel.errorMessage = L("Couldn't save the version.")
        }
        versionNameDraft = ""
    }

    /// Sketch-state chip inside the sketch pill (plan §C4). Under-defined
    /// geometry is conveyed by the on-canvas point/edge colours (blue = free),
    /// not a toolbar badge that reads like an error while you're mid-sketch —
    /// so this only surfaces the positive GREEN "Fully defined" confirmation.
    @ViewBuilder
    private func sketchStateChip(_ viewModel: EditorViewModel) -> some View {
        if viewModel.sketchSolveConflict {
            // A conflicting system is the one sketch state that IS an error:
            // drags spring back rather than writing the solver's compromise
            // into the document, and without this chip that reads as a
            // stuck gesture.
            Text("Constraints conflict")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.red, in: Capsule())
                .accessibilityIdentifier("SketchConflictChip")
        } else if let status = viewModel.sketchDefinitionStatus, status.fullyDefined {
            Text("Fully defined")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.green, in: Capsule())
                .accessibilityIdentifier("SketchStateChip")
        }
    }

    private func sketchStatusText(_ viewModel: EditorViewModel) -> String? {
        if viewModel.isPickingSymmetryAxis { return L("Select a line for the axis of symmetry") }
        if viewModel.isPickingSketchMirrorAxis { return L("Tap a line to mirror across") }
        if viewModel.isPickingSketchHostPlane { return L("Tap a flat face, a construction plane or the ground") }
        guard viewModel.activeSketch != nil else { return nil }
        if case .sketching(_, let tool) = viewModel.mode {
            switch tool {
            case .text: return L("Tap to place text")
            case .project: return L("Tap a body to project its edges")
            case .offset:
                return viewModel.hasSketchOffsetSource
                    ? L("Drag the arrow or tap its value") : L("Select edges to create an offset.")
            case nil:
                return L("Drag to orbit — pick a tool to draw")
            default: break
            }
        }
        return nil
    }

    /// The sketch hint: one pill with the armed tool's glyph, name and
    /// instruction, and the Normal to Sketch button beneath it.
    private func sketchHint(_ viewModel: EditorViewModel) -> some View {
        VStack(spacing: 8) {
            sketchHintPill(viewModel, width: nil)
            normalToSketchButton(viewModel)
        }
        .padding(.top, 8)
    }

    /// The hint sits in the top bar's row once both groups are measured.
    private var sketchHintInTopBar: Bool {
        toolbarLeadingFrame.width > 0 && toolbarTrailingReach > 0
    }

    /// The sketch hint hung from the top edge, in the top bar's row: centred
    /// on the screen on one line when that clears both groups of buttons,
    /// otherwise as wide as the free middle with the instruction wrapped.
    @ViewBuilder
    private func topBarSketchHint(_ viewModel: EditorViewModel) -> some View {
        if viewModel.mode.isSketching, viewModel.pendingSymbol == nil, sketchHintInTopBar {
            GeometryReader { proxy in
                let frame = proxy.frame(in: .global)
                // The glass capsules reach ~12 pt past their content.
                let inset: CGFloat = 24
                let gapMin = toolbarLeadingFrame.maxX - frame.minX + inset
                let gapMax = frame.width - toolbarTrailingReach - inset
                let mid = frame.width / 2
                let half = min(mid - gapMin, gapMax - mid)
                let centred = sketchHintIdealWidth > 0 && sketchHintIdealWidth <= half * 2
                let width = centred ? sketchHintIdealWidth : max(0, gapMax - gapMin)
                let centerX = centred ? mid : (gapMin + gapMax) / 2
                sketchHintPill(viewModel, width: centred ? nil : width)
                    .frame(width: width)
                    .offset(x: centerX - width / 2)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    // Level with the top bar's 44 pt glass capsules.
                    .padding(.top, max(0, toolbarLeadingFrame.midY - frame.minY - 22))
                    .background(alignment: .topLeading) {
                        sketchHintPill(viewModel, width: nil)
                            .fixedSize()
                            .hidden()
                            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: {
                                sketchHintIdealWidth = $0
                            }
                    }
            }
            .ignoresSafeArea(edges: .top)
        }
    }

    /// The tool pill (Extrude, Offset Face, Revolve, Sweep, Loft…) is up:
    /// a tool is armed on a pick and the mode is one of the tool's own.
    private func toolPillShowing(_ viewModel: EditorViewModel) -> Bool {
        guard viewModel.toolOutline != nil, !viewModel.visualizeActive else { return false }
        switch viewModel.mode {
        case .faceSelected, .extruding, .pickingRevolveAxis, .pickingSweepPath, .pickingLoftProfiles:
            return true
        default:
            return false
        }
    }

    /// The tool pill hung from the top edge in the top bar's row, placed the
    /// way the sketch hint is: centred on one line when that clears both
    /// groups of buttons, else as wide as the free middle with its segments
    /// wrapped (`ToolPillLayout`). Before the bar is measured it is centred
    /// at the top.
    @ViewBuilder
    private func topBarToolPill(_ viewModel: EditorViewModel) -> some View {
        if toolPillShowing(viewModel) {
            let measured = sketchHintInTopBar
            GeometryReader { proxy in
                let frame = proxy.frame(in: .global)
                // The glass capsules reach ~12 pt past their content.
                let inset: CGFloat = 24
                let gapMin = measured ? toolbarLeadingFrame.maxX - frame.minX + inset : 16
                let gapMax = measured ? frame.width - toolbarTrailingReach - inset : frame.width - 16
                let mid = frame.width / 2
                let half = min(mid - gapMin, gapMax - mid)
                let w = toolPillWidths
                let padding = 2 * ToolPill.horizontalPadding
                let spacing = ToolPill.segmentSpacing
                // The description always sits under the head and actions.
                let idealWidth = max(w.head + w.actions + spacing, w.description) + padding
                let centred = w.isMeasured && idealWidth <= half * 2
                let width = centred ? idealWidth : max(0, gapMax - gapMin)
                let arrangement: ToolPillLayout.Arrangement = w.isMeasured
                    ? ToolPillLayout.arrangement(available: width - padding, head: w.head,
                                                 actions: w.actions, description: w.description,
                                                 spacing: spacing)
                    : .twoLines
                let centerX = centred ? mid : (gapMin + gapMax) / 2
                ToolPill(viewModel: viewModel, arrangement: arrangement, width: width)
                    .offset(x: centerX - width / 2)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    // Level with the top bar's 44 pt glass capsules.
                    .padding(.top, measured ? max(0, toolbarLeadingFrame.midY - frame.minY - 22) : 8)
                    .background(alignment: .topLeading) {
                        ToolPillMeasure(viewModel: viewModel, widths: $toolPillWidths)
                    }
            }
            .ignoresSafeArea(edges: measured ? .top : [])
        }
    }

    /// One rounded pill: the armed tool's glyph and name on the first line,
    /// the instruction wrapped beneath. `width` caps it (nil: one line wide).
    @ViewBuilder
    private func sketchHintPill(_ viewModel: EditorViewModel, width: CGFloat?) -> some View {
        let picking = viewModel.isPickingSymmetryAxis || viewModel.isPickingSketchMirrorAxis
            || viewModel.isPickingSketchHostPlane
        let tool = picking ? nil : viewModel.mode.sketchTool
        let title = SketchHint.title(tool: tool, lineArcMode: viewModel.lineArcMode,
                                     splineType: viewModel.splineType,
                                     rectangleType: viewModel.rectangleType)
        let instruction = SketchHint.instruction(
            tool: tool, lineArcInstruction: viewModel.lineArcInstruction,
            splineInstruction: viewModel.splineInstruction,
            rectangleInstruction: viewModel.rectangleInstruction,
            status: sketchStatusText(viewModel))
        let icon = SketchHint.iconKind(tool: tool, lineArcMode: viewModel.lineArcMode,
                                       splineType: viewModel.splineType,
                                       rectangleType: viewModel.rectangleType)
        // The state chip and cancel buttons show even with no tool armed: a
        // conflicting system must always say so (drags spring back otherwise).
        let hasState = viewModel.sketchSolveConflict
            || viewModel.sketchDefinitionStatus?.fullyDefined == true
            || viewModel.sketchAxisPickCancel != nil
            || (tool == .rect && viewModel.hasPendingRectangle)
        if title != nil || instruction != nil || hasState {
            VStack(spacing: 2) {
                HStack(spacing: 12) {
                    if let icon {
                        SketchToolIcon(kind: icon, selected: true, color: SelectedToolStyle.amber)
                            .frame(width: 20, height: 20)
                    } else if let symbol = SketchHint.systemImage(tool: tool) {
                        Image(systemName: symbol)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(SelectedToolStyle.amber)
                            .frame(width: 20, height: 20)
                    }
                    if let title {
                        Text(title).font(.subheadline.weight(.semibold))
                    }
                    sketchStateChip(viewModel)
                    if tool == .rect, viewModel.hasPendingRectangle {
                        Button("Cancel Rectangle") { viewModel.clearRectanglePlacement() }
                            .accessibilityIdentifier("CancelRectangle")
                    }
                    if let cancel = viewModel.sketchAxisPickCancel {
                        Button(cancel.title) { viewModel.cancelSketchAxisPick() }
                            .accessibilityIdentifier(cancel.id)
                    }
                }
                if let instruction {
                    Text(instruction).font(.subheadline).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier(tool == .spline ? "SplineInstruction"
                            : (tool == .line || tool == .arc) ? "LineArcInstruction" : "SketchInstruction")
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .frame(maxWidth: width)
            .fixedSize(horizontal: width == nil, vertical: false)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
        }
    }

    /// Shown when the camera left the head-on view.
    @ViewBuilder
    private func normalToSketchButton(_ viewModel: EditorViewModel) -> some View {
        if viewModel.showsNormalToSketch {
            Button {
                viewModel.lookAtSketch()
            } label: {
                HStack(spacing: 8) {
                    SketchToolIcon(kind: .normalToSketch, selected: true, color: SelectedToolStyle.amber)
                        .frame(width: 22, height: 22)
                    Text("Normal to Sketch").font(.subheadline.weight(.medium))
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .background(.regularMaterial, in: Capsule())
                .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            .accessibilityIdentifier("LookAtSketch")
        }
    }

    private func statusPill(
        icon: String, text: String, @ViewBuilder trailing: () -> some View
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
            Text(text)
                .font(.subheadline)
            trailing()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: Capsule())
        .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
        .padding(.top, 8)
    }

    /// Measure tool pill: prompts for picks, then shows distance + deltas.
    /// Chamfer/Fillet bar (Phase E, spec §4.3): shows the pick prompt, the
    /// size field (setback/radius), and Apply/Cancel.
    private func blendBar(_ kind: BlendKind, _ viewModel: EditorViewModel) -> some View {
        let value = Binding(
            get: { viewModel.blendValue },
            set: { viewModel.blendValue = max(0, $0) })
        return AdaptiveBar(style: .capsule, spacing: 12) {
            Image(systemName: kind == .chamfer ? "square.on.circle" : "circle.circle")
            // When the kernel refused the current size/pick, say WHY — the
            // typed diagnostic replaces the count until the preview is valid
            // again. Concrete color, not hierarchical .secondary (gotcha 10).
            if let failure = viewModel.blendPreviewFailure,
               !viewModel.blendSelectedEdges.isEmpty {
                Text(failure)
                    .font(.subheadline)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
                    .accessibilityIdentifier("BlendFailureHint")
            } else {
                Text(viewModel.blendSelectedEdges.isEmpty
                     ? L("Tap edges to \(Localization.midSentence(kind.title))")
                     : LCount(viewModel.blendSelectedEdgeCount,
                              one: "\(viewModel.blendSelectedEdgeCount) edge selected",
                              other: "\(viewModel.blendSelectedEdgeCount) edges selected"))
                    .font(.subheadline)
                    .fixedSize()
            }
            Divider().frame(height: 20)
            Text(kind.valueLabel).font(.caption).foregroundStyle(.barLabel).fixedSize()
            // Text, applied live, arithmetic allowed — see ExpressionValueField.
            ExpressionValueField(placeholder: settings.unit.symbol, value: value,
                                 clamp: nil, identifier: "BlendValueField")
            Text(settings.unit.symbol).font(.caption).foregroundStyle(.barLabel).fixedSize()
            // While dragging, show the kernel-derived ceiling the drag is
            // clamped to, so the stop doesn't read as a stuck gesture.
            if let cap = viewModel.blendDragMax {
                Text("max \(settings.unit.display(fromMM: cap), format: .number.precision(.fractionLength(0...1)))")
                    .font(.caption)
                    .foregroundStyle(.barLabel)
                    .fixedSize()
                    .accessibilityIdentifier("BlendMaxHint")
            }
        } actions: {
            Button("Cancel") { viewModel.cancelBlend() }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("BlendCancel")
            Button("Apply") { viewModel.commitBlend() }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!viewModel.canCommitBlend)
                .accessibilityIdentifier("BlendApply")
        }
    }

    /// Shell bar (Phase E, spec §4.4): pick prompt, wall-thickness field,
    /// Apply/Cancel. Zero picked faces is valid (enclosed hollow).
    /// Replace Face bar (spec §4.12): a two-stage pick, so the bar's job is to
    /// say which stage you are in and — when the kit refuses — why.
    private func replaceFaceBar(_ viewModel: EditorViewModel) -> some View {
        AdaptiveBar(style: .capsule, spacing: 12) {
            Image(systemName: "arrow.up.and.down.square")
            Text(replaceFaceHint(viewModel))
                .font(.subheadline)
                .fixedSize()
            if viewModel.replaceSourceFace != nil {
                Divider().frame(height: 20)
                Toggle("Flip", isOn: Binding(
                    get: { viewModel.replaceFaceFlip },
                    set: { viewModel.replaceFaceFlip = $0 }))
                    .toggleStyle(.button)
                    .controlSize(.small)
                    .accessibilityIdentifier("ReplaceFaceFlip")
            }
        } actions: {
            Button("Cancel") { viewModel.cancelReplaceFace() }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("ReplaceFaceCancel")
            Button("Apply") { viewModel.commitReplaceFace() }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!viewModel.canCommitReplaceFace)
                .accessibilityIdentifier("ReplaceFaceApply")
        }
    }

    /// Stage prompt, or the kit's refusal. A refusal is the interesting case:
    /// "not parallel" is a real geometric answer, not a glitch, and saying it
    /// beats a disabled Apply with no explanation.
    private func replaceFaceHint(_ viewModel: EditorViewModel) -> String {
        if let refusal = viewModel.replaceFaceRefusal {
            return refusal.prefix(1).uppercased() + refusal.dropFirst()
        }
        if viewModel.replaceSourceFace == nil { return L("Tap the face to replace") }
        if viewModel.replaceTargetPlane == nil { return L("Now tap the face to move it to") }
        return L("Ready — Apply to replace")
    }

    /// Delete Face bar (spec §4.16). No parameter to set — the whole control
    /// is "which faces", so the bar reports the pick and why Apply is off.
    private func deleteFaceBar(_ viewModel: EditorViewModel) -> some View {
        AdaptiveBar(style: .capsule, spacing: 12) {
            Image(systemName: "square.slash")
            Text(deleteFaceHint(viewModel))
                .font(.subheadline)
                .fixedSize()
        } actions: {
            Button("Cancel") { viewModel.cancelDeleteFace() }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("DeleteFaceCancel")
            Button("Apply") { viewModel.commitDeleteFace() }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!viewModel.canCommitDeleteFace)
                .accessibilityIdentifier("DeleteFaceApply")
        }
    }

    /// The bar's text. A picked face with NO preview means OCCT could not
    /// close the gap — say that, rather than leaving a disabled Apply with no
    /// explanation (§4.16: some deletions legitimately leave a sheet body).
    private func deleteFaceHint(_ viewModel: EditorViewModel) -> String {
        if viewModel.deleteFaceBodyID == nil { return L("Tap a body to edit") }
        let count = viewModel.deleteFaceTargets.count
        if count == 0 { return L("Tap the faces to delete") }
        if viewModel.deleteFacePreview == nil {
            return L("The surrounding faces can't heal that")
        }
        return LCount(count, one: "\(count) face to delete", other: "\(count) faces to delete")
    }

    private func shellBar(_ viewModel: EditorViewModel) -> some View {
        let value = Binding(
            get: { viewModel.shellThickness },
            set: { viewModel.shellThickness = max(0, $0) })
        return AdaptiveBar(style: .capsule, spacing: 12) {
            Image(systemName: "cube.transparent")
            Text(viewModel.shellBodyID == nil
                 ? L("Tap a body to shell")
                 : viewModel.shellSelectedFaces.isEmpty
                    ? L("Tap faces to open (or Apply for a closed hollow)")
                    : LCount(viewModel.shellSelectedFaces.count,
                             one: "\(viewModel.shellSelectedFaces.count) face open",
                             other: "\(viewModel.shellSelectedFaces.count) faces open"))
                .font(.subheadline)
                .fixedSize()
            Divider().frame(height: 20)
            Text("Thickness").font(.caption).foregroundStyle(.barLabel).fixedSize()
            ExpressionValueField(placeholder: settings.unit.symbol, value: value,
                                 clamp: nil, identifier: "ShellThicknessField")
            Text(settings.unit.symbol).font(.caption).foregroundStyle(.barLabel).fixedSize()
        } actions: {
            Button("Cancel") { viewModel.cancelShell() }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("ShellCancel")
            Button("Apply") { viewModel.commitShell() }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!viewModel.canCommitShell)
                .accessibilityIdentifier("ShellApply")
        }
    }

    /// Add Axis bar (spec §6.2). The construction is derived from the picks
    /// rather than chosen up front, so the bar's job is to NAME what the
    /// current picks resolve to — otherwise "tap two flat faces" and "tap one"
    /// would look identical right up until Apply.
    private func axisBar(_ viewModel: EditorViewModel) -> some View {
        let value = settings.unit.binding(Binding(
            get: { viewModel.axisLength },
            set: { viewModel.axisLength = max(0.001, $0) }))
        return AdaptiveBar(style: .capsule, spacing: 12) {
            Menu {
                ForEach(AxisConstruction.allCases, id: \.self) { construction in
                    Button {
                        viewModel.axisConstruction = construction
                    } label: {
                        Label(construction.menuTitle, systemImage: construction.symbol)
                    }
                }
            } label: {
                Image(systemName: viewModel.axisConstruction.symbol)
            }
            .accessibilityIdentifier("AxisConstructionMenu")
            Text(viewModel.axisConstructionLabel)
                .font(.subheadline)
                .fixedSize()
            Divider().frame(height: 20)
            Text("Length").font(.caption).foregroundStyle(.barLabel).fixedSize()
            TextField(settings.unit.symbol, value: value,
                      format: .number.precision(.fractionLength(0...3)))
                .textFieldStyle(.roundedBorder)
                .frame(width: 64)
                .multilineTextAlignment(.trailing)
                .keyboardType(.decimalPad)
                .accessibilityIdentifier("AxisLengthField")
            Text(settings.unit.symbol).font(.caption).foregroundStyle(.barLabel).fixedSize()
        } actions: {
            Button("Cancel") { viewModel.cancelAxisTool() }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("AxisCancel")
            Button("Apply") { viewModel.commitAxis() }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!viewModel.canCommitAxis)
                .accessibilityIdentifier("AxisApply")
        }
    }

    /// Construct ▸ Plane bar (spec §6.1): the construction (switchable), what
    /// to tap next, the one parameter the construction has — Offset's
    /// distance, Through Edge's angle, On Curve's position — and Apply.
    private func planeBar(_ viewModel: EditorViewModel) -> some View {
        let construction = viewModel.planeConstruction
        return AdaptiveBar(style: .capsule, spacing: 12) {
            Menu {
                ForEach(PlaneConstruction.allCases, id: \.self) { option in
                    Button {
                        viewModel.planeConstruction = option
                    } label: {
                        Label(option.title, systemImage: option.symbol)
                    }
                }
            } label: {
                Image(systemName: construction.symbol)
            }
            .accessibilityIdentifier("PlaneConstructionMenu")
            Text(viewModel.planeToolPrompt)
                .font(.subheadline)
                .fixedSize()
                .accessibilityIdentifier("PlaneToolPrompt")
            if construction.usesOffset {
                Divider().frame(height: 20)
                Text("Offset").font(.caption).foregroundStyle(.barLabel).fixedSize()
                TextField(settings.unit.symbol, value: settings.unit.binding(Binding(
                    get: { viewModel.planeOffsetDistance },
                    set: { viewModel.planeOffsetDistance = $0 })),
                          format: .number.precision(.fractionLength(0...3)))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 64)
                    .multilineTextAlignment(.trailing)
                    .keyboardType(.numbersAndPunctuation)
                    .accessibilityIdentifier("PlaneOffsetField")
                Text(settings.unit.symbol).font(.caption).foregroundStyle(.barLabel).fixedSize()
            }
            if construction.usesAngle {
                Divider().frame(height: 20)
                Text("Angle").font(.caption).foregroundStyle(.barLabel).fixedSize()
                TextField("°", value: Binding(
                    get: { viewModel.planeAngleDegrees },
                    set: { viewModel.planeAngleDegrees = $0 }),
                          format: .number.precision(.fractionLength(0...2)))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 56)
                    .multilineTextAlignment(.trailing)
                    .keyboardType(.numbersAndPunctuation)
                    .accessibilityIdentifier("PlaneAngleField")
                Text("°").font(.caption).foregroundStyle(.barLabel).fixedSize()
            }
            if construction.usesCurvePosition {
                Divider().frame(height: 20)
                Text("Position").font(.caption).foregroundStyle(.barLabel).fixedSize()
                TextField("%", value: Binding(
                    get: { viewModel.planeCurveFraction * 100 },
                    set: { viewModel.planeCurveFraction = min(max($0, 0), 100) / 100 }),
                          format: .number.precision(.fractionLength(0...1)))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 56)
                    .multilineTextAlignment(.trailing)
                    .keyboardType(.decimalPad)
                    .accessibilityIdentifier("PlaneCurvePositionField")
                Text("%").font(.caption).foregroundStyle(.barLabel).fixedSize()
            }
        } actions: {
            if !viewModel.planePicks.isEmpty {
                Button("Clear") { viewModel.clearPlanePicks() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityIdentifier("PlaneClear")
            }
            Button("Cancel") { viewModel.cancelPlaneTool() }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("PlaneCancel")
            Button("Apply") { viewModel.commitPlane() }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!viewModel.canCommitPlane)
                .accessibilityIdentifier("PlaneApply")
        }
    }

    /// Offset Edge bar (spec §1.9): Single/Chain type, the signed distance,
    /// and Apply/Cancel. A negative distance offsets inward on a closed
    /// profile, which is why the field is not clamped to zero the way Shell's
    /// thickness is.
    private func sketchOffsetBar(_ viewModel: EditorViewModel) -> some View {
        let value = settings.unit.binding(Binding(
            get: { viewModel.sketchOffsetDistance },
            set: { viewModel.sketchOffsetDistance = $0 }))
        let picked = viewModel.sketchOffsetSourceEntities.count
        return AdaptiveBar(style: .capsule, spacing: 12) {
            Image(systemName: "square.on.square.dashed")
            Text(picked == 0
                 ? "Select edges to create an offset."
                 : "\(picked) selected")
                .font(.subheadline)
                .fixedSize()
            Divider().frame(height: 20)
            Picker("Type", selection: Binding(
                get: { viewModel.sketchOffsetType },
                set: { viewModel.sketchOffsetType = $0 }
            )) {
                ForEach(SketchOffsetType.allCases, id: \.self) { type in
                    Text(type.title).tag(type)
                }
            }
            .pickerStyle(.segmented)
            .fixedSize()
            .accessibilityIdentifier("SketchOffsetType")
            Text("Distance").font(.caption).foregroundStyle(.barLabel).fixedSize()
            TextField(settings.unit.symbol, value: value,
                      format: .number.precision(.fractionLength(0...3)))
                .textFieldStyle(.roundedBorder)
                .frame(width: 64)
                .multilineTextAlignment(.trailing)
                .keyboardType(.numbersAndPunctuation)
                .focused($sketchOffsetFieldFocused)
                .accessibilityIdentifier("SketchOffsetDistanceField")
                // Tapping the arrow's value label types the distance here.
                .onChange(of: viewModel.sketchOffsetEntryRequest) { _, _ in
                    sketchOffsetFieldFocused = true
                }
            Text(settings.unit.symbol).font(.caption).foregroundStyle(.barLabel).fixedSize()
        } actions: {
            // Cancel / Done only once there is a source; the tool stays armed
            // after either. Escape = Cancel, Return = Done.
            if viewModel.hasSketchOffsetSource {
                Button("Cancel") { viewModel.cancelSketchOffsetSource() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("SketchOffsetCancel")
                Button("Done") { viewModel.commitSketchOffset() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!viewModel.canCommitSketchOffset)
                    .accessibilityIdentifier("SketchOffsetDone")
            }
        }
    }

    /// Marquee rectangle over the viewport (plan §B13, spec §8.2). Standard
    /// visual cue: solid border = window (L→R drag, fully-inside selects),
    /// dashed = crossing (R→L, touched selects). Screen points come straight
    /// from the gesture, so the path ignores the safe area to line up with
    /// the full-bleed Metal view.
    @ViewBuilder
    private func marqueeOverlay(_ viewModel: EditorViewModel) -> some View {
        if let armed = viewModel.holdSelectArmedPoint {
            // Press-and-hold armed: the ring under the Pencil says a drag
            // now selects.
            HoldSelectReadyRing()
                .position(x: armed.x, y: armed.y)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)
                .ignoresSafeArea()
                .accessibilityIdentifier("HoldSelectReady")
        }
        if let marquee = viewModel.marqueeState {
            let rect = CGRect(
                x: min(marquee.start.x, marquee.current.x),
                y: min(marquee.start.y, marquee.current.y),
                width: abs(marquee.current.x - marquee.start.x),
                height: abs(marquee.current.y - marquee.start.y)
            )
            Path { $0.addRect(rect) }
                .fill(Color.blue.opacity(0.08))
                .overlay(
                    Path { $0.addRect(rect) }
                        .stroke(
                            Color.blue,
                            style: StrokeStyle(
                                lineWidth: 1.5,
                                dash: marquee.isWindow ? [] : [6, 4]
                            )
                        )
                )
                .allowsHitTesting(false)
                .ignoresSafeArea()
                .accessibilityIdentifier("MarqueeOverlay")
        }
    }

    /// Writes per-body payloads into a fresh temp folder and returns exporter
    /// items named "<body>.<ext>"; nil (with a user-facing error) on failure.
    private func perBodyExportItems(
        _ payloads: [(name: String, data: Data)]?,
        fileExtension: String,
        viewModel: EditorViewModel
    ) -> [ExportFileItem]? {
        guard let payloads else { return nil }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mdlr-perbody-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true
            )
            return try payloads.map { payload in
                let stem = payload.name.replacingOccurrences(of: "/", with: "-")
                let url = directory
                    .appendingPathComponent(stem.isEmpty ? "Body" : stem)
                    .appendingPathExtension(fileExtension)
                try payload.data.write(to: url)
                return ExportFileItem(url: url)
            }
        } catch {
            viewModel.errorMessage = L("Export failed — please try again.")
            return nil
        }
    }

    /// Writes `files` into a fresh temp folder under their own names and
    /// returns exporter items for them; nil (with a user-facing error) on
    /// failure.
    private func namedExportItems(
        _ files: [(fileName: String, data: Data)], viewModel: EditorViewModel
    ) -> [ExportFileItem]? {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mdlr-export-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return try files.map { file in
                let url = directory.appendingPathComponent(file.fileName)
                try file.data.write(to: url)
                return ExportFileItem(url: url)
            }
        } catch {
            viewModel.errorMessage = L("Export failed — please try again.")
            return nil
        }
    }

    /// Mesh options sheet confirm (plan §B14): stages the chosen OBJ/GLB
    /// payload for the exporter that presents once the sheet dismisses.
    private func stageMeshExport(
        _ format: MeshExportFormat, perBody: Bool, viewModel: EditorViewModel
    ) {
        switch (format, perBody) {
        case (.obj, _):
            // An OBJ cannot hold materials: they go in an MTL beside it, so
            // a coloured design is two files (or more), saved into a folder.
            guard let files = viewModel.exportOBJFiles(designName: project.name, perBody: perBody) else { break }
            if files.count == 1, !perBody {
                pendingExport = ExportDocument(
                    data: files[0].data, contentType: ExportDocument.objType, fileExtension: "obj"
                )
            } else {
                pendingExportItems = namedExportItems(files, viewModel: viewModel)
            }
        case (.glb, false):
            if let data = viewModel.exportGLB() {
                pendingExport = ExportDocument(
                    data: data, contentType: ExportDocument.glbType, fileExtension: "glb"
                )
            }
        case (.glb, true):
            pendingExportItems = perBodyExportItems(
                viewModel.exportGLBPerBody(), fileExtension: "glb", viewModel: viewModel
            )
        }
    }

    /// AR Preview (plan §B14): exports a temp USDZ and presents Quick Look.
    private func presentARPreview(_ viewModel: EditorViewModel) {
        guard let data = viewModel.exportUSDZ() else { return }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mdlr-ar-preview-\(UUID().uuidString)")
            .appendingPathExtension("usdz")
        do {
            try data.write(to: url)
            arPreviewURL = url
        } catch {
            viewModel.errorMessage = L("Couldn't prepare the AR preview — please try again.")
        }
    }

    /// Toolbar Import menu (STL/DXF files, inserted images).
    @ViewBuilder
    private func importMenuItems(_ viewModel: EditorViewModel) -> some View {
        Button("STL File…") {
            importRequest = .stl
            showImporter = true
        }
        .accessibilityIdentifier("ImportSTL")
        // DXF import (plan §B14): entities join a ground-plane
        // sketch as one undo step.
        Button("DXF File…") {
            importRequest = .dxf
            showImporter = true
        }
        .accessibilityIdentifier("ImportDXF")
        // STEP import (spec §12.1): solids arrive analytic, so an imported
        // part can be filleted/shelled/booleaned like a native one.
        Button("STEP File…") {
            importRequest = .step
            showImporter = true
        }
        .accessibilityIdentifier("ImportSTEP")
        Button("IGES File…") {
            importRequest = .iges
            showImporter = true
        }
        .accessibilityIdentifier("ImportIGES")
        // FreeCAD documents: the visible objects' exact shapes (the same
        // OpenCASCADE BRep as ours), with their names and colours.
        Button("FreeCAD File…") {
            importRequest = .freecad
            showImporter = true
        }
        .accessibilityIdentifier("ImportFreeCAD")
        // Textured meshes: glTF/GLB, USDZ, OBJ with its MTL and images, .blend,
        // 3MF, or a zip holding any of them. Parts become mesh bodies.
        Button("OBJ / glTF / USDZ / 3MF / Blender…") {
            importRequest = .mesh
            showImporter = true
        }
        .accessibilityIdentifier("ImportMesh")
        Divider()
        // Insert Image (plan §B10, spec §6.3): the picked
        // picture waits for a plane tap (ground by default).
        Button("Image from Photos…") {
            photoPickerForDecal = false
            showPhotoPicker = true
        }
        .accessibilityIdentifier("InsertImagePhotos")
        Button("Image from Files…") {
            importRequest = .image
            showImporter = true
        }
        .accessibilityIdentifier("InsertImageFiles")
    }

    /// The Import submenu of the toolbar's "…" (More) menu.
    private func importMenu(_ viewModel: EditorViewModel) -> some View {
        Menu {
            importMenuItems(viewModel)
        } label: {
            Label("Import", systemImage: "square.and.arrow.down")
        }
        .accessibilityIdentifier("ImportMenu")
    }

    /// Write the slicer 3MF to a temporary file and hand it on.
    private func exportToSlicer(_ viewModel: EditorViewModel) {
        guard let data = viewModel.exportForSlicer() else { return }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Slicer", isDirectory: true)
        let url = folder.appendingPathComponent(SlicerExport.fileName(for: project.name))
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        } catch {
            viewModel.errorMessage = L("Couldn't write the file for the slicer: \(error.localizedDescription)")
            return
        }
        #if targetEnvironment(macCatalyst)
        UIApplication.shared.open(url) { opened in
            // No app claims .3mf: save it like any other export instead.
            if !opened {
                exportDocument = ExportDocument(data: data, contentType: ExportDocument.threeMFType,
                                                fileExtension: "3mf")
            }
        }
        #else
        slicerShare = SlicerShare(url: url)
        #endif
    }

    /// Toolbar Export menu (spec §12, plan §B14): mesh formats, sketch DXF,
    /// screenshot, and — where ModelIO can write USDZ — USDZ + AR Preview.
    @ViewBuilder
    private func exportMenuItems(_ viewModel: EditorViewModel) -> some View {
        // Send the design to modlr.tachyon.pt and get a link / QR code
        // (WebHandoff.swift). Uploads only after the sheet's Send.
        Button {
            showWebHandoff = true
        } label: {
            Label("Open on the Web…", systemImage: "globe")
        }
        .accessibilityIdentifier("OpenOnWebButton")
        // Export to Slicer: a print-ready 3MF (Z-up, on the bed). The Mac
        // opens it in the app that handles .3mf — the slicer; the iPad
        // hands it to the share sheet, where slicer apps pick it up.
        Button {
            exportToSlicer(viewModel)
        } label: {
            Label("Export to Slicer…", systemImage: "printer")
        }
        .accessibilityIdentifier("ExportToSlicerButton")
        // File ▸ New Drawing (spec §15): 2D views with PDF/SVG/DXF export.
        Button {
            viewModel.openDrawing(designName: project.name)
        } label: {
            Label("Drawing…", systemImage: "doc.richtext")
        }
        .accessibilityIdentifier("NewDrawingButton")
        // Project Versions (spec §13.3): keep the design as it is now,
        // named — a milestone the 50-version limit never drops.
        Button {
            versionNameDraft = ""
            showSaveVersion = true
        } label: {
            Label("Save Version…", systemImage: "clock.arrow.circlepath")
        }
        .accessibilityIdentifier("SaveVersionButton")
        Divider()
        Button("STL") {
            if let data = viewModel.exportSTL() {
                exportDocument = ExportDocument(
                    data: data,
                    contentType: ExportDocument.stlType,
                    fileExtension: "stl"
                )
            }
        }
        // OBJ and GLB open an options sheet (plan §B14): both
        // support the "Separate File per Body" split.
        Button("OBJ") {
            meshExportFormat = .obj
        }
        Button("GLB") {
            meshExportFormat = .glb
        }
        Button("3MF") {
            if let data = viewModel.exportThreeMF() {
                exportDocument = ExportDocument(
                    data: data,
                    contentType: ExportDocument.threeMFType,
                    fileExtension: "3mf"
                )
            }
        }
        // USDZ only where ModelIO can actually write it
        // (never faked — some simulators can't).
        if USDZExporter.isSupported {
            Button("USDZ") {
                if let data = viewModel.exportUSDZ() {
                    exportDocument = ExportDocument(
                        data: data,
                        contentType: ExportDocument.usdzType,
                        fileExtension: "usdz"
                    )
                }
            }
        }
        // DXF of the active/ground sketch (plan §B14).
        Button("DXF") {
            if let data = viewModel.exportDXF() {
                exportDocument = ExportDocument(
                    data: data,
                    contentType: ExportDocument.dxfType,
                    fileExtension: "dxf"
                )
            }
        }
        // STEP (spec §12.2): the only export here that stays EXACT — a
        // cylinder opens as a cylinder in the receiving CAD, not as a
        // prism. Mesh-only bodies are skipped, with a notice naming them.
        Button("STEP") {
            if let data = viewModel.exportSTEP() {
                exportDocument = ExportDocument(
                    data: data,
                    contentType: ExportDocument.stepType,
                    fileExtension: "step"
                )
            }
        }
        .accessibilityIdentifier("ExportSTEP")
        // IGES: the other exact-geometry exchange format older CAD and CAM
        // tools still ask for. Same rule as STEP: analytic bodies only.
        Button("IGES") {
            if let data = viewModel.exportSTEP(format: .iges) {
                exportDocument = ExportDocument(
                    data: data,
                    contentType: ExportDocument.igesType,
                    fileExtension: "igs"
                )
            }
        }
        .accessibilityIdentifier("ExportIGES")
        // FreeCAD: exact like STEP, plus each body's name and colour.
        Button("FreeCAD (.FCStd)") {
            if let data = viewModel.exportFreeCAD(documentName: project.name) {
                exportDocument = ExportDocument(
                    data: data,
                    contentType: ExportDocument.freeCADType,
                    fileExtension: FreeCADKit.fileExtension
                )
            }
        }
        .accessibilityIdentifier("ExportFreeCAD")
        Button("SVG from Sketch") {
            if let data = viewModel.exportSVG() {
                exportDocument = ExportDocument(data: data, contentType: .svg, fileExtension: "svg")
            }
        }
        .accessibilityIdentifier("ExportSVG")
        Divider()
        // Full-fidelity project archive: sketches, features, variables —
        // everything (Phase F, spec §13). Mesh exports above are geometry-
        // only; this one round-trips back through Import on any device.
        Button("Project Archive (.mdlr)") {
            viewModel.session.save()   // rows must reflect live edits
            if let data = ProjectArchive
                .archive(from: viewModel.session.project).encoded() {
                exportDocument = ExportDocument(
                    data: data,
                    contentType: ExportDocument.mdlrType,
                    fileExtension: "mdlr"
                )
            }
        }
        .accessibilityIdentifier("ExportArchiveButton")
        Divider()
        Button("PNG Screenshot…") {
            showScreenshotOptions = true
        }
        if USDZExporter.isSupported {
            Button {
                presentARPreview(viewModel)
            } label: {
                Label("AR Preview", systemImage: "arkit")
            }
            .accessibilityIdentifier("ARPreviewButton")
        }
    }

    /// The Export submenu of the toolbar's "…" (More) menu.
    private func exportMenu(_ viewModel: EditorViewModel) -> some View {
        Menu {
            exportMenuItems(viewModel)
        } label: {
            Label("Export", systemImage: "square.and.arrow.up")
        }
        .accessibilityIdentifier("ExportMenu")
    }

    /// Viewport + floating chrome + toolbar; the presentation modifiers
    /// (importers, exporters, sheets, alerts) attach in `editorContent`.
    /// Split keeps each expression type-checkable in reasonable time.
    private func viewportChrome(_ viewModel: EditorViewModel) -> some View {
        // On a phone the palette covers a sixth of the width: Zoom to Fit
        // frames, and the view centres, in the strip it leaves visible.
        // Built in stages: as one modifier chain this view was too large
        // for older Swift compilers to type-check in reasonable time.
        let base = ViewportView(viewModel: viewModel,
                     paletteFrame: horizontalSizeClass == .compact ? paletteFrame : nil,
                     paletteOnRight: settings.paletteOnRight)
            .ignoresSafeArea()
            .overlay {
                marqueeOverlay(viewModel)
            }
            .overlay {
                // Constraint glyphs: tap to select, Delete removes (plan §C3).
                // Below the dimension overlay so that when an auto-constraint
                // glyph and a dimension label share an anchor (e.g. a horizontal
                // line's "H" glyph over its length label), tapping opens the
                // dimension editor — the primary interaction — rather than
                // selecting the glyph (which is also deletable via the Items
                // panel).
                if !viewModel.isPickingSymmetryAxis {
                    SketchConstraintOverlay(viewModel: viewModel)
                }
            }
            .overlay {
                // Informational point markers belong below numeric editors:
                // otherwise endpoint circles paint over opaque keypad keys.
                SketchPointStateOverlay(viewModel: viewModel)
                // The picked spline fit point's sharp / smooth badge.
                SplinePointBadgeOverlay(viewModel: viewModel)
            }
            .overlay {
                // Pending measurements remain below opaque numeric editors.
                SketchLiveDimensionOverlay(viewModel: viewModel)
            }
            .overlay {
                // Sketch dimension annotations + inline editors (plan §C2).
                if !viewModel.isPickingSymmetryAxis {
                    SketchDimensionOverlay(viewModel: viewModel)
                }
            }
            .overlay {
                if !viewModel.isPickingSymmetryAxis {
                    SketchRadialHandleOverlay(viewModel: viewModel)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .ignoresSafeArea()
                }
                if !viewModel.isPickingSymmetryAxis {
                    SketchRectangleEdgeHandleOverlay(viewModel: viewModel)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .ignoresSafeArea()
                }
            }
            .overlay {
                // Non-interactive projected overlays, grouped in one ZStack to
                // keep the modifier chain type-checkable: cube face names
                // (§7.2), the flat extrude-style move/rotate gizmo (replaces
                // the Metal mesh; drags stay 3D-hit-tested), and the named-snap
                // chip while drawing.
                ZStack {
                    OrientationCubeLabels(viewModel: viewModel)
                    OrientationCubeSpinArrows(viewModel: viewModel)
                    MoveGizmoOverlay(viewModel: viewModel)
                    SnapChipOverlay(viewModel: viewModel)
                }
            }
            .overlay {
                // On-arrow value pills: extrude / diameter (§4.1), and
                // the move gizmo's twin — live drag distance, plus the typed
                // exact-distance field when an arrow is tapped (§5.1). One
                // ZStack, so the modifier chain stays type-checkable.
                ZStack {
                    ExtrudeGizmoOverlay(viewModel: viewModel)
                    SketchOffsetHandleOverlay(viewModel: viewModel)
                    MoveDistanceOverlay(viewModel: viewModel)
                    PinnedMeasurementsOverlay(viewModel: viewModel)
                    TutorialOverlay(viewModel: viewModel)
                    RotationOrbitOverlay(viewModel: viewModel)
                }
            }
            .overlay {
                // Hardware-keyboard hotkeys (spec §8.4). Zero-sized; see
                // CommandShortcutsView for why the shortcuts ride on buttons.
                CommandShortcutsView(viewModel: viewModel)
            }
            .overlay(alignment: settings.paletteOnRight ? .leading : .trailing) {
                if viewModel.mode.isSketching, !viewModel.isPickingSymmetryAxis {
                    let railTop = ConstraintRailLayout.topInset(onTrailingSide: !settings.paletteOnRight)
                    SketchConstraintRail(viewModel: viewModel,
                                         availableHeight: max(viewportHeight - railTop - aboveCornerCluster, 0))
                        // Inset past an open side panel (Items / Assistant on the
                        // right, History on the left), like the palette and corner
                        // clusters: at a bare 14pt the rail sat under the Items panel.
                        .padding(settings.paletteOnRight ? .leading : .trailing,
                                 settings.paletteOnRight ? leftInset(viewModel) : rightInset(viewModel))
                        // Below the view cube when on its (trailing) side.
                        .padding(.top, railTop)
                        // Clear of the corner cluster on its side.
                        .padding(.bottom, aboveCornerCluster)
                }
            }
            .overlay(alignment: .bottom) {
                // Visualization shows the model alone (spec §14).
                if !viewModel.visualizeActive {
                VStack(spacing: 10) {
                    // Selection info strip sits above the numeric bar when
                    // both are visible (spec §16.3).
                    SelectionInfoBar(viewModel: viewModel)
                    // Chamfer/Fillet pick replaces the numeric bar with the
                    // blend bar (both bottom-anchored; never stacked).
                    if case .pickingBlendEdges(let kind) = viewModel.mode {
                        blendBar(kind, viewModel)
                    } else if case .pickingShellFaces = viewModel.mode {
                        shellBar(viewModel)
                    } else if case .pickingDeleteFaces = viewModel.mode {
                        deleteFaceBar(viewModel)
                    } else if case .pickingReplaceFace = viewModel.mode {
                        replaceFaceBar(viewModel)
                    } else if case .pickingAxisReferences = viewModel.mode {
                        axisBar(viewModel)
                    } else if case .pickingPlaneReferences = viewModel.mode {
                        planeBar(viewModel)
                    } else if viewModel.mode.sketchTool == .offset {
                        sketchOffsetBar(viewModel)
                    } else {
                        NumericInputBar(viewModel: viewModel)
                    }
                }
                // The visible bars' own frame, for the corner lift.
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                    bottomBarFrame = $0
                }
                .onDisappear { bottomBarFrame = nil }
                // Centred between open side panels: a long selection strip
                // (two lines → Total Length, Angle, Distance…) ran under the
                // Items panel on an 11" screen.
                .padding(.leading, max(20, leftInset(viewModel)))
                .padding(.trailing, max(20, rightInset(viewModel)))
                .padding(.bottom, bottomBarPadding)
                }
            }
            .onChange(of: viewModel.itemsRevealRequest) { _, _ in
                withAnimation(Self.panelAnimation) { showItemsPanel = true }
            }
        return chromeToolbarStage(chromeTopStage(chromeBottomStage(
            chromeSideStage(base, viewModel), viewModel), viewModel), viewModel)
            .overlay(alignment: .topTrailing) {
                // View & Appearance drops down from under its toolbar button
                // (a custom panel, not a toolbar `.popover`: iOS 26 morphs a
                // bar popover out of the button's glass group, hiding the
                // bar's buttons and sliding the panel in from mid-screen).
                if showViewPanel {
                    ZStack(alignment: .topTrailing) {
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture { setViewPanel(false) }
                        viewPanel(viewModel)
                            .background(.regularMaterial)
                            .clipShape(RoundedRectangle(cornerRadius: 22))
                            .overlay(RoundedRectangle(cornerRadius: 22).stroke(.quaternary, lineWidth: 0.5))
                            .shadow(color: .black.opacity(0.18), radius: 18, y: 6)
                            .padding(.top, 8)
                            .padding(.bottom, 16)
                            .padding(.trailing, 12)
                            .transition(.scale(scale: 0.94, anchor: .topTrailing)
                                .combined(with: .offset(y: -10))
                                .combined(with: .opacity))
                    }
                }
            }
            .overlay {
                // Command Search (spec §8.4). An overlay rather than a sheet:
                // it must be openable from anywhere, and two sheets cannot be
                // up at once. Outermost, so the side panels never cover it.
                if viewModel.commandSearchActive {
                    CommandSearchView(viewModel: viewModel)
                }
            }
    }

    /// Side panels and the deviation key over the viewport.
    private func chromeSideStage(_ content: some View, _ viewModel: EditorViewModel) -> some View {
        content
            // The panels' width clamp.
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewportWidth = $0 }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewportHeight = $0 }
            // The home-indicator strip the corner chrome reaches into.
            .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { bottomSafeInset = $0 }
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { safeAreaBottomY = $0 }
            .overlay(alignment: .topTrailing) {
                // The deviation preview's key, where the Items panel sits
                // (the viewport's top edge survives a 16:9 crop of a recording).
                if viewModel.deviationPreview != nil || viewModel.deviationPreviewComputing,
                   !viewModel.deviationPanelHidden, !viewModel.visualizeActive {
                    DeviationLegendView(viewModel: viewModel)
                        .padding(.trailing, 14)
                        .padding(.top, 8)
                }
            }
            .overlay(alignment: .topTrailing) {
                // Visualization panel (spec §14) in place of the Items panel.
                if viewModel.visualizeActive {
                    if !viewModel.visualizePanelHidden {
                        // Full height down to the bottom bars, like Items; drag
                        // the left edge up to half as wide again.
                        ResizableSidePanel(edge: .trailing, width: $visualizationPanelWidth,
                                           availableWidth: viewportWidth,
                                           widthRange: VisualizationPanelView.widthRange) {
                            VisualizationPanelView(viewModel: viewModel, onCapture: { showScreenshotOptions = true },
                                                   onAddDecal: { fromPhotos in
                                if fromPhotos {
                                    photoPickerForDecal = true
                                    showPhotoPicker = true
                                } else {
                                    importRequest = .decal
                                    showImporter = true
                                }
                            })
                        }
                        .padding(.trailing, 14)
                        .padding(.top, 8)
                        .padding(.bottom, rightClusterRestingBottom)
                    }
                } else if showAssistantPanel {
                    // No inset for the bottom bars: on an iPhone in landscape
                    // that would leave the panel about 100 pt of height. Like
                    // the Items panel it may reach down beside them.
                    AssistantPanelView(session: assistant) { withAnimation(Self.panelAnimation) { showAssistantPanel = false } }
                        .padding(.trailing, 14)
                        .padding(.top, 8)
                        .padding(.bottom, 8)
                } else if showItemsPanel {
                    // Full height down to the bottom bars; drag the left edge.
                    ResizableSidePanel(edge: .trailing, width: $itemsPanelWidth,
                                       availableWidth: viewportWidth) {
                        ItemsPanelView(viewModel: viewModel)
                    }
                    .padding(.trailing, 14)
                    .padding(.top, 8)
                    .padding(.bottom, rightClusterRestingBottom)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .overlay(alignment: .topLeading) {
                // Feature history / timeline panel (Phase D, Task C3). Anchored
                // leading so it clears the Items panel at .topTrailing.
                if viewModel.showHistoryPanel {
                    // Full height down to the bottom bars; drag the right edge.
                    ResizableSidePanel(edge: .leading, width: $historyPanelWidth,
                                       availableWidth: viewportWidth) {
                        HistoryPanelView(viewModel: viewModel)
                    }
                    .padding(.leading, 14)
                    .padding(.top, 8)
                    .padding(.bottom, leftClusterBottom)
                    .transition(.move(edge: .leading).combined(with: .opacity))
                }
            }
            // Keep palette flyouts above the panels they temporarily overlap.
            .overlay(alignment: settings.paletteOnRight ? .trailing : .leading) {
                // Visualization is a space of its own: no modelling tools.
                if !viewModel.visualizeActive {
                ToolPaletteView(viewModel: viewModel,
                                availableHeight: max(viewportHeight - Self.paletteTopMargin
                                                     - aboveCornerCluster - Self.paletteBottomMargin, 0))
                    // The column itself (flyouts are overlays, outside it).
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                        paletteFrame = $0
                    }
                    // Interface side (spec §17): palette flips to the right
                    // for left-handed sketching.
                    .padding(settings.paletteOnRight ? .trailing : .leading,
                             settings.paletteOnRight ? rightInset(viewModel) : leftInset(viewModel))
                    // Keep the (scrollable) palette clear of the top bar and
                    // the bottom info/input bars, which span the full width:
                    // without the inset the last tools (Measure) can sit under
                    // the numeric bar and become untappable in portrait.
                    // A tall rail (the Modify submenu in landscape) keeps a
                    // clear margin above and below instead of running edge
                    // to edge.
                    .padding(.top, Self.paletteTopMargin)
                    // ...and clear of the corner cluster on its side.
                    .padding(.bottom, aboveCornerCluster + Self.paletteBottomMargin)
                }
            }
            .overlay(alignment: .bottomLeading) {
                leftCornerCluster(viewModel)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                        leftClusterFrame = $0
                    }
                    .padding(.leading, leftInset(viewModel))
                    .padding(.bottom, leftClusterBottom)
            }
            .overlay(alignment: .bottomTrailing) {
                // Visualization keeps its own panel there: no Items, no grid.
                if !viewModel.visualizeActive {
                    rightCornerCluster(viewModel)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                            rightClusterFrame = $0
                        }
                        .padding(.trailing, rightInset(viewModel))
                        .padding(.bottom, rightClusterBottom(viewModel))
                }
            }
            .overlay(alignment: .bottomLeading) {
                // Variables panel (Phase D, Task B3). Anchored bottom-leading so
                // it clears the History panel (.topLeading) and Items
                // (.topTrailing); the tool palette is inset above it.
                if viewModel.showVariablesPanel {
                    VariablesPanelView(viewModel: viewModel)
                        .padding(.leading, 14)
                        // Above the History / Undo cluster.
                        .padding(.bottom, aboveCornerCluster)
                }
            }
    }

    /// Bottom-left corner: History and Variables over the Undo | Redo
    /// capsule. Variables sits here because its panel opens just above.
    private func leftCornerCluster(_ viewModel: EditorViewModel) -> some View {
        let canUndo = viewModel.session.undoStack.canUndo || viewModel.hasPendingRectangle
        let canRedo = viewModel.session.undoStack.canRedo
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                Button {
                    withAnimation(Self.panelAnimation) { viewModel.showHistoryPanel.toggle() }
                } label: {
                    Image(systemName: "clock.arrow.circlepath")
                        .frame(width: 44, height: 44)
                        .chromeChip(selected: viewModel.showHistoryPanel)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("History")
                .accessibilityAddTraits(viewModel.showHistoryPanel ? .isSelected : [])
                .accessibilityIdentifier("HistoryButton")

                Button {
                    viewModel.showVariablesPanel.toggle()
                } label: {
                    Image(systemName: "function")
                        .frame(width: 44, height: 44)
                        .chromeChip(selected: viewModel.showVariablesPanel)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L("Variables"))
                .accessibilityAddTraits(viewModel.showVariablesPanel ? .isSelected : [])
                .accessibilityIdentifier("VariablesButton")
            }

            HStack(spacing: 14) {
                HStack(spacing: 0) {
                    Button {
                        viewModel.undo()
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                            .foregroundStyle(canUndo ? Color.primary : Color(uiColor: .tertiaryLabel))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canUndo)
                    .accessibilityLabel("Undo")
                    // Distinct from the software keyboard's own "Undo": with
                    // only a label to match on, `app.buttons["Undo"]` found two
                    // elements and every single-element query threw.
                    .accessibilityIdentifier("UndoButton")

                    Divider().frame(height: 22)

                    Button {
                        viewModel.redo()
                    } label: {
                        Image(systemName: "arrow.uturn.forward")
                            .foregroundStyle(canRedo ? Color.primary : Color(uiColor: .tertiaryLabel))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canRedo)
                    .accessibilityLabel("Redo")
                    .accessibilityIdentifier("RedoButton")
                }
                .chromeChip()

                // Delete, in both modes (body mode moved it off the tool rail).
                let canDelete = viewModel.mode.isSketching
                    ? (!viewModel.selectedSketchEntityIDs.isEmpty || viewModel.hasSketchGlyphSelection)
                    : (!viewModel.selection.isEmpty || viewModel.selectedImage != nil
                       || !viewModel.selectedSketchEntityIDs.isEmpty)
                Button {
                    viewModel.deleteSelection()
                } label: {
                    SketchToolIcon(kind: .delete, selected: false,
                                   color: canDelete ? Color.primary : Color(uiColor: .tertiaryLabel))
                        .frame(width: 26, height: 26)
                        .frame(width: 44, height: 44)
                        .chromeChip()
                }
                .buttonStyle(.plain)
                .disabled(!canDelete)
                .accessibilityLabel("Delete")
                .accessibilityIdentifier("DeleteButton")

                if viewModel.mode.isSketching {
                    // Trim lives here, beside Delete, rather than on the rail.
                    let trimArmed: Bool = {
                        if case .sketching(_, .trim) = viewModel.mode { return true }
                        return false
                    }()
                    Button {
                        if trimArmed { viewModel.deselectSketchTool() } else { viewModel.startSketch(tool: .trim) }
                    } label: {
                        Image(systemName: "scissors")
                            .font(.system(size: 17, weight: .regular))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                            .chromeChip(selected: trimArmed)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Trim")
                    .accessibilityAddTraits(trimArmed ? .isSelected : [])
                    .accessibilityIdentifier("TrimButton")
                }
            }
        }
    }

    /// Bottom-right corner: Items over the grid size (tool drags snap to it).
    private func rightCornerCluster(_ viewModel: EditorViewModel) -> some View {
        VStack(alignment: .trailing, spacing: 8) {
            Button {
                withAnimation(Self.panelAnimation) { showItemsPanel.toggle() }
            } label: {
                Image(systemName: "list.bullet.indent")
                    .frame(width: 44, height: 44)
                    .chromeChip(selected: showItemsPanel)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Items")
            .accessibilityAddTraits(showItemsPanel ? .isSelected : [])
            .accessibilityIdentifier("ItemsButton")

            GridSizeButton(viewModel: viewModel)
        }
    }

    /// Bottom-trailing badges and controls over the viewport.
    private func chromeBottomStage(_ content: some View, _ viewModel: EditorViewModel) -> some View {
        content
            .overlay(alignment: .bottomTrailing) {
                // Copy badge (spec §5.1): next gizmo drag moves a duplicate.
                if viewModel.gizmoOrigin != nil || viewModel.isRotatingModelSketches {
                  HStack(spacing: 10) {
                    if viewModel.gizmoOrigin != nil {
                    // "Move the gizmo" mode (tap the pivot): say what a touch
                    // does now, and how to leave (iPad, 2026-09-14).
                    if viewModel.gizmoRepositionArmed {
                        Text("Tap or drag where the gizmo should sit")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.orange, in: Capsule())
                            .accessibilityIdentifier("GizmoRepositionHint")
                    }
                    // Recenter: back to the selection's centre once the gizmo
                    // has been dropped elsewhere (Jason, iPad, 2026-09-14).
                    if viewModel.gizmoRepositionArmed, viewModel.gizmoPivotIsOffset {
                        Button {
                            viewModel.recenterGizmoPivot()
                        } label: {
                            Label("Recenter", systemImage: "arrow.counterclockwise")
                                .font(.subheadline.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .tint(Color.secondary)
                        .background(.regularMaterial, in: Capsule())
                        .accessibilityIdentifier("RecenterBadge")
                    }
                    // Reposition badge: the same mode a tap on the pivot
                    // enters, from a button that is easy to hit (the pivot
                    // dot was still too small a target — Jason, iPad,
                    // 2026-09-14). Reads "Done" while the mode is on.
                    Button {
                        viewModel.toggleGizmoReposition()
                    } label: {
                        Label(viewModel.gizmoRepositionArmed ? "Done" : "Reposition",
                              systemImage: viewModel.gizmoRepositionArmed ? "checkmark" : "scope")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .tint(viewModel.gizmoRepositionArmed ? Color.orange : Color.secondary)
                    .background(.regularMaterial, in: Capsule())
                    .accessibilityIdentifier("RepositionBadge")
                    // Orient badge (Auto-Orient, spec §5.1): line the
                    // gizmo up with the selection's own axes. Offered only
                    // when that differs from the world's.
                    if viewModel.gizmoCanAutoOrient || viewModel.gizmoAutoOrient {
                        Button {
                            viewModel.toggleGizmoAutoOrient()
                        } label: {
                            Label("Orient", systemImage: "move.3d")
                                .font(.subheadline.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .tint(viewModel.gizmoAutoOrient ? Color.blue : Color.secondary)
                        .background(.regularMaterial, in: Capsule())
                        .accessibilityIdentifier("OrientBadge")
                        .accessibilityValue(viewModel.gizmoAutoOrient ? "on" : "off")
                    }
                    }
                    Button {
                        viewModel.copyOnDrag.toggle()
                    } label: {
                        Label("Copy", systemImage: "plus.square.on.square")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .tint(viewModel.copyOnDrag ? Color.blue : Color.secondary)
                    .background(.regularMaterial, in: Capsule())
                    .accessibilityIdentifier("CopyBadge")
                  }
                    // Beside an open Items/Assistant panel, not on top of it.
                    .padding(.trailing, rightInset(viewModel) + 2)
                    .padding(.bottom, bottomBarInset)
                } else if viewModel.sectionState != nil {
                    // Section badges (spec §16.1): Flip switches the visible
                    // side; Off restores the full model.
                    HStack(spacing: 8) {
                        Button {
                            viewModel.flipSection()
                        } label: {
                            Label("Flip", systemImage: "arrow.left.arrow.right")
                                .font(.subheadline.weight(.semibold))
                        }
                        .accessibilityIdentifier("SectionFlip")
                        Button {
                            viewModel.toggle2DSectionView()
                        } label: {
                            Label("2D", systemImage: "square.split.diagonal")
                                .font(.subheadline.weight(.semibold))
                        }
                        .tint(viewModel.sectionState?.isTwoD == true ? Color.blue : Color.secondary)
                        .accessibilityIdentifier("Section2D")
                        .accessibilityValue(viewModel.sectionState?.isTwoD == true ? "on" : "off")
                        Button {
                            viewModel.toggleSectionOnly()
                        } label: {
                            Label("Section Only", systemImage: "square.dashed")
                                .font(.subheadline.weight(.semibold))
                        }
                        .tint(viewModel.sectionState?.sectionOnly == true ? Color.blue : Color.secondary)
                        .accessibilityIdentifier("SectionOnly")
                        .accessibilityValue(viewModel.sectionState?.sectionOnly == true ? "on" : "off")
                        Button {
                            viewModel.editSectionView()
                        } label: {
                            Label("Edit", systemImage: "pencil")
                                .font(.subheadline.weight(.semibold))
                        }
                        .accessibilityIdentifier("SectionEdit")
                        Button {
                            viewModel.endSection()
                        } label: {
                            Label("Section Off", systemImage: "xmark")
                                .font(.subheadline.weight(.semibold))
                        }
                        .accessibilityIdentifier("SectionOff")
                    }
                    .buttonStyle(.bordered)
                    .tint(Color.secondary)
                    .background(.regularMaterial, in: Capsule())
                    // Beside an open Items/Assistant panel, not on top of it.
                    .padding(.trailing, rightInset(viewModel) + 2)
                    .padding(.bottom, bottomBarInset)
                }
            }
    }

    /// Status pills and notices along the top of the viewport.
    private func chromeTopStage(_ content: some View, _ viewModel: EditorViewModel) -> some View {
        content
            .overlay(alignment: .top) {
                if let tool = viewModel.pendingCreateTool {
                    // Modify group armed (pick the operation, then the region).
                    statusPill(
                        icon: "cube",
                        text: L("Tap a sketch region to \(LKey(tool.rawValue.capitalized))")
                    ) {
                        Button("Cancel") { viewModel.cancelCreate() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .keyboardShortcut(.cancelAction)
                            .accessibilityIdentifier("CreateToolCancel")
                    }
                } else if viewModel.mode.isSketching, let symbol = viewModel.pendingSymbol {
                    // Insert Symbol armed (plan §B16): each tap stamps an
                    // instance; Done (or Esc) exits placement.
                    statusPill(
                        icon: "rectangle.stack",
                        text: L("Tap to place \"\(symbol.name)\"")
                    ) {
                        Button("Done") {
                            viewModel.cancelInsertSymbol()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("InsertSymbolDone")
                    }
                } else if viewModel.mode.isSketching {
                    if sketchHintInTopBar {
                        normalToSketchButton(viewModel).padding(.top, 8)
                    } else {
                        sketchHint(viewModel)
                    }
                } else if case .pickingSketchPlane = viewModel.mode {
                    statusPill(
                        icon: "square.3.layers.3d",
                        text: L("Choose a sketch plane")
                    ) {
                        Button("Cancel") {
                            viewModel.cancelPlanePicking()
                        }
                        .controlSize(.small)
                        .keyboardShortcut(.cancelAction)
                    }
                } else if let prompt = viewModel.planePickPrompt {
                    // Section View and Mirror both wait for a plane here.
                    statusPill(icon: prompt.icon, text: prompt.text) {
                        Button("Cancel") {
                            viewModel.cancelPlanePickPrompt()
                        }
                        .controlSize(.small)
                        .keyboardShortcut(.cancelAction)
                    }
                } else if case .pickingImagePlane = viewModel.mode {
                    statusPill(
                        icon: "photo",
                        text: L("Tap a plane for the image")
                    ) {
                        Button("Cancel") {
                            viewModel.cancelImagePlanePick()
                        }
                        .controlSize(.small)
                        .keyboardShortcut(.cancelAction)
                    }
                } else if case .pickingBooleanTool(let kind, _) = viewModel.mode {
                    statusPill(
                        icon: "square.on.square",
                        text: L("Tap the second body to \(LKey(kind.rawValue))")
                    ) {
                        Button("Cancel") {
                            viewModel.cancelBooleanPicking()
                        }
                        .controlSize(.small)
                        .keyboardShortcut(.cancelAction)
                    }
                } else if case .pickingFeatureBody = viewModel.mode {
                    statusPill(
                        icon: "cube",
                        text: viewModel.featureBodyPickPrompt ?? L("Tap the body")
                    ) {
                        Button("Cancel") {
                            viewModel.cancelFeatureBodyPick()
                        }
                        .controlSize(.small)
                        .keyboardShortcut(.cancelAction)
                    }
                } else if case .pickingFeatureFace = viewModel.mode {
                    statusPill(
                        icon: "square.on.square.dashed",
                        text: viewModel.featureFacePickPrompt ?? L("Tap the face")
                    ) {
                        Button("Cancel") {
                            viewModel.cancelFeatureFacePick()
                        }
                        .controlSize(.small)
                        .keyboardShortcut(.cancelAction)
                    }
                } else if case .pickingFeatureProfile = viewModel.mode {
                    statusPill(
                        icon: "pencil.and.outline",
                        text: viewModel.featureProfilePickPrompt ?? L("Tap the profile")
                    ) {
                        Button("Cancel") {
                            viewModel.cancelFeatureProfilePick()
                        }
                        .controlSize(.small)
                        .keyboardShortcut(.cancelAction)
                    }
                } else if viewModel.toolOutline == nil, case .pickingRevolveAxis = viewModel.mode {
                    statusPill(
                        icon: "arrow.triangle.2.circlepath",
                        text: L("Tap a sketch line to set the revolve axis")
                    ) {
                        Button("Cancel") {
                            viewModel.cancelRevolveAxisPick()
                        }
                        .controlSize(.small)
                        .keyboardShortcut(.cancelAction)
                    }
                } else if viewModel.toolOutline == nil, case .pickingSweepPath = viewModel.mode {
                    // Pill mirrors the sweep bar's segment count (plan §B1).
                    let count = viewModel.toolOutline?.sweepPathCount ?? 0
                    statusPill(
                        icon: "point.topleft.down.to.point.bottomright.curvepath",
                        text: count == 0
                            ? L("Tap sketch lines to build the sweep path")
                            : LCount(count, one: "Sweep path: \(count) segment chained", other: "Sweep path: \(count) segments chained")
                    ) {
                        Button("Cancel") {
                            viewModel.cancelSweepPathPick()
                        }
                        .controlSize(.small)
                        .keyboardShortcut(.cancelAction)
                    }
                } else if viewModel.toolOutline == nil, case .pickingLoftProfiles = viewModel.mode {
                    // Pill mirrors the loft bar's section count (plan §B2).
                    let count = viewModel.toolOutline?.loftProfileCount ?? 0
                    statusPill(
                        icon: "square.stack.3d.up",
                        text: count < 2
                            ? L("Tap profile fills to add loft sections")
                            : L("Loft: \(count) sections in tap order")
                    ) {
                        Button("Cancel") {
                            viewModel.cancelLoftProfilePick()
                        }
                        .controlSize(.small)
                        .keyboardShortcut(.cancelAction)
                    }
                } else if case .pickingImprintSketch = viewModel.mode {
                    statusPill(
                        icon: "square.dashed.inset.filled",
                        text: L("Tap a sketch on the body to imprint its edges")
                    ) {
                        Button("Cancel") {
                            viewModel.cancelImprint()
                        }
                        .controlSize(.small)
                        .keyboardShortcut(.cancelAction)
                    }
                } else if case .pickingSplitCutter = viewModel.mode {
                    statusPill(
                        icon: "square.split.1x2",
                        text: L("Tap a plane or profile to split")
                    ) {
                        Button("Cancel") {
                            viewModel.cancelSplitCutterPick()
                        }
                        .controlSize(.small)
                        .keyboardShortcut(.cancelAction)
                    }
                } else if case .patterning = viewModel.mode {
                    statusPill(
                        icon: "square.grid.3x3",
                        text: L("Set pattern options below, then Apply")
                    ) {
                        Button("Cancel") {
                            viewModel.cancelPattern()
                        }
                        .controlSize(.small)
                        .keyboardShortcut(.cancelAction)
                    }
                } else if case .rotatingAroundAxis = viewModel.mode {
                    statusPill(
                        icon: "arrow.clockwise",
                        text: viewModel.rotateAxisState?.hasAxis == true
                            ? L("Drag to rotate, or type an angle")
                            : L("Tap a sketch line, or pick a world axis")
                    ) {
                        if viewModel.rotateAxisState?.hasAxis != true {
                            Button("X") { viewModel.setRotateWorldAxis(.x) }
                                .controlSize(.small)
                                .accessibilityIdentifier("RotateAxisX")
                            Button("Y") { viewModel.setRotateWorldAxis(.y) }
                                .controlSize(.small)
                                .accessibilityIdentifier("RotateAxisY")
                            Button("Z") { viewModel.setRotateWorldAxis(.z) }
                                .controlSize(.small)
                                .accessibilityIdentifier("RotateAxisZ")
                        }
                        Button("Cancel") {
                            viewModel.cancelRotateAxis()
                        }
                        .controlSize(.small)
                        .keyboardShortcut(.cancelAction)
                    }
                } else if case .translating = viewModel.mode {
                    statusPill(
                        icon: "arrow.right.to.line",
                        text: viewModel.transformPickPoints.isEmpty
                            ? L("Tap the source point")
                            : L("Tap the destination point")
                    ) {
                        Button("Cancel") {
                            viewModel.cancelTranslate()
                        }
                        .controlSize(.small)
                        .keyboardShortcut(.cancelAction)
                    }
                } else if case .aligning = viewModel.mode {
                    statusPill(
                        icon: "point.3.connected.trianglepath.dotted",
                        text: viewModel.transformPickPoints.isEmpty
                            ? L("Tap a point on the body to move")
                            : L("Tap the destination point")
                    ) {
                        Button("Cancel") {
                            viewModel.cancelAlign()
                        }
                        .controlSize(.small)
                        .keyboardShortcut(.cancelAction)
                    }
                } else if case .faceSelected = viewModel.mode, viewModel.toolOutline == nil {
                    // (With a tool armed the top tool pill takes over.)
                    statusPill(
                        icon: viewModel.notice != nil
                            ? "exclamationmark.circle.fill"
                            : "square.3.layers.3d.top.filled",
                        // A refusal (e.g. Move on a curved face) takes over the
                        // pill so the reason lands where the user is looking.
                        text: viewModel.notice ?? (viewModel.faceMoveActive
                            ? L("Move face — drag to shear the solid")
                            : viewModel.faceScaleActive
                                ? L("Scale face — drag to taper the solid")
                                : viewModel.faceRotateActive
                                    ? L("Rotate face — drag a ring to tilt the solid")
                                    : viewModel.toolOutline?.offsetFace == true
                                        ? L("Offset Face — drag the arrow to move the face")
                                    : viewModel.toolOutline?.curvedRegion == true
                                        ? L("Curved face — no push/pull or transform")
                                        : L("Face selected — drag it to push or pull"))
                    ) {
                        Button("Done") {
                            viewModel.commitTool()
                        }
                        .controlSize(.small)
                    }
                }
            }
            // Transient explanation (e.g. a tool refusing a curved face). Its OWN
            // overlay, pushed below the status pill — sharing the pill's overlay
            // would stack the two at the same .top alignment, hiding this one.
            .overlay(alignment: .top) {
                if let notice = viewModel.notice {
                    Label(notice, systemImage: "exclamationmark.circle.fill")
                        .font(.subheadline)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(.regularMaterial, in: Capsule())
                        .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
                        .padding(.top, 68)
                        .transition(.opacity)
                        .accessibilityIdentifier("EditorNotice")
                }
            }
            .animation(.easeInOut(duration: 0.2), value: viewModel.notice)
    }

    /// Full-screen overlays, the toolbar and the sheets.
    private func chromeToolbarStage(_ content: some View, _ viewModel: EditorViewModel) -> some View {
        content
            .overlay {
                // Measure's panel stays up for the whole mode (spec §16.3).
                if case .measuring = viewModel.mode {
                    MeasurePanel(viewModel: viewModel,
                                 compact: horizontalSizeClass == .compact,
                                 bottomInset: bottomBarInset)
                }
            }
            .overlay {
                if viewModel.isComputingBoolean || viewModel.isComputingFaceCommit {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("Computing…")
                            .font(.subheadline)
                        Button("Cancel") {
                            if viewModel.isComputingFaceCommit {
                                viewModel.cancelFaceCommit()
                            } else {
                                viewModel.cancelBooleanComputation()
                            }
                        }
                        .controlSize(.small)
                    }
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                    .shadow(color: .black.opacity(0.2), radius: 12, y: 4)
                }
            }
            .navigationBarBackButtonHidden(true)
            .toolbar {
                // Home (back to the gallery) with the design's name beside
                // it; tapping the name renames the design.
                ToolbarItem(placement: .topBarLeading) {
                    HStack(spacing: 12) {
                        Button {
                            dismiss()
                        } label: {
                            Image(systemName: "house")
                                // Matches the inset after the title, so the
                                // capsule's two ends look balanced.
                                .padding(.leading, 8)
                        }
                        .accessibilityLabel("Home")
                        .accessibilityIdentifier("HomeButton")
                        Capsule()
                            .fill(Color.primary.opacity(0.2))
                            .frame(width: 1.5, height: 20)
                            .accessibilityHidden(true)
                        Button {
                            renameDesignDraft = project.name
                            showRenameDesign = true
                        } label: {
                            Text(project.name)
                                .font(.headline)
                                .lineLimit(1)
                                .frame(maxWidth: 260, alignment: .leading)
                        }
                        .accessibilityHint("Renames the design")
                        .accessibilityIdentifier("DesignTitleButton")
                    }
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                        toolbarLeadingFrame = $0
                    }
                    // The trailing icons are plain bar buttons SwiftUI can't
                    // measure: read how far they reach in from the bar's
                    // right edge through UIKit, from this hosted view.
                    .background(NavigationBarTrailingProbe { toolbarTrailingReach = $0 })
                }
                // The name sits beside Home instead of centred.
                ToolbarItem(placement: .principal) { Color.clear.frame(width: 1, height: 1) }
                ToolbarItemGroup(placement: .primaryAction) {
                    // View & Appearance (spec §7.3, §16): one panel with
                    // a View tab (camera, isolate, section) and an
                    // Appearance tab (display, grid, formats, analysis).
                    Button {
                        setViewPanel(!showViewPanel)
                    } label: {
                        ToolbarLabel(L("View & Appearance"), systemImage: "cube.transparent")
                    }
                    .accessibilityIdentifier("ViewsMenu")

                    // The built-in assistant (#119), on the person's own API key.
                    Button {
                        withAnimation(Self.panelAnimation) { showAssistantPanel.toggle() }
                    } label: {
                        ToolbarLabel(L("Assistant"), systemImage: "sparkles")
                    }
                    .accessibilityIdentifier("AssistantButton")

                    // Tools ▸ Visualize (spec §14).
                    Button {
                        if viewModel.visualizeActive { viewModel.exitVisualize() } else { viewModel.enterVisualize() }
                    } label: {
                        ToolbarLabel(L("Visualize"), systemImage: viewModel.visualizeActive ? "paintpalette.fill" : "paintpalette")
                    }
                    .accessibilityIdentifier("VisualizeButton")

                    // Command Search (spec §8.4). A toolbar button, not just
                    // the X / ⌘F chords: without one the launcher would be
                    // unreachable on a touch-only iPad, which is most of them.
                    Button {
                        viewModel.openCommandSearch()
                    } label: {
                        ToolbarLabel(L("Command Search"), systemImage: "magnifyingglass")
                    }
                    .accessibilityIdentifier("CommandSearchButton")

                    // "…" overflow: Import, Export and Settings in one menu.
                    // Its label keeps a `Text` (via `ToolbarLabel`) so the
                    // bar's own overflow lists it when narrow (gotcha 58).
                    Menu {
                        importMenu(viewModel)
                        exportMenu(viewModel)
                        Divider()
                        Button {
                            showSettings = true
                        } label: {
                            Label("Settings…", systemImage: "gearshape")
                        }
                        .accessibilityIdentifier("SettingsButton")
                    } label: {
                        ToolbarLabel(L("More"), systemImage: "ellipsis.circle")
                    }
                    .accessibilityIdentifier("MoreMenu")
                }
            }
            // The sketch hint hangs from the top edge, in the top bar's row.
            .overlay(alignment: .top) { topBarSketchHint(viewModel) }
            .overlay(alignment: .top) { topBarToolPill(viewModel) }
            .dismissibleSheet(isPresented: Bindable(viewModel).showHelixOptions) {
                HelixOptionsSheet { radius, pitch, turns in
                    viewModel.commitHelixSweep(radius: radius, pitch: pitch, turns: turns)
                }
            }
            .dismissibleSheet(isPresented: $showSettings) {
                SettingsView(settings: AppSettings.shared)
            }
            .alert("Rename Design", isPresented: $showRenameDesign) {
                TextField("Name", text: $renameDesignDraft)
                Button("Cancel", role: .cancel) {}
                Button("Rename") {
                    let trimmed = renameDesignDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        project.name = trimmed
                        project.modifiedAt = Date()
                    }
                }
            }
            .dismissibleSheet(isPresented: $showWebHandoff) {
                WebHandoffSheet(designName: project.name) {
                    viewModel.session.save()   // rows must reflect live edits
                    return ProjectArchive.archive(from: viewModel.session.project).encoded()
                }
            }
    }

    /// Opens or closes the View & Appearance panel.
    private func setViewPanel(_ shown: Bool) {
        withAnimation(.snappy(duration: 0.22)) { showViewPanel = shown }
    }

    /// The View & Appearance panel: a View tab (camera, standard views,
    /// isolate, section) and an Appearance tab (display, grid, number
    /// formats, analysis). Every row and header shares one text size, and
    /// rows are plain text in the primary colour, not tinted links.
    private func viewPanel(_ viewModel: EditorViewModel) -> some View {
        VStack(spacing: 0) {
            Picker("Tab", selection: $viewPanelTab) {
                ForEach(ViewPanelTab.allCases, id: \.self) { tab in
                    Text(tab.title).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding([.horizontal, .top], 16)
            .padding(.bottom, 4)
            .accessibilityIdentifier("ViewPopoverTabs")
            List {
                switch viewPanelTab {
                case .view: viewTab(viewModel)
                case .appearance: appearanceTab(viewModel)
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            // Rows read as plain black text, not blue links.
            .tint(.primary)
            .listSectionSpacing(12)
            .environment(\.defaultMinListRowHeight, 40)
        }
        .font(Self.panelFont)
        .frame(width: 340)
        .frame(maxHeight: 520)   // the List flexes: shorter screens shrink it
    }

    private static let panelFont: Font = .subheadline

    /// A section header in the panel's one text size.
    private func panelHeader(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(Self.panelFont.weight(.semibold))
            .foregroundStyle(.secondary)
            .textCase(nil)
    }

    @ViewBuilder
    private func viewTab(_ viewModel: EditorViewModel) -> some View {
        Section {
            let current = viewModel.currentStandardView
            ForEach(StandardView.allCases) { standard in
                Button {
                    viewModel.applyStandardView(standard)
                } label: {
                    HStack {
                        Text(LocalizedStringKey(standard.rawValue))
                        Spacer()
                        if standard == current {
                            Image(systemName: "checkmark")
                                .fontWeight(.semibold)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .accessibilityAddTraits(standard == current ? .isSelected : [])
            }
            Button("Nearest Ortho View") { viewModel.nearestOrthoView() }
                .accessibilityIdentifier("NearestOrthoView")
        } header: {
            panelHeader("Standard Views")
        }
        Section {
            Button("Zoom to Fit") { viewModel.fitView() }
                .accessibilityIdentifier("FitViewButton")
            Toggle("Orthographic", isOn: Binding(
                get: { viewModel.orthographicEnabled },
                set: { viewModel.setOrthographic($0) }
            ))
            .tint(.green)
            // Field of View (spec §7.3) live in the panel: 0° is orthographic.
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Field of View")
                    Spacer()
                    Text(viewModel.fieldOfViewDegrees < 1
                         ? L("Orthographic")
                         : "\(Int(viewModel.fieldOfViewDegrees.rounded()))°")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("FieldOfViewValue")
                }
                Slider(value: Binding(
                    get: { viewModel.fieldOfViewDegrees },
                    set: { viewModel.setFieldOfView($0) }
                ), in: 0...100, step: 1)
                .tint(.accentColor)
                .accessibilityIdentifier("FieldOfViewSlider")
            }
            .padding(.vertical, 4)
            Menu("Rotate View") {
                ForEach([15.0, 45.0], id: \.self) { step in
                    Button("Rotate Left by \(Int(step))°") { viewModel.rotateView(yaw: -step) }
                    Button("Rotate Right by \(Int(step))°") { viewModel.rotateView(yaw: step) }
                    Button("Rotate Up by \(Int(step))°") { viewModel.rotateView(pitch: step) }
                    Button("Rotate Down by \(Int(step))°") { viewModel.rotateView(pitch: -step) }
                }
            }
            Button("Reset View & Grid") { viewModel.resetViewAndGrid() }
                .accessibilityIdentifier("ResetViewAndGrid")
        } header: {
            panelHeader("Camera")
        }
        Section {
            // Isolate (spec §16.2): hide everything but the selection;
            // exiting restores.
            if viewModel.isIsolateActive {
                Button("Exit Isolate") { viewModel.exitIsolate() }
            } else {
                Button("Isolate") { viewModel.enterIsolate() }
                    .disabled(viewModel.selection.isEmpty)
            }
            // Section View (spec §16.1).
            if viewModel.sectionState != nil {
                Button("Flip Section") { viewModel.flipSection() }
                Button("Edit Section View") {
                    setViewPanel(false)
                    viewModel.editSectionView()
                }
                Toggle("2D Section View", isOn: Binding(
                    get: { viewModel.sectionState?.isTwoD == true },
                    set: { _ in viewModel.toggle2DSectionView() }
                ))
                .tint(.green)
                Toggle("Section Only", isOn: Binding(
                    get: { viewModel.sectionState?.sectionOnly == true },
                    set: { _ in viewModel.toggleSectionOnly() }
                ))
                .tint(.green)
                Button("Section Off") { viewModel.endSection() }
            } else {
                // The plane is picked in the viewport: get out of its way.
                Button("Section") {
                    setViewPanel(false)
                    viewModel.beginSectionPlanePick()
                }
            }
        } header: {
            panelHeader("Isolate & Section")
        }
        // Spec §7.5: under View while a SpaceMouse is connected.
        if SpaceMouseDriver.shared.deviceName != nil {
            Section {
                Button("SpaceMouse Settings…") {
                    setViewPanel(false)
                    showSettings = true
                }
                .accessibilityIdentifier("SpaceMouseSettingsButton")
            } header: {
                panelHeader("Input")
            }
        }
    }

    @ViewBuilder
    private func appearanceTab(_ viewModel: EditorViewModel) -> some View {
        Section {
            // Display modes (spec §16.4).
            Picker("Display", selection: Binding(
                get: { viewModel.displayMode },
                set: { viewModel.displayMode = $0 }
            )) {
                ForEach(DisplayMode.allCases, id: \.self) { mode in
                    Text(mode.displayLabel).tag(mode)
                }
            }
            Picker("Surface Analysis", selection: Binding(
                get: { viewModel.surfaceAnalysis },
                set: { viewModel.surfaceAnalysis = $0 }
            )) {
                ForEach(SurfaceAnalysis.allCases, id: \.self) { analysis in
                    Text(analysis.title).tag(analysis)
                }
            }
            Toggle("Hidden Edges", isOn: Binding(
                get: { viewModel.showHiddenEdges },
                set: { viewModel.showHiddenEdges = $0 }
            ))
            .tint(.green)
            Toggle("Pinned Measurements", isOn: Binding(
                get: { viewModel.showPinnedMeasurements },
                set: { viewModel.showPinnedMeasurements = $0 }
            ))
            .tint(.green)
            // Ground blob shadows (visualization v1, plan §B15).
            Toggle("Ground Shadow", isOn: Binding(
                get: { viewModel.groundShadowEnabled },
                set: { viewModel.groundShadowEnabled = $0 }
            ))
            .tint(.green)
        } header: {
            panelHeader("Display")
        }
        Section {
            Picker("Position", selection: Binding(
                get: { viewModel.gridPosition },
                set: { viewModel.gridPosition = $0 })) {
                ForEach(EditorViewModel.GridPosition.allCases, id: \.self) { position in
                    Text(position.title).tag(position)
                }
            }
            Toggle(viewModel.lockGridSizeTitle, isOn: Binding(
                get: { viewModel.lockedGridSpacing != nil },
                set: { _ in viewModel.toggleLockGridSize() }))
            .tint(.green)
        } header: {
            panelHeader("Grid")
        }
        Section {
            Picker("Foot & Inch", selection: Binding(
                get: { settings.footInchFormat },
                set: { settings.footInchFormat = $0 })) {
                ForEach(FootInchFormat.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .disabled(settings.unit != .feet && settings.unit != .inches)
            Picker("Degrees", selection: Binding(
                get: { settings.degreeFormat },
                set: { settings.degreeFormat = $0 })) {
                ForEach(DegreeFormat.allCases, id: \.self) { Text($0.title).tag($0) }
            }
        } header: {
            panelHeader("Number Format")
        }
        Section {
            // One body measured against another (a part built over a scan).
            Button("Accuracy Report…") {
                setViewPanel(false)
                viewModel.showAccuracyReportSheet = true
            }
            .disabled(viewModel.session.document.bodies.count < 2)
            .accessibilityIdentifier("AccuracyReportButton")
            // The report's colours on the part itself (`DeviationPreview`).
            Button(viewModel.deviationPreview != nil || viewModel.deviationPreviewComputing
                   ? "Hide Deviation Preview" : "Deviation Preview") {
                _ = viewModel.runCommand("view.deviationPreview")
            }
            .disabled(viewModel.session.document.bodies.count < 2)
            .accessibilityIdentifier("DeviationPreviewButton")
        } header: {
            panelHeader("Analysis")
        }
    }

    /// The one Import-menu completion handler; `importRequest` says which
    /// entry opened the picker. Every kind needs the same security-scoped
    /// read, so only the last line differs.
    private func handleImport(
        _ result: Result<URL, Error>, viewModel: EditorViewModel
    ) {
        guard case .success(let url) = result else {
            viewModel.errorMessage = L("Import failed — please try again.")
            return
        }
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            // Keep the image wording the image importer had before these were
            // merged — "file" would be a small step backwards for that entry.
            viewModel.errorMessage = importRequest == .image || importRequest == .decal
                ? L("Couldn't read the selected image.")
                : L("Couldn't read the selected file.")
            return
        }
        let name = url.lastPathComponent
        switch importRequest {
        case .stl, .mesh:
            // Mesh formats go through the units prompt:
            // parse now, build only once the user has picked the unit.
            if let probe = viewModel.probeMesh(data: data, fileName: name) {
                pendingMeshImport = probe
            }
        case .dxf: viewModel.importDXF(data: data, fileName: name)
        case .step: viewModel.importSTEP(data: data, fileName: name)
        case .iges: viewModel.importSTEP(data: data, fileName: name, format: .iges)
        case .freecad: viewModel.importFreeCAD(data: data, fileName: name)
        case .image: viewModel.beginInsertImage(data: data)
        case .decal: beginDecal(data, name: (name as NSString).deletingPathExtension, viewModel: viewModel)
        }
    }

    /// A picked picture as a decal waiting for its tap (spec §14).
    private func beginDecal(_ data: Data, name: String, viewModel: EditorViewModel) {
        guard let prepared = DecalImage.prepare(data) else {
            viewModel.errorMessage = L("Couldn't read the selected image.")
            return
        }
        viewModel.beginDecal(name: name.isEmpty ? L("Decal") : name, image: prepared.image, aspect: prepared.aspect)
    }

    private func editorContent(_ viewModel: EditorViewModel) -> some View {
        // In stages, for older Swift compilers (see `viewportChrome`).
        let base = viewportChrome(viewModel)
            // ONE importer for every Import-menu entry (see `ImportRequest`).
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: importRequest.contentTypes
            ) { result in
                handleImport(result, viewModel: viewModel)
            }
            .dismissibleSheet(item: $pendingMeshImport) { probe in
                MeshUnitPromptSheet(probe: probe) { unit in
                    viewModel.importParts(
                        MeshImportKit.scaled(probe.parts, by: unit.millimetresPerUnit),
                        fileName: probe.fileName)
                }
            }
            .onAppear {
                // DEBUG hook for the UI suite: M3D_DEBUG_IMPORT_MESH=<path>
                // opens the units prompt for that file as if it had been
                // picked — the system file picker can't be driven by XCUITest.
                #if DEBUG
                guard !didHandleDebugImport else { return }
                didHandleDebugImport = true
                // M3D_DEBUG_REPORTABLE_FAILURE=<text> raises that failure
                // alert, so the UI suite can reach "Report This…" without
                // depending on which geometry happens to break the kernel.
                if let failure = ProcessInfo.processInfo.environment["M3D_DEBUG_REPORTABLE_FAILURE"] {
                    viewModel.reportFailure(failure)
                }
                if let path = ProcessInfo.processInfo.environment["M3D_DEBUG_IMPORT_MESH"],
                   let data = try? Data(contentsOf: URL(fileURLWithPath: path)) {
                    pendingMeshImport = viewModel.probeMesh(
                        data: data, fileName: (path as NSString).lastPathComponent)
                }
                #endif
            }
            .photosPicker(
                isPresented: $showPhotoPicker,
                selection: $photoPickerItem,
                matching: .images
            )
            .onChange(of: photoPickerItem) { _, item in
                guard let item else { return }
                photoPickerItem = nil
                let forDecal = photoPickerForDecal
                photoPickerForDecal = false
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self) {
                        if forDecal {
                            beginDecal(data, name: L("Photo"), viewModel: viewModel)
                        } else {
                            viewModel.beginInsertImage(data: data)
                        }
                    } else {
                        viewModel.errorMessage = L("Couldn't read the selected image.")
                    }
                }
            }
            .dismissibleSheet(
                isPresented: $showScreenshotOptions,
                onDismiss: {
                    if let data = pendingScreenshot {
                        pendingScreenshot = nil
                        exportDocument = ExportDocument(
                            data: data, contentType: .png, fileExtension: "png"
                        )
                    }
                }
            ) {
                ScreenshotOptionsSheet(
                    visualizing: viewModel.visualizeActive,
                    transparent: viewModel.visualizeActive
                        && viewModel.visualizationEnvironment.background == .transparent
                ) { width, height, transparent, showGrid in
                    pendingScreenshot = viewModel.captureScreenshot(
                        width: width,
                        height: height,
                        transparentBackground: transparent,
                        showGrid: showGrid
                    )
                }
            }
            .dismissibleSheet(
                item: $meshExportFormat,
                onDismiss: {
                    // Promote whichever payload the sheet staged; the
                    // exporter can only present after the sheet is gone.
                    if let staged = pendingExport {
                        pendingExport = nil
                        exportDocument = staged
                    } else if let staged = pendingExportItems {
                        pendingExportItems = nil
                        exportItems = staged
                    }
                }
            ) { format in
                MeshExportOptionsSheet(
                    formatName: format.rawValue,
                    note: format == .obj && viewModel.designHasMaterials
                        ? L("Colours and materials are saved in a .mtl file beside the .obj. Keep the two together.")
                        : nil
                ) { perBody in
                    stageMeshExport(format, perBody: perBody, viewModel: viewModel)
                }
            }
            .fileExporter(
                isPresented: Binding(
                    get: { exportItems != nil },
                    set: { if !$0 { exportItems = nil } }
                ),
                items: exportItems ?? []
            ) { result in
                exportItems = nil
                if case .failure = result {
                    viewModel.errorMessage = L("Export failed — please try again.")
                }
            }
        return contentDialogStage(contentSheetStage(base, viewModel), viewModel)
    }

    /// Document sheets and exporters.
    private func contentSheetStage(_ content: some View, _ viewModel: EditorViewModel) -> some View {
        content
            .dismissibleSheet(isPresented: Binding(
                get: { arPreviewURL != nil },
                set: { if !$0 { arPreviewURL = nil } }
            )) {
                if let url = arPreviewURL {
                    ARQuickLookView(url: url)
                        .ignoresSafeArea()
                }
            }
            .dismissibleSheet(isPresented: Binding(
                get: { viewModel.textPlacement != nil },
                set: { if !$0 { viewModel.textPlacement = nil } }
            )) {
                TextToolSheet { content, height, fontName in
                    viewModel.commitText(content: content, height: height, fontName: fontName)
                }
            }
            // Kept out on the editor's own modifier chain: a sheet hung off
            // a toolbar item is dropped whenever the toolbar redraws.
            .dismissibleSheet(item: $slicerShare) { share in
                ActivityShareSheet(items: [share.url])
                    .accessibilityIdentifier("SlicerShareSheet")
            }
            // Drawings get the whole screen, like a workspace of their own.
            .fullScreenCover(isPresented: Binding(get: { viewModel.showDrawingSheet },
                                                  set: { if !$0 { viewModel.closeDrawing() } })) {
                DrawingSheetView(viewModel: viewModel)
            }
            .dismissibleSheet(isPresented: Binding(
                get: { viewModel.showFieldOfViewSheet },
                set: { viewModel.showFieldOfViewSheet = $0 }
            )) {
                FieldOfViewSheet(viewModel: viewModel)
                    .presentationDetents([.height(220)])
            }
            .dismissibleSheet(isPresented: Binding(
                get: { viewModel.showAccuracyReportSheet },
                set: { viewModel.showAccuracyReportSheet = $0 }
            )) {
                AccuracyReportSheet(viewModel: viewModel)
                    .modifier(PageSheetSizing())
            }
            .dismissibleSheet(isPresented: Binding(
                get: { viewModel.showConstraintSettings },
                set: { viewModel.showConstraintSettings = $0 }
            )) {
                // Auto-constrain inference settings (plan §B, contract D).
                ConstraintSettingsView(viewModel: viewModel)
            }
            .fileExporter(
                isPresented: Binding(
                    get: { exportDocument != nil },
                    set: { if !$0 { exportDocument = nil } }
                ),
                document: exportDocument,
                contentType: exportDocument?.contentType ?? .data,
                defaultFilename: "\(project.name).\(exportDocument?.fileExtension ?? "stl")"
            ) { result in
                exportDocument = nil
                if case .failure = result {
                    viewModel.errorMessage = L("Export failed — please try again.")
                }
            }
    }

    /// Dialogs, alerts and the save-error watcher.
    private func contentDialogStage(_ content: some View, _ viewModel: EditorViewModel) -> some View {
        content
            .confirmationDialog(
                "Select Through",
                isPresented: Binding(
                    get: { viewModel.selectThroughCandidates != nil },
                    set: { if !$0 { viewModel.selectThroughCandidates = nil } }
                ),
                titleVisibility: .visible
            ) {
                // Long-press hit list, front→back (plan §B13, spec §8.3):
                // choosing an occluded body selects it (Select Through).
                ForEach(viewModel.selectThroughCandidates ?? []) { candidate in
                    Button(candidate.name) {
                        viewModel.chooseSelectThrough(candidate)
                    }
                }
                Button("Cancel", role: .cancel) {
                    viewModel.selectThroughCandidates = nil
                }
            }
            .alert("Save Version", isPresented: $showSaveVersion) {
                TextField("Name", text: $versionNameDraft)
                    .accessibilityIdentifier("SaveVersionName")
                Button("Save") { saveNamedVersion(viewModel) }
                    .accessibilityIdentifier("SaveVersionConfirm")
                Button("Cancel", role: .cancel) { versionNameDraft = "" }
            } message: {
                Text("Keep the design as it is now. Named versions are listed in the gallery under Versions… and are never removed to make room.")
            }
            .overlay(alignment: .top) {
                if let notice = versionSavedNotice {
                    Text(notice)
                        .font(.callout.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.top, 70)
                        .transition(.opacity)
                        .accessibilityIdentifier("VersionSavedNotice")
                        .task(id: notice) {
                            try? await Task.sleep(for: .seconds(2.5))
                            withAnimation { versionSavedNotice = nil }
                        }
                }
            }
            .alert(
                "Make Symbol",
                isPresented: Binding(
                    get: { viewModel.showMakeSymbolPrompt },
                    set: { viewModel.showMakeSymbolPrompt = $0 }
                )
            ) {
                // Name prompt (plan §B16): the selected sketch entities
                // become a reusable symbol in the document.
                TextField("Name", text: $symbolNameDraft)
                Button("Create") {
                    viewModel.makeSymbol(named: symbolNameDraft)
                    symbolNameDraft = ""
                }
                Button("Cancel", role: .cancel) {
                    symbolNameDraft = ""
                }
            } message: {
                Text("Save the selected sketch entities as a reusable symbol.")
            }
            .alert(
                "Rename Sketch",
                isPresented: Binding(
                    get: { viewModel.showRenameSketchPrompt },
                    set: { viewModel.showRenameSketchPrompt = $0 }
                )
            ) {
                // Sketch menu ▸ Rename: an empty name or Cancel keeps the old one
                // (`renameItem` ignores blanks).
                TextField("Name", text: $sketchNameDraft)
                    .accessibilityIdentifier("RenameSketchField")
                Button("OK") { viewModel.renameActiveSketch(to: sketchNameDraft) }
                Button("Cancel", role: .cancel) {}
            }
            .onChange(of: viewModel.showRenameSketchPrompt) { _, showing in
                if showing { sketchNameDraft = viewModel.activeSketch?.name ?? "" }
            }
            .alert(
                "Something Went Wrong",
                isPresented: Binding(
                    get: { viewModel.errorMessage != nil },
                    set: { if !$0 { viewModel.errorMessage = nil } }
                )
            ) {
                Button("OK") { viewModel.errorMessage = nil }
            } message: {
                Text(viewModel.errorMessage ?? "")
            }
            .onChange(of: viewModel.session.lastSaveError) { _, saveError in
                // A failed SwiftData save means recent work isn't reaching
                // disk — the one storage problem worth an alert mid-session.
                if let saveError {
                    viewModel.reportFailure(
                        L("Saving failed — recent changes may not be stored. (\(saveError))"))
                }
            }
    }
}

/// A toolbar button's label. Settings ▸ Interface ▸ Menu Button Labels puts
/// the name under the icon; otherwise it is the usual icon-only `Label`. The
/// bar turns any `Label` into a bare icon whatever its style, so the titled
/// form is a plain stack — with a `Text`, so the "…" overflow menu still
/// lists the button by name (gotcha 58).
/// Finds the navigation bar it sits in and reports how far the bar's
/// trailing buttons reach in from its right edge, after each layout.
private struct NavigationBarTrailingProbe: UIViewRepresentable {
    let onReach: (CGFloat) -> Void

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.onReach = onReach
        return view
    }

    func updateUIView(_ view: ProbeView, context: Context) {
        view.onReach = onReach
        view.report()
    }

    final class ProbeView: UIView {
        var onReach: ((CGFloat) -> Void)?
        override func layoutSubviews() { super.layoutSubviews(); report() }
        override func didMoveToWindow() { super.didMoveToWindow(); report() }

        func report() {
            // After the bar has placed its items.
            DispatchQueue.main.async { [weak self] in
                guard let self, let bar = self.navigationBar else { return }
                let mid = bar.bounds.midX
                var minX = CGFloat.infinity
                func visit(_ view: UIView) {
                    for sub in view.subviews where !sub.isHidden && sub.alpha > 0.01 {
                        if sub is UIControl {
                            let frame = sub.convert(sub.bounds, to: bar)
                            if frame.minX > mid { minX = min(minX, frame.minX) }
                        } else {
                            visit(sub)
                        }
                    }
                }
                visit(bar)
                guard minX.isFinite else { return }
                let reach = bar.bounds.maxX - minX
                if reach > 0 { self.onReach?(reach) }
            }
        }

        private var navigationBar: UINavigationBar? {
            var view = superview
            while let current = view {
                if let bar = current as? UINavigationBar { return bar }
                view = current.superview
            }
            return nil
        }
    }
}

private struct ToolbarLabel: View {
    let title: String
    let systemImage: String

    init(_ title: String, systemImage: String) {
        self.title = title
        self.systemImage = systemImage
    }

    var body: some View {
        if AppSettings.shared.menuButtonLabels {
            VStack(spacing: 0) {
                Image(systemName: systemImage)
                    .font(.system(size: 15))
                    .frame(height: 20)
                Text(title)
                    .font(.system(size: 9, weight: .medium))
                    .lineLimit(1)
                    .fixedSize()
            }
            .padding(.horizontal, 2)
            .accessibilityElement(children: .combine)
        } else {
            Label(title, systemImage: systemImage)
        }
    }
}

/// The View & Appearance panel's tabs.
enum ViewPanelTab: String, CaseIterable {
    case view, appearance

    var title: String {
        switch self {
        case .view: return L("View")
        case .appearance: return L("Appearance")
        }
    }
}

/// Press-and-hold's "ready to drag-select" cue: a ring that pops open around
/// the Pencil tip (wide enough to show around it) with a dashed selection
/// square inside, then breathes until the drag starts.
private struct HoldSelectReadyRing: View {
    @State private var shown = false
    @State private var breathing = false

    var body: some View {
        ZStack {
            Circle()
                .fill(Color.blue.opacity(0.14))
            Circle()
                .stroke(Color.blue, lineWidth: 2.5)
            RoundedRectangle(cornerRadius: 3)
                .stroke(Color.blue, style: StrokeStyle(lineWidth: 1.5, dash: [3, 2.5]))
                .frame(width: 22, height: 22)
        }
        .frame(width: 64, height: 64)
        .scaleEffect(shown ? (breathing ? 1.08 : 1) : 0.3)
        .opacity(shown ? 1 : 0)
        .onAppear {
            withAnimation(.spring(response: 0.25, dampingFraction: 0.6)) { shown = true }
            withAnimation(.easeInOut(duration: 0.7).repeatForever().delay(0.25)) { breathing = true }
        }
    }
}
