//
//  GridScale.swift
//  openshape3d
//
//  The grid size and the step tool drags snap to (the reference app: dragging an
//  extrude, fillet or chamfer arrow moves in steps of the current grid size).
//
//  Grid sizes are always "round": 1 and 5 times a power of ten — 0.01, 0.05,
//  0.1, 0.5, 1, 5, 10, 50 mm … — never a linear 7 mm. Metric units share the
//  millimetre series (cm and m are decades of it); inches and feet use the
//  same series counted in inches, so an imperial grid reads 0.1", 0.5", 1",
//  5" … instead of 25.4 mm fractions.
//
//  Pure values: unit-testable without a session or a renderer.
//

import Foundation

nonisolated enum GridScale {
    /// How many minor cells the view's height holds at least: the size is
    /// the largest round step that still fits this many times (50–250
    /// cells). the reference app's density: a view ~100 mm tall shows a 1 mm grid.
    /// (10, then 20, left cells too big to slide and snap a sketch in.) The
    /// grid shader fades minor lines once cells get only a few points wide,
    /// so the dense end of each range reads as detail, not noise.
    static let cellsPerView: Double = 50

    /// Smallest and largest grid size, in the series' base unit.
    static let minimumSteps: Double = 0.01
    static let maximumSteps: Double = 1e6

    /// Millimetres in one base unit of the series: 1 (metric) or 25.4 (inch).
    static func baseMM(imperial: Bool) -> Double { imperial ? 25.4 : 1 }

    /// The round grid size (mm) for a view `viewHeightMM` tall.
    static func spacing(viewHeightMM: Double, imperial: Bool = false) -> Double {
        let base = baseMM(imperial: imperial)
        let target = max(viewHeightMM / base / cellsPerView, 1e-12)
        let decade = pow(10, floor(log10(target)))
        let round = target >= 5 * decade ? 5 * decade : decade
        return min(max(round, minimumSteps), maximumSteps) * base
    }

    /// `value` rounded to a whole number of `step`s. The result is cleaned to
    /// the step's own precision, so 0.1 steps give 0.3 and not
    /// 0.30000000000000004.
    static func snap(_ value: Double, step: Double) -> Double {
        guard step > 0, value.isFinite else { return value }
        let snapped = (value / step).rounded() * step
        let decimals = max(0, -Int(floor(log10(step))) + 2)
        let scale = pow(10, Double(min(decimals, 12)))
        return (snapped * scale).rounded() / scale
    }
}
