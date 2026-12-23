//
//  NumericInputBar.swift
//  modlr3d
//
//  Bottom contextual numeric input: dimension fields for the primitive being
//  edited. Committing a value goes through the same command path as any other
//  mutation, so it's undoable.
//

import SwiftUI

struct NumericInputBar: View {
    @Bindable var viewModel: EditorViewModel

    // (The Extrude-family tools' controls — Distance, End, Result, Revolve's
    // angle, Offset Face's type — live in `ToolOptionsForm`, opened from the
    // sliders button; no bar is drawn for them. The Distance field's text is
    // `EditorViewModel.extrudeEntry`, see there.)

    static func extrudeDistanceDisplay(_ mm: Double?) -> String {
        let shown = AppSettings.shared.unit.display(fromMM: mm ?? 0)
        if abs(shown - shown.rounded()) < 1e-6 { return String(Int(shown.rounded())) }
        return String(format: "%g", (shown * 100).rounded() / 100)
    }

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    /// A couple of bars carry controls too wide to share one row at iPhone
    /// width and move them to the bar's own row instead.
    private var isCompact: Bool { horizontalSizeClass == .compact }

    var body: some View {
        // (Exact-distance moves are typed in the pill riding the gizmo arrow —
        // `MoveDistanceOverlay` — not down here, so the field sits where the
        // user is looking.)
        if viewModel.activeBodyTool != nil {
            // Scale, Rotate, Pattern and the primitive edit draw no bar:
            // the top tool pill and the options window
            // (`BodyToolOptionsForm`).
            EmptyView()
        } else if let image = viewModel.selectedImage {
            imageBar(image)
        } else if viewModel.toolOutline != nil {
            // Extrude, Offset Face, Diameter, Revolve, Offset Plane, Sweep and
            // Loft draw no bar: their controls are the options window
            // (`ToolOptionsForm`) and the top tool pill, so nothing here lifts
            // the palette or the corner clusters.
            EmptyView()
        } else if case .sketching(_, .some(.polygon)) = viewModel.mode {
            polygonBar
        }
    }

    /// Opacity label + slider, sized for whichever row it lands on.
    private func opacityControl(_ image: InsertedImage, width: CGFloat) -> some View {
        HStack(spacing: 6) {
            Text("Opacity")
                .font(.caption)
                .foregroundStyle(.barLabel)
                .fixedSize()
            Slider(
                value: Binding(
                    get: { viewModel.selectedImage?.opacity ?? image.opacity },
                    set: { viewModel.setImageOpacity($0) }
                ),
                in: 0...1,
                onEditingChanged: { editing in
                    if editing {
                        viewModel.beginImageInteraction()
                    } else {
                        viewModel.endImageInteraction()
                    }
                }
            )
            .frame(width: width)
            .accessibilityIdentifier("ImageOpacitySlider")
        }
    }

    /// Selected inserted image (plan §B10): size field (max dimension, aspect
    /// preserved), opacity slider, and delete — all through UpdateImageCommand.
    private func imageBar(_ image: InsertedImage) -> some View {
        // At iPhone width the opacity slider ran off the right edge, and a
        // slider sharing a row with a horizontal ScrollView competes with it
        // for the drag. Giving it the bar's own row solves both: alone it fits,
        // so the scroll view never engages and the slider owns the gesture.
        AdaptiveBar(showsFooter: isCompact) {
            Text(image.name)
                .font(.headline)
                .lineLimit(1)
                .fixedSize()

            HStack(spacing: 6) {
                Text("Size")
                    .font(.caption)
                    .foregroundStyle(.barLabel)
                    .fixedSize()
                ExpressionValueField(
                    placeholder: L("Size"),
                    value: Binding(
                        get: {
                            viewModel.selectedImage.map { max($0.width, $0.height) }
                                ?? max(image.width, image.height)
                        },
                        set: { viewModel.setImageMaxDimension($0) }
                    ),
                    kind: .length,
                    clamp: nil,
                    width: 80,
                    identifier: "ImageSizeField"
                )
            }

            if !isCompact { opacityControl(image, width: 140) }

            Spacer()
        } actions: {
            Button("Delete", role: .destructive) {
                viewModel.deleteImage(image.id)
            }
            .accessibilityIdentifier("ImageDelete")
            Button("Done") {
                viewModel.selectedImageID = nil
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("ImageDone")
        } footer: {
            opacityControl(image, width: 220)
        }
    }

    private var polygonBar: some View {
        AdaptiveBar {
            Text("Polygon")
                .font(.headline)
                .fixedSize()
            BarHint(L("Drag from center to a vertex"))

            HStack(spacing: 6) {
                Text("Sides")
                    .font(.caption)
                    .foregroundStyle(.barLabel)
                    .fixedSize()
                ExpressionValueField(
                    placeholder: L("Sides"),
                    value: Binding(
                        get: { Double(viewModel.polygonSides) },
                        set: { viewModel.polygonSides = Int($0.rounded()) }
                    ),
                    kind: .plain,
                    clamp: 3...64,
                    width: 60,
                    identifier: "PolygonSidesField"
                )
                Stepper(
                    "Sides",
                    value: Binding(
                        get: { viewModel.polygonSides },
                        set: { viewModel.polygonSides = min(max($0, 3), 64) }
                    ),
                    in: 3...64
                )
                .labelsHidden()
            }

            Spacer()
        }
    }
}

/// A field for one of the armed tool's numbers (a diameter, a plane's
/// distance, an angle), which a drag changes on every step.
///
/// A view of its own because making a `Binding` from a getter reads the
/// value there and then: built in the bar's body, the binding made the whole
/// bar depend on `toolContext`, and the bar was rebuilt on every step of the
/// drag (#139). Built here, only this field is.
struct ToolNumberField: View {
    let placeholder: String
    let kind: ExpressionValueField.Kind
    let width: CGFloat
    let identifier: String
    let get: () -> Double
    let set: (Double) -> Void
    let onSubmit: () -> Void

    var body: some View {
        ExpressionValueField(
            placeholder: placeholder,
            value: Binding(get: get, set: set),
            kind: kind,
            clamp: nil,
            width: width,
            identifier: identifier,
            onSubmit: onSubmit
        )
    }
}

/// What is typed in the extrude bar's Distance field, kept where both the
/// field and the bar's buttons reach it (see `EditorViewModel.extrudeEntry`).
@MainActor
@Observable
final class ExtrudeDistanceEntry {
    var text = ""
    var padOpen = false
    var usesKeyboard = AppSettings.prefersSystemKeyboard
    /// The field's focus, mirrored for the Extrude button.
    var isFocused = false

    /// How often the field follows a distance that is changing under it.
    static let mirrorInterval: TimeInterval = 0.1
    @ObservationIgnored private var lastMirror: TimeInterval = 0
    @ObservationIgnored private var pendingMirror: Task<Void, Never>?

    /// The distance changed under the field (a drag on the arrow): show it,
    /// at once if the field has been still for a moment and otherwise a
    /// tenth of a second later with whatever the distance is by then.
    ///
    /// Setting a text field's text is not cheap, and a drag changes the
    /// distance on every step; the pill on the arrow is what shows the value
    /// under the finger (#139). Nothing is shown while the person is typing.
    func mirror(_ current: @escaping @MainActor () -> String) {
        guard !isFocused, !padOpen else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastMirror >= Self.mirrorInterval {
            pendingMirror?.cancel()
            pendingMirror = nil
            lastMirror = now
            text = current()
            return
        }
        guard pendingMirror == nil else { return }
        pendingMirror = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.mirrorInterval))
            guard let self, !Task.isCancelled else { return }
            self.pendingMirror = nil
            guard !self.isFocused, !self.padOpen else { return }
            self.lastMirror = ProcessInfo.processInfo.systemUptime
            self.text = current()
        }
    }

    /// Before a button reads the field: if the last change is still on its
    /// way, the text is an older distance and not something typed, so bring
    /// it up to date first.
    func settle(_ current: String) {
        guard pendingMirror != nil else { return }
        pendingMirror?.cancel()
        pendingMirror = nil
        text = current
    }

    // An isolated deinit on a @MainActor @Observable class double-frees in
    // the Swift 6.2 runtime shipped with Xcode 26.0 (STATUS gotcha 8, as
    // `AppSettings` and `SpaceMouse`). A pending mirror holds only a weak
    // reference and ends on its own, so there is nothing to tear down.
    nonisolated deinit {}
}

/// The extrude bar's Distance field.
///
/// A view of its own so that an arrow drag, which changes the distance on
/// every step, evaluates this one field again and nothing around it (#139).
struct ExtrudeDistanceField: View {
    let viewModel: EditorViewModel
    @Bindable var entry: ExtrudeDistanceEntry
    /// Return in the field, or Done on the keypad.
    let onSubmit: () -> Void

    @FocusState private var focused: Bool

    var body: some View {
        TextField("Distance", text: $entry.text)
            .keyboardType(.numbersAndPunctuation)
            .autocorrectionDisabled()
            .textFieldStyle(.roundedBorder)
            // No wider than the Symmetric switch under it in the options form.
            .frame(width: 62)
            .multilineTextAlignment(.trailing)
            .focused($focused)
            .onAppear { entry.text = NumericInputBar.extrudeDistanceDisplay(viewModel.toolContext?.distance) }
            .onChange(of: focused) { _, now in entry.isFocused = now }
            .preference(key: NumberEntryActiveKey.self, value: focused || entry.padOpen)
            // Applied live, like every other bar field: the preview follows
            // the typing and Apply can never commit a stale number.
            .onChange(of: entry.text) { _, new in
                if entry.isFocused || entry.padOpen, let typed = ExpressionEvaluator.evaluate(new) {
                    viewModel.setExtrudeDistance(AppSettings.shared.unit.mm(fromDisplay: typed))
                }
            }
            // The distance is watched from behind the field, not from this
            // body: reading it here would rebuild the text field on every
            // step of a drag, whether or not its text is about to change.
            .background(ExtrudeDistanceWatcher(viewModel: viewModel, entry: entry))
            .onSubmit { onSubmit() }
            .allowsHitTesting(entry.usesKeyboard)
            .contentShape(Rectangle())
            .onTapGesture {
                if !entry.usesKeyboard { entry.padOpen = true }
            }
            .numericKeypad(
                isPresented: $entry.padOpen,
                text: $entry.text,
                onCommit: {
                    entry.padOpen = false
                    onSubmit()
                },
                onSwitchToSystemKeyboard: {
                    entry.padOpen = false
                    entry.usesKeyboard = true
                    focused = true
                }
            )
    }
}

/// Watches the armed tool's distance for `ExtrudeDistanceField` and hands
/// each change to the entry, which decides when the field shows it. Draws
/// nothing; it is the one view evaluated on every step of an arrow drag.
private struct ExtrudeDistanceWatcher: View {
    let viewModel: EditorViewModel
    let entry: ExtrudeDistanceEntry

    var body: some View {
        Color.clear
            // A drag on the arrow moves the distance under the field;
            // mirror it unless the person is mid-edit (`mirror` checks).
            .onChange(of: viewModel.toolContext?.distance) { _, _ in
                entry.mirror { [viewModel] in
                    NumericInputBar.extrudeDistanceDisplay(viewModel.toolContext?.distance)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Helix sweep options (plan §B16, spec §1.17): the armed profile sweeps
/// along a helical spine coiling about the sketch-plane normal or a chosen
/// in-plane axis line.
struct HelixOptionsSheet: View {
    private static let planeNormalID = "planeNormal"

    @State private var radius = 3.0
    @State private var pitch = 2.0
    @State private var turns = 3.0
    @State private var leftHanded = false
    @State private var selectedAxisID = Self.planeNormalID

    @Environment(\.dismiss) private var dismiss
    let axes: [EditorViewModel.HelixAxisOption]
    let profileCentroid: SIMD2<Double>
    let onCreate: (Double, Double, Double, Bool, RevolveAxis?) -> Void

    init(
        axes: [EditorViewModel.HelixAxisOption] = [],
        profileCentroid: SIMD2<Double> = .zero,
        onCreate: @escaping (Double, Double, Double, Bool, RevolveAxis?) -> Void
    ) {
        self.axes = axes
        self.profileCentroid = profileCentroid
        self.onCreate = onCreate
    }

    private var selectedAxis: RevolveAxis? {
        axes.first(where: { $0.id == selectedAxisID })?.axis
    }

    private var axisRadius: Double? {
        guard let axis = selectedAxis else { return nil }
        let len = simd_length(axis.direction)
        guard len > 1e-9 else { return nil }
        let dir = axis.direction / len
        let offset = profileCentroid - axis.point
        return simd_length(offset - simd_dot(offset, dir) * dir)
    }

    var body: some View {
        NavigationStack {
            Form {
                if !axes.isEmpty {
                    Picker("Axis", selection: $selectedAxisID) {
                        Text("Plane Normal").tag(Self.planeNormalID)
                        ForEach(axes) { option in
                            Text(option.label).tag(option.id)
                        }
                    }
                    .accessibilityIdentifier("HelixAxis")
                }
                // Radius and pitch are lengths and read in the document's
                // display unit like every other length in the app. Turns is a
                // count, so it stays `.plain`.
                if let computed = axisRadius {
                    LabeledContent("Radius") {
                        Text(EditorViewModel.formattedLength(computed))
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("HelixComputedRadius")
                    }
                } else {
                    LabeledContent("Radius") {
                        ExpressionValueField(
                            placeholder: L("Radius"), value: $radius, kind: .length,
                            clamp: 0.001...1e6, width: 90, identifier: "HelixRadius")
                    }
                }
                LabeledContent("Pitch") {
                    ExpressionValueField(
                        placeholder: L("Pitch"), value: $pitch, kind: .length,
                        clamp: 0.001...1e6, width: 90, identifier: "HelixPitch")
                }
                LabeledContent("Turns") {
                    ExpressionValueField(
                        placeholder: L("Turns"), value: $turns, kind: .plain,
                        clamp: 0.01...1000, width: 90, identifier: "HelixTurns")
                }
                Toggle("Left-Handed", isOn: $leftHanded)
                    .accessibilityIdentifier("HelixLeftHanded")
            }
            .navigationTitle("Helix")
            .onDisappear { MacWindowTitle.restore() }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .accessibilityIdentifier("HelixCancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        onCreate(axisRadius ?? radius, pitch, turns, leftHanded, selectedAxis)
                        dismiss()
                    }
                    .accessibilityIdentifier("HelixCreate")
                }
            }
        }
        .presentationDetents([.medium])
    }
}
