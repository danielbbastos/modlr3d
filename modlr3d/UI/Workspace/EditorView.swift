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

struct EditorView: View {
    let project: Project

    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @State var viewModel: EditorViewModel?
    /// The top bar's Home/title group, in window space, and how far the
    /// trailing icons reach in from the right edge: the sketch hint hangs
    /// between them. Zero until laid out.
    @State var toolbarLeadingFrame: CGRect = .zero
    @State var toolbarTrailingReach: CGFloat = 0
    /// The sketch hint's one-line width, to tell whether it fits centred.
    @State var sketchHintIdealWidth: CGFloat = 0
    /// The top tool pill's three segments, one line wide each.
    @State var toolPillWidths = ToolPillWidths()
    /// The tool pill's bottom (global y) while it hangs below the top bar;
    /// 0 when it sits in the bar or is gone.
    @State var toolPillBottom: CGFloat = 0
    @State var exportDocument: ExportDocument?
    @State var showItemsPanel = false
    /// The built-in assistant (#119): its conversation, and whether its
    /// panel is open. The panel takes the Items panel's place while shown.
    @State var assistant = AssistantSession()
    @State var showAssistantPanel = false
    @Environment(\.dismiss) var dismiss
    /// The toolbar's View & Appearance panel, and its last tab.
    @State var showViewPanel = false
    /// The bottom-right Grid settings panel.
    @State var showGridPanel = false
    @AppStorage("viewPopoverTab") var viewPanelTab: ViewPanelTab = .view
    /// Rename from the title beside the Home button.
    @State var showRenameDesign = false
    @State var renameDesignDraft = ""
    /// Export to Slicer on iPad: the 3MF waiting in the share sheet.
    @State var slicerShare: SlicerShare?
    @State var pendingMeshImport: MeshImportProbe?
    @State var didHandleDebugImport = false
    @State var showSettings = false
    /// The visible bottom bar content's frame (global coordinates), measured
    /// on the bar views themselves, not their full-width container.
    @State var bottomBarFrame: CGRect?
    /// The Offset Edge bar's distance field (focused by the arrow label).
    @FocusState var sketchOffsetFieldFocused: Bool
    /// The viewport's safe-area bottom edge (global y), measured in `chromeSideStage`.
    @State var safeAreaBottomY: CGFloat = 0
    /// The corner clusters' resting frames (global); only their x-extent is
    /// used, which lifting does not change — so no feedback loop.
    @State var leftClusterFrame: CGRect?
    @State var rightClusterFrame: CGRect?
    /// How far the top of the bottom bar sits above the safe-area bottom edge
    /// (0 when no bar shows). The palette and the corner chips inset above
    /// it — see `bottomBarInset`.
    var bottomBarHeight: CGFloat {
        guard bottomBarShowing, let bar = bottomBarFrame else { return 0 }
        return max(0, safeAreaBottomY - bar.minY)
    }
    /// The tool palette's frame (global coordinates), measured for the
    /// viewport's phone safe area — see `ViewportSafeArea`.
    @State var paletteFrame: CGRect?
    @Environment(\.horizontalSizeClass) var horizontalSizeClass
    /// App-wide preferences; reads in body are Observation-tracked so unit /
    /// palette-side changes re-render live.
    var settings: AppSettings { AppSettings.shared }

    /// How far the tool palette and the bottom corner chips must sit above the
    /// bottom edge to clear the bars. 96pt is the historical iPad value and
    /// stays the floor so nothing moves on iPad; a taller compact bar pushes
    /// them further up instead of being overlapped by them.
    var bottomBarInset: CGFloat { max(96, bottomBarHeight + 16) }

    /// Side panel widths the person dragged (see `ResizableSidePanel`).
    @AppStorage("historyPanelWidth") var historyPanelWidth: Double = 290
    @AppStorage("itemsPanelWidth") var itemsPanelWidth: Double = 290
    @AppStorage("visualizationPanelWidth") var visualizationPanelWidth: Double =
        Double(VisualizationPanelView.baseWidth)
    /// The viewport's width, for the side panels' upper clamp.
    @State var viewportWidth: CGFloat = 0
    @State var viewportHeight: CGFloat = 0
    /// The bottom safe area (home-indicator strip), measured in `chromeSideStage`.
    @State var bottomSafeInset: CGFloat = 0

    /// A bottom bar (numeric input, pickers) is actually showing.
    var bottomBarShowing: Bool { (bottomBarFrame?.height ?? 0) > 1 }
    /// The bottom bar stack's bottom padding inside the safe area: 14pt off
    /// the screen's own edge, like the corner clusters (reaching into the
    /// home-indicator strip). Compact (iPhone) keeps clear of the home
    /// indicator: never below the safe area.
    var bottomBarPadding: CGFloat {
        let fromEdge = 14 - bottomSafeInset
        return horizontalSizeClass == .compact ? max(0, fromEdge) : fromEdge
    }
    var leftClusterBottom: CGFloat {
        cornerClusterBottom(lifts: CornerLift.lifts(
            barFrame: bottomBarShowing ? bottomBarFrame : nil,
            clusterFrame: leftClusterFrame, side: .leading))
    }
    var rightClusterRestingBottom: CGFloat {
        cornerClusterBottom(lifts: CornerLift.lifts(
            barFrame: bottomBarShowing ? bottomBarFrame : nil,
            clusterFrame: rightClusterFrame, side: .trailing))
    }
    /// Chrome stacked above either corner clears the higher of the two.
    var cornerClusterBottom: CGFloat { max(leftClusterBottom, rightClusterRestingBottom) }
    /// Height of the taller corner cluster (History over Undo|Redo).
    private static let cornerClusterHeight: CGFloat = 96
    /// The tool palette's clear space under the top bar and above the
    /// corner cluster.
    static let paletteTopMargin: CGFloat = 24
    static let paletteBottomMargin: CGFloat = 16
    /// Bottom inset for chrome that must clear a corner cluster.
    var aboveCornerCluster: CGFloat { cornerClusterBottom + Self.cornerClusterHeight + 8 }
    /// One motion for a side panel and everything it pushes.
    static let panelAnimation: Animation = .snappy(duration: 0.3)

    var shownHistoryWidth: CGFloat {
        ResizablePanelWidth.clamped(historyPanelWidth, available: viewportWidth)
    }
    var shownItemsWidth: CGFloat {
        ResizablePanelWidth.clamped(itemsPanelWidth, available: viewportWidth)
    }
    /// Which file the Import menu asked for. There is exactly ONE
    /// `.fileImporter` in this view because stacking several on one view
    /// silently leaves only the LAST one live — the STL and DXF entries did
    /// nothing at all for as long as they had importers ahead of the image
    /// one in the chain (found 2026-08-29 while wiring STEP: "Image from
    /// Files…" presented, the three above it did not).
    enum ImportRequest: Equatable {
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
    @State var importRequest: ImportRequest = .stl
    @State var showImporter = false
    @State var showScreenshotOptions = false
    /// Insert Image (plan §B10): Photos picker + image file importer.
    @State var showPhotoPicker = false
    @State var photoPickerItem: PhotosPickerItem?
    /// The Photos picker is choosing a decal (Visualize ▸ Decals), not an image to insert.
    @State var photoPickerForDecal = false
    /// Screenshot captured by the options sheet; promoted to `exportDocument`
    /// once the sheet has dismissed (two presentations can't overlap).
    @State var pendingScreenshot: Data?

    /// Mesh export options (plan §B14): which format's sheet is up.
    enum MeshExportFormat: String, Identifiable {
        case obj = "OBJ"
        case glb = "GLB"
        var id: String { rawValue }
    }
    @State var meshExportFormat: MeshExportFormat?
    /// Payloads produced inside the mesh options sheet; promoted once the
    /// sheet has dismissed (two presentations can't overlap), single-file
    /// into `exportDocument`, per-body into `exportItems`.
    @State var pendingExport: ExportDocument?
    @State var pendingExportItems: [ExportFileItem]?
    /// Per-body temp files currently offered by `.fileExporter(items:)`.
    @State var exportItems: [ExportFileItem]?

    /// Draft name for the Make Symbol prompt (plan §B16).
    @State var symbolNameDraft = ""
    @State var sketchNameDraft = ""
    /// Export ▸ Save Version…: the name being typed, and the notice after.
    @State var showSaveVersion = false
    @State var versionNameDraft = ""
    @State var versionSavedNotice: String?
    /// Temp USDZ shown by the AR preview sheet (plan §B14).
    @State var arPreviewURL: URL?
    /// Project Versions (spec §13.3): the session's change count when the
    /// design was last kept as a version, and when.
    @State var versionedChangeCount: Int?
    @State var lastVersionAt = Date()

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
                viewModel = EditorViewModel.reopenClosing(project)
                    ?? EditorViewModel(project: project, modelContext: modelContext)
                viewModel?.debugSeedIfRequested()
                #if DEBUG
                OpenTiming.mark("view model built")
                #endif
            } else {
                viewModel?.session.reacquireWriterLockIfNeeded()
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
            viewModel?.keepOpen()
            viewModel?.session.reacquireWriterLockIfNeeded()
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
                AgentBridge.shared.unregister(viewModel)
                // At once, unless a Done is still computing: then once it
                // is in the document and saved.
                viewModel.close { recordVersion(viewModel) }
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

    /// The hint sits in the top bar's row once both groups are measured.
    var sketchHintInTopBar: Bool {
        toolbarLeadingFrame.width > 0 && toolbarTrailingReach > 0
    }

    static let panelFont: Font = .subheadline

}

/// A toolbar button's label. Settings ▸ Interface ▸ Menu Button Labels puts
/// the name under the icon; otherwise it is the usual icon-only `Label`. The
/// bar turns any `Label` into a bare icon whatever its style, so the titled
/// form is a plain stack — with a `Text`, so the "…" overflow menu still
/// lists the button by name (gotcha 58).
/// Finds the navigation bar it sits in and reports how far the bar's
/// trailing buttons reach in from its right edge, after each layout.
struct NavigationBarTrailingProbe: UIViewRepresentable {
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

struct ToolbarLabel: View {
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
