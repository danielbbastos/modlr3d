//
//  RevolveLiftDrag.swift
//  modlr3d
//
//  The maths of dragging Revolve's elevation arrow, as a pure value: each
//  move gives a ray (and the screen fallback's distance), and this turns it
//  into the raw elevation; the view model snaps it to the grid step.
//
//  - The elevation follows the point on the axis line nearest to the ray,
//    measured from where the grab's ray came nearest, added to the elevation
//    at grab. Done in Double: coils run to tens of thousands of degrees and
//    long pitches, where Float drifts.
//  - With the view nearly along the axis (decided at grab, kept for the drag)
//    that nearest point is unreliable, so the screen distance along the
//    axis' projected direction is used instead, as Extrude's arrow does.
//  - The angle at grab is carried through the drag: a flat revolve allows
//    only a full turn, so while the elevation reads 0 the angle shows clamped
//    to ±360, and once it leaves 0 again the grabbed angle comes back. A
//    720° coil dragged from +20 through 0 to -20 is still 720°; let go at 0
//    it is ±360.
//

import Foundation
import simd

nonisolated struct RevolveLiftDrag {
    /// A point on the axis and its unit direction, world space.
    let origin: SIMD3<Double>
    let axis: SIMD3<Double>
    /// Elevation and angle when grabbed.
    let startElevation: Double
    let startAngle: Double
    /// The view was nearly along the axis at grab: the screen fallback
    /// drives the drag.
    let usesScreenFallback: Bool
    /// Axis parameter of the grab's nearest point (nil in the fallback).
    private let anchor: Double?

    /// |cos| between the view ray and the axis above which the axis counts
    /// as end-on (the same threshold as Extrude's arrow).
    static let endOnCosine = 0.95

    init(origin: SIMD3<Double>, axis: SIMD3<Double>, startElevation: Double, startAngle: Double,
         grabOrigin: SIMD3<Double>, grabDirection: SIMD3<Double>) {
        let a = simd_normalize(axis)
        self.origin = origin
        self.axis = a
        self.startElevation = startElevation
        self.startAngle = startAngle
        let dir = simd_normalize(grabDirection)
        let anchor = abs(simd_dot(dir, a)) < Self.endOnCosine
            ? Self.closestParam(origin: origin, axis: a, rayOrigin: grabOrigin, rayDirection: dir)
            : nil
        self.anchor = anchor
        self.usesScreenFallback = anchor == nil
    }

    /// The raw (unsnapped) elevation for one move. `screenAlong` is the
    /// cumulative world distance the pointer has moved along the axis'
    /// projected direction since the grab (positive the way the axis
    /// points); it is only read in the end-on fallback. Nil when the ray
    /// runs along the axis (keep the last value).
    func elevation(rayOrigin: SIMD3<Double>, rayDirection: SIMD3<Double>,
                   screenAlong: Double) -> Double? {
        guard let anchor else { return startElevation + screenAlong }
        guard let t = Self.closestParam(origin: origin, axis: axis, rayOrigin: rayOrigin,
                                        rayDirection: simd_normalize(rayDirection))
        else { return nil }
        return startElevation + (t - anchor)
    }

    /// The angle to show at `elevation` (already snapped): the grabbed one,
    /// clamped to a full turn while the elevation is 0.
    func angle(atElevation elevation: Double) -> Double {
        EditorViewModel.normalisedRevolve(angle: startAngle, elevation: elevation).angle
    }

    /// Parameter along `origin + t * axis` of the point nearest to the ray;
    /// nil when they are nearly parallel.
    static func closestParam(origin: SIMD3<Double>, axis: SIMD3<Double>,
                             rayOrigin: SIMD3<Double>, rayDirection: SIMD3<Double>) -> Double? {
        let w0 = rayOrigin - origin
        let a = simd_dot(rayDirection, rayDirection)
        let b = simd_dot(rayDirection, axis)
        let c = simd_dot(axis, axis)
        let d = simd_dot(rayDirection, w0)
        let e = simd_dot(axis, w0)
        let denom = a * c - b * b
        guard abs(denom) > 1e-9 else { return nil }
        let t = (a * e - b * d) / denom
        return t.isFinite ? t : nil
    }
}
