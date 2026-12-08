//
//  SplineConstruction.swift
//  modlr3d
//
//  Sketch ▸ Spline (spec §1.4): the two ways the tool places a spline.
//
//  * **Fit** — the curve passes through every placed point: a smooth
//    interpolating cubic (`hermiteSpans`), committed densely sampled.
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
        return .spline(id: id, points: bake(SplineDesign(type: type, points: points, closed: closed)),
                       closed: closed)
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

    // MARK: - Designs

    /// The curve an entity stores for `design`: the B-spline's fit points for
    /// a control polygon; for a fit spline, a dense sampling of its
    /// interpolating cubic (`hermiteSpans`).
    static func bake(_ design: SplineDesign) -> [SIMD2<Double>] {
        switch design.type {
        case .control:
            return fitPoints(control: design.points, closed: design.closed)
        case .fit:
            guard design.points.count >= 2 else { return design.points }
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

    /// The Bézier spans of a fit design: the interpolating cubic through its
    /// points (chord-length parameters), curvature-continuous at every point
    /// without a tangent override, with zero curvature at an open spline's
    /// free ends (a "natural" end). An overridden point's arms are its
    /// handle, exactly. Two points and no override give a straight line; a
    /// start override alone bends it toward that direction.
    static func hermiteSpans(_ design: SplineDesign) -> [CatmullRomBezier.Span] {
        let points = design.points
        let n = points.count
        guard n >= 2 else { return [] }
        let closed = design.closed && n >= 3
        let spanCount = closed ? n : n - 1
        let h = (0..<spanCount).map { simd_length(points[($0 + 1) % n] - points[$0]) }
        guard h.allSatisfy({ $0 > 1e-12 }) else { return CatmullRomBezier.spans(points, closed: closed) }
        func prevSpan(_ i: Int) -> Int? { i > 0 ? i - 1 : (closed ? n - 1 : nil) }
        func nextSpan(_ i: Int) -> Int? { i < spanCount ? i : nil }
        // Derivatives an override fixes (per unit of chord-length parameter).
        func fixedOut(_ i: Int) -> SIMD2<Double>? {
            guard let t = design.tangents[i], let k = nextSpan(i) else { return nil }
            return t.direction * (3 * t.outLength / h[k])
        }
        func fixedIn(_ i: Int) -> SIMD2<Double>? {
            guard let t = design.tangents[i], let k = prevSpan(i) else { return nil }
            return t.incomingDirection * (3 * t.inLength / h[k])
        }
        let free = (0..<n).filter { design.tangents[$0] == nil }
        var column: [Int: Int] = [:]
        for (c, i) in free.enumerated() { column[i] = c }
        let m = free.count
        var a = [[Double]](repeating: [Double](repeating: 0, count: m), count: m)
        var rhs = [SIMD2<Double>](repeating: .zero, count: m)
        for (row, i) in free.enumerated() {
            let ps = prevSpan(i), ns = nextSpan(i)
            a[row][row] = (ps.map { 2 / h[$0] } ?? 0) + (ns.map { 2 / h[$0] } ?? 0)
            if let k = ps {
                let j = (i - 1 + n) % n
                rhs[row] += 3 * (points[i] - points[j]) / (h[k] * h[k])
                if let c = column[j] { a[row][c] += 1 / h[k] } else { rhs[row] -= fixedOut(j)! / h[k] }
            }
            if let k = ns {
                let j = (i + 1) % n
                rhs[row] += 3 * (points[j] - points[i]) / (h[k] * h[k])
                if let c = column[j] { a[row][c] += 1 / h[k] } else { rhs[row] -= fixedIn(j)! / h[k] }
            }
        }
        guard let solved = solve(a, rhs) else { return CatmullRomBezier.spans(points, closed: closed) }
        func outDerivative(_ i: Int) -> SIMD2<Double> { column[i].map { solved[$0] } ?? fixedOut(i)! }
        func inDerivative(_ i: Int) -> SIMD2<Double> { column[i].map { solved[$0] } ?? fixedIn(i)! }
        return (0..<spanCount).map { k in
            let b = (k + 1) % n
            return CatmullRomBezier.Span(p0: points[k], p1: points[k] + outDerivative(k) * (h[k] / 3),
                                         p2: points[b] - inDerivative(b) * (h[k] / 3), p3: points[b])
        }
    }

    /// Gaussian elimination with partial pivoting, two right-hand sides.
    private static func solve(_ matrix: [[Double]], _ rhs: [SIMD2<Double>]) -> [SIMD2<Double>]? {
        var a = matrix, b = rhs
        let n = b.count
        for col in 0..<n {
            guard let pivot = (col..<n).max(by: { abs(a[$0][col]) < abs(a[$1][col]) }),
                  abs(a[pivot][col]) > 1e-15 else { return nil }
            a.swapAt(col, pivot); b.swapAt(col, pivot)
            for r in (col + 1)..<max(col + 1, n) {
                let f = a[r][col] / a[col][col]
                guard f != 0 else { continue }
                for c in col..<n { a[r][c] -= f * a[col][c] }
                b[r] -= f * b[col]
            }
        }
        var x = [SIMD2<Double>](repeating: .zero, count: n)
        for r in stride(from: n - 1, through: 0, by: -1) {
            var sum = b[r]
            for c in (r + 1)..<max(r + 1, n) { sum -= a[r][c] * x[c] }
            x[r] = sum / a[r][r]
        }
        return x
    }

    /// The tangent handle shown at fit point `index`: its override, or the
    /// curve's own arms there (the spans' inner Bézier handles).
    static func tangent(of design: SplineDesign, at index: Int) -> SplineTangent? {
        let points = design.points
        let n = points.count
        guard design.type == .fit, n >= 2, points.indices.contains(index) else { return nil }
        if let t = design.tangents[index] { return t }
        let spans = hermiteSpans(design)
        let previous = design.closed ? (index - 1 + spans.count) % spans.count : index - 1
        let outArm = index < spans.count ? spans[index].p1 - spans[index].p0 : nil
        let inArm = spans.indices.contains(previous) ? spans[previous].p3 - spans[previous].p2 : nil
        guard let direction = [outArm, inArm].compactMap({ $0 }).first(where: { simd_length($0) > 1e-12 })
        else { return nil }
        return SplineTangent(direction: simd_normalize(direction),
                             inLength: inArm.map(simd_length) ?? 0, outLength: outArm.map(simd_length) ?? 0)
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
        return (arms.incoming ? p - t.incomingDirection * t.inLength : nil,
                arms.outgoing ? p + t.direction * t.outLength : nil)
    }

    /// Dragging a tangent knob to `knob`: the dragged arm's direction and
    /// length follow the knob. A smooth point's other arm mirrors it (same
    /// line, same length); a sharp point's other arm stays put.
    static func draggedTangent(
        _ design: SplineDesign, index: Int, outgoing: Bool, knob: SIMD2<Double>
    ) -> SplineTangent? {
        guard var t = tangent(of: design, at: index) else { return nil }
        t.drawn = nil
        let v = knob - design.points[index]
        let length = simd_length(v)
        guard length > 1e-9 else { return nil }
        if t.isSharp {
            if outgoing {
                t.direction = v / length
                t.outLength = length
            } else {
                t.inDirection = -v / length
                t.inLength = length
            }
        } else {
            t.direction = outgoing ? v / length : -v / length
            t.inLength = length
            t.outLength = length
        }
        return t
    }

    /// Whether fit point `index` can be made sharp: a point with arms on
    /// both sides (interior, or any point of a closed spline).
    static func canToggleSharp(_ design: SplineDesign, at index: Int) -> Bool {
        guard design.type == .fit, design.points.indices.contains(index) else { return false }
        let arms = tangentArms(of: design, at: index)
        return arms.incoming && arms.outgoing
    }

    /// The design with fit point `index` switched between smooth (collinear
    /// arms) and sharp (independent arms). Pins the handle where it is, so
    /// the curve is unchanged until an arm is dragged.
    static func togglingSharp(_ design: SplineDesign, at index: Int) -> SplineDesign? {
        guard canToggleSharp(design, at: index), var t = tangent(of: design, at: index) else { return nil }
        t.inDirection = t.isSharp ? nil : t.direction
        var out = design
        out.tangents[index] = t
        return out
    }

    /// The design with a design point or tangent knob dragged to `p`.
    static func applying(
        _ kind: SketchHitTester.ControlKind, at p: SIMD2<Double>, to design: SplineDesign
    ) -> SplineDesign {
        var out = releasingDrawnTangents(design)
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

    /// `design` without the tangents its stroke set (`SplineTangent.drawn`).
    static func releasingDrawnTangents(_ design: SplineDesign) -> SplineDesign {
        var out = design
        out.tangents = design.tangents.filter { $0.value.drawn != true }
        return out
    }

    /// `design` with `point` added as its new last point, or as its new first
    /// point (`atStart`), with tangent overrides kept on the same points.
    static func adding(_ point: SIMD2<Double>, to design: SplineDesign, atStart: Bool) -> SplineDesign {
        var out = design
        guard atStart else { out.points.append(point); return out }
        out.points.insert(point, at: 0)
        out.tangents = Dictionary(uniqueKeysWithValues: design.tangents.map { ($0.key + 1, $0.value) })
        return out
    }

    /// The design with the points at `indices` moved rigidly by `delta`
    /// (their tangent handles are relative, so they move along).
    static func translating(
        _ design: SplineDesign, indices: Set<Int>, by delta: SIMD2<Double>
    ) -> SplineDesign {
        var out = design
        for index in indices where out.points.indices.contains(index) {
            out.points[index] += delta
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

    // MARK: - Exact curve for the kernel

    /// The design's curve as a chain of cubic Béziers the kernel builds ONE
    /// B-spline edge from — the exact curve, a handful of spans, rather than
    /// the dense bake (each baked sample would become its own B-spline span,
    /// which makes extrudes and fillets several times slower).
    static func exactCurve(_ design: SplineDesign) -> ExactSplineCurve? {
        switch design.type {
        case .fit:
            guard design.points.count >= 2 else { return nil }
            var spans = hermiteSpans(design)
            guard !spans.isEmpty else { return nil }
            // A closed curve starts at a smooth point: a corner at the seam
            // would sit inside one edge (start meets end at an angle), so the
            // wall would be a single face creased along its seam — which
            // fillets and offsets refuse. Elsewhere a corner splits edges.
            func smoothJoint(_ k: Int) -> Bool {
                let previous = spans[(k + spans.count - 1) % spans.count]
                return isSmoothJoint(previous.p3 - previous.p2, spans[k].p1 - spans[k].p0)
            }
            if design.closed, spans.count > 1, !smoothJoint(0),
               let start = spans.indices.first(where: smoothJoint) {
                spans = Array(spans[start...] + spans[..<start])
            }
            // Knot intervals chosen so every smooth joint is parametric C1
            // (the arms' length ratio); a sharp joint keeps its chord.
            var intervals: [Double] = []
            var cornerJoints: [Int] = []
            for (k, span) in spans.enumerated() {
                let chord = max(simd_length(span.p3 - span.p0), 1e-9)
                guard k > 0 else { intervals.append(chord); continue }
                let inArm = spans[k - 1].p3 - spans[k - 1].p2
                let outArm = span.p1 - span.p0
                if isSmoothJoint(inArm, outArm) {
                    intervals.append(intervals[k - 1] * simd_length(outArm) / simd_length(inArm))
                } else {
                    intervals.append(chord)
                    cornerJoints.append(k)
                }
            }
            return ExactSplineCurve(poles: bezierPoles(spans), intervals: intervals,
                                    closed: design.closed && design.points.count >= 3, cornerJoints: cornerJoints)
        case .control:
            let control = design.points
            let n = control.count
            guard n >= 3 else { return nil }
            var spans: [CatmullRomBezier.Span] = []
            if design.closed {
                for span in 0..<n {
                    let p = (0..<4).map { control[(span + $0) % n] }
                    spans.append(bezier { uniform(p[0], p[1], p[2], p[3], $0) })
                }
            } else {
                let degree = min(3, n - 1)
                let knots = clampedKnots(count: n, degree: degree)
                for span in 0..<(n - degree) {
                    spans.append(bezier { deBoor(control, knots: knots, degree: degree, u: Double(span) + $0) })
                }
            }
            return ExactSplineCurve(poles: bezierPoles(spans),
                                    intervals: Array(repeating: 1, count: spans.count),
                                    closed: design.closed, cornerJoints: [])
        }
    }

    /// Whether a joint's incoming and outgoing arms are collinear and point
    /// the same way (a smooth joint; otherwise a corner).
    private static func isSmoothJoint(_ inArm: SIMD2<Double>, _ outArm: SIMD2<Double>) -> Bool {
        let li = simd_length(inArm), lo = simd_length(outArm)
        return li > 1e-12 && lo > 1e-12
            && abs(inArm.x * outArm.y - inArm.y * outArm.x) <= 1e-9 * li * lo
            && simd_dot(inArm, outArm) > 0
    }

    /// The cubic Bézier of a polynomial curve of degree ≤ 3 on [0, 1], from
    /// four samples (exact: the Bernstein basis at 0, ⅓, ⅔, 1 inverted).
    private static func bezier(_ curve: (Double) -> SIMD2<Double>) -> CatmullRomBezier.Span {
        let c0 = curve(0), c1 = curve(1.0 / 3), c2 = curve(2.0 / 3), c3 = curve(1)
        let r1 = 27 * c1 - 8 * c0 - c3
        let r2 = 27 * c2 - c0 - 8 * c3
        return CatmullRomBezier.Span(p0: c0, p1: (2 * r1 - r2) / 18, p2: (2 * r2 - r1) / 18, p3: c3)
    }

    private static func bezierPoles(_ spans: [CatmullRomBezier.Span]) -> [SIMD2<Double>] {
        guard let first = spans.first else { return [] }
        return [first.p0] + spans.flatMap { [$0.p1, $0.p2, $0.p3] }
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
                              inLength: t.inLength * mapped.scale, outLength: t.outLength * mapped.scale,
                              inDirection: t.inDirection.map { simd_normalize(mapped.vector($0)) })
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

/// A spline's exact curve for the kernel (`SplineConstruction.exactCurve`):
/// `3·spans + 1` Bézier poles (consecutive spans share their joint pole; a
/// closed curve's last pole is its first) and each span's knot interval.
nonisolated struct ExactSplineCurve: Equatable, Sendable {
    var poles: [SIMD2<Double>]
    var intervals: [Double]
    var closed: Bool
    /// Interior joints that are corners (a sharp point, or a degenerate
    /// arm), each as the index of the span it starts. The kernel splits the
    /// edge exactly there — one piece more each — and keeps every other
    /// joint whole, so the wire's edge count is always `corners + 1`.
    var cornerJoints: [Int]

    var corners: Int { cornerJoints.count }

    var start: SIMD2<Double> { poles[0] }
    var end: SIMD2<Double> { poles[poles.count - 1] }

    /// The same curve walked the other way.
    func reversed() -> ExactSplineCurve {
        // Walked backwards, the joint starting span k starts span n − k.
        ExactSplineCurve(poles: poles.reversed(), intervals: intervals.reversed(),
                         closed: closed,
                         cornerJoints: cornerJoints.map { intervals.count - $0 }.sorted())
    }

    /// Scaled about the origin (a body's uniform scale).
    func scaled(by factor: Double) -> ExactSplineCurve {
        var out = self
        out.poles = poles.map { $0 * factor }
        out.intervals = intervals.map { $0 * factor }
        return out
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
    /// Unit direction of travel through the point (leaving it, when sharp).
    var direction: SIMD2<Double>
    /// Handle arm lengths (sketch units).
    var inLength: Double
    var outLength: Double
    /// A sharp point's unit direction of travel arriving at it; nil for a
    /// smooth point, whose arms are collinear along `direction`.
    var inDirection: SIMD2<Double>? = nil
    /// Set by the stroke that drew the spline (its start direction), not by
    /// the user: it keeps a straight first stroke straight while drawing,
    /// and the first point or handle edit releases it so the whole curve
    /// responds (`SplineConstruction.applying`). Nil when the user set it.
    var drawn: Bool? = nil

    var isSharp: Bool { inDirection != nil }
    var incomingDirection: SIMD2<Double> { inDirection ?? direction }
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

    /// The exact curve of spline `id` for the kernel, when its design is in
    /// step with the entity (nil otherwise: the kernel then builds the edge
    /// through the entity's points, as for a spline without a design).
    func exactSplineCurve(for id: UUID) -> ExactSplineCurve? {
        guard let entry = splineDesignWithBake(for: id), !entry.stale else { return nil }
        return SplineConstruction.exactCurve(entry.design)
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
