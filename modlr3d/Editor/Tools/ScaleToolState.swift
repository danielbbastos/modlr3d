//
//  ScaleToolState.swift
//  modlr3d
//
//  Pure-value state for the interactive Scale tool: uniform and non-uniform
//  scaling about a draggable pivot, Copy toggle, inline factor editing, drag
//  math, and status/instruction text. Testable without an editor.
//

import Foundation
import simd

nonisolated struct ScaleToolState: Equatable, Sendable {
    enum ScaleMode: String, CaseIterable, Equatable, Sendable {
        case uniform
        case nonUniform

        var title: String {
            switch self {
            case .uniform: L("Uniform")
            case .nonUniform: L("Non-uniform")
            }
        }
    }

    enum ScaleTarget: Equatable, Sendable {
        case bodies([BodyID])
        case plane(ConstructionPlaneID)
    }

    var target: ScaleTarget
    var mode: ScaleMode = .uniform
    /// Per-axis scale factors (in `.uniform` mode all three stay equal).
    var factors: SIMD3<Double> = SIMD3(1, 1, 1)
    /// Starting pivot (bounds center of the selection / plane origin).
    var defaultPivot: SIMD3<Double>
    /// Active pivot that scaling happens about.
    var pivot: SIMD3<Double>
    /// Highlighted arrow axis: 0 = X, 1 = Y (default uniform), 2 = Z.
    var activeAxis: Int = 1
    /// When true, committing scales a duplicate and keeps the original.
    var copy = false
    /// When non-nil, the factor pill on that axis is showing its text field.
    var editingAxis: Int?
    /// Non-nil when a factor is invalid or preview/commit cannot proceed.
    var failureMessage: String?

    init(
        target: ScaleTarget,
        mode: ScaleMode = .uniform,
        factors: SIMD3<Double> = SIMD3(1, 1, 1),
        pivot: SIMD3<Double>,
        copy: Bool = false
    ) {
        self.target = target
        self.mode = mode
        self.factors = factors
        self.defaultPivot = pivot
        self.pivot = pivot
        self.copy = copy
    }

    var uniformFactor: Double { factors[activeAxis] }

    var isUniform: Bool {
        abs(factors.x - factors.y) < 1e-6 && abs(factors.y - factors.z) < 1e-6
    }

    var isPivotOffset: Bool {
        simd_length(pivot - defaultPivot) > 1e-3
    }

    var hasChange: Bool {
        abs(factors.x - 1) > 1e-6 || abs(factors.y - 1) > 1e-6 || abs(factors.z - 1) > 1e-6
    }

    var canApply: Bool {
        factors.x > 0.001 && factors.y > 0.001 && factors.z > 0.001
            && (hasChange || copy) && failureMessage == nil
    }

    var supportsNonUniform: Bool {
        if case .bodies = target { return true }
        return false
    }

    mutating func setFactor(_ value: Double, axis: Int) {
        let clampedAxis = min(max(axis, 0), 2)
        activeAxis = clampedAxis
        guard value.isFinite, value > 0.001 else {
            failureMessage = L("Scale factor must be greater than 0.001.")
            return
        }
        failureMessage = nil
        if mode == .uniform || !supportsNonUniform {
            factors = SIMD3(repeating: value)
        } else {
            factors[clampedAxis] = value
        }
    }

    mutating func setMode(_ nextMode: ScaleMode) {
        guard supportsNonUniform || nextMode == .uniform else { return }
        mode = nextMode
        if nextMode == .uniform {
            let value = max(0.002, factors[activeAxis])
            factors = SIMD3(repeating: value)
            activeAxis = 1
        }
        failureMessage = nil
    }

    mutating func resetPivot() {
        pivot = defaultPivot
    }

    /// How far from the pivot an arrow sits: `restOffset` at 1×, and in
    /// proportion to its factor from there, so it follows the finger and
    /// carries its dashed line with it. Stops short of the pivot, where it
    /// could no longer be told from the pivot dot.
    static func arrowOffset(factor: Double, restOffset: Double) -> Double {
        restOffset * max(factor, 0.35)
    }

    /// Maps a signed drag distance along a scale arrow into a smooth, clamped
    /// scale factor with gentle snap near `1.0`. `referenceSize` is the drag
    /// that adds 1× (the arrow's rest offset, see `arrowOffset`).
    static func factor(
        forDragDelta delta: Double,
        referenceSize: Double,
        baseFactor: Double
    ) -> Double {
        let ref = max(referenceSize, 1.0)
        let raw = baseFactor + delta / ref
        let clamped = min(max(raw, 0.01), 1000.0)
        if abs(clamped - 1.0) < 0.03 { return 1.0 }
        return (clamped * 100.0).rounded() / 100.0
    }
}

nonisolated enum ScaleToolText {
    static var title: String { L("Scale") }

    static func status(state: ScaleToolState) -> BodyToolText.Status? {
        if let failure = state.failureMessage, !failure.isEmpty {
            return BodyToolText.Status(text: failure, isFailure: true)
        }
        switch state.target {
        case .bodies(let ids):
            let count = ids.count
            return BodyToolText.Status(
                text: LCount(count, one: "\(count) body", other: "\(count) bodies"),
                isFailure: false
            )
        case .plane:
            return BodyToolText.Status(text: L("1 plane"), isFailure: false)
        }
    }

    static func instruction(state: ScaleToolState) -> String {
        if state.mode == .nonUniform && state.supportsNonUniform {
            return L("Drag an axis arrow to scale, or drag the center to move the pivot")
        }
        return L("Drag the arrow to scale, or drag the center to move the pivot")
    }

    static func formatFactor(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...2))) + "×"
    }

    static func arrowBadgeLabel(axisName: String, factor: Double, mode: ScaleToolState.ScaleMode) -> String {
        let value = formatFactor(factor)
        return mode == .nonUniform ? "\(axisName): \(value)" : value
    }
}
