//
//  OrientationCubeLabels.swift
//  modlr3d
//
//  Standard-view names drawn over the orientation cube (spec §7.2). The cube
//  itself is Metal; the names ride above it as SwiftUI text, which keeps them
//  crisp at any size and avoids a glyph atlas in the render pass for six words.
//
//  Each name looks printed on its face: it rotates, foreshortens and skews with
//  the face (`FaceLabel.transform`), and is only ever turned 180° within the
//  face when it would otherwise read upside down. Faces nearly edge-on fade out,
//  so every visible name is a face you can actually tap to snap to.
//

import SwiftUI

struct OrientationCubeLabels: View {
    @Bindable var viewModel: EditorViewModel

    /// The tripod letters' colours by name, for the background on screen
    /// behind the cube: the canvas's, or Visualize's own.
    private func axisColors(viewSize: CGSize) -> [String: Color] {
        let top: SIMD3<Float>
        let bottom: SIMD3<Float>
        if viewModel.visualizeActive {
            let lighting = VisualizationLighting(viewModel.visualizationEnvironment)
            top = lighting.backgroundTop
            bottom = lighting.backgroundBottom
        } else {
            let canvas = Renderer.viewportBackground(dark: viewModel.darkCanvas)
            top = SIMD3(canvas.top.x, canvas.top.y, canvas.top.z)
            bottom = SIMD3(canvas.bottom.x, canvas.bottom.y, canvas.bottom.z)
        }
        let letters = OrientationCubePalette.axisLetters(
            on: OrientationCube.backgroundColor(top: top, bottom: bottom, viewSize: viewSize))
        var colors: [String: Color] = [:]
        for (axis, c) in zip(OrientationCube.tripodAxes, letters) {
            colors[axis.name] = Color(red: Double(c.x), green: Double(c.y), blue: Double(c.z))
        }
        return colors
    }

    /// Face-name ink: white at 0.92 on the dark cube, dark ink on the light one.
    static func labelColor(dark: Bool) -> Color {
        let c = OrientationCubePalette.palette(dark: dark).labelInk
        return Color(red: Double(c.x), green: Double(c.y), blue: Double(c.z))
            .opacity(dark ? 0.92 : 1)
    }

    static let faceLabelHeight: CGFloat = 16

    /// `transform` applied about the centre of a face name's frame.
    static func aboutCentre(_ transform: CGAffineTransform, width: CGFloat) -> CGAffineTransform {
        let cx: CGFloat = width / 2
        let cy: CGFloat = faceLabelHeight / 2
        return CGAffineTransform(translationX: -cx, y: -cy)
            .concatenating(transform)
            .concatenating(CGAffineTransform(translationX: cx, y: cy))
    }

    var body: some View {
        // Re-project as the camera turns.
        let _ = viewModel.cameraEpoch
        let dark = viewModel.darkCanvas
        let width = OrientationCube.faceLabelWidth
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                ForEach(viewModel.cameraControl?.orientationCubeLabels() ?? []) { label in
                    // Ink on the face: no shadow, and the face's own projection
                    // applied about the frame's centre.
                    Text(label.title)
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                        .foregroundStyle(Self.labelColor(dark: dark))
                        .frame(width: width, height: Self.faceLabelHeight)
                        .transformEffect(Self.aboutCentre(label.transform, width: width))
                        .opacity(label.opacity)
                        .position(label.point)
                }
                // The tripod's letters, in the axis colours.
                let axisColors = axisColors(viewSize: proxy.size)
                ForEach(viewModel.cameraControl?.orientationCubeAxisLabels() ?? []) { label in
                    Text(label.name)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(axisColors[label.name] ?? .primary)
                        .opacity(label.opacity)
                        .position(label.point)
                }
            }
        }
        // The cube's own tap/drag handling lives in the viewport; the names
        // must not intercept either.
        .allowsHitTesting(false)
        // The Metal viewport is full-bleed while a SwiftUI overlay is
        // safe-area inset by default; without this every projected point lands
        // ~85pt below the geometry it annotates.
        .ignoresSafeArea()
    }
}

/// Spin arrows under the orientation cube while a cube face or named view is
/// up (spec §7.2): each turns the plane 90° about the line of sight.
struct OrientationCubeSpinArrows: View {
    @Bindable var viewModel: EditorViewModel

    var body: some View {
        if viewModel.canSpinPlaneView {
            GeometryReader { proxy in
                let cube = OrientationCube.rect(in: proxy.size)
                HStack(spacing: 18) {
                    arrow("arrow.counterclockwise", "Spin View Left", "SpinViewLeft", clockwise: false)
                    arrow("arrow.clockwise", "Spin View Right", "SpinViewRight", clockwise: true)
                }
                .position(x: cube.midX, y: cube.maxY + 16)
            }
            // Same frame as the Metal viewport (see `OrientationCubeLabels`).
            .ignoresSafeArea()
        }
    }

    private func arrow(_ icon: String, _ label: String, _ id: String, clockwise: Bool) -> some View {
        Button {
            viewModel.spinPlaneView(clockwise: clockwise)
        } label: {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 30, height: 26)
                .background(.thinMaterial, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }
}
