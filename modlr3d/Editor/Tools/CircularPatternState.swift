//
//  CircularPatternState.swift
//  modlr3d
//
//  The Circular Pattern tool's values and rules as a plain value: the source
//  bodies, the 3D pivot centre, the rotation axis (one of the three orthogonal
//  planes, a construction axis or a recorded line), angle type (Total or
//  Spacing), signed angle in degrees, quantity, orientation (Rotated or
//  Uniform), and optional boolean result. No document, no view model, so every
//  rule here is unit-tested on its own.
//

import Foundation
import simd

nonisolated struct CircularPatternState: Equatable, Sendable {
    enum Status: Equatable {
        case noBodies
        case needsQuantity
        case needsAngle
        /// Subtract or Intersect with no body to act on.
        case needsTargets(BooleanIntent.Op)
        case ready(bodies: Int)
    }

    static let worldAxes: [SIMD3<Double>] = [SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1)]

    var sources: [BodyID]
    /// New Body, or what the originals and copies do to `targets`.
    var op: BooleanIntent.Op = .newBody
    /// The bodies a result acts on. Remembered, and ignored, under New Body.
    /// Subtract and Intersect may act on a source too, with its copies.
    /// Losing the last one a result needs makes it what the next tap fills.
    var targets: [BodyID] = [] {
        didSet { if !oldValue.isEmpty, lacksTargets { pickingTargets = true } }
    }
    /// A tap on a new body fills `targets`, not `sources`.
    var pickingTargets = false
    /// A tap in the viewport places `center` (or picks a construction axis).
    var pickingCenter = false

    /// Pivot point on the rotation axis, world space.
    var center: SIMD3<Double>
    /// Unit rotation axis, world space.
    var axis: SIMD3<Double>
    /// Active orthogonal world ring (0=X, 1=Y, 2=Z), or nil before a ring is
    /// activated or when using a non-world construction/recorded axis.
    var activeRing: Int?
    /// A construction axis chosen for this pattern, or nil.
    var constructionAxisID: ConstructionAxisID?

    /// Total (first→last, or 360° full ring) or Spacing (adjacent step).
    var angleType: PatternDirection.DistanceType = .total
    /// Signed angle in degrees.
    var angleDegrees: Double = 0
    /// Total instances, original included.
    var count: Int = 1
    /// True = Rotated (copies spin with the ring); false = Uniform (keep orientation).
    var rotateInstances: Bool = true

    init(
        sources: [BodyID],
        center: SIMD3<Double>,
        axis: SIMD3<Double> = SIMD3(0, 0, 1),
        activeRing: Int? = nil,
        constructionAxisID: ConstructionAxisID? = nil,
        angleType: PatternDirection.DistanceType = .total,
        angleDegrees: Double = 0,
        count: Int = 1,
        rotateInstances: Bool = true
    ) {
        self.sources = sources
        self.center = center
        self.axis = simd_length(axis) > 1e-12 ? simd_normalize(axis) : SIMD3(0, 0, 1)
        self.activeRing = activeRing
        self.constructionAxisID = constructionAxisID
        self.angleType = angleType
        self.angleDegrees = angleDegrees
        self.count = count
        self.rotateInstances = rotateInstances
    }

    /// A fresh tool: every selected body, pivot at their combined centre,
    /// Total 0°, 1×, Rotated, with all three orthogonal rings ready to drag.
    static func opening(sources: [BodyID], center: SIMD3<Double>) -> CircularPatternState {
        CircularPatternState(sources: sources, center: center)
    }

    // MARK: Values

    var isUsed: Bool { count > 1 }

    /// Whether a single active ring (with orbit guide and badges) should show
    /// instead of the three orthogonal idle rings. Returning to 0° restores the
    /// complete 3-ring gizmo (unless a non-world construction axis is selected).
    var showsActiveRing: Bool {
        abs(angleDegrees) > 1e-9 || (constructionAxisID != nil && activeRing == nil)
    }

    /// The octant signs `(±1, ±1, ±1)` pointing from `center` toward `eye`,
    /// so the three orthogonal idle rings always face the camera as it orbits.
    static func cameraFacingOctant(eye: SIMD3<Double>?, center: SIMD3<Double>) -> SIMD3<Double> {
        guard let eye else { return SIMD3(1, 1, 1) }
        let v = eye - center
        return SIMD3(v.x >= 0 ? 1 : -1, v.y >= 0 ? 1 : -1, v.z >= 0 ? 1 : -1)
    }

    /// Radial direction in world plane `axisIndex` (0=X, 1=Y, 2=Z) facing `eye`.
    static func facingRadial(forWorldAxis axisIndex: Int, eye: SIMD3<Double>?,
                             center: SIMD3<Double>) -> SIMD3<Double> {
        let s = cameraFacingOctant(eye: eye, center: center)
        switch axisIndex {
        case 0: return simd_normalize(SIMD3(0, s.y, s.z))
        case 1: return simd_normalize(SIMD3(s.x, 0, s.z))
        default: return simd_normalize(SIMD3(s.x, s.y, 0))
        }
    }

    var maxQuantity: Int {
        PatternKit.maxCircularQuantity(bodyCount: max(1, sources.count))
    }

    mutating func setCenter(_ point: SIMD3<Double>) {
        guard point.x.isFinite, point.y.isFinite, point.z.isFinite else { return }
        center = point
        constructionAxisID = nil
        pickingCenter = false
    }

    mutating func setWorldAxis(_ index: Int) {
        guard Self.worldAxes.indices.contains(index) else { return }
        axis = Self.worldAxes[index]
        activeRing = index
        constructionAxisID = nil
    }

    mutating func setAxis(_ direction: SIMD3<Double>, center newCenter: SIMD3<Double>? = nil,
                          constructionAxisID: ConstructionAxisID? = nil) {
        guard simd_length(direction) > 1e-12 else { return }
        let unit = simd_normalize(direction)
        axis = unit
        if let newCenter, newCenter.x.isFinite, newCenter.y.isFinite, newCenter.z.isFinite {
            center = newCenter
        }
        self.constructionAxisID = constructionAxisID
        activeRing = constructionAxisID == nil ? Self.matchingWorldAxis(unit) : nil
    }

    mutating func setAngle(_ degrees: Double, dragging: Bool = false) {
        guard degrees.isFinite else { return }
        angleDegrees = degrees
        if abs(degrees) <= 1e-9 {
            if !dragging { resetToIdleRing() }
            return
        }
        if activeRing == nil, constructionAxisID == nil {
            activeRing = Self.matchingWorldAxis(axis) ?? 1
        }
    }

    /// Returning to 0° restores the complete 3-ring gizmo and idle 1× state.
    mutating func resetToIdleRing() {
        guard abs(angleDegrees) <= 1e-9 else { return }
        if constructionAxisID == nil {
            activeRing = nil
        }
        count = 1
    }

    mutating func setCount(_ value: Int) {
        count = min(max(1, value), maxQuantity)
        if count > 1, activeRing == nil, constructionAxisID == nil {
            activeRing = Self.matchingWorldAxis(axis) ?? 1
        }
    }

    /// Switching keeps the number and changes what it means.
    mutating func setAngleType(_ type: PatternDirection.DistanceType) {
        angleType = type
    }

    mutating func setRotateInstances(_ rotate: Bool) {
        rotateInstances = rotate
    }

    /// A drag starts on one of the three orthogonal rings (0=X, 1=Y, 2=Z), or
    /// on the active ring (`ringIndex == nil` when using a custom/construction
    /// axis). An unused pattern (1×) bumps to 3× so copies appear at once.
    mutating func beginRingDrag(_ ringIndex: Int?) {
        pickingCenter = false
        if let ringIndex, Self.worldAxes.indices.contains(ringIndex) {
            axis = Self.worldAxes[ringIndex]
            activeRing = ringIndex
            constructionAxisID = nil
        }
        if count == 1 {
            count = min(3, maxQuantity)
        }
    }

    /// Add `id` to the sources, or take it out if it is one. Either way it
    /// leaves the targets.
    mutating func toggleSource(_ id: BodyID) {
        targets.removeAll { $0 == id }
        if let i = sources.firstIndex(of: id) {
            sources.remove(at: i)
        } else {
            sources.append(id)
            clampCounts()
        }
    }

    var hasResult: Bool { op != .newBody }

    /// The result choice. Leaving New Body with no targets takes `touching`
    /// and starts filling the targets; back to New Body fills the sources.
    mutating func setOp(_ next: BooleanIntent.Op, touching: [BodyID]) {
        guard next != op else { return }
        let wasNewBody = op == .newBody
        op = next
        if next == .union { targets.removeAll(where: sources.contains) }
        if next == .newBody {
            pickingTargets = false
            return
        }
        if wasNewBody, targets.isEmpty { targets = touching.filter { !sources.contains($0) } }
        if wasNewBody || lacksTargets { pickingTargets = true }
    }

    private var lacksTargets: Bool { targets.isEmpty && (op == .subtract || op == .intersect) }

    /// A tap on a body: a source or target leaves its list; a new body joins
    /// the list being filled (the sources while there are none). While the
    /// targets of a Subtract or Intersect are filled, a source is a body like
    /// any other.
    mutating func tap(_ id: BodyID) {
        if sources.contains(id), !pickingTargets || (op != .subtract && op != .intersect) {
            toggleSource(id)
        } else if hasResult, let i = targets.firstIndex(of: id) {
            targets.remove(at: i)
        } else if sources.isEmpty || !hasResult || !pickingTargets {
            toggleSource(id)
        } else {
            targets.append(id)
        }
    }

    /// Drop sources and targets that no longer exist.
    mutating func keepSources(where exists: (BodyID) -> Bool) {
        sources.removeAll { !exists($0) }
        targets.removeAll { !exists($0) }
    }

    /// The result a step records: nil for New Body.
    func result(ref: (BodyID) -> BodyRef?) -> BooleanIntent? {
        guard hasResult else { return nil }
        return BooleanIntent(op: op, resolvedTargets: targets.compactMap(ref))
    }

    /// Bring quantity back within the limit.
    mutating func clampCounts() {
        count = min(max(1, count), maxQuantity)
    }

    var instanceCount: Int { max(1, count) }

    /// Bodies the result has, originals included.
    var totalBodies: Int { PatternKit.saturatingProduct([sources.count, instanceCount]) }

    var status: Status {
        if sources.isEmpty { return .noBodies }
        if count < 2 { return .needsQuantity }
        if abs(angleDegrees) <= 1e-9 { return .needsAngle }
        switch op {
        case .newBody: return .ready(bodies: totalBodies)
        case .union: return .ready(bodies: 1)
        case .subtract, .intersect: return targets.isEmpty ? .needsTargets(op) : .ready(bodies: targets.count)
        }
    }

    var canApply: Bool {
        if case .ready = status { return true }
        return false
    }

    // MARK: Spec

    var spec: PatternSpec {
        PatternSpec(
            kind: .circular,
            axis: axis,
            center: center,
            count: count,
            totalAngle: angleDegrees * .pi / 180,
            rotateInstances: rotateInstances,
            angleType: angleType == .spacing ? .spacing : nil
        )
    }

    /// The tool filled from a recorded circular step.
    static func from(spec: PatternSpec, sources: [BodyID], result: BooleanIntent? = nil) -> CircularPatternState {
        let unit = simd_length(spec.axis) > 1e-12 ? simd_normalize(spec.axis) : SIMD3(0, 0, 1)
        var state = CircularPatternState(
            sources: sources,
            center: spec.center,
            axis: unit,
            activeRing: matchingWorldAxis(unit),
            angleType: spec.circularAngleType,
            angleDegrees: spec.totalAngle * 180 / .pi,
            count: max(1, spec.count),
            rotateInstances: spec.rotateInstances
        )
        if let result, result.op != .newBody {
            state.op = result.op
            state.targets = result.resolvedTargets.map(\.bodyID)
        }
        return state
    }

    static func matchingWorldAxis(_ direction: SIMD3<Double>) -> Int? {
        guard simd_length(direction) > 1e-12 else { return nil }
        let unit = simd_normalize(direction)
        return worldAxes.firstIndex { simd_distance($0, unit) < 1e-9 }
    }
}

/// What the tool pill says for Circular Pattern.
nonisolated enum CircularPatternText {
    static func status(_ status: CircularPatternState.Status) -> BodyToolText.Status {
        switch status {
        case .noBodies: BodyToolText.Status(text: L("Tap a body to pattern"), isFailure: true)
        case .needsQuantity: BodyToolText.Status(text: L("Set a quantity of 2 or more"), isFailure: true)
        case .needsAngle: BodyToolText.Status(text: L("Set an angle"), isFailure: true)
        case let .needsTargets(op):
            BodyToolText.Status(text: op == .intersect
                                    ? BooleanToolText.emptyList(.intersect, primary: false)
                                    : BooleanToolText.emptyList(.subtract, primary: true),
                                isFailure: true)
        case let .ready(n): BodyToolText.Status(text: LCount(n, one: "\(n) body", other: "\(n) bodies"),
                                                isFailure: false)
        }
    }

    static var title: String { L("Pattern – Circular") }
    static var instruction: String { L("Drag the center or a ring to pattern") }
    static var pickCenterInstruction: String { L("Tap a point or axis for the center") }
}
