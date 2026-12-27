//
//  PathPatternState.swift
//  modlr3d
//
//  The Pattern – Along Path tool's values and rules as a plain value: the
//  source bodies, picked path pieces (sketch curves, body edges or recorded
//  history segments) validated into a single connected open or closed chain,
//  distance type (Spacing or Total), spacing distance, quantity, orientation
//  (Uniform or Follow Path), reverse direction, and optional boolean result.
//  No document, no view model, so every rule here is unit-tested on its own.
//

import Foundation
import simd

/// One picked curve or edge piece in Pattern – Along Path.
nonisolated struct PathPatternPiece: Equatable, Sendable {
    enum Source: Equatable, Sendable {
        case sketchEntity(SketchID, entity: UUID, side: Int)
        case bodyEdge(BodyID, points: [SIMD3<Double>])
        case recorded(Int)
    }

    var source: Source
    var label: String
    var segments: [SweepPathSegment]
    /// Sampled world polyline for viewport highlighting.
    var displayPolyline: [SIMD3<Double>]
    /// Unit normal of the piece's sketch plane when picked from a sketch.
    var planeNormal: SIMD3<Double>? = nil

    func matches(_ other: Source, tolerance: Double = 1e-3) -> Bool {
        switch (source, other) {
        case let (.sketchEntity(sA, eA, sideA), .sketchEntity(sB, eB, sideB)):
            return sA == sB && eA == eB && sideA == sideB
        case let (.bodyEdge(bA, pA), .bodyEdge(bB, pB)):
            return bA == bB && Self.samePolyline(pA, pB, tolerance: max(1e-4, tolerance))
        case let (.recorded(iA), .recorded(iB)):
            return iA == iB
        default:
            return false
        }
    }

    private static func samePolyline(_ a: [SIMD3<Double>], _ b: [SIMD3<Double>], tolerance: Double) -> Bool {
        guard a.count == b.count, !a.isEmpty else { return false }
        func match(_ x: [SIMD3<Double>], _ y: [SIMD3<Double>]) -> Bool {
            zip(x, y).allSatisfy { simd_distance($0, $1) <= tolerance }
        }
        return match(a, b) || match(a, b.reversed())
    }
}

/// Converts sketch entities and body-edge polylines into exact `SweepPathSegment`s
/// and validates/chains picked pieces into one connected open or closed path.
nonisolated enum PathPatternChain {
    enum Validation: Equatable, Sendable {
        case empty
        case valid(segments: [SweepPathSegment], isClosed: Bool, length: Double)
        case invalid
    }

    static let defaultTolerance: Double = 0.75

    // MARK: Segment extraction

    /// Exact path segments for ANY sketch entity (including closed circles,
    /// ellipses, closed splines, and individual sides of rectangles/polygons).
    static func segments(
        of entity: SketchEntity,
        exact: ExactSplineCurve?,
        side: Int,
        in plane: SketchPlane
    ) -> [SweepPathSegment]? {
        switch entity {
        case .line, .arc:
            return SweepPathBuilder.segments(of: entity, exact: exact, in: plane)
        case .rect, .polygon:
            let sides = RevolveAxisPicker.straightSides(of: entity)
            guard sides.indices.contains(side) else { return nil }
            let seg = SweepPathSegment(shape: .line, points: [plane.toWorld(sides[side].0), plane.toWorld(sides[side].1)])
            return seg.isUsable ? [seg] : nil
        case let .circle(_, center, radius):
            guard radius > 1e-7 else { return nil }
            func at(_ angle: Double) -> SIMD3<Double> {
                plane.toWorld(SketchEntity.arcPoint(center: center, radius: radius, angle: angle))
            }
            let first = SweepPathSegment(shape: .arc, points: [at(0), at(.pi / 2), at(.pi)])
            let second = SweepPathSegment(shape: .arc, points: [at(.pi), at(3 * .pi / 2), at(0)])
            return first.isUsable && second.isUsable ? [first, second] : nil
        case let .ellipse(_, center, radiusX, radiusY, rotation):
            guard radiusX > 1e-7, radiusY > 1e-7 else { return nil }
            let count = 16
            let pts = SketchEntity.ellipsePoints(
                center: center, radiusX: radiusX, radiusY: radiusY, rotation: rotation, segments: count)
            return splineSegments(localPoints: pts, closed: true, in: plane)
        case let .spline(_, points, closed):
            guard points.count >= 2 else { return nil }
            if !closed {
                return SweepPathBuilder.segments(of: entity, exact: exact, in: plane)
            }
            if let exact, exact.closed, exact.poles.count == 3 * exact.intervals.count + 1 {
                let seg = SweepPathSegment(
                    shape: .spline,
                    points: exact.poles.map { plane.toWorld($0) },
                    intervals: exact.intervals.map { abs($0) })
                return seg.isUsable ? [seg] : nil
            }
            return splineSegments(localPoints: points, closed: true, in: plane)
        }
    }

    static func label(for entity: SketchEntity) -> String {
        switch entity {
        case .line, .rect, .polygon: return L("Line")
        case .arc: return L("Arc")
        case .circle: return L("Circle")
        case .ellipse: return L("Ellipse")
        case .spline: return L("Spline")
        }
    }

    /// World-space path segments from a body edge polyline: exact line when
    /// straight, exact circular arc(s) when circular, otherwise a smooth 3D
    /// cubic Bézier spline.
    static func segments(fromBodyEdge rawPoints: [SIMD3<Double>]) -> [SweepPathSegment]? {
        var pts: [SIMD3<Double>] = []
        for p in rawPoints where p.x.isFinite && p.y.isFinite && p.z.isFinite {
            if let last = pts.last, simd_distance(last, p) <= 1e-7 { continue }
            pts.append(p)
        }
        guard pts.count >= 2 else { return nil }
        if ConstructionPicker.isStraight(pts) {
            let line = SweepPathSegment(shape: .line, points: [pts[0], pts[pts.count - 1]])
            return line.isUsable ? [line] : nil
        }
        let closed = pts.count >= 4 && simd_distance(pts[0], pts[pts.count - 1]) <= 1e-3
        if let arcs = fitCircularSegments(pts, closed: closed) {
            return arcs
        }
        return fit3DSpline(pts, closed: closed).map { [$0] }
    }

    /// World polyline for viewport highlighting of any segment list.
    static func displayPolyline(of segments: [SweepPathSegment]) -> [SIMD3<Double>] {
        SweepPathBuilder.polyline(segments)
    }

    // MARK: Chaining & validation

    /// Validates that `pieces` form ONE single connected non-branching chain
    /// (open or closed), orders them end-to-end, closes endpoint tolerances,
    /// and orients the start toward `referencePoint`.
    static func resolve(
        pieces: [PathPatternPiece],
        near referencePoint: SIMD3<Double>,
        tolerance: Double = defaultTolerance
    ) -> Validation {
        guard !pieces.isEmpty else { return .empty }
        for piece in pieces {
            guard !piece.segments.isEmpty, piece.segments.allSatisfy(\.isUsable) else { return .invalid }
        }

        if pieces.count == 1 {
            let segs = pieces[0].segments
            let isClosed = simd_distance(segs[0].start, segs[segs.count - 1].end) <= tolerance
            let oriented: [SweepPathSegment]
            if isClosed {
                oriented = restartClosed(closeLoopGap(segs), near: referencePoint)
            } else {
                oriented = orientOpen(segs, near: referencePoint)
            }
            guard let path = PatternPath(segments: oriented), path.totalLength > 1e-6 else { return .invalid }
            return .valid(segments: oriented, isClosed: path.isClosed, length: path.totalLength)
        }

        // Multiple pieces: an already-closed single piece cannot join others
        // without forming a gap or branch.
        for piece in pieces {
            if simd_distance(piece.segments[0].start, piece.segments[piece.segments.count - 1].end) <= tolerance {
                return .invalid
            }
        }

        // Cluster endpoints into graph vertices within `tolerance`.
        var vertices: [SIMD3<Double>] = []
        var pieceEnds: [(start: Int, end: Int)] = []
        func vertex(for p: SIMD3<Double>) -> Int {
            if let idx = vertices.indices.first(where: { simd_distance(vertices[$0], p) <= tolerance }) {
                return idx
            }
            vertices.append(p)
            return vertices.count - 1
        }
        for piece in pieces {
            let v0 = vertex(for: piece.segments[0].start)
            let v1 = vertex(for: piece.segments[piece.segments.count - 1].end)
            if v0 == v1 { return .invalid }
            pieceEnds.append((v0, v1))
        }

        var adjacency: [[Int]] = Array(repeating: [], count: vertices.count)
        for (idx, ends) in pieceEnds.enumerated() {
            adjacency[ends.start].append(idx)
            adjacency[ends.end].append(idx)
        }
        // Reject branches (degree > 2).
        if adjacency.contains(where: { $0.count > 2 }) { return .invalid }

        let endpoints = vertices.indices.filter { adjacency[$0].count == 1 }
        guard endpoints.count == 0 || endpoints.count == 2 else { return .invalid }

        let startVertex: Int
        let startPiece: Int
        if endpoints.count == 2 {
            // Open chain: begin at whichever endpoint is nearer `referencePoint`.
            let d0 = simd_distance(vertices[endpoints[0]], referencePoint)
            let d1 = simd_distance(vertices[endpoints[1]], referencePoint)
            startVertex = d1 < d0 - 1e-6 ? endpoints[1] : endpoints[0]
            startPiece = adjacency[startVertex][0]
        } else {
            startPiece = 0
            startVertex = pieceEnds[0].start
        }

        // Walk the single connected chain.
        var visited = Set<Int>()
        var orderedRuns: [[SweepPathSegment]] = []
        var currentVertex = startVertex
        var currentPiece: Int? = startPiece
        while let idx = currentPiece {
            guard visited.insert(idx).inserted else { break }
            let ends = pieceEnds[idx]
            let forward = ends.start == currentVertex
            let run = forward ? pieces[idx].segments : reverseRun(pieces[idx].segments)
            orderedRuns.append(run)
            currentVertex = forward ? ends.end : ends.start
            let nextChoices = adjacency[currentVertex].filter { !visited.contains($0) }
            currentPiece = nextChoices.first
        }
        // Reject disconnected components (gaps).
        guard visited.count == pieces.count else { return .invalid }

        // Join runs end-to-end, closing small endpoint gaps.
        var chained = orderedRuns[0]
        for run in orderedRuns.dropFirst() {
            chained += closingGap(run, start: chained[chained.count - 1].end)
        }
        let isClosed = endpoints.isEmpty
        if isClosed {
            chained = restartClosed(closeLoopGap(chained), near: referencePoint)
        }
        guard let path = PatternPath(segments: chained), path.totalLength > 1e-6 else { return .invalid }
        return .valid(segments: chained, isClosed: path.isClosed, length: path.totalLength)
    }

    // MARK: Splitting & orientation helpers

    /// Split `segment` exactly at parameter `u` in `(0, 1)`.
    static func splitSegment(_ segment: SweepPathSegment, at rawU: Double)
        -> (first: SweepPathSegment, second: SweepPathSegment)? {
        let u = min(max(rawU, 1e-6), 1 - 1e-6)
        let curve = SweepCurve(segment)
        switch segment.shape {
        case .line:
            let cut = curve.point(u)
            let first = SweepPathSegment(shape: .line, points: [segment.start, cut])
            let second = SweepPathSegment(shape: .line, points: [cut, segment.end])
            return first.isUsable && second.isUsable ? (first, second) : nil
        case .arc:
            let cut = curve.point(u)
            let first = SweepPathSegment(shape: .arc, points: [segment.start, curve.point(u / 2), cut])
            let second = SweepPathSegment(shape: .arc, points: [cut, curve.point((u + 1) / 2), segment.end])
            return first.isUsable && second.isUsable ? (first, second) : nil
        case .spline:
            let spans = (segment.points.count - 1) / 3
            guard spans >= 1 else { return nil }
            let scaled = u * Double(spans)
            let k = min(Int(scaled), spans - 1)
            let t = min(max(scaled - Double(k), 0), 1)
            let p0 = segment.points[3 * k]
            let p1 = segment.points[3 * k + 1]
            let p2 = segment.points[3 * k + 2]
            let p3 = segment.points[3 * k + 3]
            func lerp(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> SIMD3<Double> { a + (b - a) * t }
            let ab = lerp(p0, p1), bc = lerp(p1, p2), cd = lerp(p2, p3)
            let abc = lerp(ab, bc), bcd = lerp(bc, cd), cut = lerp(abc, bcd)
            var firstPoles = Array(segment.points[...(3 * k)])
            var secondPoles: [SIMD3<Double>] = []
            if t > 1e-6 {
                firstPoles += [ab, abc, cut]
            }
            if t < 1 - 1e-6 {
                secondPoles = [cut, bcd, cd, p3]
                if k + 1 < spans {
                    secondPoles += segment.points[(3 * (k + 1) + 1)...]
                }
            } else if k + 1 < spans {
                secondPoles = Array(segment.points[(3 * (k + 1))...])
            }
            guard firstPoles.count >= 4, secondPoles.count >= 4 else { return nil }
            let first = SweepPathSegment(shape: .spline, points: firstPoles)
            let second = SweepPathSegment(shape: .spline, points: secondPoles)
            return first.isUsable && second.isUsable ? (first, second) : nil
        }
    }

    private static func orientOpen(_ segments: [SweepPathSegment], near referencePoint: SIMD3<Double>)
        -> [SweepPathSegment] {
        guard let first = segments.first, let last = segments.last else { return segments }
        if simd_distance(last.end, referencePoint) < simd_distance(first.start, referencePoint) - 1e-6 {
            return reverseRun(segments)
        }
        return segments
    }

    /// Rotate/split a closed segment loop so `s = 0` starts at the point on
    /// the loop closest to `referencePoint`.
    private static func restartClosed(_ segments: [SweepPathSegment], near referencePoint: SIMD3<Double>)
        -> [SweepPathSegment] {
        guard !segments.isEmpty else { return segments }
        var bestSeg = 0
        var bestU = 0.0
        var bestDist = Double.infinity
        for (i, seg) in segments.enumerated() {
            let curve = SweepCurve(seg)
            let steps = seg.shape == .line ? 16 : 64
            var localBestU = 0.0
            var localBestD = Double.infinity
            for k in 0...steps {
                let u = Double(k) / Double(steps)
                let d = simd_distance(curve.point(u), referencePoint)
                if d < localBestD { localBestD = d; localBestU = u }
            }
            // Refine with golden-section search in the winning bracket.
            var lo = max(0.0, localBestU - 1.0 / Double(steps))
            var hi = min(1.0, localBestU + 1.0 / Double(steps))
            for _ in 0..<24 {
                let m1 = lo + (hi - lo) / 3
                let m2 = hi - (hi - lo) / 3
                if simd_distance(curve.point(m1), referencePoint) < simd_distance(curve.point(m2), referencePoint) {
                    hi = m2
                } else {
                    lo = m1
                }
            }
            let refinedU = (lo + hi) / 2
            let refinedD = simd_distance(curve.point(refinedU), referencePoint)
            if refinedD < bestDist - 1e-9 {
                bestDist = refinedD
                bestSeg = i
                bestU = refinedU
            }
        }
        if bestU <= 1e-4 {
            return Array(segments[bestSeg...] + segments[..<bestSeg])
        }
        if bestU >= 1 - 1e-4 {
            let next = (bestSeg + 1) % segments.count
            return Array(segments[next...] + segments[..<next])
        }
        guard let (first, second) = splitSegment(segments[bestSeg], at: bestU) else {
            return Array(segments[bestSeg...] + segments[..<bestSeg])
        }
        return [second] + segments[(bestSeg + 1)...] + segments[..<bestSeg] + [first]
    }

    private static func reverseRun(_ run: [SweepPathSegment]) -> [SweepPathSegment] {
        run.reversed().map { $0.reversed() }
    }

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

    private static func closeLoopGap(_ segments: [SweepPathSegment]) -> [SweepPathSegment] {
        var out = segments
        guard let first = out.first, let last = out.last,
              simd_distance(first.start, last.end) > 0 else { return out }
        out[out.count - 1].points[out[out.count - 1].points.count - 1] = first.start
        return out
    }

    // MARK: Curve fitting

    private static func splineSegments(localPoints: [SIMD2<Double>], closed: Bool, in plane: SketchPlane)
        -> [SweepPathSegment]? {
        let spans = CatmullRomBezier.spans(localPoints, closed: closed)
        guard let first = spans.first else { return nil }
        var poles = [first.p0]
        for span in spans { poles += [span.p1, span.p2, span.p3] }
        let seg = SweepPathSegment(
            shape: .spline,
            points: poles.map { plane.toWorld($0) },
            intervals: spans.map { max(simd_distance($0.p0, $0.p3).squareRoot(), 1e-9) })
        return seg.isUsable ? [seg] : nil
    }

    /// Fits exact circular arc segment(s) when every point of `pts` lies on a
    /// single 3D circle and progresses monotonically around it.
    private static func fitCircularSegments(_ pts: [SIMD3<Double>], closed: Bool) -> [SweepPathSegment]? {
        let loop = closed ? Array(pts.dropLast()) : pts
        guard loop.count >= 3 else { return nil }
        let a = loop[0]
        let b = loop[loop.count / 3]
        let c = loop[closed ? (2 * loop.count) / 3 : loop.count - 1]
        let ab = b - a, ac = c - a
        let n = simd_cross(ab, ac)
        let n2 = simd_length_squared(n)
        guard n2 > 1e-16 else { return nil }
        let toCenter = (simd_length_squared(ac) * simd_cross(n, ab)
                        + simd_length_squared(ab) * simd_cross(ac, n)) / (2 * n2)
        let center = a + toCenter
        let radius = simd_length(toCenter)
        guard radius > 1e-6, radius < 1e7 else { return nil }
        let axis = n / n2.squareRoot()
        let x = (a - center) / radius
        let y = simd_cross(axis, x)
        let tol = max(1e-3, radius * 2e-3)

        var prevAngle = 0.0
        var totalSweep = 0.0
        for p in pts.dropFirst() {
            let rel = p - center
            let planeErr = abs(simd_dot(rel, axis))
            let radialErr = abs(simd_length(rel - axis * simd_dot(rel, axis)) - radius)
            guard planeErr <= tol, radialErr <= tol else { return nil }
            let ang = atan2(simd_dot(rel, y), simd_dot(rel, x))
            var delta = ang - prevAngle
            while delta <= -.pi { delta += 2 * .pi }
            while delta > .pi { delta -= 2 * .pi }
            guard delta >= -1e-3 else { return nil }
            totalSweep += max(0, delta)
            prevAngle = ang
        }

        func at(_ angle: Double) -> SIMD3<Double> {
            center + radius * (cos(angle) * x + sin(angle) * y)
        }
        if closed {
            guard abs(totalSweep - 2 * .pi) < 0.1 else { return nil }
            let s1 = SweepPathSegment(shape: .arc, points: [at(0), at(.pi / 2), at(.pi)])
            let s2 = SweepPathSegment(shape: .arc, points: [at(.pi), at(3 * .pi / 2), at(0)])
            return s1.isUsable && s2.isUsable ? [s1, s2] : nil
        }
        guard totalSweep > 1e-4, totalSweep < 2 * .pi - 1e-3 else { return nil }
        if totalSweep <= .pi {
            let seg = SweepPathSegment(shape: .arc, points: [pts[0], at(totalSweep / 2), pts[pts.count - 1]])
            return seg.isUsable ? [seg] : nil
        }
        let mid = at(totalSweep / 2)
        let s1 = SweepPathSegment(shape: .arc, points: [pts[0], at(totalSweep / 4), mid])
        let s2 = SweepPathSegment(shape: .arc, points: [mid, at(3 * totalSweep / 4), pts[pts.count - 1]])
        return s1.isUsable && s2.isUsable ? [s1, s2] : nil
    }

    /// Centripetal Catmull-Rom cubic Bézier spline in 3D for general curved body edges.
    private static func fit3DSpline(_ pts: [SIMD3<Double>], closed: Bool) -> SweepPathSegment? {
        var knots = closed ? Array(pts.dropLast()) : pts
        guard knots.count >= (closed ? 3 : 2) else { return nil }
        // Downsample very dense tessellations while preserving endpoints.
        if knots.count > 48 {
            let strideStep = Double(knots.count - 1) / 47.0
            knots = (0..<48).map { knots[min(Int((Double($0) * strideStep).rounded()), knots.count - 1)] }
        }
        let n = knots.count
        let spanCount = closed ? n : n - 1
        func knot(_ i: Int) -> SIMD3<Double> {
            if closed { return knots[(i % n + n) % n] }
            if i < 0 { return knots[0] * 2 - knots[1] }
            if i >= n { return knots[n - 1] * 2 - knots[n - 2] }
            return knots[i]
        }
        var poles: [SIMD3<Double>] = [knots[0]]
        var intervals: [Double] = []
        for i in 0..<spanCount {
            let p0 = knot(i - 1), p1 = knot(i), p2 = knot(i + 1), p3 = knot(i + 2)
            let d01 = max(simd_distance(p0, p1).squareRoot(), 1e-6)
            let d12 = max(simd_distance(p1, p2).squareRoot(), 1e-6)
            let d23 = max(simd_distance(p2, p3).squareRoot(), 1e-6)
            let s01: SIMD3<Double> = (p1 - p0) / d01
            let s02: SIMD3<Double> = (p2 - p0) / (d01 + d12)
            let s12: SIMD3<Double> = (p2 - p1) / d12
            let s13: SIMD3<Double> = (p3 - p1) / (d12 + d23)
            let s23: SIMD3<Double> = (p3 - p2) / d23
            let t1: SIMD3<Double> = (s01 - s02 + s12) * d12
            let t2: SIMD3<Double> = (s12 - s13 + s23) * d12
            poles += [p1 + t1 / 3, p2 - t2 / 3, p2]
            intervals.append(d12)
        }
        let seg = SweepPathSegment(shape: .spline, points: poles, intervals: intervals)
        return seg.isUsable ? seg : nil
    }
}

/// Pure-value state for Pattern – Along Path on bodies.
nonisolated struct PathPatternState: Equatable, Sendable {
    enum Status: Equatable {
        case noBodies
        case needsPath
        case invalidPath
        case needsQuantity
        case needsDistance
        /// Subtract or Intersect with no body to act on.
        case needsTargets(BooleanIntent.Op)
        case ready(bodies: Int)
    }

    enum PickMode: Equatable, Sendable {
        case path
        case bodies
        case targets
    }

    var sources: [BodyID]
    /// New Body, or what the originals and copies do to `targets`.
    var op: BooleanIntent.Op = .newBody
    /// The bodies a result acts on. Remembered, and ignored, under New Body.
    var targets: [BodyID] = [] {
        didSet { if !oldValue.isEmpty, lacksTargets { pickMode = .targets } }
    }
    /// What a viewport tap edits: path curves/edges (default), source bodies,
    /// or result targets.
    var pickMode: PickMode = .path

    /// Picked path pieces (in pick order), highlighted in the viewport and
    /// shown as removable chips in Options.
    var pathPieces: [PathPatternPiece] = []
    /// Validated, ordered, end-to-end world segments (empty when none or invalid).
    var resolvedPath: [SweepPathSegment] = []
    var isPathClosed: Bool = false
    var pathLength: Double = 0
    /// Cached start point, unit tangent, and plane normal (when planar) of the
    /// active oriented path (`s = 0`).
    var pathStartPoint: SIMD3<Double>?
    var pathStartTangent: SIMD3<Double>?
    var pathPlaneNormal: SIMD3<Double>?
    /// True when picked pieces have gaps or branches.
    var pathInvalid: Bool = false
    /// Combined world bounds centre of `sources` (arrow origin and Follow Path pivot).
    var sourcesCenter: SIMD3<Double>

    var distanceType: PatternDirection.DistanceType = .spacing
    /// Adjacent arc-length spacing in mm (used when `distanceType == .spacing`).
    var spacing: Double = 0
    /// Total instances, original included.
    var count: Int = 1
    /// False = Uniform (keep orientation); true = Follow Path (rotate with curve).
    var rotateInstances: Bool = false
    /// Traverse the resolved path in reverse order.
    var reverseDirection: Bool = false

    init(
        sources: [BodyID],
        center: SIMD3<Double>,
        pathPieces: [PathPatternPiece] = [],
        distanceType: PatternDirection.DistanceType = .spacing,
        spacing: Double = 0,
        count: Int = 1,
        rotateInstances: Bool = false,
        reverseDirection: Bool = false
    ) {
        self.sources = sources
        self.sourcesCenter = center
        self.pathPieces = pathPieces
        self.distanceType = distanceType
        self.spacing = max(0, spacing)
        self.count = count
        self.rotateInstances = rotateInstances
        self.reverseDirection = reverseDirection
        self.pickMode = sources.isEmpty ? .bodies : .path
        resolvePath()
    }

    /// A fresh tool: every selected body, Spacing 0 mm, 1×, Uniform, ready to
    /// tap curves or edges for the path.
    static func opening(sources: [BodyID], center: SIMD3<Double>) -> PathPatternState {
        PathPatternState(sources: sources, center: center)
    }

    // MARK: Derived

    var hasValidPath: Bool { !resolvedPath.isEmpty && !pathInvalid && pathLength > 1e-6 }

    var initialTangent: SIMD3<Double>? {
        guard hasValidPath else { return nil }
        return pathStartTangent
    }

    var maxQuantity: Int {
        PatternKit.maxPathQuantity(bodyCount: max(1, sources.count))
    }

    var hasResult: Bool { op != .newBody }

    var instanceCount: Int { max(1, count) }

    var totalBodies: Int { PatternKit.saturatingProduct([sources.count, instanceCount]) }

    /// Distance from `sourcesCenter` along `initialTangent` where the Spacing
    /// drag arrow sits: at `rest` when unused or 0, else past copy 1.
    func arrowOffset(rest: Double, margin: Double) -> Double {
        guard count > 1, spacing > 1e-9 else { return rest }
        return spacing + margin
    }

    private var lacksTargets: Bool { targets.isEmpty && (op == .subtract || op == .intersect) }

    var status: Status {
        if sources.isEmpty { return .noBodies }
        if pathInvalid { return .invalidPath }
        if !hasValidPath { return .needsPath }
        if count < 2 { return .needsQuantity }
        if distanceType == .spacing && spacing <= 1e-9 { return .needsDistance }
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

    // MARK: Path edits

    /// Add `piece` to the path, or remove it if already picked. Revalidates
    /// the chain without discarding disconnected pieces so a gap can be closed
    /// on the next tap.
    mutating func togglePathPiece(_ piece: PathPatternPiece) {
        if let idx = pathPieces.firstIndex(where: { $0.matches(piece.source) }) {
            pathPieces.remove(at: idx)
        } else {
            pathPieces.append(piece)
        }
        resolvePath()
    }

    mutating func removePathPiece(at index: Int) {
        guard pathPieces.indices.contains(index) else { return }
        pathPieces.remove(at: index)
        resolvePath()
    }

    mutating func clearPath() {
        pathPieces.removeAll()
        resolvePath()
    }

    mutating func resolvePath() {
        switch PathPatternChain.resolve(pieces: pathPieces, near: sourcesCenter) {
        case .empty:
            resolvedPath = []
            isPathClosed = false
            pathLength = 0
            pathStartPoint = nil
            pathStartTangent = nil
            pathPlaneNormal = nil
            pathInvalid = false
        case let .valid(segments, closed, length):
            resolvedPath = segments
            isPathClosed = closed
            pathLength = length
            pathInvalid = false
            refreshPathStartFrame()
        case .invalid:
            resolvedPath = []
            isPathClosed = false
            pathLength = 0
            pathStartPoint = nil
            pathStartTangent = nil
            pathPlaneNormal = nil
            pathInvalid = true
        }
    }

    private mutating func refreshPathStartFrame() {
        guard let path = PatternPath(segments: resolvedPath, reverseDirection: reverseDirection) else {
            pathStartPoint = nil
            pathStartTangent = nil
            pathPlaneNormal = nil
            return
        }
        let start = path.startPoint
        var tangent = path.startTangent
        let normal = Self.resolvePlaneNormal(pieces: pathPieces, path: path, tangent: tangent)
        if let n = normal {
            let inPlane = tangent - n * simd_dot(tangent, n)
            if simd_length_squared(inPlane) > 1e-12 {
                tangent = simd_normalize(inPlane)
            }
        }
        pathStartPoint = start
        pathStartTangent = tangent
        pathPlaneNormal = normal
    }

    /// Resolves the unit plane normal of the active path: first from shared
    /// sketch-plane metadata on picked pieces, else by fitting a plane to the
    /// sampled 3D path points (nil for non-planar 3D curves or single straight
    /// body edges).
    private static func resolvePlaneNormal(
        pieces: [PathPatternPiece],
        path: PatternPath,
        tangent: SIMD3<Double>
    ) -> SIMD3<Double>? {
        let p0 = path.startPoint
        let tol = max(1e-2, path.totalLength * 1e-3)
        if !pieces.isEmpty, pieces.allSatisfy({ $0.planeNormal != nil }),
           let firstRaw = pieces[0].planeNormal, simd_length_squared(firstRaw) > 1e-12 {
            let n = simd_normalize(firstRaw)
            let allParallel = pieces.dropFirst().allSatisfy { piece in
                guard let other = piece.planeNormal, simd_length_squared(other) > 1e-12 else { return false }
                return abs(simd_dot(n, simd_normalize(other))) > 1 - 1e-3
            }
            if allParallel,
               abs(simd_dot(n, tangent)) < 1e-2,
               path.samples.allSatisfy({ abs(simd_dot($0.point - p0, n)) <= tol }) {
                return n
            }
        }
        var bestCross = SIMD3<Double>.zero
        var bestLen2 = 0.0
        for sample in path.samples {
            let c = simd_cross(tangent, sample.point - p0)
            let l2 = simd_length_squared(c)
            if l2 > bestLen2 {
                bestLen2 = l2
                bestCross = c
            }
        }
        let minArea = max(1e-4, path.totalLength * 1e-3)
        guard bestLen2 > minArea * minArea else { return nil }
        let n = simd_normalize(bestCross)
        guard path.samples.allSatisfy({ abs(simd_dot($0.point - p0, n)) <= tol }) else { return nil }
        return n
    }

    // MARK: Value edits

    mutating func setSpacing(_ mm: Double) {
        guard mm.isFinite else { return }
        spacing = max(0, mm)
    }

    mutating func setCount(_ value: Int) {
        count = min(max(1, value), maxQuantity)
    }

    mutating func setDistanceType(_ type: PatternDirection.DistanceType) {
        guard type != distanceType else { return }
        distanceType = type
        if type == .total {
            if count == 1 {
                count = min(3, maxQuantity)
            }
        } else if spacing <= 1e-9, hasValidPath, count >= 2 {
            let derived = isPathClosed ? pathLength / Double(count) : pathLength / Double(count - 1)
            spacing = max(0, (derived * 10).rounded() / 10)
        }
    }

    mutating func setRotateInstances(_ followPath: Bool) {
        rotateInstances = followPath
    }

    mutating func setReverseDirection(_ reversed: Bool) {
        reverseDirection = reversed
        refreshPathStartFrame()
    }

    /// A drag starts on the Spacing arrow: an unused pattern (1×) bumps to 3×
    /// and starts at `resting` so copies appear immediately under the finger.
    mutating func beginDrag(resting: Double) {
        distanceType = .spacing
        if count == 1 {
            count = min(3, maxQuantity)
            if spacing <= 1e-9 {
                spacing = max(0, resting)
            }
        }
    }

    // MARK: Bodies & Result

    mutating func toggleSource(_ id: BodyID) {
        targets.removeAll { $0 == id }
        if let i = sources.firstIndex(of: id) {
            sources.remove(at: i)
        } else {
            sources.append(id)
            clampCounts()
        }
    }

    mutating func setOp(_ next: BooleanIntent.Op, touching: [BodyID]) {
        guard next != op else { return }
        let wasNewBody = op == .newBody
        op = next
        if next == .union { targets.removeAll(where: sources.contains) }
        if next == .newBody {
            if pickMode == .targets { pickMode = .path }
            return
        }
        if wasNewBody, targets.isEmpty { targets = touching.filter { !sources.contains($0) } }
        if lacksTargets { pickMode = .targets }
    }

    mutating func tapBody(_ id: BodyID) {
        if sources.contains(id), pickMode != .targets || (op != .subtract && op != .intersect) {
            toggleSource(id)
        } else if hasResult, let i = targets.firstIndex(of: id) {
            targets.remove(at: i)
        } else if sources.isEmpty || !hasResult || pickMode != .targets {
            toggleSource(id)
        } else {
            targets.append(id)
        }
    }

    mutating func keepSources(where exists: (BodyID) -> Bool) {
        sources.removeAll { !exists($0) }
        targets.removeAll { !exists($0) }
    }

    func result(ref: (BodyID) -> BodyRef?) -> BooleanIntent? {
        guard hasResult else { return nil }
        return BooleanIntent(op: op, resolvedTargets: targets.compactMap(ref))
    }

    mutating func clampCounts() {
        count = min(max(1, count), maxQuantity)
    }

    // MARK: Spec

    var spec: PatternSpec {
        PatternSpec(
            kind: .alongPath,
            axis: initialTangent ?? SIMD3(1, 0, 0),
            center: sourcesCenter,
            count: count,
            spacing: spacing,
            totalAngle: 0,
            rotateInstances: rotateInstances,
            path: resolvedPath,
            pathDistanceType: distanceType,
            reverseDirection: reverseDirection ? true : nil
        )
    }

    /// The tool filled from a recorded along-path step. Preserves the exact
    /// recorded path order without auto-flipping it.
    static func from(
        spec: PatternSpec,
        sources: [BodyID],
        result: BooleanIntent? = nil,
        center: SIMD3<Double>
    ) -> PathPatternState {
        let recorded = spec.path ?? []
        let pieces: [PathPatternPiece] = recorded.enumerated().map { idx, seg in
            let label: String
            switch seg.shape {
            case .line: label = L("Line")
            case .arc: label = L("Arc")
            case .spline: label = L("Spline")
            }
            return PathPatternPiece(
                source: .recorded(idx),
                label: label,
                segments: [seg],
                displayPolyline: PathPatternChain.displayPolyline(of: [seg]))
        }
        var state = PathPatternState(
            sources: sources,
            center: center,
            pathPieces: pieces,
            distanceType: spec.resolvedPathDistanceType,
            spacing: max(0, spec.spacing),
            count: max(1, spec.count),
            rotateInstances: spec.rotateInstances,
            reverseDirection: spec.isPathReversed
        )
        // Preserve exact recorded orientation instead of re-orienting toward `center`.
        if let path = PatternPath(segments: recorded) {
            state.resolvedPath = recorded
            state.isPathClosed = path.isClosed
            state.pathLength = path.totalLength
            state.pathInvalid = false
            state.refreshPathStartFrame()
        }
        if let result, result.op != .newBody {
            state.op = result.op
            state.targets = result.resolvedTargets.map(\.bodyID)
        }
        return state
    }
}

/// What the tool pill and options say for Pattern – Along Path.
nonisolated enum PathPatternText {
    static func status(_ status: PathPatternState.Status) -> BodyToolText.Status {
        switch status {
        case .noBodies:
            BodyToolText.Status(text: L("Tap a body to pattern"), isFailure: true)
        case .needsPath:
            BodyToolText.Status(text: L("Tap curves or edges for the path"), isFailure: true)
        case .invalidPath:
            BodyToolText.Status(
                text: L("The path has gaps or branches. Select one chain of connected curves or edges."),
                isFailure: true)
        case .needsQuantity:
            BodyToolText.Status(text: L("Set a quantity of 2 or more"), isFailure: true)
        case .needsDistance:
            BodyToolText.Status(text: L("Set a distance"), isFailure: true)
        case let .needsTargets(op):
            BodyToolText.Status(
                text: op == .intersect
                    ? BooleanToolText.emptyList(.intersect, primary: false)
                    : BooleanToolText.emptyList(.subtract, primary: true),
                isFailure: true)
        case let .ready(n):
            BodyToolText.Status(text: LCount(n, one: "\(n) body", other: "\(n) bodies"), isFailure: false)
        }
    }

    static var title: String { L("Pattern – Along Path") }
    static var pickPathInstruction: String { L("Tap curves or edges to form a path") }
    static var dragInstruction: String { L("Drag the arrow, or tap curves to edit the path") }
    static var totalInstruction: String { L("Set quantity, or tap curves to edit the path") }
    static var pickBodiesInstruction: String { L("Tap a body to add or remove") }
    static var pickTargetsInstruction: String { L("Tap a body for the result") }
    static var invalidPathMessage: String {
        L("The path has gaps or branches. Select one chain of connected curves or edges.")
    }
}
