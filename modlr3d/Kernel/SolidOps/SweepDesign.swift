//
//  SweepDesign.swift
//  modlr3d
//
//  What the Sweep tool asks for: an exact path (lines, arcs, splines) plus
//  the profile position, orientation, twist, end scale and corner type. It is
//  stored on the sweep feature; older sweeps and helical ones have none.
//
//  `SweepLayout` turns a design, a profile and its plane into sections along
//  the path. The preview mesh (`ApproximateSweep`) and the exact solid
//  (`SweepSolidKit`) are both built from it, so they agree.
//

import Foundation
import simd

// MARK: - Design

/// Where along the path the profile sits.
nonisolated enum SweepPosition: String, Codable, Hashable, Sendable, CaseIterable {
    /// The path's crossing of the profile plane, else its closest end.
    case auto
    case pathIntersection
    case closestPoint
    case closestEndpoint
}

nonisolated enum SweepOrientation: String, Codable, Hashable, Sendable, CaseIterable {
    /// Sections turn with the path and stay square to it.
    case normalToPath
    /// Sections keep the profile's own orientation.
    case parallelToProfile
}

nonisolated enum SweepCorner: String, Codable, Hashable, Sendable, CaseIterable {
    case mitre
    case round
}

/// One piece of a sweep path, world space, millimetres.
nonisolated struct SweepPathSegment: Codable, Hashable, Sendable {
    enum Shape: String, Codable, Hashable, Sendable {
        /// `points` = start, end.
        case line
        /// `points` = start, a point on the arc halfway, end.
        case arc
        /// `points` = 3n + 1 poles of n cubic Bézier spans.
        case spline
    }

    var shape: Shape
    var points: [SIMD3<Double>]
    /// Spline only: the parameter length of each span, which makes the
    /// smooth joints parametric C1.
    var intervals: [Double]? = nil

    var start: SIMD3<Double> { points[0] }
    var end: SIMD3<Double> { points[points.count - 1] }

    var isUsable: Bool {
        guard points.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }) else { return false }
        switch shape {
        case .line: return points.count == 2 && simd_distance(start, end) > 1e-7
        case .arc: return points.count == 3 && simd_distance(start, points[1]) > 1e-7
        case .spline:
            return points.count >= 4 && (points.count - 1) % 3 == 0
                && (intervals.map { $0.count == (points.count - 1) / 3 } ?? true)
        }
    }

    func reversed() -> SweepPathSegment {
        SweepPathSegment(shape: shape, points: points.reversed(), intervals: intervals?.reversed())
    }

    func translated(by delta: SIMD3<Double>) -> SweepPathSegment {
        SweepPathSegment(shape: shape, points: points.map { $0 + delta }, intervals: intervals)
    }

    /// The same curve in two pieces, cut about halfway: at the parameter `u`.
    func split() -> (first: SweepPathSegment, second: SweepPathSegment, u: Double) {
        let curve = SweepCurve(self)
        switch shape {
        case .line:
            let middle = curve.point(0.5)
            return (SweepPathSegment(shape: .line, points: [start, middle]),
                    SweepPathSegment(shape: .line, points: [middle, end]), 0.5)
        case .arc:
            let middle = curve.point(0.5)
            return (SweepPathSegment(shape: .arc, points: [start, curve.point(0.25), middle]),
                    SweepPathSegment(shape: .arc, points: [middle, curve.point(0.75), end]), 0.5)
        case .spline:
            let spans = (points.count - 1) / 3
            if spans > 1 {
                let k = spans / 2
                return (SweepPathSegment(shape: .spline, points: Array(points[...(3 * k)]),
                                         intervals: intervals.map { Array($0[..<k]) }),
                        SweepPathSegment(shape: .spline, points: Array(points[(3 * k)...]),
                                         intervals: intervals.map { Array($0[k...]) }),
                        Double(k) / Double(spans))
            }
            func middle(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> SIMD3<Double> { (a + b) / 2 }
            let ab = middle(points[0], points[1]), bc = middle(points[1], points[2])
            let cd = middle(points[2], points[3])
            let abc = middle(ab, bc), bcd = middle(bc, cd), cut = middle(abc, bcd)
            let half = intervals.map { $0.map { $0 / 2 } }
            return (SweepPathSegment(shape: .spline, points: [points[0], ab, abc, cut], intervals: half),
                    SweepPathSegment(shape: .spline, points: [cut, bcd, cd, points[3]], intervals: half), 0.5)
        }
    }
}

nonisolated struct SweepDesign: Codable, Hashable, Sendable {
    /// Chained end to end, in order.
    var path: [SweepPathSegment]
    var position: SweepPosition = .auto
    var orientation: SweepOrientation = .normalToPath
    var corner: SweepCorner = .mitre
    /// Degrees over the whole path, right-handed about the way it runs.
    var twist = Expr(value: 0)
    /// The section's size at the far end; it grows evenly from 1.
    var scale = Expr(value: 1)

    /// The smallest end scale offered.
    static let minScale = 0.01
    static let maxScale = 100.0
    static let maxTwist = 36_000.0

    func translated(by delta: SIMD3<Double>) -> SweepDesign {
        var out = self
        out.path = path.map { $0.translated(by: delta) }
        return out
    }
}

nonisolated extension SweepPosition {
    var title: String {
        switch self {
        case .auto: return L("Auto")
        case .pathIntersection: return L("Path Intersection")
        case .closestPoint: return L("Closest Point")
        case .closestEndpoint: return L("Closest Endpoint")
        }
    }
}

nonisolated extension SweepOrientation {
    var title: String {
        switch self {
        case .normalToPath: return L("Normal to Path")
        case .parallelToProfile: return L("Parallel to Profile")
        }
    }
}

nonisolated extension SweepCorner {
    var title: String {
        switch self {
        case .mitre: return L("Mitre")
        case .round: return L("Round")
        }
    }
}

// MARK: - Path building

nonisolated enum SweepPathBuilder {

    /// The exact path pieces of an OPEN sketch entity, world space; nil for
    /// closed ones. A spline with sharp points gives one piece per run.
    static func segments(of entity: SketchEntity, exact: ExactSplineCurve?,
                         in plane: SketchPlane) -> [SweepPathSegment]? {
        switch entity {
        case let .line(_, a, b):
            let segment = SweepPathSegment(shape: .line, points: [plane.toWorld(a), plane.toWorld(b)])
            return segment.isUsable ? [segment] : nil
        case let .arc(_, center, radius, startAngle, endAngle):
            let sweep = SketchEntity.arcSweep(startAngle: startAngle, endAngle: endAngle)
            guard sweep > 1e-6, radius > 1e-7 else { return nil }
            func at(_ angle: Double) -> SIMD3<Double> {
                plane.toWorld(SketchEntity.arcPoint(center: center, radius: radius, angle: angle))
            }
            let segment = SweepPathSegment(
                shape: .arc, points: [at(startAngle), at(startAngle + sweep / 2), at(startAngle + sweep)])
            return segment.isUsable ? [segment] : nil
        case let .spline(_, points, closed):
            guard !closed, points.count >= 2 else { return nil }
            if let exact, !exact.closed, exact.poles.count == 3 * exact.intervals.count + 1 {
                var out: [SweepPathSegment] = []
                let cuts = [0] + exact.cornerJoints.sorted() + [exact.intervals.count]
                for (from, to) in zip(cuts, cuts.dropFirst()) where to > from {
                    out.append(SweepPathSegment(
                        shape: .spline,
                        points: exact.poles[(3 * from)...(3 * to)].map { plane.toWorld($0) },
                        intervals: exact.intervals[from..<to].map { abs($0) }))
                }
                return out.isEmpty ? nil : out
            }
            let spans = CatmullRomBezier.spans(points, closed: false)
            guard let first = spans.first else { return nil }
            if spans.count == 1, first.isStraight {
                let line = SweepPathSegment(shape: .line, points: [plane.toWorld(first.p0), plane.toWorld(first.p3)])
                return line.isUsable ? [line] : nil
            }
            var poles = [first.p0]
            for span in spans { poles += [span.p1, span.p2, span.p3] }
            return [SweepPathSegment(
                shape: .spline, points: poles.map { plane.toWorld($0) },
                // The centripetal spacing the tangents were derived with.
                intervals: spans.map { max(simd_distance($0.p0, $0.p3).squareRoot(), 1e-9) })]
        case .rect, .circle, .ellipse, .polygon:
            return nil
        }
    }

    /// Joins picked pieces (each a run of segments) end to end, whatever
    /// order they were picked in. The chain starts from the first piece;
    /// `used` lists the pieces that made it, in path order, and a piece that
    /// connects to neither end is left out.
    static func chain(_ pieces: [[SweepPathSegment]], tolerance: Double = 0.75)
        -> (path: [SweepPathSegment], used: [Int]) {
        guard let first = pieces.first, !first.isEmpty else { return ([], []) }
        var path = first
        var used = [0]
        var left = Array(pieces.indices.dropFirst())
        func reversed(_ run: [SweepPathSegment]) -> [SweepPathSegment] { run.reversed().map { $0.reversed() } }
        while true {
            var best: (index: Int, atEnd: Bool, flip: Bool, gap: Double)?
            for index in left {
                guard let a = pieces[index].first?.start, let b = pieces[index].last?.end else { continue }
                let start = path[0].start, end = path[path.count - 1].end
                for (atEnd, flip, gap) in [(true, false, simd_distance(end, a)), (true, true, simd_distance(end, b)),
                                           (false, false, simd_distance(start, b)), (false, true, simd_distance(start, a))]
                where gap <= tolerance && gap < (best?.gap ?? .infinity) {
                    best = (index, atEnd, flip, gap)
                }
            }
            guard let best else { return (path, used) }
            left.removeAll { $0 == best.index }
            let run = best.flip ? reversed(pieces[best.index]) : pieces[best.index]
            if best.atEnd {
                path += closingGap(run, start: path[path.count - 1].end)
                used.append(best.index)
            } else {
                let shifted = closingGap(reversed(run), start: path[0].start)
                path = reversed(shifted) + path
                used.insert(best.index, at: 0)
            }
        }
    }

    /// Moves `run` so it starts exactly at `start`: a line keeps its far end,
    /// anything else shifts whole (with what follows it).
    private static func closingGap(_ run: [SweepPathSegment], start: SIMD3<Double>) -> [SweepPathSegment] {
        var run = run
        let delta = start - run[0].start
        guard simd_length(delta) > 0 else { return run }
        if run[0].shape == .line, simd_distance(start, run[0].end) > 1e-6 {
            run[0].points[0] = start
            return run
        }
        return run.map { $0.translated(by: delta) }
    }

    /// The path as a polyline (the feature's stored spine).
    static func polyline(_ path: [SweepPathSegment]) -> [SIMD3<Double>] {
        var out: [SIMD3<Double>] = []
        for segment in path {
            let curve = SweepCurve(segment)
            let params = curve.parameters(maxTurn: 7.5 * .pi / 180)
            for u in out.isEmpty ? params[...] : params.dropFirst() { out.append(curve.point(u)) }
        }
        return out
    }
}

// MARK: - Curve evaluation

/// A path segment ready to evaluate at u in [0, 1].
nonisolated struct SweepCurve {
    private enum Form {
        case line(SIMD3<Double>, SIMD3<Double>)
        /// centre, unit direction to the start, unit direction 90 degrees on, radius, sweep
        case arc(SIMD3<Double>, SIMD3<Double>, SIMD3<Double>, Double, Double)
        case spline([SIMD3<Double>])
    }
    private let form: Form

    init(_ segment: SweepPathSegment) {
        let p = segment.points
        switch segment.shape {
        case .line:
            form = .line(p[0], p[1])
        case .spline:
            form = .spline(p)
        case .arc:
            // Circle through three points.
            let a = p[0], b = p[1], c = p[2]
            let ab = b - a, ac = c - a
            let n = simd_cross(ab, ac)
            let n2 = simd_length_squared(n)
            if n2 < 1e-18 {
                if simd_distance(a, c) < 1e-9 {
                    // A full turn: `mid` is opposite the start, plane unknown.
                    form = .line(a, b)
                } else {
                    form = .line(a, c)
                }
                return
            }
            let toCentre = (simd_length_squared(ac) * simd_cross(n, ab)
                            + simd_length_squared(ab) * simd_cross(ac, n)) / (2 * n2)
            let centre = a + toCentre
            let radius = simd_length(toCentre)
            let x = -toCentre / radius
            let axis = n / n2.squareRoot()
            let y = simd_cross(axis, x)
            var sweep = atan2(simd_dot(c - centre, y), simd_dot(c - centre, x))
            if sweep <= 1e-12 { sweep += 2 * .pi }
            form = .arc(centre, x, y, radius, sweep)
        }
    }

    func point(_ u: Double) -> SIMD3<Double> {
        switch form {
        case let .line(a, b): return a + (b - a) * u
        case let .arc(c, x, y, r, sweep):
            let turned: SIMD3<Double> = cos(u * sweep) * x + sin(u * sweep) * y
            return c + r * turned
        case let .spline(p):
            let (i, t) = Self.span(u, count: (p.count - 1) / 3)
            let v = 1 - t
            let a: SIMD3<Double> = p[3 * i] * (v * v * v)
            let b: SIMD3<Double> = p[3 * i + 1] * (3 * v * v * t)
            let c: SIMD3<Double> = p[3 * i + 2] * (3 * v * t * t)
            let d: SIMD3<Double> = p[3 * i + 3] * (t * t * t)
            return a + b + c + d
        }
    }

    /// Unit tangent, the way u grows.
    func tangent(_ u: Double) -> SIMD3<Double> {
        switch form {
        case let .line(a, b): return simd_normalize(b - a)
        case let .arc(_, x, y, _, sweep):
            return -sin(u * sweep) * x + cos(u * sweep) * y
        case let .spline(p):
            let (i, t) = Self.span(u, count: (p.count - 1) / 3)
            let v = 1 - t
            let a = p[3 * i], b = p[3 * i + 1], c = p[3 * i + 2], d = p[3 * i + 3]
            let first: SIMD3<Double> = (b - a) * (v * v)
            let middle: SIMD3<Double> = (c - b) * (2 * v * t)
            let last: SIMD3<Double> = (d - c) * (t * t)
            var out = first + middle + last
            // A pole on top of an end: the direction comes from the next one.
            if simd_length(out) < 1e-12 { out = t < 0.5 ? c - a : d - b }
            if simd_length(out) < 1e-12 { out = d - a }
            return simd_normalize(out)
        }
    }

    private static func span(_ u: Double, count: Int) -> (Int, Double) {
        let x = min(max(u, 0), 1) * Double(count)
        let i = min(Int(x), count - 1)
        return (i, x - Double(i))
    }

    /// Parameters from 0 to 1 no more than `maxTurn` radians apart in
    /// direction (a line: its two ends).
    func parameters(maxTurn: Double) -> [Double] {
        switch form {
        case .line: return [0, 1]
        case let .arc(_, _, _, _, sweep):
            let n = max(2, Int((sweep / maxTurn - 1e-9).rounded(.up)))
            return (0...n).map { Double($0) / Double(n) }
        case let .spline(p):
            let spans = (p.count - 1) / 3
            var out = [0.0]
            for i in 0..<spans {
                // Total turning over the span, from a fixed probe.
                var turn = 0.0
                var last = tangent(Double(i) / Double(spans) + 1e-9)
                for k in 1...8 {
                    let t = tangent((Double(i) + Double(k) / 8) / Double(spans) - 1e-9)
                    turn += acos(min(max(simd_dot(last, t), -1), 1))
                    last = t
                }
                let steps = min(64, max(1, Int((turn / maxTurn - 1e-9).rounded(.up))))
                for k in 1...steps { out.append((Double(i) + Double(k) / Double(steps)) / Double(spans)) }
            }
            return out
        }
    }
}

// MARK: - Layout

/// The sections along the path, for one profile and one design.
nonisolated struct SweepLayout: Sendable {

    enum Problem: Error, Equatable, Sendable {
        case noPath
        case alongProfilePlane
        case turnsBack
        case badScale
        case badTwist
        case tooTight

        var message: String {
            switch self {
            case .noPath: return L("Pick at least one line, arc or spline for the path.")
            case .alongProfilePlane:
                return L("The path runs along the profile's plane. Set Orientation to Normal to Path.")
            case .turnsBack:
                return L("The path turns back past the profile's plane. Set Orientation to Normal to Path.")
            case .badScale: return L("The end scale must be between 0.01 and 100.")
            case .badTwist: return L("That is too much twist. The most is 100 turns.")
            case .tooTight: return L("The path bends too tightly for this profile.")
            }
        }
    }

    /// Where a profile-local point lands: `origin + x * u + y * v`. `u` and
    /// `v` carry the twist, the scale and, at a mitre, the shear.
    struct Section: Sendable {
        var origin: SIMD3<Double>
        var u: SIMD3<Double>
        var v: SIMD3<Double>
        /// The path's direction here.
        var tangent: SIMD3<Double>

        @inline(__always)
        func place(_ q: SIMD2<Double>) -> SIMD3<Double> { origin + u * q.x + v * q.y }
    }

    /// A stretch of path with no corner in it.
    struct Run: Sendable {
        /// Indices into `path`.
        var segments: Range<Int>
        var sections: [Section]
        /// Indices into `sections` where one path piece runs smoothly into
        /// the next.
        var joints: [Int] = []
        /// Every segment in it is a line.
        var isStraight: Bool
    }

    /// A Round corner between run i and run i + 1.
    struct Bend: Sendable {
        /// The section there, square to the arriving run.
        var section: Section
        var pivot: SIMD3<Double>
        /// Unit; turning by `angle` about it takes one run's direction to the next's.
        var axis: SIMD3<Double>
        var angle: Double
        /// Unit, in the section, pointing away from the inside of the bend.
        var outward: SIMD3<Double>
    }

    /// The path as swept: moved to the profile, starting at the profile's end.
    var path: [SweepPathSegment]
    var runs: [Run]
    /// Between runs, with Round corners only.
    var bends: [Bend]
    var length: Double
    /// Whether `u` x `v` points along the path (false: the profile's normal
    /// points against it, and loops wind the other way).
    var facesForward: Bool
    /// The path ends where it began and the last section is the first one:
    /// a ring, with no caps.
    var isClosed: Bool
    /// The path was begun in the middle of a piece: its first and last pieces
    /// are halves of one.
    var isRestarted: Bool
    /// The section at the far end before any twist, for the handle.
    var untwistedEnd: Section
    /// What a twist turns about at the far end.
    var twistAxis: SIMD3<Double>
    var twistsOrScales: Bool
    var design: SweepDesign

    /// Direction change below which a joint counts as smooth (the kernel's
    /// own pipe tolerance is about the same).
    static let smoothJoint = 0.5 * Double.pi / 180
    /// A path whose ends are this close is closed.
    private static let closedGap = 1e-4
    /// cos of half the sharpest turn a mitre can take (about 169 degrees):
    /// past it the corner's point runs off to nowhere.
    private static let sharpestMitre = 0.1

    private struct Sample {
        var segment: Int
        var u: Double
        var point: SIMD3<Double>
        var tangent: SIMD3<Double>
        var s: Double = 0
    }

    /// `maxTurn` / `maxTwist`: the most the path direction and the twist may
    /// change from one section to the next, radians.
    static func make(design: SweepDesign, profile: Profile, plane: SketchPlane,
                     maxTurn: Double, maxTwist: Double) -> Result<SweepLayout, Problem> {
        let twist = design.twist.value * .pi / 180
        let scale = design.scale.value
        guard scale.isFinite, scale >= SweepDesign.minScale, scale <= SweepDesign.maxScale else {
            return .failure(.badScale)
        }
        guard twist.isFinite, abs(design.twist.value) <= SweepDesign.maxTwist else { return .failure(.badTwist) }
        var path = design.path.filter(\.isUsable)
        guard !path.isEmpty, profile.loop.count >= 3 else { return .failure(.noPath) }
        let parallel = design.orientation == .parallelToProfile
        let last = path.count - 1
        let pathCloses = !parallel && (last > 0 || path[0].shape == .spline)
            && simd_distance(path[0].start, path[last].end) <= closedGap
        if pathCloses { path[last].points[path[last].points.count - 1] = path[0].start }

        var samples = sample(path, maxTurn: maxTurn)
        var length = samples[samples.count - 1].s
        guard length > 1e-6 else { return .failure(.noPath) }
        // Curves carry sections close enough for the twist too (lines get
        // theirs between their two ends, below).
        let maxStep = abs(twist) > 1e-9 ? length * maxTwist / abs(twist) : Double.infinity
        if maxStep < length {
            samples = sample(path, maxTurn: maxTurn, maxStep: maxStep)
            length = samples[samples.count - 1].s
        }

        // Where on the path the profile sits.
        let normal = simd_normalize(plane.normal)
        let centroid = plane.toWorld(profile.centroid)
        var anchor = findAnchor(samples, path: path, position: design.position,
                                plane: plane, normal: normal, centroid: centroid)
        // The ends meet only at the same size and angle.
        var isRestarted = false
        let endsMatch = abs(scale - 1) <= 1e-9 && abs(remainder(design.twist.value, 360)) <= 1e-6
        if pathCloses, endsMatch, angle(samples[samples.count - 1].tangent, samples[0].tangent) > smoothJoint {
            // Closed at a corner: started mid-piece instead, that corner is
            // one like the others. Not when the ends differ: the step between
            // them stays at the profile, which the sizes count from.
            (path, anchor) = restarted(path, anchor)
            isRestarted = true
            samples = sample(path, maxTurn: maxTurn, maxStep: maxStep)
            length = samples[samples.count - 1].s
            if let before = samples.last(where: { $0.segment == anchor.segment && $0.u <= anchor.u }) {
                anchor.s = before.s + simd_distance(before.point, anchor.point)
            }
        } else if anchor.s > length / 2 + 1e-9 {
            // The sweep starts at whichever end is nearer along the path.
            path = path.reversed().map { $0.reversed() }
            let old = anchor
            samples = sample(path, maxTurn: maxTurn, maxStep: maxStep)
            length = samples[samples.count - 1].s
            anchor = Anchor(segment: path.count - 1 - old.segment, u: 1 - old.u, point: old.point,
                            s: max(0, length - old.s), crosses: old.crosses)
        }
        // A path that crosses the profile's plane is used where it is, with
        // the profile's own offset from it. Any other path is moved so the
        // profile stays put and the path passes through its centre.
        let delta = anchor.crosses ? .zero : centroid - anchor.point
        if simd_length(delta) > 0 {
            path = path.map { $0.translated(by: delta) }
            for i in samples.indices { samples[i].point += delta }
        }
        let local = plane.toLocal(anchor.point + delta)

        // The anchor needs a sample of its own.
        let anchorIndex = insert(anchor, delta: delta, into: &samples, path: path)
        let anchorTangent = samples[anchorIndex].tangent

        let forward: Bool
        if parallel {
            // Sections that never turn must keep moving to one side of the
            // profile's plane: along it the walls have no thickness, and back
            // through it they overlap, which the kernel does not notice.
            var rises = false, falls = false, flat = false
            for (a, b) in zip(samples, samples.dropFirst()) {
                let step = b.point - a.point, size = simd_length(step)
                guard size > 1e-9 else { continue }
                let height = simd_dot(step, normal)
                if abs(height) <= 1e-6 * size { flat = true } else if height > 0 { rises = true } else { falls = true }
            }
            if rises && falls { return .failure(.turnsBack) }
            if flat || !(rises || falls) { return .failure(.alongProfilePlane) }
            forward = rises
        } else {
            forward = simd_dot(normal, anchorTangent) >= 0
        }

        // Unscaled, untwisted frames: square to the path by minimal turning
        // from the anchor outwards, or constant.
        var us = [SIMD3<Double>](repeating: plane.xAxis, count: samples.count)
        var vs = [SIMD3<Double>](repeating: plane.yAxis, count: samples.count)
        if !parallel {
            let facing = forward ? normal : -normal
            let turn = SweepLoftKit.rotation(from: facing, to: anchorTangent)
            us[anchorIndex] = simd_act(turn, plane.xAxis)
            vs[anchorIndex] = simd_act(turn, plane.yAxis)
            for i in stride(from: anchorIndex + 1, to: samples.count, by: 1) {
                let r = SweepLoftKit.rotation(from: samples[i - 1].tangent, to: samples[i].tangent)
                us[i] = simd_act(r, us[i - 1]); vs[i] = simd_act(r, vs[i - 1])
            }
            for i in stride(from: anchorIndex - 1, through: 0, by: -1) {
                let r = SweepLoftKit.rotation(from: samples[i + 1].tangent, to: samples[i].tangent)
                us[i] = simd_act(r, us[i + 1]); vs[i] = simd_act(r, vs[i + 1])
            }
        }

        // Runs: split where the direction jumps. With a fixed orientation a
        // corner needs no joint, but the kernel still wants smooth pieces.
        var runRanges: [Range<Int>] = []
        var runStart = 0
        for i in 1..<samples.count where samples[i].segment != samples[i - 1].segment {
            if angle(samples[i].tangent, samples[i - 1].tangent) > smoothJoint {
                runRanges.append(runStart..<i)
                runStart = i
            }
        }
        runRanges.append(runStart..<samples.count)
        let mitred = !parallel && design.corner == .mitre
        if mitred {
            for range in runRanges.dropFirst() {
                let into = samples[range.lowerBound - 1].tangent, out = samples[range.lowerBound].tangent
                guard cos(angle(into, out) / 2) >= sharpestMitre else { return .failure(.tooTight) }
            }
        }

        let anchorS = samples[anchorIndex].s
        func twistAxis(_ i: Int) -> SIMD3<Double> {
            parallel ? (forward ? normal : -normal) : samples[i].tangent
        }
        /// The profile's image at `s`, square to the path, before any mitre.
        func section(point: SIMD3<Double>, u: SIMD3<Double>, v: SIMD3<Double>, axis: SIMD3<Double>,
                     tangent: SIMD3<Double>, s: Double) -> Section {
            let k = 1 + (scale - 1) * s / length
            let q = simd_quatd(angle: twist * (s - anchorS) / length, axis: axis)
            let uu = simd_act(q, u) * k, vv = simd_act(q, v) * k
            return Section(origin: point - uu * local.x - vv * local.y, u: uu, v: vv, tangent: tangent)
        }

        let twists = abs(twist) > 1e-9 || abs(scale - 1) > 1e-9
        var runs: [Run] = []
        var bends: [Bend] = []
        /// Along-path shift per unit of (unscaled frame) offset at a mitre.
        func shear(_ i: Int, toward other: SIMD3<Double>) -> SIMD2<Double> {
            let t = samples[i].tangent
            let b = simd_normalize(t + other)
            let tb = simd_dot(t, b)
            return SIMD2(-simd_dot(us[i], b) / tb, -simd_dot(vs[i], b) / tb)
        }
        for (r, range) in runRanges.enumerated() {
            let first = range.lowerBound, last = range.upperBound - 1
            let s0 = samples[first].s, s1 = samples[last].s
            let startShear = mitred && r > 0
                ? shear(first, toward: samples[first - 1].tangent) : .zero
            let endShear = mitred && r + 1 < runRanges.count
                ? shear(last, toward: samples[last + 1].tangent) : .zero
            var sections: [Section] = [], joints: [Int] = []
            func add(_ i: Int, _ j: Int, _ f: Double) {
                // Between samples i and j (the same direction, or one sample).
                let point = samples[i].point + (samples[j].point - samples[i].point) * f
                let s = samples[i].s + (samples[j].s - samples[i].s) * f
                let base = f >= 1 ? j : i
                var out = section(point: point, u: us[base], v: vs[base], axis: twistAxis(base),
                                  tangent: samples[base].tangent, s: s)
                let w = s1 > s0 ? (s - s0) / (s1 - s0) : 0
                let k = startShear * (1 - w) + endShear * w
                if k != .zero {
                    let t = samples[base].tangent
                    func shift(_ d: SIMD3<Double>) -> SIMD3<Double> {
                        t * (simd_dot(d, us[base]) * k.x + simd_dot(d, vs[base]) * k.y)
                    }
                    let arm = point - out.origin
                    out.origin += shift(-arm)
                    out.u += shift(out.u)
                    out.v += shift(out.v)
                }
                sections.append(out)
            }
            add(first, first, 0)
            for i in stride(from: first + 1, through: last, by: 1) {
                if samples[i].segment != samples[i - 1].segment { joints.append(sections.count - 1) }
                let step = samples[i].s - samples[i - 1].s
                guard step > 1e-12 else { continue }
                // Twist needs sections between the ends of a line; on a curve
                // the samples may already be close enough.
                let n = max(1, Int((abs(twist) * step / length / maxTwist - 1e-9).rounded(.up)))
                if n > 1, samples[i].segment == samples[i - 1].segment,
                   path[samples[i].segment].shape == .line {
                    for k in 1..<n { add(i - 1, i, Double(k) / Double(n)) }
                }
                add(i, i, 0)
            }
            guard sections.count >= 2 else { return .failure(.noPath) }
            let segments = samples[first].segment..<(samples[last].segment + 1)
            runs.append(Run(segments: segments, sections: sections, joints: joints,
                            isStraight: path[segments].allSatisfy { $0.shape == .line }))
            if !parallel, design.corner == .round, r + 1 < runRanges.count {
                let t0 = samples[last].tangent, t1 = samples[last + 1].tangent
                let turn = SweepLoftKit.rotation(from: t0, to: t1)
                let inward = t1 - simd_dot(t1, t0) * t0
                bends.append(Bend(
                    section: sections[sections.count - 1], pivot: samples[last].point,
                    axis: simd_normalize(turn.axis), angle: turn.angle,
                    outward: simd_length(inward) > 1e-9 ? -simd_normalize(inward) : us[last]))
            }
        }
        var isClosed = false
        if pathCloses, let a = runs.first?.sections.first, let b = runs.last?.sections.last {
            let reach = profile.loop.map { simd_distance(a.place($0), b.place($0)) }.max() ?? 0
            isClosed = reach <= closedGap
        }
        let end = samples.count - 1
        let endU = us[end] * scale, endV = vs[end] * scale
        let untwisted = Section(origin: samples[end].point - endU * local.x - endV * local.y,
                                u: endU, v: endV, tangent: samples[end].tangent)
        return .success(SweepLayout(
            path: path, runs: runs, bends: bends, length: length, facesForward: forward, isClosed: isClosed,
            isRestarted: isRestarted,
            untwistedEnd: untwisted, twistAxis: twistAxis(end), twistsOrScales: twists, design: design))
    }

    /// The path piece each step between two sections of `run` lies on; both
    /// halves of a piece the path was begun in count as one.
    func pieces(ofRun run: Int) -> [Int] {
        let run = runs[run]
        var piece = run.segments.lowerBound, next = 0
        return (0..<max(0, run.sections.count - 1)).map { step in
            while next < run.joints.count, run.joints[next] <= step { piece += 1; next += 1 }
            return isRestarted && piece == path.count - 1 ? 0 : piece
        }
    }

    /// The first section: the profile where the exact pipe starts.
    var startPlane: SketchPlane {
        let s = runs[0].sections[0]
        return SketchPlane(origin: s.origin, xAxis: s.u, yAxis: s.v)
    }

    private static func angle(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Double {
        acos(min(max(simd_dot(a, b), -1), 1))
    }

    // MARK: Closed paths

    /// A closed path begun in the middle of one of its pieces (a line when it
    /// has one), with `anchor` at the same place on it.
    private static func restarted(_ path: [SweepPathSegment],
                                  _ anchor: Anchor) -> ([SweepPathSegment], Anchor) {
        let k = path.firstIndex { $0.shape == .line } ?? 0
        let (first, second, cut) = path[k].split()
        var moved = anchor
        if anchor.segment != k {
            moved.segment = (anchor.segment - k + path.count) % path.count
        } else if anchor.u < cut {
            moved.segment = path.count
            moved.u = anchor.u / cut
        } else {
            moved.segment = 0
            moved.u = (anchor.u - cut) / (1 - cut)
        }
        return ([second] + path[(k + 1)...] + path[..<k] + [first], moved)
    }

    // MARK: Sampling

    private static func sample(_ path: [SweepPathSegment], maxTurn: Double,
                               maxStep: Double = .infinity) -> [Sample] {
        var out: [Sample] = []
        var s = 0.0
        for (index, segment) in path.enumerated() {
            let curve = SweepCurve(segment)
            var last: SIMD3<Double>?
            var parameters = curve.parameters(maxTurn: maxTurn)
            if maxStep.isFinite, segment.shape != .line {
                var closer = [parameters[0]]
                for (a, b) in zip(parameters, parameters.dropFirst()) {
                    let gap = simd_distance(curve.point(a), curve.point(b))
                    let n = max(1, Int((gap / maxStep - 1e-9).rounded(.up)))
                    for k in 1...n { closer.append(k == n ? b : a + (b - a) * Double(k) / Double(n)) }
                }
                parameters = closer
            }
            for u in parameters {
                let point = curve.point(u)
                if let last { s += simd_distance(last, point) }
                last = point
                out.append(Sample(segment: index, u: u, point: point, tangent: curve.tangent(u), s: s))
            }
        }
        return out
    }

    // MARK: Anchor

    private struct Anchor {
        var segment: Int
        var u: Double
        var point: SIMD3<Double>
        var s: Double
        /// The path passes through the profile's plane here.
        var crosses: Bool
    }

    /// sin of the smallest angle at which a path counts as crossing the plane.
    private static let crossingSine = 0.1

    private static func findAnchor(_ samples: [Sample], path: [SweepPathSegment], position: SweepPosition,
                                   plane: SketchPlane, normal: SIMD3<Double>,
                                   centroid: SIMD3<Double>) -> Anchor {
        let tolerance = 1e-3
        func height(_ p: SIMD3<Double>) -> Double { simd_dot(p - plane.origin, normal) }
        func at(_ sample: Sample) -> Anchor {
            Anchor(segment: sample.segment, u: sample.u, point: sample.point, s: sample.s,
                   crosses: abs(height(sample.point)) <= tolerance
                       && abs(simd_dot(sample.tangent, normal)) > crossingSine)
        }
        func at(_ curve: SweepCurve, _ u: Double, between a: Sample, _ b: Sample) -> Anchor {
            let point = curve.point(u)
            return Anchor(segment: a.segment, u: u, point: point,
                          s: min(a.s + simd_distance(a.point, point), b.s),
                          crosses: abs(height(point)) <= tolerance
                              && abs(simd_dot(curve.tangent(u), normal)) > crossingSine)
        }

        if position == .auto || position == .pathIntersection {
            var best: Anchor?
            func offer(_ candidate: Anchor) {
                guard candidate.crosses else { return }
                if let best, simd_distance(best.point, centroid) <= simd_distance(candidate.point, centroid) + 1e-9 {
                    return
                }
                best = candidate
            }
            for sample in samples { offer(at(sample)) }
            for (a, b) in zip(samples, samples.dropFirst()) where a.segment == b.segment {
                let ha = height(a.point), hb = height(b.point)
                guard ha * hb < 0 else { continue }
                let curve = SweepCurve(path[a.segment])
                var lo = a.u, hi = b.u
                for _ in 0..<60 {
                    let mid = (lo + hi) / 2
                    if height(curve.point(mid)) * ha > 0 { lo = mid } else { hi = mid }
                }
                offer(at(curve, (lo + hi) / 2, between: a, b))
            }
            if let best { return best }
        }
        if position == .closestPoint {
            var best = at(samples[0]), bestD = Double.infinity
            for (a, b) in zip(samples, samples.dropFirst()) where a.segment == b.segment {
                let curve = SweepCurve(path[a.segment])
                var lo = a.u, hi = b.u
                for _ in 0..<60 {
                    let m1 = lo + (hi - lo) / 3, m2 = hi - (hi - lo) / 3
                    if simd_distance(curve.point(m1), centroid) < simd_distance(curve.point(m2), centroid) {
                        hi = m2
                    } else {
                        lo = m1
                    }
                }
                for candidate in [at(curve, (lo + hi) / 2, between: a, b), at(a), at(b)] {
                    let d = simd_distance(candidate.point, centroid)
                    if d < bestD - 1e-9 { best = candidate; bestD = d }
                }
            }
            return best
        }
        let first = samples[0], last = samples[samples.count - 1]
        return at(simd_distance(last.point, centroid) < simd_distance(first.point, centroid) - 1e-9 ? last : first)
    }

    private static func insert(_ anchor: Anchor, delta: SIMD3<Double>, into samples: inout [Sample],
                               path: [SweepPathSegment]) -> Int {
        let point = anchor.point + delta
        var nearest = 0, nearestD = Double.infinity
        for (i, sample) in samples.enumerated() where sample.segment == anchor.segment {
            let d = simd_distance(sample.point, point)
            if d < nearestD { nearest = i; nearestD = d }
        }
        if nearestD < 1e-6 { return nearest }
        let index = samples.firstIndex { $0.segment == anchor.segment && $0.u > anchor.u } ?? nearest
        samples.insert(Sample(segment: anchor.segment, u: anchor.u, point: point,
                              tangent: SweepCurve(path[anchor.segment]).tangent(anchor.u), s: anchor.s), at: index)
        return index
    }
}
