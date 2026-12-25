//
//  PointMarkerMesh.swift
//  modlr3d
//
//  The dots drawn for picked points and snap hints (`PointMarker`): discs of
//  constant screen size facing the camera, stacked from the halo in. Built
//  per frame, since the scene is not rebuilt while the camera moves.
//

import Foundation
import simd

nonisolated enum PointMarkerMesh {

    /// One disc of a dot.
    struct Layer: Equatable {
        /// Screen points.
        var radius: Float
        var color: SIMD4<Float>
    }

    /// Triangles of one colour, world space.
    struct Batch {
        var color: SIMD4<Float>
        var triangles: [SIMD3<Float>]
    }

    /// The discs of a dot, back to front.
    static func layers(_ style: PointMarker.Style) -> [Layer] {
        switch style {
        case .picked:
            // The thin dark rim keeps white readable on a light canvas.
            return [Layer(radius: 10, color: SIMD4(1, 1, 1, 0.45)),
                    Layer(radius: 5.75, color: SIMD4(0, 0, 0, 0.35)),
                    Layer(radius: 5, color: SIMD4(1, 1, 1, 1))]
        case .active: return dragged(SIMD3(0, 0.52, 1))
        case .invalid: return dragged(SIMD3(0.92, 0.26, 0.26))
        case .hint: return [Layer(radius: 2.6, color: SIMD4(0.545, 0.361, 0.965, 1))]
        }
    }

    private static func dragged(_ tint: SIMD3<Float>) -> [Layer] {
        [Layer(radius: 14, color: SIMD4(tint, 0.28)),
         Layer(radius: 7, color: SIMD4(1, 1, 1, 1)),
         Layer(radius: 6, color: SIMD4(tint, 1))]
    }

    static let segments = 24

    /// `markers` as triangles for a camera with the given screen axes, back
    /// to front, one batch per disc colour. `worldPerPoint` is the size of a
    /// screen point at a position; `towardEye` the unit direction to the eye
    /// from there.
    static func batches(_ markers: [PointMarker], right: SIMD3<Float>, up: SIMD3<Float>,
                        worldPerPoint: (SIMD3<Float>) -> Float,
                        towardEye: (SIMD3<Float>) -> SIMD3<Float>) -> [Batch] {
        var out: [Batch] = []
        // Hints first, so a picked dot lies over them.
        for style in [PointMarker.Style.hint, .picked, .active, .invalid] {
            let layers = layers(style)
            let widest = layers.map(\.radius).max() ?? 0
            let centres = markers.filter { $0.style == style }.map { marker -> (SIMD3<Float>, Float) in
                let p = SIMD3<Float>(marker.position)
                // Lifted off the surface it sits on, which would otherwise
                // cut through the disc; at the size it has where it ends up.
                let lifted = p + towardEye(p) * worldPerPoint(p) * widest * 2.5
                return (lifted, worldPerPoint(lifted))
            }
            guard !centres.isEmpty else { continue }
            for layer in layers {
                var triangles: [SIMD3<Float>] = []
                triangles.reserveCapacity(centres.count * segments * 3)
                for (centre, unit) in centres {
                    let r = layer.radius * unit
                    func rim(_ i: Int) -> SIMD3<Float> {
                        let a = Float(i) / Float(segments) * 2 * .pi
                        return centre + (right * cos(a) + up * sin(a)) * r
                    }
                    for i in 0..<segments { triangles += [centre, rim(i), rim(i + 1)] }
                }
                out.append(Batch(color: layer.color, triangles: triangles))
            }
        }
        return out
    }
}
