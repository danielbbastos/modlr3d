//
//  EditorViewExportHelpers.swift
//  modlr3d
//
//  Extracted from EditorView.swift: export documents/sheets, DisplayMode ext, ViewPanelTab.
//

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
struct HoldSelectReadyRing: View {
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
