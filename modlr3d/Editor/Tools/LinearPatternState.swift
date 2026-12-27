//
//  LinearPatternState.swift
//  modlr3d
//
//  The Linear Pattern tool's values and rules as a plain value: the source
//  bodies and three directions (line, grid, block), each with its own axis,
//  distance type, signed distance and quantity. No document, no view model,
//  so every rule here is unit-tested on its own.
//

import Foundation
import simd

nonisolated struct LinearPatternState: Equatable, Sendable {
    struct Direction: Equatable, Sendable {
        /// Unit world direction the copies step along.
        var axis: SIMD3<Double>
        /// A construction axis chosen for this direction (its line is in
        /// `axis`), or nil for a world axis or a recorded line.
        var constructionAxisID: ConstructionAxisID?
        var distanceType: PatternDirection.DistanceType = .spacing
        /// Signed: negative steps the other way. Millimetres.
        var distance: Double = 0
        /// Instances along this direction, the original included.
        var count: Int = 1

        var isUsed: Bool { count > 1 }

        var pattern: PatternDirection {
            PatternDirection(axis: axis, distanceType: distanceType, distance: distance, count: count)
        }
    }

    enum Status: Equatable {
        case noBodies
        case needsDistance
        case needsQuantity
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
    /// Losing the last one a result needs makes it what the next tap fills, as
    /// the status line then asks for.
    var targets: [BodyID] = [] {
        didSet { if !oldValue.isEmpty, lacksTargets { pickingTargets = true } }
    }
    /// A tap on a new body fills `targets`, not `sources`.
    var pickingTargets = false
    /// Always three, in slot order.
    var directions: [Direction]
    /// The arrow lit blue: the one last dragged, tapped or typed.
    var active: Int = 0

    init(sources: [BodyID], directions: [Direction]) {
        self.sources = sources
        self.directions = directions
    }

    /// A fresh tool: every selected body, direction 1 along X at 3× Spacing
    /// by `spacing`, Y and Z at 0 mm, 1×.
    static func opening(sources: [BodyID], spacing: Double) -> LinearPatternState {
        var dirs = worldAxes.map { Direction(axis: $0) }
        dirs[0].distance = spacing
        dirs[0].count = 3
        var state = LinearPatternState(sources: sources, directions: dirs)
        state.clampCounts()
        return state
    }

    // MARK: Values

    /// The largest quantity direction `index` may take within the limit.
    func maxQuantity(_ index: Int) -> Int {
        PatternKit.maxQuantity(forDirection: index, of: directions.map(\.pattern), bodyCount: max(1, sources.count))
    }

    mutating func setDistance(_ index: Int, _ value: Double) {
        guard directions.indices.contains(index), value.isFinite else { return }
        directions[index].distance = value
        active = index
    }

    mutating func setCount(_ index: Int, _ value: Int) {
        guard directions.indices.contains(index) else { return }
        directions[index].count = min(max(1, value), maxQuantity(index))
        active = index
    }

    /// Switching keeps the number and changes what it means.
    mutating func setDistanceType(_ index: Int, _ type: PatternDirection.DistanceType) {
        guard directions.indices.contains(index) else { return }
        directions[index].distanceType = type
        active = index
    }

    mutating func setAxis(_ index: Int, _ axis: SIMD3<Double>, constructionAxisID: ConstructionAxisID? = nil) {
        guard directions.indices.contains(index), simd_length(axis) > 1e-12 else { return }
        directions[index].axis = simd_normalize(axis)
        directions[index].constructionAxisID = constructionAxisID
        active = index
    }

    /// A drag starts on an arrow: it becomes active, and a direction at 1×
    /// goes to 3× (fewer if the limit says so) so the drag shows copies.
    /// `resting` is the distance that puts a used arrow where the unused one
    /// rests, so the first copy starts under the finger.
    mutating func beginDrag(_ index: Int, resting: Double) {
        guard directions.indices.contains(index) else { return }
        active = index
        if directions[index].count == 1 {
            directions[index].count = min(3, maxQuantity(index))
            directions[index].distance = resting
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
        // A Union joins its sources as it is.
        if next == .union { targets.removeAll(where: sources.contains) }
        if next == .newBody {
            pickingTargets = false
            return
        }
        if wasNewBody, targets.isEmpty { targets = touching.filter { !sources.contains($0) } }
        if wasNewBody || lacksTargets { pickingTargets = true }
    }

    /// Subtract and Intersect act on something; a Union can join the copies alone.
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

    /// Bring every quantity back within the limit, last directions first.
    mutating func clampCounts() {
        for i in directions.indices.reversed() {
            directions[i].count = min(max(1, directions[i].count), maxQuantity(i))
        }
    }

    /// X, Y and Z, each in its own slot, as the tool opens. Anything else
    /// needs the Axis rows to say, and change, what each direction runs along.
    var hasDefaultAxes: Bool {
        zip(directions, Self.worldAxes).allSatisfy { simd_distance($0.axis, $1) < 1e-9 }
    }

    var instanceCount: Int { PatternKit.saturatingProduct(directions.map { max(1, $0.count) }) }

    /// Bodies the result has, originals included.
    var totalBodies: Int { PatternKit.saturatingProduct([sources.count, instanceCount]) }

    var status: Status {
        if sources.isEmpty { return .noBodies }
        if directions.contains(where: { $0.isUsed && abs($0.distance) < 1e-9 }) { return .needsDistance }
        if !directions.contains(where: \.isUsed) { return .needsQuantity }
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
        PatternSpec(kind: .linear, directions: directions.map(\.pattern))
    }

    /// The tool filled from a recorded linear step. A step with
    /// `directions` fills the slots in order, and the slots it leaves take
    /// the world axes it does not use, so all three stay reachable; an older
    /// one-direction step lands in the X, Y or Z slot its line runs along
    /// (keeping its own vector, so it is written back exactly), else slot 1.
    static func from(spec: PatternSpec, sources: [BodyID], result: BooleanIntent? = nil) -> LinearPatternState {
        var dirs = worldAxes.map { Direction(axis: $0) }
        if let recorded = spec.directions {
            for (i, d) in recorded.prefix(3).enumerated() {
                dirs[i] = Direction(axis: d.axis, distanceType: d.distanceType, distance: d.distance, count: d.count)
            }
            let taken = recorded.prefix(3).filter { simd_length($0.axis) > 1e-12 }.map { simd_normalize($0.axis) }
            let unused = worldAxes.filter { axis in
                !taken.contains { abs(abs(simd_dot($0, axis)) - 1) < 1e-9 }
            }
            for (i, axis) in zip(dirs.indices.dropFirst(recorded.count), unused) { dirs[i].axis = axis }
        } else {
            let unit = simd_length(spec.axis) > 1e-12 ? simd_normalize(spec.axis) : SIMD3(1, 0, 0)
            let slot = worldAxes.firstIndex { abs(abs(simd_dot($0, unit)) - 1) < 1e-9 } ?? 0
            dirs[slot] = Direction(axis: spec.axis, distanceType: .spacing, distance: spec.spacing, count: spec.count)
        }
        var state = LinearPatternState(sources: sources, directions: dirs)
        if let result, result.op != .newBody {
            state.op = result.op
            state.targets = result.resolvedTargets.map(\.bodyID)
        }
        return state
    }

    // MARK: Arrows

    /// Signed distance from the sources' centre to the arrow's middle along
    /// its axis. An unused arrow rests at `rest`; a used one sits `margin`
    /// past the first copy (Spacing) or the last (Total), the way the
    /// distance's sign goes, so a drag moves it 1:1 without a jump.
    func arrowOffset(_ index: Int, rest: Double, margin: Double) -> Double {
        let d = directions[index]
        guard d.isUsed else { return rest }
        let sign: Double = d.distance < 0 ? -1 : 1
        return d.distance + sign * margin
    }

    /// The way the arrow points: along the axis, or against it when the
    /// distance is negative.
    func arrowDirection(_ index: Int) -> SIMD3<Double> {
        let d = directions[index]
        return d.isUsed && d.distance < 0 ? -d.axis : d.axis
    }

    // MARK: Commit

    /// Sources a history step can replay (`owned`) and the rest, which are
    /// copied as plain geometry in the same undo. Order is kept.
    static func partition(_ sources: [BodyID], isOwned: (BodyID) -> Bool) -> (owned: [BodyID], plain: [BodyID]) {
        (sources.filter(isOwned), sources.filter { !isOwned($0) })
    }
}

/// What the tool pill says for Linear Pattern.
nonisolated enum LinearPatternText {
    static func status(_ status: LinearPatternState.Status) -> BodyToolText.Status {
        switch status {
        case .noBodies: BodyToolText.Status(text: L("Tap a body to pattern"), isFailure: true)
        case .needsDistance: BodyToolText.Status(text: L("Set a distance"), isFailure: true)
        case .needsQuantity: BodyToolText.Status(text: L("Set a quantity of 2 or more"), isFailure: true)
        case let .needsTargets(op):
            BodyToolText.Status(text: op == .intersect
                                    ? BooleanToolText.emptyList(.intersect, primary: false)
                                    : BooleanToolText.emptyList(.subtract, primary: true),
                                isFailure: true)
        case let .ready(n): BodyToolText.Status(text: LCount(n, one: "\(n) body", other: "\(n) bodies"),
                                                isFailure: false)
        }
    }

    static var title: String { L("Pattern – Linear") }
    static var instruction: String { L("Drag an arrow to space the copies") }
}
