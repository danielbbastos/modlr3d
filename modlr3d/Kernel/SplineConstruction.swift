//
//  SplineConstruction.swift
//  modlr3d
//
//  Sketch ▸ Spline (spec §1.4): the two ways the tool places a spline.
//
//  * **Fit** — the curve passes through every tapped point; the tapped points
//    ARE the entity's points (`SketchEntity.spline` interpolates them).
//  * **Control** — the tapped points are a control polygon the curve is
//    pulled toward but (except at an open spline's ends) does not touch: a
//    cubic B-spline, clamped at the ends when open, periodic when closed.
//    The sketch stores splines by their pass-through points, so a control
//    spline is committed as the fit points that reproduce its B-spline
//    (`fitPoints(control:closed:)`), sampled densely enough that the
//    interpolated curve stays within a hair of the B-spline.
//

import Foundation
import simd

nonisolated enum SplineType: String, CaseIterable, Codable, Sendable {
    case fit, control

    var title: String {
        switch self {
        case .fit: return L("Fit Point")
        case .control: return L("Control Point")
        }
    }
}

nonisolated enum SplineConstruction {

    /// Points along the cubic B-spline of `control`, `perSpan` per span.
    /// Fewer than three control points degenerate to the polygon itself
    /// (two points: a straight line, which is what a degree-reduced
    /// B-spline is).
    static func bSpline(
        control: [SIMD2<Double>], closed: Bool, perSpan: Int = 16
    ) -> [SIMD2<Double>] {
        let n = control.count
        guard n >= 3 else { return control }
        let steps = max(2, perSpan)
        if closed {
            // Uniform periodic cubic: one span per control point.
            var out: [SIMD2<Double>] = []
            for span in 0..<n {
                let p0 = control[span], p1 = control[(span + 1) % n]
                let p2 = control[(span + 2) % n], p3 = control[(span + 3) % n]
                for i in 0..<steps {
                    out.append(uniform(p0, p1, p2, p3, Double(i) / Double(steps)))
                }
            }
            return out
        }
        // Open: clamped uniform knots, so the curve starts and ends on the
        // first and last control points and leaves them along the polygon.
        let degree = min(3, n - 1)
        let knots = clampedKnots(count: n, degree: degree)
        let spans = n - degree
        var out: [SIMD2<Double>] = []
        let total = spans * steps
        for i in 0...total {
            let u = Double(i) / Double(total) * Double(spans)
            out.append(deBoor(control, knots: knots, degree: degree, u: u))
        }
        return out
    }

    /// Fit points whose interpolating spline reproduces the B-spline of
    /// `control`: the B-spline sampled at `perSpan` points per span.
    ///
    /// An open fit spline's first and last spans are drawn straight (see
    /// `CatmullRomBezier`, which the kernel mirrors), so the open case adds a
    /// sample a hair inside each end: the straight piece shrinks to a sliver
    /// and the curve leaves its end point along the B-spline's tangent.
    static func fitPoints(control: [SIMD2<Double>], closed: Bool, perSpan: Int = 6) -> [SIMD2<Double>] {
        guard control.count >= 3 else { return control }
        if closed {
            var points = bSpline(control: control, closed: true, perSpan: perSpan)
            if let first = points.first, let last = points.last, simd_length(first - last) < 1e-12 {
                points.removeLast()
            }
            return points
        }
        let degree = min(3, control.count - 1)
        let knots = clampedKnots(count: control.count, degree: degree)
        let spans = Double(control.count - degree)
        let steps = max(2, perSpan) * (control.count - degree)
        var params = (0...steps).map { Double($0) / Double(steps) * spans }
        let sliver = spans / Double(steps) / 16
        params.insert(sliver, at: 1)
        params.insert(spans - sliver, at: params.count - 1)
        return params.map { deBoor(control, knots: knots, degree: degree, u: $0) }
    }

    /// The entity a finished placement commits.
    static func entity(
        id: UUID, type: SplineType, points: [SIMD2<Double>], closed: Bool
    ) -> SketchEntity? {
        guard points.count >= 2 else { return nil }
        if points.count == 2 {
            return .line(id: id, a: points[0], b: points[1])
        }
        let fit = type == .fit ? points : fitPoints(control: points, closed: closed)
        return .spline(id: id, points: fit, closed: closed)
    }

    // MARK: - Evaluation

    private static func uniform(
        _ p0: SIMD2<Double>, _ p1: SIMD2<Double>, _ p2: SIMD2<Double>, _ p3: SIMD2<Double>, _ t: Double
    ) -> SIMD2<Double> {
        let t2 = t * t, t3 = t2 * t
        let b0 = (1 - t) * (1 - t) * (1 - t) / 6
        let b1 = (3 * t3 - 6 * t2 + 4) / 6
        let b2 = (-3 * t3 + 3 * t2 + 3 * t + 1) / 6
        let b3 = t3 / 6
        return p0 * b0 + p1 * b1 + p2 * b2 + p3 * b3
    }

    private static func clampedKnots(count n: Int, degree p: Int) -> [Double] {
        let interior = n - p - 1
        return Array(repeating: 0, count: p + 1)
            + (0..<max(0, interior)).map { Double($0 + 1) }
            + Array(repeating: Double(interior + 1), count: p + 1)
    }

    private static func deBoor(
        _ control: [SIMD2<Double>], knots: [Double], degree p: Int, u: Double
    ) -> SIMD2<Double> {
        let n = control.count
        // The knot span containing u (the last span owns its right end).
        var k = p
        while k < n - 1 && u >= knots[k + 1] { k += 1 }
        var d = (0...p).map { control[$0 + k - p] }
        if p == 0 { return d[0] }
        for r in 1...p {
            for j in stride(from: p, through: r, by: -1) {
                let i = j + k - p
                let denom = knots[i + p - r + 1] - knots[i]
                let alpha = denom > 1e-12 ? (u - knots[i]) / denom : 0
                d[j] = d[j - 1] * (1 - alpha) + d[j] * alpha
            }
        }
        return d[p]
    }

    // MARK: - Stroke drawing

    /// Reduces a freehand stroke to a few fit points (Douglas–Peucker): the
    /// first and last samples always survive, and every dropped sample lies
    /// within `tolerance` of the polyline through the kept ones.
    static func simplifyStroke(_ samples: [SIMD2<Double>], tolerance: Double) -> [SIMD2<Double>] {
        guard samples.count > 2 else { return samples }
        var keep = [Bool](repeating: false, count: samples.count)
        keep[0] = true
        keep[samples.count - 1] = true
        var stack = [(0, samples.count - 1)]
        while let (lo, hi) = stack.popLast() {
            guard hi > lo + 1 else { continue }
            var worst = -1.0
            var index = lo
            for i in (lo + 1)..<hi {
                let d = SketchHitTester.distanceToSegment(samples[i], a: samples[lo], b: samples[hi])
                if d > worst { worst = d; index = i }
            }
            if worst > tolerance {
                keep[index] = true
                stack.append((lo, index))
                stack.append((index, hi))
            }
        }
        return samples.indices.filter { keep[$0] }.map { samples[$0] }
    }

    // MARK: - Designs

    /// The curve an entity stores for `design`: the B-spline's fit points for
    /// a control polygon, the design points themselves for a plain fit
    /// spline, and a dense sampling of the Hermite curve when any fit point
    /// carries a tangent override.
    static func bake(_ design: SplineDesign) -> [SIMD2<Double>] {
        switch design.type {
        case .control:
            return fitPoints(control: design.points, closed: design.closed)
        case .fit:
            guard design.points.count >= 2, !design.tangents.isEmpty else { return design.points }
            let spans = hermiteSpans(design)
            let perSpan = 24
            var out: [SIMD2<Double>] = []
            for (k, span) in spans.enumerated() {
                for i in 0..<perSpan {
                    let u = Double(i) / Double(perSpan)
                    out.append(CatmullRomBezier.point(span, u))
                    // An open fit spline draws its end spans straight; a
                    // sliver sample keeps that straight piece negligible.
                    if !design.closed, k == 0, i == 0 {
                        out.append(CatmullRomBezier.point(span, 1.0 / Double(perSpan) / 16))
                    }
                }
            }
            if !design.closed, let last = spans.last {
                out.append(CatmullRomBezier.point(last, 1 - 1.0 / Double(perSpan) / 16))
                out.append(last.p3)
            }
            return out
        }
    }

    /// The Bézier spans of a fit design: the Catmull–Rom spans with the
    /// handles of every overridden point replaced by its tangent arms.
    static func hermiteSpans(_ design: SplineDesign) -> [CatmullRomBezier.Span] {
        let points = design.points
        let n = points.count
        var spans = CatmullRomBezier.spans(points, closed: design.closed)
        for k in spans.indices {
            let a = k, b = (k + 1) % n
            if let t = design.tangents[a] { spans[k].p1 = points[a] + t.direction * t.outLength }
            if let t = design.tangents[b] { spans[k].p2 = points[b] - t.direction * t.inLength }
        }
        return spans
    }

    /// The tangent handle shown at fit point `index`: its override, or the
    /// Catmull–Rom derivative direction with arms a third of each chord.
    static func tangent(of design: SplineDesign, at index: Int) -> SplineTangent? {
        let points = design.points
        let n = points.count
        guard design.type == .fit, n >= 2, points.indices.contains(index) else { return nil }
        if let t = design.tangents[index] { return t }
        let spans = CatmullRomBezier.spans(points, closed: design.closed)
        var direction = SIMD2<Double>(0, 0)
        if index < spans.count { direction = spans[index].p1 - spans[index].p0 }
        if simd_length(direction) < 1e-12 {
            let previous = design.closed ? (index - 1 + spans.count) % spans.count : index - 1
            if spans.indices.contains(previous) { direction = spans[previous].p3 - spans[previous].p2 }
        }
        guard simd_length(direction) > 1e-12 else { return nil }
        func chord(_ j: Int) -> Double {
            let k = design.closed ? (j + n) % n : j
            guard points.indices.contains(k) else { return 0 }
            return simd_length(points[k] - points[index]) / 3
        }
        return SplineTangent(direction: simd_normalize(direction),
                             inLength: chord(index - 1), outLength: chord(index + 1))
    }

    /// Whether fit point `index` shows an incoming / outgoing knob (an open
    /// spline's ends have one arm).
    static func tangentArms(of design: SplineDesign, at index: Int) -> (incoming: Bool, outgoing: Bool) {
        if design.closed { return (true, true) }
        return (index > 0, index < design.points.count - 1)
    }

    /// Knob positions of the tangent handle at `index`.
    static func tangentKnobs(
        of design: SplineDesign, at index: Int
    ) -> (incoming: SIMD2<Double>?, outgoing: SIMD2<Double>?) {
        guard let t = tangent(of: design, at: index) else { return (nil, nil) }
        let p = design.points[index]
        let arms = tangentArms(of: design, at: index)
        return (arms.incoming ? p - t.direction * t.inLength : nil,
                arms.outgoing ? p + t.direction * t.outLength : nil)
    }

    /// Dragging a tangent knob to `knob`: the direction follows the knob, the
    /// dragged arm's length follows the drag, the other arm stays collinear
    /// with its length kept.
    static func draggedTangent(
        _ design: SplineDesign, index: Int, outgoing: Bool, knob: SIMD2<Double>
    ) -> SplineTangent? {
        guard var t = tangent(of: design, at: index) else { return nil }
        let v = knob - design.points[index]
        let length = simd_length(v)
        guard length > 1e-9 else { return nil }
        if outgoing {
            t.direction = v / length
            t.outLength = length
        } else {
            t.direction = -v / length
            t.inLength = length
        }
        return t
    }

    /// The design with a design point or tangent knob dragged to `p`.
    static func applying(
        _ kind: SketchHitTester.ControlKind, at p: SIMD2<Double>, to design: SplineDesign
    ) -> SplineDesign {
        var out = design
        switch kind {
        case let .splinePoint(index) where design.points.indices.contains(index):
            out.points[index] = p
        case let .splineTangent(index, outgoing):
            if let t = draggedTangent(design, index: index, outgoing: outgoing, knob: p) {
                out.tangents[index] = t
            }
        default:
            break
        }
        return out
    }

    /// `points` without any point within `tolerance` of the one kept before
    /// it (starting from `anchor`, the last point already placed).
    static func droppingNearDuplicates(
        _ points: [SIMD2<Double>], after anchor: SIMD2<Double>?, tolerance: Double
    ) -> [SIMD2<Double>] {
        var out: [SIMD2<Double>] = []
        var previous = anchor
        for p in points where previous.map({ simd_length(p - $0) > tolerance }) ?? true {
            out.append(p)
            previous = p
        }
        return out
    }

    // MARK: - Keeping a design in step with its entity

    /// The design that matches `entityPoints`, or nil when the entity changed
    /// in a way the design cannot follow. An unchanged entity keeps the
    /// design; a similarity transform of the whole curve (move, rotate,
    /// scale, mirror) transforms it; moved end points with an unchanged
    /// interior (the solver welding an end) move the design's end points.
    /// In that last case `bake(result)` no longer equals `entityPoints`
    /// (the ends' neighbourhood re-shapes); callers that show or edit the
    /// design use `Sketch.splineDesignWithBake(for:)` so the curve they draw
    /// is the one the next edit will commit, and the first design edit
    /// replaces the entity with the bake.
    static func reconcile(
        _ design: SplineDesign, entityPoints: [SIMD2<Double>], closed: Bool
    ) -> SplineDesign? {
        guard closed == design.closed else { return nil }
        let baked = bake(design)
        guard baked.count == entityPoints.count, !baked.isEmpty else { return nil }
        let tol = 1e-6
        func same(_ a: SIMD2<Double>, _ b: SIMD2<Double>) -> Bool { simd_length(a - b) <= tol }
        if zip(baked, entityPoints).allSatisfy(same) { return design }
        if let mapped = similarity(from: baked, to: entityPoints) {
            var out = design
            out.points = design.points.map(mapped.point)
            out.tangents = design.tangents.mapValues { t in
                SplineTangent(direction: simd_normalize(mapped.vector(t.direction)),
                              inLength: t.inLength * mapped.scale, outLength: t.outLength * mapped.scale)
            }
            return out
        }
        let n = baked.count
        guard !closed, n >= 3, design.points.count >= 2,
              (1..<(n - 1)).allSatisfy({ same(baked[$0], entityPoints[$0]) })
        else { return nil }
        var out = design
        out.points[0] += entityPoints[0] - baked[0]
        out.points[out.points.count - 1] += entityPoints[n - 1] - baked[n - 1]
        return out
    }

    private struct Similarity {
        var origin: SIMD2<Double>, target: SIMD2<Double>
        var z: SIMD2<Double>, reflect: Bool
        var scale: Double { simd_length(z) }
        func vector(_ v: SIMD2<Double>) -> SIMD2<Double> {
            let w = reflect ? SIMD2(v.x, -v.y) : v
            return SIMD2(z.x * w.x - z.y * w.y, z.x * w.y + z.y * w.x)
        }
        func point(_ p: SIMD2<Double>) -> SIMD2<Double> { target + vector(p - origin) }
    }

    /// The rotation + uniform scale (+ optional reflection) + translation
    /// mapping `a` onto `b` point for point, if there is one.
    private static func similarity(from a: [SIMD2<Double>], to b: [SIMD2<Double>]) -> Similarity? {
        guard a.count == b.count, a.count >= 2 else { return nil }
        let far = a.indices.max { simd_length(a[$0] - a[0]) < simd_length(a[$1] - a[0]) }!
        let da = a[far] - a[0], db = b[far] - b[0]
        let la = simd_length_squared(da)
        guard la > 1e-18 else { return nil }
        for reflect in [false, true] {
            let w = reflect ? SIMD2(da.x, -da.y) : da
            // z = db / w as complex numbers.
            let z = SIMD2((db.x * w.x + db.y * w.y) / la, (db.y * w.x - db.x * w.y) / la)
            let map = Similarity(origin: a[0], target: b[0], z: z, reflect: reflect)
            let tol = 1e-6 * max(1, map.scale)
            if zip(a, b).allSatisfy({ simd_length(map.point($0.0) - $0.1) <= tol }) { return map }
        }
        return nil
    }
}

/// A spline as the user designed it (`Sketch.splineDesigns`): the points
/// they placed and, for fit splines, any tangent handles they set. The
/// entity stores `SplineConstruction.bake(design)`.
nonisolated struct SplineDesign: Codable, Equatable, Sendable {
    var type: SplineType
    /// Fit points the user placed, or the control polygon.
    var points: [SIMD2<Double>]
    var closed: Bool
    /// Fit only: optional per-point tangent override, index → handle.
    var tangents: [Int: SplineTangent] = [:]
}

nonisolated struct SplineTangent: Codable, Equatable, Sendable {
    /// Unit direction of travel through the point.
    var direction: SIMD2<Double>
    /// Handle arm lengths (sketch units).
    var inLength: Double
    var outLength: Double
}

nonisolated extension Sketch {
    /// The design of spline `id`, brought in step with the entity (see
    /// `SplineConstruction.reconcile`); nil when there is none or it can no
    /// longer follow the entity.
    func splineDesign(for id: UUID) -> SplineDesign? {
        guard let design = splineDesigns[id],
              let entity = entities.first(where: { $0.id == id }),
              case let .spline(_, points, closed) = entity
        else { return nil }
        return SplineConstruction.reconcile(design, entityPoints: points, closed: closed)
    }

    /// `splineDesign(for:)` with its bake, and whether that bake differs from
    /// the stored entity curve (the solver moved an end; see `reconcile`).
    func splineDesignWithBake(for id: UUID) -> (design: SplineDesign, baked: [SIMD2<Double>], stale: Bool)? {
        guard let design = splineDesign(for: id),
              case let .spline(_, points, _)? = entities.first(where: { $0.id == id })
        else { return nil }
        let baked = SplineConstruction.bake(design)
        let stale = baked.count != points.count
            || zip(baked, points).contains { simd_length($0 - $1) > 1e-6 }
        return (design, baked, stale)
    }
}
