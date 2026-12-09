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
            let a = CGPoint(x: tip.x - dir.dx * Self.halfLength, y: tip.y - dir.dy * Self.halfLength)
            let b = CGPoint(x: tip.x + dir.dx * Self.halfLength, y: tip.y + dir.dy * Self.halfLength)
            // Sideways off the shaft so the pill never hides the arrow.
            let label = CGPoint(x: tip.x - dir.dy * Self.labelGap, y: tip.y + dir.dx * Self.labelGap)
            ZStack {
                Path { path in
                    path.move(to: a)
                    path.addLine(to: b)
                    for (end, sign) in [(a, -1.0), (b, 1.0)] {
                        let ux = dir.dx * sign, uy = dir.dy * sign
                        path.move(to: end)
                        path.addLine(to: CGPoint(x: end.x - ux * 10 - uy * 6, y: end.y - uy * 10 + ux * 6))
                        path.move(to: end)
                        path.addLine(to: CGPoint(x: end.x - ux * 10 + uy * 6, y: end.y - uy * 10 - ux * 6))
                    }
                }
                .stroke(tint, style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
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
