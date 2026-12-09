//
//  SketchOffsetHandleOverlay.swift
//  modlr3d
//
//  Offset Edge's distance handle: a double-headed arrow on the offset curve,
//  along the source's normal, with the signed distance in a small pill beside
//  it. The arrow itself is drawn only (drags reach the viewport, which
//  grabs it through `beginSketchOffsetHandleDrag`); the pill is a button that
//  opens numeric entry in the Offset Edge bar. Red when the kernel cannot
//  offset at the current distance.
//

import SwiftUI
import simd

struct SketchOffsetHandleOverlay: View {
    @Bindable var viewModel: EditorViewModel

    /// Half the arrow's on-screen length, in points.
    private static let halfLength = CGFloat(SketchOffsetHandle.arrowHalfLengthPoints)
    /// How far the pill floats off the arrow, sideways.
    private static let labelGap: CGFloat = 34

    var body: some View {
        // Reproject whenever the camera moves.
        let _ = viewModel.cameraEpoch
        if let handle = viewModel.sketchOffsetHandleWorld,
           let cam = viewModel.cameraControl,
           let tip = cam.worldToScreenPoint(handle.tip) {
            let dir = screenDirection(from: handle.tip, along: handle.direction, at: tip, cam: cam)
            let tint: Color = handle.failed ? .red : .blue
            let outline = GizmoSlab.pullArrowOutline2D(
                centre: tip, direction: dir, length: Self.halfLength * 2)
            let radius = CGFloat(GizmoSlab.pullArrowCornerRadius / GizmoSlab.pullArrowLength)
                * Self.halfLength * 2
            // Sideways off the shaft so the pill never hides the arrow.
            let label = CGPoint(x: tip.x - dir.dy * Self.labelGap, y: tip.y + dir.dx * Self.labelGap)
            ZStack {
                if let base = cam.worldToScreenPoint(handle.anchor), hypot(tip.x - base.x, tip.y - base.y) > 2 {
                    Path { path in
                        path.move(to: base)
                        path.addLine(to: tip)
                    }
                    .stroke(ExtrudeGizmoOverlay.axisLineColor(darkCanvas: viewModel.darkCanvas),
                            style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [0, 5]))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
                let arrow = Self.roundedPath(outline, radius: radius)
                arrow.fill(Self.fillColor(failed: handle.failed))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                arrow.stroke(Self.outlineColor(failed: handle.failed), lineWidth: Self.outlineWidth)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                Button {
                    viewModel.requestSketchOffsetEntry()
                } label: {
                    Text(handle.label)
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
                        .overlay(RoundedRectangle(cornerRadius: 7).stroke(tint, lineWidth: 1.5))
                        .foregroundStyle(tint)
                }
                .buttonStyle(.plain)
                .position(label)
                .accessibilityIdentifier("SketchOffsetDistanceLabel")
            }
            // `worldToScreenPoint` is in full-screen (MTKView) coordinates.
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea()
        }
    }

    /// The extrude arrow's lit cap colour; its red variant while the kernel
    /// cannot offset.
    static func fillColor(failed: Bool) -> Color {
        failed ? Color(red: 0.95, green: 0.30, blue: 0.30) : Color(red: 0.36, green: 0.62, blue: 1.0)
    }

    /// A slightly darker shade of the fill, for the hairline outline.
    static func outlineColor(failed: Bool) -> Color {
        failed ? Color(red: 0.70, green: 0.16, blue: 0.16) : Color(red: 0.16, green: 0.40, blue: 0.80)
    }

    static let outlineWidth: CGFloat = 0.6

    /// The polygon with every corner rounded to `radius`.
    static func roundedPath(_ points: [CGPoint], radius: CGFloat) -> Path {
        Path { path in
            guard points.count >= 3 else { return }
            let last = points[points.count - 1], first = points[0]
            path.move(to: CGPoint(x: (last.x + first.x) / 2, y: (last.y + first.y) / 2))
            for i in points.indices {
                path.addArc(tangent1End: points[i], tangent2End: points[(i + 1) % points.count],
                            radius: radius)
            }
            path.closeSubpath()
        }
    }

    /// Unit on-screen direction of the world `direction` at `world`; straight
    /// up when it is foreshortened to nothing.
    private func screenDirection(from world: SIMD3<Double>, along direction: SIMD3<Double>,
                                 at p0: CGPoint, cam: any ViewportCameraControl) -> CGVector {
        let step = max(cam.worldUnitsPerPoint * 20, 1e-6)
        guard let p1 = cam.worldToScreenPoint(world + direction * step) else { return CGVector(dx: 0, dy: -1) }
        let dx = p1.x - p0.x, dy = p1.y - p0.y
        let len = hypot(dx, dy)
        guard len > 0.5 else { return CGVector(dx: 0, dy: -1) }
        return CGVector(dx: dx / len, dy: dy / len)
    }
}
