//
//  MaterialSheet.swift
//  modlr3d
//
//  The Visualization panel's material editor (plan §B15, spec §14): the
//  Custom controls — colour, metallic, roughness, opacity, glow — and Texture
//  Mapping — a pattern (wood grain, brushed, carbon fibre…) or a picture of
//  your own, with its size and rotation. Apply commits one undoable material
//  change over the selection or the picked faces (EditorViewModel.applyMaterial).
//  It used to be a sheet of its own, opened from the left rail's Material.
//

import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct MaterialEditor: View {
    /// The selection's material; the controls reload when it changes (a
    /// library swatch applied, another body picked).
    let current: BodyMaterialSpec
    let onApply: (BodyMaterialSpec) -> Void

    @State private var color: Color = .white
    @State private var metallic: Double = 0
    @State private var roughness: Double = 0
    @State private var opacity: Double = 1
    @State private var emission: Double = 0
    @State private var pattern: MaterialPattern = .none
    @State private var patternSize: Double = 1
    @State private var patternRotation: Double = 0
    /// The `.image` pattern's picture, and an imported mesh's own texture
    /// (laid on through its texcoords), kept apart: choosing a pattern must
    /// not turn one into the other.
    @State private var image: Data?
    @State private var meshTexture: Data?
    @State private var loaded = false
    @State private var showImagePhotos = false
    @State private var imagePhotoItem: PhotosPickerItem?
    @State private var showImageFiles = false
    @State private var imageError = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header(L("Custom"))
            ColorPicker("Color", selection: $color, supportsOpacity: false)
                .font(.caption)
                .accessibilityIdentifier("MaterialColorPicker")
            sliderRow(L("Metallic"), value: $metallic,
                      sliderID: "MaterialMetallicSlider", valueID: "MaterialMetallicValue")
            sliderRow(L("Roughness"), value: $roughness,
                      sliderID: "MaterialRoughnessSlider", valueID: "MaterialRoughnessValue")
            sliderRow(L("Opacity"), value: $opacity,
                      sliderID: "MaterialOpacitySlider", valueID: "MaterialOpacityValue")
            sliderRow(L("Glow"), value: $emission,
                      sliderID: "MaterialGlowSlider", valueID: "MaterialGlowValue")

            header(L("Texture Mapping"))
            HStack {
                Text(L("Pattern", context: "texture")).font(.caption)
                Spacer()
                Picker(L("Pattern", context: "texture"), selection: Binding(get: { pattern }, set: { next in
                    // A new pattern starts at its own size.
                    if next != pattern { patternSize = next.defaultSize }
                    pattern = next
                })) {
                    ForEach(MaterialPattern.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .accessibilityIdentifier("MaterialPatternPicker")
            }
            if pattern == .image { imageRow }
            if pattern != .none {
                valueSlider(L("Size"), format: AppSettings.shared.unit.compactLengthString(fromMM: patternSize)) {
                    Slider(value: Binding(get: { log10(patternSize) },
                                          set: { patternSize = DecalKit.tidyWidth(pow(10, $0)) }),
                           in: log10(MaterialPattern.sizeRange.lowerBound)...log10(MaterialPattern.sizeRange.upperBound))
                        .accessibilityIdentifier("MaterialPatternSize")
                }
                valueSlider(L("Rotation"), format: "\(Int(patternRotation.rounded()))°") {
                    Slider(value: $patternRotation, in: -180...180, step: 1)
                        .accessibilityIdentifier("MaterialPatternRotation")
                }
            }

            HStack {
                Spacer()
                Button(L("Apply")) { onApply(currentSpec) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(pattern == .image && image == nil)
                    .accessibilityIdentifier("MaterialApply")
            }
        }
        .onAppear { if !loaded { load(current); loaded = true } }
        .onChange(of: current) { _, next in load(next) }
        .photosPicker(isPresented: $showImagePhotos, selection: $imagePhotoItem, matching: .images)
        .onChange(of: imagePhotoItem) { _, item in
            guard let item else { return }
            imagePhotoItem = nil
            Task { setImage(try? await item.loadTransferable(type: Data.self)) }
        }
        .fileImporter(isPresented: $showImageFiles, allowedContentTypes: [.png, .jpeg, .image]) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            setImage(try? Data(contentsOf: url))
        }
        .alert("Couldn't read the selected image.", isPresented: $imageError) { Button("OK", role: .cancel) {} }
    }

    private func load(_ initial: BodyMaterialSpec) {
        let spec = initial.clamped
        color = Color(red: spec.baseColor.x, green: spec.baseColor.y, blue: spec.baseColor.z)
        metallic = spec.metallic
        roughness = spec.roughness
        opacity = spec.baseColor.w
        emission = spec.emission
        pattern = spec.pattern
        patternSize = spec.patternSize
        patternRotation = spec.patternRotation
        image = spec.pattern == .image ? spec.baseColorTexture : nil
        meshTexture = spec.pattern == .image ? nil : spec.baseColorTexture
    }

    private func header(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(Color.barLabel)
            .padding(.top, 4)
    }

    /// Texture Mapping ▸ Image: the picture, and where to get another.
    @ViewBuilder
    private var imageRow: some View {
        HStack {
            if let image, let picture = UIImage(data: image) {
                Image(uiImage: picture)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 36, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .accessibilityIdentifier("MaterialImagePreview")
            } else {
                Text("Choose a picture to lay on the part.")
                    .font(.caption)
                    .foregroundStyle(Color.barLabel)
            }
            Spacer()
            Menu(image == nil ? L("Choose Image…") : L("Replace…")) {
                Button("Photos") { pickImage(fromPhotos: true) }
                Button("Files") { pickImage(fromPhotos: false) }
            }
            .font(.caption)
            .accessibilityIdentifier("MaterialChooseImage")
        }
    }

    private func pickImage(fromPhotos: Bool) {
        // The system pickers can't be driven by XCUITest:
        // M3D_DEBUG_MATERIAL_IMAGE stands the debug seed picture in.
        #if DEBUG
        if ProcessInfo.processInfo.environment["M3D_DEBUG_MATERIAL_IMAGE"] != nil {
            setImage(EditorViewModel.debugSeedImagePNG)
            return
        }
        #endif
        if fromPhotos { showImagePhotos = true } else { showImageFiles = true }
    }

    private func setImage(_ data: Data?) {
        guard let data, let prepared = MaterialImage.prepare(data) else {
            imageError = true
            return
        }
        // A first picture shows as it is: white leaves it untinted.
        if image == nil { color = .white }
        image = prepared
    }

    /// A caption row with its value on the right, the control under it (the
    /// panel's Environment sliders' layout).
    private func valueSlider(_ title: String, format: String,
                             @ViewBuilder control: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.caption)
                Spacer()
                Text(format).font(.caption.monospacedDigit()).foregroundStyle(Color.barLabel)
            }
            control()
        }
    }

    private func sliderRow(_ title: String, value: Binding<Double>, sliderID: String, valueID: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.caption)
                Spacer()
                Text("\(Int((value.wrappedValue * 100).rounded()))%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Color.barLabel)
                    .accessibilityIdentifier(valueID)
            }
            Slider(value: value, in: 0...1)
                .accessibilityIdentifier(sliderID)
        }
    }

    /// The editor state as a model spec (sRGB components from the picker).
    private var currentSpec: BodyMaterialSpec {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
        UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a)
        return BodyMaterialSpec(
            baseColor: SIMD4(Double(r), Double(g), Double(b), max(opacity, 0.05)),
            metallic: metallic,
            roughness: roughness,
            baseColorTexture: pattern == .image ? image : meshTexture,
            emission: emission,
            pattern: pattern,
            patternSize: patternSize,
            patternRotation: patternRotation
        ).clamped
    }
}

/// A picked picture made ready to be a material's image (spec §14 texture
/// mapping): at most `maxPixels` on a side — a tiled texture needs no more,
/// and it is stored in every body that wears it — as JPEG, or PNG when it
/// has transparency.
enum MaterialImage {
    static let maxPixels: CGFloat = 1024

    static func prepare(_ data: Data) -> Data? {
        guard let image = UIImage(data: data), let cg = image.cgImage, image.size.width > 0, image.size.height > 0 else {
            return nil
        }
        let pixels = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let scale = min(1, maxPixels / max(pixels.width, pixels.height))
        let target = CGSize(width: max(1, (pixels.width * scale).rounded()), height: max(1, (pixels.height * scale).rounded()))
        let alpha = cg.alphaInfo
        let opaque = alpha == .none || alpha == .noneSkipFirst || alpha == .noneSkipLast
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = opaque
        let renderer = UIGraphicsImageRenderer(size: target, format: format)
        let draw: (UIGraphicsImageRendererContext) -> Void = { _ in image.draw(in: CGRect(origin: .zero, size: target)) }
        return opaque ? renderer.jpegData(withCompressionQuality: 0.85, actions: draw) : renderer.pngData(actions: draw)
    }
}
