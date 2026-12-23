//
//  RevolvePitch.swift
//  modlr3d
//
//  A revolve read as a coil: turns and pitch (rise per turn) are another way
//  to enter the stored angle and elevation, never stored themselves.
//
//  turns = angle / 360 (signed: negative turns the other way)
//  pitch = elevation * 360 / |angle| (signed as the elevation; none at 0°)
//  angle = turns * 360, elevation = pitch * |turns|
//

import Foundation

nonisolated enum RevolvePitch {

    static func turns(angle: Double) -> Double { angle / 360 }

    /// Nil at angle 0, where any pitch gives the same (empty) revolve.
    static func pitch(angle: Double, elevation: Double) -> Double? {
        abs(angle) < 1e-9 ? nil : elevation * 360 / abs(angle)
    }

    /// The most turns at `pitch`: one either way when flat, as the angle is.
    static func maxTurns(pitch: Double) -> Double {
        pitch == 0 ? 1 : RevolveValidity.maxDegrees / 360
    }

    /// The (angle, elevation) for `turns` at `pitch`. The turns are clamped
    /// first, so the pitch still holds at the limit.
    static func revolve(turns: Double, pitch: Double) -> (angle: Double, elevation: Double) {
        let limit = maxTurns(pitch: pitch)
        let clamped = min(max(turns, -limit), limit)
        let elevation = pitch * abs(clamped)
        // No -0: a zero rise reads as flat.
        return (clamped * 360, elevation == 0 ? 0 : elevation)
    }
}
