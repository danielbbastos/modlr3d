//
//  LoftLoop.swift
//  modlr3d
//
//  One section loop of a loft in world space, as rational Bézier spans
//  grouped into the profile's boundary pieces (a line, an arc, a spline, a
//  whole circle). Poles are homogeneous (x·w, y·w, z·w, w) with every span's
//  end weights 1, so neighbouring spans and columns share their end points
//  exactly. Arcs and circles are exact.
//

import Foundation
import simd

nonisolated struct LoftLoop: Sendable {

    struct Span: Sendable {
        var poles: [SIMD4<Double>]
        /// Cumulative arc length at `tableSteps` even steps of t.
        var table: [Double]
        var length: Double { table[table.count - 1] }

        init(_ poles: [SIMD4<Double>]) {
            self.poles = LoftLoop.normalized(poles)
            var t: [Double] = [0]
            var previous = LoftLoop.project(self.poles[0])
            for k in 1...LoftLoop.tableSteps {
                let p = LoftLoop.point(self.poles, Double(k) / Double(LoftLoop.tableSteps))
                t.append(t[t.count - 1] + simd_distance(p, previous))
                previous = p
            }
            table = t
        }

        /// The t where the arc length from the start reaches `s`.
        func parameter(atLength s: Double) -> Double {
            guard length > 1e-15 else { return 0 }
            let target = min(max(s, 0), length)
            var k = 1
            while k < table.count - 1, table[k] < target { k += 1 }
            let a = table[k - 1], b = table[k]
            let f = b - a > 1e-15 ? (target - a) / (b - a) : 0
            return (Double(k - 1) + f) / Double(LoftLoop.tableSteps)
        }
    }

    struct Piece: Sendable {
        var spans: [Span]
        /// The wire edge of the profile this came from (0-based).
        var index: Int
        var length: Double { spans.reduce(0) { $0 + $1.length } }
    }

    static let tableSteps = 16

    var pieces: [Piece]
    var loopIndex: Int
    var centre: SIMD3<Double>
    /// RMS distance of the loop from its centre.
    var radius: Double

    var total: Double { pieces.reduce(0) { $0 + $1.length } }

    // MARK: From a profile

    /// `curves` holds, per wire edge, an exact curve to use instead of the
    /// profile's own segment (`LoftSectionInput.curves`).
    init?(_ profile: Profile, curves: [[[SIMD3<Double>]]?] = [], plane: SketchPlane, loopIndex: Int) {
        guard let flat = LoftLoop.flatPieces(profile, curves: curves), !flat.isEmpty else { return nil }
        func world(_ q: SIMD3<Double>) -> SIMD4<Double> {
            let p = plane.origin * q.z + plane.xAxis * q.x + plane.yAxis * q.y
            return SIMD4(p.x, p.y, p.z, q.z)
        }
        pieces = flat.enumerated().map { index, spans in
            Piece(spans: spans.map { Span($0.map(world)) }, index: index)
        }
        self.loopIndex = loopIndex
        guard pieces.allSatisfy({ $0.spans.allSatisfy { $0.poles.allSatisfy { $0.w > 1e-12 } } }) else {
            return nil
        }
        let total = pieces.reduce(0) { $0 + $1.length }
        guard total > 1e-9 else { return nil }
        centre = plane.toWorld(profile.centroid)
        radius = 1
        let samples = (0..<64).map { point(atFraction: Double($0) / 64) }
        let rms = sqrt(samples.reduce(0) { $0 + simd_distance_squared($1, centre) } / 64)
        guard rms > 1e-9, abs(profile.area) > 1e-12 else { return nil }
        radius = rms
    }

    /// The profile's boundary pieces in its own plane, as homogeneous 2D
    /// Bézier spans (x·w, y·w, w), in wire edge order.
    static func flatPieces(_ profile: Profile, curves: [[[SIMD3<Double>]]?] = []) -> [[[SIMD3<Double>]]]? {
        func h(_ p: SIMD2<Double>, _ w: Double = 1) -> SIMD3<Double> { SIMD3(p.x * w, p.y * w, w) }
        func line(_ a: SIMD2<Double>, _ b: SIMD2<Double>) -> [[SIMD3<Double>]] { [[h(a), h(b)]] }
        func quarters(_ map: (SIMD2<Double>) -> SIMD2<Double>) -> [[SIMD3<Double>]] {
            let w = sqrt(0.5)
            return (0..<4).map { k in
                let a = Double(k) * Double.pi / 2
                let r = { (p: SIMD2<Double>) in SIMD2(p.x * cos(a) - p.y * sin(a), p.x * sin(a) + p.y * cos(a)) }
                return [h(map(r(SIMD2(1, 0)))), h(map(r(SIMD2(1, 1))), w), h(map(r(SIMD2(0, 1))))]
            }
        }
        switch profile.kind {
        case let .circle(center, radius):
            guard radius > 1e-12 else { return nil }
            return [quarters { center + $0 * radius }]
        case let .ellipse(center, rx, ry, rotation):
            guard rx > 1e-12, ry > 1e-12 else { return nil }
            let c = cos(rotation), s = sin(rotation)
            return [quarters { p in
                let q = SIMD2(p.x * rx, p.y * ry)
                return center + SIMD2(q.x * c - q.y * s, q.x * s + q.y * c)
            }]
        case .polygonal:
            break
        }
        if !profile.segments.isEmpty {
            var out: [[[SIMD3<Double>]]] = []
            for (edge, segment) in profile.segments.enumerated() {
                if edge < curves.count, let exact = curves[edge] {
                    out.append(exact)
                    continue
                }
                guard let pieces = segmentPieces(segment) else { return polygonPieces(profile.loop) }
                out += pieces
            }
            return out
        }
        return polygonPieces(profile.loop)
    }

    private static func polygonPieces(_ loop: [SIMD2<Double>]) -> [[[SIMD3<Double>]]]? {
        var points: [SIMD2<Double>] = []
        for p in loop where points.last.map({ simd_distance($0, p) > 1e-9 }) ?? true { points.append(p) }
        while points.count > 1, simd_distance(points[0], points[points.count - 1]) <= 1e-9 { points.removeLast() }
        guard points.count >= 3 else { return nil }
        return points.indices.map { i in
            let a = points[i], b = points[(i + 1) % points.count]
            return [[SIMD3(a.x, a.y, 1), SIMD3(b.x, b.y, 1)]]
        }
    }

    private static func segmentPieces(_ segment: Profile.Segment) -> [[[SIMD3<Double>]]]? {
        func h(_ p: SIMD2<Double>, _ w: Double = 1) -> SIMD3<Double> { SIMD3(p.x * w, p.y * w, w) }
        if let exact = segment.exact {
            let spans = exact.intervals.count
            guard spans >= 1, exact.poles.count == 3 * spans + 1 else { return nil }
            var pieces: [[[SIMD3<Double>]]] = [[]]
            let corners = Set(exact.cornerJoints)
            for k in 0..<spans {
                if k > 0, corners.contains(k) { pieces.append([]) }
                pieces[pieces.count - 1].append((0...3).map { h(exact.poles[3 * k + $0]) })
            }
            return pieces
        }
        if let control = segment.controlPoints {
            return catmullRom(control, closed: segment.closed).map { [$0] }
        }
        if let mid = segment.mid, let arc = arcSpans(segment.start, mid, segment.end) {
            return [arc]
        }
        guard simd_distance(segment.start, segment.end) > 1e-12 else { return nil }
        return [[[h(segment.start), h(segment.end)]]]
    }

    /// A centripetal Catmull–Rom run as cubic Bézier spans, the same curve
    /// the kernel builds for a spline edge.
    private static func catmullRom(_ xy: [SIMD2<Double>], closed: Bool) -> [[SIMD3<Double>]]? {
        let n = xy.count
        guard n >= 2 else { return nil }
        func h(_ p: SIMD2<Double>) -> SIMD3<Double> { SIMD3(p.x, p.y, 1) }
        if n == 2 { return [[h(xy[0]), h(xy[1])]] }
        let spans = closed ? n : n - 1
        func P(_ i: Int) -> SIMD2<Double> {
            closed ? xy[((i % n) + n) % n] : xy[min(max(i, 0), n - 1)]
        }
        var out: [[SIMD3<Double>]] = []
        for s in 0..<spans {
            let p0 = P(s - 1), p1 = P(s), p2 = P(s + 1), p3 = P(s + 2)
            let t1: Double = sqrt(simd_distance(p0, p1))
            let t2: Double = t1 + sqrt(simd_distance(p1, p2))
            let t3: Double = t2 + sqrt(simd_distance(p2, p3))
            let third: SIMD2<Double> = (p2 - p1) / 3
            var b1: SIMD2<Double> = p1 + third, b2: SIMD2<Double> = p2 - third
            if t1 > 0, t2 > t1, t3 > t2 {
                let hh = t2 - t1
                let a1: SIMD2<Double> = (p1 - p0) / t1 * (t2 - t1)
                let a2: SIMD2<Double> = (p2 - p1) / (t2 - t1) * t1
                let d1: SIMD2<Double> = (a1 + a2) / t2
                let c1: SIMD2<Double> = (p2 - p1) / (t2 - t1) * (t3 - t2)
                let c2: SIMD2<Double> = (p3 - p2) / (t3 - t2) * (t2 - t1)
                let d2: SIMD2<Double> = (c1 + c2) / (t3 - t1)
                b1 = p1 + d1 * (hh / 3)
                b2 = p2 - d2 * (hh / 3)
            }
            out.append([h(p1), h(b1), h(b2), h(p2)])
        }
        return out
    }

    /// An arc through three points as rational quadratic spans of at most a
    /// quarter turn. Nil when the points are in a line.
    private static func arcSpans(_ a: SIMD2<Double>, _ m: SIMD2<Double>, _ b: SIMD2<Double>) -> [[SIMD3<Double>]]? {
        let d = 2 * (a.x * (m.y - b.y) + m.x * (b.y - a.y) + b.x * (a.y - m.y))
        let scale = max(simd_distance(a, m), simd_distance(m, b), simd_distance(a, b))
        guard abs(d) > 1e-12 * max(1, scale * scale) else { return nil }
        let a2 = simd_length_squared(a), m2 = simd_length_squared(m), b2 = simd_length_squared(b)
        let c = SIMD2((a2 * (m.y - b.y) + m2 * (b.y - a.y) + b2 * (a.y - m.y)) / d,
                      (a2 * (b.x - m.x) + m2 * (a.x - b.x) + b2 * (m.x - a.x)) / d)
        let r = simd_distance(a, c)
        func angle(_ p: SIMD2<Double>) -> Double { atan2(p.y - c.y, p.x - c.x) }
        let twoPi = 2 * Double.pi
        func ccw(_ from: Double, _ to: Double) -> Double {
            var x = (to - from).truncatingRemainder(dividingBy: twoPi)
            if x < 0 { x += twoPi }
            return x
        }
        let a0 = angle(a)
        let toMid = ccw(a0, angle(m)), toEnd = ccw(a0, angle(b))
        let sweep = toMid <= toEnd ? toEnd : toEnd - twoPi
        guard abs(sweep) > 1e-12 else { return nil }
        let count = max(1, Int((abs(sweep) / (Double.pi / 2) - 1e-9).rounded(.up)))
        let step = sweep / Double(count)
        let w = cos(step / 2)
        return (0..<count).map { k in
            let s0 = a0 + step * Double(k), s1 = s0 + step, sm = (s0 + s1) / 2
            let p0 = k == 0 ? a : c + r * SIMD2(cos(s0), sin(s0))
            let p2 = k == count - 1 ? b : c + r * SIMD2(cos(s1), sin(s1))
            let p1 = c + (r / w) * SIMD2(cos(sm), sin(sm))
            return [SIMD3(p0.x, p0.y, 1), SIMD3(p1.x * w, p1.y * w, w), SIMD3(p2.x, p2.y, 1)]
        }
    }

    // MARK: Orientation and seam

    /// Runs counter-clockwise seen from where `n` points.
    mutating func orient(along n: SIMD3<Double>) {
        let samples = (0..<64).map { point(atFraction: Double($0) / 64) }
        var newell = SIMD3<Double>.zero
        for i in samples.indices {
            newell += simd_cross(samples[i] - centre, samples[(i + 1) % samples.count] - centre)
        }
        guard simd_dot(newell, n) < 0 else { return }
        pieces = pieces.reversed().map { piece in
            Piece(spans: piece.spans.reversed().map { Span($0.poles.reversed()) }, index: piece.index)
        }
    }

    /// Start fractions of each piece.
    var cornerFractions: [Double] {
        let total = self.total
        var out: [Double] = [], run = 0.0
        for piece in pieces {
            out.append(run / total)
            run += piece.length
        }
        return out
    }

    func point(atFraction f: Double) -> SIMD3<Double> {
        var target = (f - floor(f)) * total
        let spans = pieces.flatMap(\.spans)
        for (k, span) in spans.enumerated() {
            if target <= span.length || k == spans.count - 1 {
                return LoftLoop.point(span.poles, span.parameter(atLength: target))
            }
            target -= span.length
        }
        return LoftLoop.project(spans[0].poles[0])
    }

    /// The same loop started where it best matches `reference` (points of
    /// the previous loop, centred and scaled, at even fractions): at one of
    /// its corners, or anywhere on a loop that is one smooth piece.
    func seamed(toMatch reference: [SIMD3<Double>]) -> LoftLoop {
        let count = reference.count
        func cost(_ start: Double) -> Double {
            var sum = 0.0
            for k in 0..<count {
                let p = (point(atFraction: start + Double(k) / Double(count)) - centre) / radius
                sum += simd_distance_squared(p, reference[k])
            }
            return sum
        }
        if pieces.count > 1 {
            let starts = cornerFractions
            var best = 0, bestCost = Double.infinity
            for (k, f) in starts.enumerated() {
                let c = cost(f)
                if c < bestCost - 1e-12 { bestCost = c; best = k }
            }
            var out = self
            out.pieces = Array(pieces[best...] + pieces[..<best])
            return out
        }
        // Every offset of a dense sampling first, then refine.
        let stride = 10, steps = count * stride
        let dense = (0..<steps).map { (point(atFraction: Double($0) / Double(steps)) - centre) / radius }
        var bestIndex = 0, bestCost = Double.infinity
        for j in 0..<steps {
            var sum = 0.0
            for k in 0..<count {
                sum += simd_distance_squared(dense[(j + stride * k) % steps], reference[k])
                if sum >= bestCost { break }
            }
            if sum < bestCost { bestCost = sum; bestIndex = j }
        }
        let best = Double(bestIndex) / Double(steps)
        var lo = best - 1.0 / Double(steps), hi = best + 1.0 / Double(steps)
        let g = (sqrt(5.0) - 1) / 2
        for _ in 0..<20 {
            let x1 = hi - g * (hi - lo), x2 = lo + g * (hi - lo)
            if cost(x1) < cost(x2) { hi = x2 } else { lo = x1 }
        }
        var start = (lo + hi) / 2
        start -= floor(start)
        if cost(start) > bestCost { start = best }
        guard start > 1e-6, start < 1 - 1e-6 else { return self }
        var out = self
        let parts = cut(pieces[0], atLengths: [start * total])
        out.pieces = [Piece(spans: parts[1] + parts[0], index: pieces[0].index)]
        return out
    }

    // MARK: Columns

    struct Column: Sendable {
        var spans: [Span]
        var piece: Int
        var loopIndex: Int

        func point(_ t: Double) -> SIMD3<Double> {
            let total = spans.reduce(0) { $0 + $1.length }
            var target = min(max(t, 0), 1) * total
            for (k, span) in spans.enumerated() {
                if target <= span.length || k == spans.count - 1 {
                    return LoftLoop.point(span.poles, span.parameter(atLength: target))
                }
                target -= span.length
            }
            return LoftLoop.project(spans[0].poles[0])
        }
    }

    func column(_ k: Int) -> Column {
        Column(spans: pieces[k].spans, piece: pieces[k].index, loopIndex: loopIndex)
    }

    /// Columns cut at the given fractions; a cut next to a corner of this
    /// loop falls on the corner.
    func columns(cutAt cuts: [Double]) -> [Column] {
        let total = self.total
        let corners = cornerFractions
        var out: [Column] = []
        for (k, piece) in pieces.enumerated() {
            let a = corners[k], b = k + 1 < corners.count ? corners[k + 1] : 1
            let inside = cuts.filter { cut in
                cut > a + 1e-4 && cut < b - 1e-4
                    && !corners.contains { abs($0 - cut) <= 1e-4 }
            }
            let parts = cut(piece, atLengths: inside.map { ($0 - a) * total })
            out += parts.map { Column(spans: $0, piece: piece.index, loopIndex: loopIndex) }
        }
        return out
    }

    /// A piece cut at arc lengths from its start (ascending).
    private func cut(_ piece: Piece, atLengths cuts: [Double]) -> [[Span]] {
        var parts: [[Span]] = [[]]
        var consumed = 0.0
        var queue = piece.spans
        var pending = cuts[...]
        while !queue.isEmpty {
            let span = queue.removeFirst()
            if let next = pending.first, next - consumed > 1e-9 * max(1, span.length),
               next - consumed < span.length - 1e-9 * max(1, span.length) {
                let t = span.parameter(atLength: next - consumed)
                let (left, right) = LoftLoop.split(span.poles, at: t)
                parts[parts.count - 1].append(Span(left))
                parts.append([])
                pending = pending.dropFirst()
                consumed = next
                queue.insert(Span(right), at: 0)
            } else {
                if let next = pending.first, abs(next - consumed) <= 1e-9 * max(1, span.length),
                   !parts[parts.count - 1].isEmpty {
                    parts.append([])
                    pending = pending.dropFirst()
                }
                parts[parts.count - 1].append(span)
                consumed += span.length
            }
        }
        return parts.filter { !$0.isEmpty }
    }

    /// One column across all sections, every section's spans on the same
    /// breaks and degree, so their poles pair one to one.
    struct CompatibleColumn: Sendable {
        var degree: Int
        var breaks: [Double]
        /// Per section, the flat pole list (`spans · degree + 1`).
        var poles: [[SIMD4<Double>]]
    }
}

nonisolated extension LoftLoop.Column {
    static func compatible(_ columns: [LoftLoop.Column]) -> LoftLoop.CompatibleColumn {
        let degree = columns.flatMap { $0.spans.map { $0.poles.count - 1 } }.max() ?? 1
        func breaks(_ column: LoftLoop.Column) -> [Double] {
            let total = max(column.spans.reduce(0) { $0 + $1.length }, 1e-300)
            var out = [0.0], run = 0.0
            for span in column.spans.dropLast() {
                run += span.length
                out.append(run / total)
            }
            out.append(1)
            return out
        }
        var merged: [Double] = []
        for b in columns.flatMap(breaks).sorted() where merged.last.map({ b - $0 > 1e-9 }) ?? true {
            merged.append(b)
        }
        merged[merged.count - 1] = 1
        var poles: [[SIMD4<Double>]] = []
        for column in columns {
            let own = breaks(column)
            var flat: [SIMD4<Double>] = []
            for (k, span) in column.spans.enumerated() {
                let a = own[k], b = own[k + 1]
                var rest = span.poles, from = a
                let inner = merged.filter { $0 > a + 1e-9 && $0 < b - 1e-9 }
                var pieces: [[SIMD4<Double>]] = []
                for cut in inner {
                    let t = (cut - from) / (b - from)
                    let (left, right) = LoftLoop.split(rest, at: t)
                    pieces.append(left)
                    rest = right
                    from = cut
                }
                pieces.append(rest)
                for piece in pieces {
                    let elevated = LoftLoop.elevated(LoftLoop.normalized(piece), to: degree)
                    flat += flat.isEmpty ? elevated : Array(elevated.dropFirst())
                }
            }
            poles.append(flat)
        }
        return LoftLoop.CompatibleColumn(degree: degree, breaks: merged, poles: poles)
    }
}

// MARK: - Rational Bézier helpers

nonisolated extension LoftLoop {
    @inline(__always)
    static func project(_ h: SIMD4<Double>) -> SIMD3<Double> { SIMD3(h.x, h.y, h.z) / h.w }

    /// End weights 1, the same curve (a Möbius reparametrisation).
    static func normalized(_ poles: [SIMD4<Double>]) -> [SIMD4<Double>] {
        let n = poles.count - 1
        guard n >= 1, poles[0].w > 0, poles[n].w > 0 else { return poles }
        var out = poles.map { $0 / poles[0].w }
        let c = pow(1 / out[n].w, 1 / Double(n))
        var f = 1.0
        for i in 0...n {
            out[i] *= f
            f *= c
        }
        out[0] /= out[0].w
        out[n] /= out[n].w
        return out
    }

    static func split(_ poles: [SIMD4<Double>], at t: Double) -> ([SIMD4<Double>], [SIMD4<Double>]) {
        var level = poles
        var left: [SIMD4<Double>] = [level[0]], right: [SIMD4<Double>] = [level[level.count - 1]]
        let s = 1 - t
        var count = level.count
        while count > 1 {
            for k in 0..<(count - 1) {
                let a: SIMD4<Double> = level[k] * s
                let b: SIMD4<Double> = level[k + 1] * t
                level[k] = a + b
            }
            count -= 1
            left.append(level[0])
            right.append(level[count - 1])
        }
        return (normalized(left), normalized(Array(right.reversed())))
    }

    static func elevated(_ poles: [SIMD4<Double>], to degree: Int) -> [SIMD4<Double>] {
        var out = poles
        while out.count - 1 < degree {
            let n = out.count - 1
            var next = [out[0]]
            for i in 1...n {
                let a = Double(i) / Double(n + 1)
                let left: SIMD4<Double> = out[i - 1] * a
                let right: SIMD4<Double> = out[i] * (1 - a)
                next.append(left + right)
            }
            next.append(out[n])
            out = next
        }
        return out
    }

    static func homogeneous(_ poles: [SIMD4<Double>], _ t: Double) -> (SIMD4<Double>, SIMD4<Double>) {
        let n = poles.count - 1
        guard n >= 1 else { return (poles[0], .zero) }
        var level = poles
        let s = 1 - t
        var count = level.count
        while count > 2 {
            for k in 0..<(count - 1) {
                let a: SIMD4<Double> = level[k] * s
                let b: SIMD4<Double> = level[k + 1] * t
                level[k] = a + b
            }
            count -= 1
        }
        let p: SIMD4<Double> = level[0] * s + level[1] * t
        let d: SIMD4<Double> = (level[1] - level[0]) * Double(n)
        return (p, d)
    }

    static func point(_ poles: [SIMD4<Double>], _ t: Double) -> SIMD3<Double> {
        project(homogeneous(poles, t).0)
    }

    /// The direction a pole list leaves its first pole, or arrives at its last.
    static func endTangent(_ poles: [SIMD4<Double>], atStart: Bool) -> SIMD3<Double> {
        let n = poles.count
        let a = atStart ? project(poles[0]) : project(poles[n - 2])
        let b = atStart ? project(poles[1]) : project(poles[n - 1])
        let d = b - a
        let l = simd_length(d)
        return l > 1e-15 ? d / l : .zero
    }

    static func rotation(from a: SIMD3<Double>, to b: SIMD3<Double>) -> simd_quatd {
        SweepLoftKit.rotation(from: simd_normalize(a), to: simd_normalize(b))
    }
}
