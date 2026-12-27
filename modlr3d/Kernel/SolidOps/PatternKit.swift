//
//  PatternKit.swift
//  modlr3d
//
//  Pattern math (spec §1.11 sketch patterns, §5.7 3D patterns): pure
//  instance-transform generation for linear and circular patterns. The first
//  instance is always the ORIGINAL (identity) — spec §1.11 says to constrain
//  the first copy, never the last, so instance 0 must stay put.
//

import Foundation
import simd

/// Rigid 2D transform in sketch-plane coordinates: rotate by `rotation`
/// (radians, CCW) about `pivot`, then translate.
nonisolated struct SketchPatternTransform: Equatable, Sendable {
    var translation: SIMD2<Double> = .zero
    var rotation: Double = 0
    var pivot: SIMD2<Double> = .zero

    static let identity = SketchPatternTransform()

    func apply(_ p: SIMD2<Double>) -> SIMD2<Double> {
        let cosR = cos(rotation)
        let sinR = sin(rotation)
        let d = p - pivot
        let rotated = SIMD2(d.x * cosR - d.y * sinR, d.x * sinR + d.y * cosR)
        return pivot + rotated + translation
    }
}

nonisolated enum PatternKit {

    // MARK: - 3D transforms

    /// Linear pattern deltas along one, two, or three axes (spec §5.7).
    /// `spacing` is the adjacent-center distance along the (normalized)
    /// direction. Instance order varies the first direction fastest; the
    /// first element is always `.identity`.
    static func linearTransforms(
        direction: SIMD3<Double>,
        spacing: Double,
        count: Int,
        secondDirection: SIMD3<Double>? = nil,
        secondSpacing: Double = 0,
        secondCount: Int = 1,
        thirdDirection: SIMD3<Double>? = nil,
        thirdSpacing: Double = 0,
        thirdCount: Int = 1
    ) -> [Transform3D] {
        let step1 = unitOrZero(direction) * spacing
        let step2 = unitOrZero(secondDirection ?? .zero) * secondSpacing
        let step3 = unitOrZero(thirdDirection ?? .zero) * thirdSpacing
        var result: [Transform3D] = []
        for k in 0..<max(1, thirdCount) {
            for j in 0..<max(1, secondCount) {
                for i in 0..<max(1, count) {
                    var t = Transform3D.identity
                    t.translation = step1 * Double(i) + step2 * Double(j) + step3 * Double(k)
                    result.append(t)
                }
            }
        }
        return result
    }

    /// Most bodies a single pattern step may produce (sources × positions).
    /// Shared by the tool and the assistant so neither can exceed the other.
    static let maxPatternResult = 1000

    /// Every instance transform for `spec`; element 0 is identity. Linear
    /// varies the first direction fastest, then the second, then the third.
    /// `referencePoint` is the sources' world bounds centre, used by circular
    /// Uniform (`rotateInstances: false`) to orbit copies without spinning them.
    /// Silly stored values (count ≤ 0, zero or NaN axis, NaN distance) fall
    /// back to "no step" rather than producing bad placements.
    static func transforms(for spec: PatternSpec, referencePoint: SIMD3<Double> = .zero) -> [Transform3D] {
        switch spec.kind {
        case .circular:
            let angle = spec.totalAngle.isFinite ? spec.totalAngle : 0
            return circularTransforms(
                center: finiteOrZero(spec.center), axis: spec.axis, count: clampedCount(spec.count),
                totalAngle: angle, rotateInstances: spec.rotateInstances,
                referencePoint: finiteOrZero(referencePoint), angleType: spec.circularAngleType)
        case .linear:
            let dirs = Array(spec.linearDirections.prefix(3))
            let counts = gridCounts(dirs)
            func axis(_ i: Int) -> SIMD3<Double>? { i < dirs.count ? dirs[i].axis : nil }
            func step(_ i: Int) -> Double {
                guard i < dirs.count else { return 0 }
                let s = dirs[i].step
                return s.isFinite ? s : 0
            }
            func count(_ i: Int) -> Int { counts[i] }
            return linearTransforms(
                direction: axis(0) ?? SIMD3(1, 0, 0), spacing: step(0), count: count(0),
                secondDirection: axis(1), secondSpacing: step(1), secondCount: count(1),
                thirdDirection: axis(2), thirdSpacing: step(2), thirdCount: count(2))
        case .alongPath:
            return pathTransforms(
                segments: spec.path ?? [],
                reverseDirection: spec.isPathReversed,
                count: clampedCount(spec.count),
                distanceType: spec.resolvedPathDistanceType,
                spacing: spec.spacing.isFinite ? spec.spacing : 0,
                rotateInstances: spec.rotateInstances,
                referencePoint: finiteOrZero(referencePoint))
        }
    }

    /// Grid index (i, j, k) of each element of `transforms(for:)` — the key
    /// that lets a copy keep its id when quantities change. Circular and
    /// along-path patterns use i.
    static func gridKeys(for spec: PatternSpec) -> [SIMD3<Int>] {
        switch spec.kind {
        case .circular, .alongPath:
            return (0..<clampedCount(spec.count)).map { SIMD3($0, 0, 0) }
        case .linear:
            let counts = gridCounts(Array(spec.linearDirections.prefix(3)))
            func count(_ i: Int) -> Int { counts[i] }
            var keys: [SIMD3<Int>] = []
            for k in 0..<count(2) { for j in 0..<count(1) { for i in 0..<count(0) { keys.append(SIMD3(i, j, k)) } } }
            return keys
        }
    }

    /// Output ids for a pattern step after an edit, so each copy keeps its id
    /// while its (source body, grid position) survives. Output order is: for
    /// each source, its instances 1..<instanceCount. Directions pair up as
    /// `matchedDirections` says; a new key gets a fresh id. Circular matches
    /// by instance index.
    static func remappedOutputIDs(
        oldSpec: PatternSpec, oldSources: [BodyID], oldOutputs: [BodyID],
        newSpec: PatternSpec, newSources: [BodyID],
        makeID: () -> BodyID = { BodyID() }
    ) -> [BodyID] {
        struct Key: Hashable { var source: BodyID; var index: SIMD3<Int> }
        // Old outputs keyed by (source, grid position).
        let oldKeys = gridKeys(for: oldSpec)
        var oldByKey: [Key: BodyID] = [:]
        var cursor = 0
        for source in oldSources {
            for key in oldKeys.dropFirst() {
                guard cursor < oldOutputs.count else { break }
                oldByKey[Key(source: source, index: key)] = oldOutputs[cursor]
                cursor += 1
            }
        }
        // Which old direction slot feeds each new slot (nil = new direction).
        var slotMap: [Int?] = [nil, nil, nil]
        if oldSpec.kind == .linear, newSpec.kind == .linear {
            slotMap = matchedDirections(old: Array(oldSpec.linearDirections.prefix(3)),
                                        new: Array(newSpec.linearDirections.prefix(3)))
        } else if oldSpec.kind == newSpec.kind {
            slotMap[0] = 0
        }
        // An old direction no new slot takes stays at index 0: only copies
        // that sat at its start survive.
        var result: [BodyID] = []
        for source in newSources {
            for key in gridKeys(for: newSpec).dropFirst() {
                var old = SIMD3<Int>(0, 0, 0)
                var valid = true
                for n in 0..<3 {
                    let v = key[n]
                    if let o = slotMap[n] { old[o] = v } else if v != 0 { valid = false }
                }
                if valid, let id = oldByKey[Key(source: source, index: old)] {
                    result.append(id)
                } else {
                    result.append(makeID())
                }
            }
        }
        return result
    }

    /// For each of three new direction slots, the old one its copies come
    /// from. Only directions with copies (a quantity above 1) pair up: an
    /// unused one has no ids to pass on, and must not stand in the way of
    /// one that has. Best match first: the same axis in the same slot, the
    /// same axis, the same slot (its axis was changed), then what is left in
    /// order.
    private static func matchedDirections(old: [PatternDirection], new: [PatternDirection]) -> [Int?] {
        var result: [Int?] = [nil, nil, nil]
        var free = old.indices.filter { old[$0].count > 1 }
        let rules: [(Int, Int) -> Bool] = [
            { $0 == $1 && sameAxis(old[$0].axis, new[$1].axis) },
            { sameAxis(old[$0].axis, new[$1].axis) },
            { $0 == $1 },
            { _, _ in true },
        ]
        for matches in rules {
            for n in new.indices where new[n].count > 1 && result[n] == nil {
                guard let at = free.firstIndex(where: { matches($0, n) }) else { continue }
                result[n] = free.remove(at: at)
            }
        }
        return result
    }

    /// Largest quantity direction `index` may take so sources × positions
    /// stays within `maxPatternResult`, given the other directions' counts.
    static func maxQuantity(forDirection index: Int, of directions: [PatternDirection], bodyCount: Int) -> Int {
        let others = directions.enumerated().filter { $0.offset != index }.map { max(1, $0.element.count) }
        return max(1, maxPatternResult / saturatingProduct(others + [max(1, bodyCount)]))
    }

    /// A typed number as a quantity in 1...maxPatternResult. `Int(_:)` traps
    /// on a value too large for it, or not a number.
    static func quantity(_ typed: Double) -> Int {
        guard !typed.isNaN else { return 1 }
        return Int(min(max(1, typed.rounded()), Double(maxPatternResult)))
    }

    /// A tidy default spacing for a body `extent` wide: extent × 1.2, rounded
    /// up to tenths of its leading power of ten, so copies never touch.
    static func defaultSpacing(extent: Double) -> Double {
        guard extent.isFinite, extent > 0 else { return 10 }
        let raw = extent * 1.2
        let unit = pow(10, floor(log10(raw))) / 10
        var tidy = (raw / unit - 1e-9).rounded(.up) * unit
        if tidy <= extent { tidy += unit }
        return tidy
    }

    /// Product that stops at `Int.max` instead of trapping on overflow.
    static func saturatingProduct(_ values: [Int]) -> Int {
        var result = 1
        for v in values {
            let (p, overflow) = result.multipliedReportingOverflow(by: v)
            if overflow { return Int.max }
            result = p
        }
        return result
    }

    /// Per-direction counts actually built, for three slots: each in
    /// 1...maxPatternResult and the whole grid within it too, so a damaged
    /// file cannot ask for a billion copies. Later directions give way first.
    /// `transforms(for:)` and `gridKeys(for:)` both use this, so ids still
    /// match positions.
    static func gridCounts(_ dirs: [PatternDirection]) -> [Int] {
        var counts: [Int] = []
        var used = 1
        for i in 0..<3 {
            let wanted = i < dirs.count ? clampedCount(dirs[i].count) : 1
            let c = max(1, min(wanted, maxPatternResult / used))
            counts.append(c)
            used *= c
        }
        return counts
    }

    private static func sameAxis(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Bool {
        let ua = unitOrZero(a), ub = unitOrZero(b)
        guard simd_length(ua) > 0.5, simd_length(ub) > 0.5 else { return false }
        return simd_length(ua - ub) < 1e-9
    }

    /// Stored counts may be anything; keep them in 1...maxPatternResult.
    private static func clampedCount(_ n: Int) -> Int { min(max(1, n), maxPatternResult) }

    private static func finiteOrZero(_ v: SIMD3<Double>) -> SIMD3<Double> {
        v.x.isFinite && v.y.isFinite && v.z.isFinite ? v : .zero
    }

    /// Largest quantity a circular pattern may take so sources × count stays
    /// within `maxPatternResult`.
    static func maxCircularQuantity(bodyCount: Int) -> Int {
        max(1, maxPatternResult / max(1, bodyCount))
    }

    /// Largest quantity a path pattern may take so sources × count stays
    /// within `maxPatternResult`.
    static func maxPathQuantity(bodyCount: Int) -> Int {
        max(1, maxPatternResult / max(1, bodyCount))
    }

    /// Pattern along a connected 3D curve path (`segments`, world space mm).
    /// Under `.spacing`, copies step by `spacing` in arc length along the path
    /// (extrapolating along the end tangent past an open path's ends, or
    /// wrapping modulo length on a closed loop). Under `.total`, copies spread
    /// evenly over the full path length (`L / (count - 1)` when open,
    /// `L / count` when closed so the last copy doesn't overlap the original).
    /// `rotateInstances == false` (Uniform) keeps orientation; `true` (Follow
    /// Path) transports copies rigidly about `referencePoint` using a
    /// rotation-minimizing (Bishop) frame so S-curves and straight segments
    /// never flip. Element 0 is always `.identity`.
    static func pathTransforms(
        segments: [SweepPathSegment],
        reverseDirection: Bool = false,
        count: Int,
        distanceType: PatternDirection.DistanceType = .spacing,
        spacing: Double = 0,
        rotateInstances: Bool = false,
        referencePoint: SIMD3<Double> = .zero
    ) -> [Transform3D] {
        let n = max(1, count)
        guard n > 1, let path = PatternPath(segments: segments, reverseDirection: reverseDirection) else {
            return Array(repeating: .identity, count: n)
        }
        let step: Double
        switch distanceType {
        case .total:
            step = path.isClosed ? path.totalLength / Double(n) : path.totalLength / Double(n - 1)
        case .spacing:
            step = spacing.isFinite ? spacing : 0
        }
        let ref = finiteOrZero(referencePoint)
        return (0..<n).map { i in
            if i == 0 { return .identity }
            let sample = path.sample(at: step * Double(i))
            let delta = sample.point - path.startPoint
            var t = Transform3D.identity
            if rotateInstances {
                t.rotation = sample.rotation
                t.translation = (ref + delta) - sample.rotation.act(ref)
            } else {
                t.translation = delta
            }
            return t
        }
    }

    /// Circular pattern about `axis` through `center` (spec §5.7). Under
    /// `.total` (default), if `totalAngle` is a full turn the step is
    /// `totalAngle / count` so the last instance doesn't coincide with the
    /// first; otherwise `totalAngle` is the first→last center-to-center sweep
    /// (`totalAngle / (count - 1)`). Under `.spacing`, `totalAngle` is the
    /// adjacent-instance angular step directly.
    /// `rotateInstances` (Rotated) spins each copy about the axis; Uniform
    /// keeps orientation, moving `referencePoint` along the circle instead.
    /// The first element is always `.identity`.
    static func circularTransforms(
        center: SIMD3<Double>,
        axis: SIMD3<Double>,
        count: Int,
        totalAngle: Double,
        rotateInstances: Bool,
        referencePoint: SIMD3<Double> = .zero,
        angleType: PatternDirection.DistanceType = .total
    ) -> [Transform3D] {
        let n = max(1, count)
        let step: Double
        switch angleType {
        case .total: step = angularStep(totalAngle: totalAngle, count: n)
        case .spacing: step = n > 1 ? totalAngle : 0
        }
        let unitAxis = unitOrZero(axis)
        guard simd_length(unitAxis) > 0.5 else {
            return Array(repeating: .identity, count: n)
        }
        return (0..<n).map { i in
            let q = simd_quatd(angle: step * Double(i), axis: unitAxis)
            var t = Transform3D.identity
            if rotateInstances {
                t.rotation = q
                t.translation = center - q.act(center)
            } else {
                t.translation = center + q.act(referencePoint - center) - referencePoint
            }
            return t
        }
    }

    // MARK: - Sketch-space (2D) transforms

    /// In-plane linear pattern (spec §1.11). Same conventions as the 3D
    /// variant: normalized directions, first instance identity, first
    /// direction varies fastest.
    static func linearSketchTransforms(
        direction: SIMD2<Double>,
        spacing: Double,
        count: Int,
        secondDirection: SIMD2<Double>? = nil,
        secondSpacing: Double = 0,
        secondCount: Int = 1
    ) -> [SketchPatternTransform] {
        let step1 = unitOrZero(direction) * spacing
        let step2 = unitOrZero(secondDirection ?? .zero) * secondSpacing
        var result: [SketchPatternTransform] = []
        for j in 0..<max(1, secondCount) {
            for i in 0..<max(1, count) {
                var t = SketchPatternTransform.identity
                t.translation = step1 * Double(i) + step2 * Double(j)
                result.append(t)
            }
        }
        return result
    }

    /// In-plane circular pattern about `center` (spec §1.11). Rotated spins
    /// each copy about `center`; Uniform keeps orientation and moves
    /// `referencePoint` along the circle. The first element is `.identity`.
    static func circularSketchTransforms(
        center: SIMD2<Double>,
        count: Int,
        totalAngle: Double,
        rotateInstances: Bool,
        referencePoint: SIMD2<Double> = .zero
    ) -> [SketchPatternTransform] {
        let n = max(1, count)
        let step = angularStep(totalAngle: totalAngle, count: n)
        return (0..<n).map { i in
            let angle = step * Double(i)
            var t = SketchPatternTransform.identity
            if rotateInstances {
                t.rotation = angle
                t.pivot = center
            } else {
                let cosA = cos(angle)
                let sinA = sin(angle)
                let d = referencePoint - center
                let rotated = SIMD2(d.x * cosA - d.y * sinA, d.x * sinA + d.y * cosA)
                t.translation = center + rotated - referencePoint
            }
            return t
        }
    }

    // MARK: - Entity instancing

    /// A transformed copy of `entity` with fresh IDs. Most entities map 1:1;
    /// an axis-aligned rect under a real rotation explodes into four lines
    /// (there is no rotated-rect case in `SketchEntity`).
    static func transformed(_ entity: SketchEntity, by t: SketchPatternTransform) -> [SketchEntity] {
        switch entity {
        case let .line(_, a, b):
            return [.line(id: UUID(), a: t.apply(a), b: t.apply(b))]
        case let .rect(_, lo, hi):
            if isPureTranslation(t) {
                return [.rect(id: UUID(), min: t.apply(lo), max: t.apply(hi))]
            }
            let corners = [
                lo, SIMD2(hi.x, lo.y), hi, SIMD2(lo.x, hi.y),
            ].map { t.apply($0) }
            return corners.indices.map { i in
                .line(id: UUID(), a: corners[i], b: corners[(i + 1) % corners.count])
            }
        case let .circle(_, center, radius):
            return [.circle(id: UUID(), center: t.apply(center), radius: radius)]
        case let .arc(_, center, radius, startAngle, endAngle):
            return [.arc(
                id: UUID(), center: t.apply(center), radius: radius,
                startAngle: startAngle + t.rotation, endAngle: endAngle + t.rotation
            )]
        case let .ellipse(_, center, radiusX, radiusY, rotation):
            return [.ellipse(
                id: UUID(), center: t.apply(center), radiusX: radiusX,
                radiusY: radiusY, rotation: rotation + t.rotation
            )]
        case let .polygon(_, center, radius, sides, rotation):
            return [.polygon(
                id: UUID(), center: t.apply(center), radius: radius,
                sides: sides, rotation: rotation + t.rotation
            )]
        case let .spline(_, points, closed):
            // Transforming the fit points transforms the curve exactly, for
            // rotation as well as translation — no explode needed.
            return [.spline(id: UUID(), points: points.map(t.apply), closed: closed)]
        }
    }

    // MARK: - Helpers

    /// Angular step between adjacent instances. A full ±360° total closes the
    /// ring (`totalAngle / count`, spec §1.11 "snapping to 360° near full
    /// turn"); anything else spreads first→last over `totalAngle`.
    private static func angularStep(totalAngle: Double, count: Int) -> Double {
        guard count > 1 else { return 0 }
        let fullTurn = abs(abs(totalAngle) - 2 * .pi) < 1e-9
        return fullTurn ? totalAngle / Double(count) : totalAngle / Double(count - 1)
    }

    private static func unitOrZero(_ v: SIMD3<Double>) -> SIMD3<Double> {
        let length = simd_length(v)
        return length > 1e-12 ? v / length : .zero
    }

    private static func unitOrZero(_ v: SIMD2<Double>) -> SIMD2<Double> {
        let length = simd_length(v)
        return length > 1e-12 ? v / length : .zero
    }

    private static func isPureTranslation(_ t: SketchPatternTransform) -> Bool {
        abs(sin(t.rotation)) < 1e-12 && cos(t.rotation) > 0
    }
}

/// Arc-length parameterized 3D path with rotation-minimizing (Bishop) frames,
/// used by `PatternKit.pathTransforms` and the live Pattern – Along Path tool.
nonisolated struct PatternPath: Sendable {
    struct Sample: Sendable {
        var segmentIndex: Int
        var u: Double
        var s: Double
        var point: SIMD3<Double>
        var tangent: SIMD3<Double>
        /// Minimal-twist rotation mapping `startTangent` to `tangent`.
        var rotation: simd_quatd
    }

    let segments: [SweepPathSegment]
    let samples: [Sample]
    let totalLength: Double
    let isClosed: Bool

    var startPoint: SIMD3<Double> { samples[0].point }
    var startTangent: SIMD3<Double> { samples[0].tangent }
    var endPoint: SIMD3<Double> { samples[samples.count - 1].point }
    var endTangent: SIMD3<Double> { samples[samples.count - 1].tangent }
    var endRotation: simd_quatd { samples[samples.count - 1].rotation }

    /// Closed-loop endpoint tolerance (mm).
    static let closedGap = 1e-4

    init?(segments rawSegments: [SweepPathSegment], reverseDirection: Bool = false) {
        let usable = rawSegments.filter(\.isUsable)
        guard !usable.isEmpty else { return nil }
        let ordered = reverseDirection ? usable.reversed().map { $0.reversed() } : usable

        var rawSamples: [(segIndex: Int, u: Double, pt: SIMD3<Double>, tangent: SIMD3<Double>?)] = []
        var cumulativeS = 0.0
        var lastPoint: SIMD3<Double>?

        for (segIndex, segment) in ordered.enumerated() {
            let curve = SweepCurve(segment)
            let params = Self.denseParameters(for: segment, curve: curve)
            for u in params {
                let pt = curve.point(u)
                let rawT = curve.tangent(u)
                let tLen = simd_length(rawT)
                let validT: SIMD3<Double>? = (rawT.x.isFinite && rawT.y.isFinite && rawT.z.isFinite && tLen > 1e-12)
                    ? rawT / tLen : nil
                if let prev = lastPoint {
                    cumulativeS += simd_distance(prev, pt)
                }
                rawSamples.append((segIndex, u, pt, validT))
                lastPoint = pt
            }
        }
        guard rawSamples.count >= 2, cumulativeS > 1e-9 else { return nil }

        // Resolve any leading degenerate/NaN tangents from the first valid
        // tangent or forward chord on the path, never an arbitrary world axis.
        var leadingTangent = rawSamples.compactMap(\.tangent).first
        if leadingTangent == nil {
            let p0 = rawSamples[0].pt
            if let next = rawSamples.dropFirst().first(where: { simd_distance($0.pt, p0) > 1e-12 }) {
                leadingTangent = simd_normalize(next.pt - p0)
            }
        }
        guard let fallbackTangent = leadingTangent else { return nil }

        var built: [Sample] = []
        built.reserveCapacity(rawSamples.count)
        var s = 0.0
        var currentRotation = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
        var prevPoint: SIMD3<Double>?
        var prevTangent: SIMD3<Double>?

        for entry in rawSamples {
            let tangent = entry.tangent ?? prevTangent ?? fallbackTangent
            if let prev = prevPoint {
                s += simd_distance(prev, entry.pt)
            }
            if let prevT = prevTangent {
                let dq = SweepLoftKit.rotation(from: prevT, to: tangent)
                currentRotation = simd_normalize(dq * currentRotation)
            }
            built.append(Sample(
                segmentIndex: entry.segIndex, u: entry.u, s: s,
                point: entry.pt, tangent: tangent, rotation: currentRotation))
            prevPoint = entry.pt
            prevTangent = tangent
        }
        guard built.count >= 2, s > 1e-9 else { return nil }
        self.segments = ordered
        self.samples = built
        self.totalLength = s
        self.isClosed = simd_distance(ordered[0].start, ordered[ordered.count - 1].end) <= Self.closedGap
    }

    /// Evaluate exact point, unit tangent, and RMF rotation at arc length `distance`.
    /// Open paths extrapolate linearly along the start/end tangent past `[0, totalLength]`;
    /// closed loops wrap modulo `totalLength`.
    func sample(at distance: Double) -> (point: SIMD3<Double>, tangent: SIMD3<Double>, rotation: simd_quatd) {
        guard distance.isFinite, totalLength > 1e-9 else {
            return (startPoint, startTangent, simd_quatd(ix: 0, iy: 0, iz: 0, r: 1))
        }
        let s: Double
        if isClosed {
            var wrapped = distance.truncatingRemainder(dividingBy: totalLength)
            if wrapped < 0 { wrapped += totalLength }
            if abs(wrapped - totalLength) <= 1e-12 { wrapped = 0 }
            s = wrapped
        } else if distance <= 0 {
            return (startPoint + startTangent * distance, startTangent, simd_quatd(ix: 0, iy: 0, iz: 0, r: 1))
        } else if distance >= totalLength {
            return (endPoint + endTangent * (distance - totalLength), endTangent, endRotation)
        } else {
            s = distance
        }

        // Binary search for the rightmost sample with sample.s <= s.
        var lo = 0
        var hi = samples.count - 1
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if samples[mid].s <= s { lo = mid } else { hi = mid }
        }
        // Advance past zero-length joint samples (segment boundaries share the same s).
        while lo + 1 < samples.count && samples[lo + 1].s <= s && samples[lo + 1].segmentIndex != samples[lo].segmentIndex {
            lo += 1
        }
        let a = samples[lo]
        let b = samples[min(lo + 1, samples.count - 1)]
        let span = b.s - a.s
        guard span > 1e-12, a.segmentIndex == b.segmentIndex else {
            return (a.point, a.tangent, a.rotation)
        }
        let alpha = min(max((s - a.s) / span, 0), 1)
        let u = a.u + (b.u - a.u) * alpha
        let curve = SweepCurve(segments[a.segmentIndex])
        let pt = curve.point(u)
        let rawT = curve.tangent(u)
        let t = simd_length(rawT) > 1e-12 ? simd_normalize(rawT) : a.tangent
        let rot = simd_normalize(SweepLoftKit.rotation(from: a.tangent, to: t) * a.rotation)
        return (pt, t, rot)
    }

    private static func denseParameters(for segment: SweepPathSegment, curve: SweepCurve) -> [Double] {
        switch segment.shape {
        case .line:
            return [0, 1]
        case .arc:
            let base = curve.parameters(maxTurn: 1.5 * .pi / 180)
            if base.count >= 17 { return base }
            let n = 16
            return (0...n).map { Double($0) / Double(n) }
        case .spline:
            let spans = max(1, (segment.points.count - 1) / 3)
            let stepsPerSpan = 32
            let total = spans * stepsPerSpan
            return (0...total).map { Double($0) / Double(total) }
        }
    }
}
