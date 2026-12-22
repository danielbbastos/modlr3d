//
//  RevolveRingDrag.swift
//  modlr3d
//
//  The maths of dragging Revolve's ring handle, as a pure value: each move
//  gives a ray (and the screen fallback's distance), and this turns it into
//  the revolve angle.
//
//  - The ray meets the ring's plane (through the ring centre, normal along
//    the axis); the angle of that point about the axis is measured
//    right-handed, the way a positive revolve turns, and unwrapped tick to
//    tick so a drag can run past a half turn.
//  - The total accumulates from the value at grab and is clamped to `limit`
//    either way (a full turn when flat, many turns for a coil), absorbing
//    overshoot: turning back after running past the limit responds at once.
//  - Flat and grabbed at a full turn, the drag restarts from 0 in the
//    direction it moves (a small backward move reads -5, not 355); until the
//    first whole step it still reads as the full turn. A coil has no such
//    edge: grabbed at 360 it carries on to 365 or back to 355.
//  - With the ring nearly edge-on to the view (decided at grab, kept for the
//    drag) the ray angle is unreliable, so the screen distance along the
//    ring's projected tangent at the handle is used instead, converted to an
//    angle by the ring radius.
//

import Foundation
import simd

nonisolated struct RevolveRingDrag {
    /// Ring centre, unit axis and the in-plane zero direction (the start
    /// radius), world space.
    let center: SIMD3<Double>
    let axis: SIMD3<Double>
    let radial: SIMD3<Double>
    let radius: Double
    /// The angle when grabbed, degrees.
    let startValue: Double
    let snapToGrid: Bool
    /// The ring was edge-on at grab: the screen fallback drives the drag.
    let usesScreenFallback: Bool

    /// Largest |angle|, degrees: 360 flat, `RevolveValidity.maxDegrees` elevated.
    let limit: Double
    /// Unsnapped, clamped angle accumulated so far (from 0 after a restart).
    private(set) var continuous: Double
    /// Grabbed at a full turn and not yet a whole step away from it.
    private(set) var restartPending: Bool
    private var lastRayAngle: Double?
    private var lastScreenAlong: Double = 0

    /// |cos| between the view ray and the axis below which the ring counts
    /// as edge-on.
    static let edgeOnCosine = 0.2

    init(center: SIMD3<Double>, axis: SIMD3<Double>, radial: SIMD3<Double>, radius: Double,
         startValue: Double, grabOrigin: SIMD3<Double>, grabDirection: SIMD3<Double>,
         snapToGrid: Bool, limit: Double = 360) {
        let a = simd_normalize(axis)
        self.center = center
        self.axis = a
        // Keep the zero direction square to the axis.
        let r = radial - a * simd_dot(radial, a)
        self.radial = simd_length(r) > 1e-12 ? simd_normalize(r) : Self.anyPerpendicular(to: a)
        self.radius = max(radius, 1e-9)
        self.startValue = startValue
        self.snapToGrid = snapToGrid
        self.limit = limit
        let dir = simd_normalize(grabDirection)
        self.usesScreenFallback = abs(simd_dot(dir, a)) < Self.edgeOnCosine
        // Only a flat revolve tops out at a full turn.
        let fullTurn = limit <= 360 && abs(abs(startValue) - 360) < 1e-9
        self.restartPending = fullTurn
        self.continuous = fullTurn ? 0 : max(-limit, min(limit, startValue))
        if !usesScreenFallback {
            lastRayAngle = rayAngle(origin: grabOrigin, direction: dir)
        }
    }

    /// The angle to show for the current state, snapped when snapping is on.
    var value: Double {
        if restartPending { return startValue }
        return GridScale.snapRotation(continuous, snapToGrid: snapToGrid)
    }

    /// One move. `screenAlong` is the cumulative world distance the pointer
    /// has moved along the ring's projected tangent at the handle since the
    /// grab (positive the way a positive angle turns); it is only read in
    /// the edge-on fallback. Returns the new value.
    @discardableResult
    mutating func update(rayOrigin: SIMD3<Double>, rayDirection: SIMD3<Double>,
                         screenAlong: Double) -> Double {
        let delta: Double
        if usesScreenFallback {
            delta = (screenAlong - lastScreenAlong) / radius * 180 / .pi
            lastScreenAlong = screenAlong
        } else {
            guard let angle = rayAngle(origin: rayOrigin, direction: simd_normalize(rayDirection))
            else { return value }
            guard let last = lastRayAngle else {
                lastRayAngle = angle
                return value
            }
            var d = angle - last
            while d > .pi { d -= 2 * .pi }
            while d <= -.pi { d += 2 * .pi }
            lastRayAngle = angle
            delta = d * 180 / .pi
        }
        apply(delta)
        return value
    }

    /// Add `delta` degrees, clamped (overshoot absorbed).
    mutating func apply(_ delta: Double) {
        guard delta.isFinite else { return }
        continuous = max(-limit, min(limit, continuous + delta))
        if restartPending, Self.leftFullTurn(continuous, snapToGrid: snapToGrid) {
            restartPending = false
        }
    }

    /// A restart is under way once the value reads as a whole step.
    static func leftFullTurn(_ continuous: Double, snapToGrid: Bool) -> Bool {
        let step = GridScale.rotationStepDegrees
        if snapToGrid { return abs(GridScale.snapRotation(continuous, snapToGrid: true)) >= step - 1e-9 }
        return abs(continuous) >= step - 1e-9
    }

    /// The right-handed angle (radians) about the axis of where the ray
    /// meets the ring plane; nil when the ray runs along the plane, points
    /// away from it, or lands on the centre.
    func rayAngle(origin: SIMD3<Double>, direction: SIMD3<Double>) -> Double? {
        let denom = simd_dot(direction, axis)
        guard abs(denom) > 1e-9 else { return nil }
        let t = simd_dot(center - origin, axis) / denom
        guard t >= 0, t.isFinite else { return nil }
        let p = origin + direction * t - center
        // e2 = axis x radial: a right-handed turn about the axis takes the
        // radial toward it.
        let e2 = simd_cross(axis, radial)
        let x = simd_dot(p, radial), y = simd_dot(p, e2)
        guard x * x + y * y > 1e-18 else { return nil }
        return atan2(y, x)
    }

    static func anyPerpendicular(to a: SIMD3<Double>) -> SIMD3<Double> {
        let other: SIMD3<Double> = abs(a.x) < 0.9 ? SIMD3(1, 0, 0) : SIMD3(0, 1, 0)
        return simd_normalize(simd_cross(a, other))
    }
}
