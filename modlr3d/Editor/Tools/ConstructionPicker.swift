//
//  ConstructionPicker.swift
//  modlr3d
//
//  The pick rules Construct ▸ Plane and Construct ▸ Axis share, as pure
//  values: which line or curve a tap ray takes (measured from the ray, so a
//  tap just beside a thin edge still lands), where each pick came from, and
//  what a tap does to the picks already made (fill the next slot, remove a
//  picked reference, or start over).
//

import Foundation
import simd

/// Where a construction pick came from: what a re-tap compares, what a
/// delete or hide drops, and what the highlight draws.
nonisolated enum ConstructionSource: Equatable {
    /// A flat or round face of a body: its triangles, valid for that mesh.
    case bodyFace(BodyID, triangles: [Int], meshRevision: UInt64)
    /// A body edge (or smooth chain) as a world polyline, valid for that mesh.
    case bodyEdge(BodyID, points: [SIMD3<Double>], meshRevision: UInt64)
    /// A sketch entity; `side` numbers a rectangle's or polygon's sides.
    case sketchEntity(SketchID, entity: UUID, side: Int)
    case constructionPlane(ConstructionPlaneID)
    case constructionAxis(ConstructionAxisID)
    /// One of the three origin planes, by its unit normal.
    case originPlane(normal: SIMD3<Double>)
    /// The world X, Y or Z axis, by its unit direction.
    case worldAxis(SIMD3<Double>)
    /// A picked point; `snapped` when it is a notable point (a corner, a
    /// sketch point), which is exact, rather than a free spot on a surface
    /// or the grid.
    case point(SIMD3<Double>, snapped: Bool = false)

    /// The document item the pick depends on, if any.
    var item: DocumentItemKey? {
        switch self {
        case .bodyFace(let id, _, _), .bodyEdge(let id, _, _): return .body(id)
        case .sketchEntity(let id, _, _): return .sketch(id)
        case .constructionPlane(let id): return .plane(id)
        case .constructionAxis(let id): return .axis(id)
        case .originPlane, .worldAxis, .point: return nil
        }
    }

    /// Whether two picks are the same thing, wherever on it each tap fell.
    /// Points match within `tolerance`.
    func isSame(as other: ConstructionSource, tolerance: Double) -> Bool {
        switch (self, other) {
        case let (.bodyFace(a, ta, _), .bodyFace(b, tb, _)):
            return a == b && Set(ta) == Set(tb)
        case let (.bodyEdge(a, pa, _), .bodyEdge(b, pb, _)):
            return a == b && Self.samePolyline(pa, pb, tolerance: max(1e-6, tolerance * 1e-3))
        case let (.sketchEntity(a, ea, sa), .sketchEntity(b, eb, sb)):
            return a == b && ea == eb && sa == sb
        case let (.constructionPlane(a), .constructionPlane(b)): return a == b
        case let (.constructionAxis(a), .constructionAxis(b)): return a == b
        case let (.originPlane(a), .originPlane(b)): return simd_length(a - b) < 1e-6
        case let (.worldAxis(a), .worldAxis(b)): return simd_length(a - b) < 1e-6
        case let (.point(a, snappedA), .point(b, snappedB)):
            // Two snapped points are the same only exactly, so two corners
            // a hair apart stay two picks; free spots share the screen reach.
            let exact = 1e-9 * max(1, simd_length(a), simd_length(b))
            return simd_length(a - b) <= (snappedA || snappedB ? exact : tolerance)
        default: return false
        }
    }

    /// Same points, either way round (a chain may come back reversed).
    private static func samePolyline(_ a: [SIMD3<Double>], _ b: [SIMD3<Double>], tolerance: Double) -> Bool {
        guard a.count == b.count, !a.isEmpty else { return false }
        func match(_ x: [SIMD3<Double>], _ y: [SIMD3<Double>]) -> Bool {
            zip(x, y).allSatisfy { simd_length($0 - $1) <= tolerance }
        }
        if match(a, b) || match(a, b.reversed()) { return true }
        // A closed loop can start anywhere: compare as point sets.
        return a.allSatisfy { p in b.contains { simd_length($0 - p) <= tolerance } }
            && b.allSatisfy { p in a.contains { simd_length($0 - p) <= tolerance } }
    }
}

nonisolated enum ConstructionPicker {

    /// A line or curve a tap can take, in world space.
    struct LineCandidate {
        var kind: RevolveAxisPicker.Kind
        /// An ordered polyline; two points for a straight line. For an
        /// unbounded line (a world axis) any two distinct points on it.
        var points: [SIMD3<Double>]
        var bounded = true
        var source: ConstructionSource
    }

    struct LineHit {
        var candidate: LineCandidate
        /// Distance between the ray and the line, world units.
        var distance: Double
        /// The point on the line nearest the ray.
        var at: SIMD3<Double>
        /// How far along the ray that is.
        var rayT: Double = 0
    }

    /// Near-ties within this fraction of the tolerance go to the kind with
    /// priority; anything clearly nearer wins whatever its kind.
    static let tieFraction = 0.25

    /// Which lines behind the nearest surface a tap can still take.
    enum HiddenLines {
        /// Body edges behind it are hidden; other lines are not.
        case bodyEdgesHidden
        /// Every line behind it is hidden.
        case allHidden
        /// A visible line wins; a sketch line or axis behind the surface
        /// only when no visible line is in reach. Body edges stay hidden.
        case visibleFirst
    }

    /// The line a tap ray takes: the nearest within `tolerance`, a near-tie
    /// going to the candidate kind with priority. Lines behind
    /// `occlusionDepth` (the ray parameter of the nearest surface) are
    /// hidden as `hidden` says. Lines are drawn depth-tested, so one behind
    /// a surface can't be seen.
    static func pickLine(rayOrigin: SIMD3<Double>, rayDirection: SIMD3<Double>,
                         candidates: [LineCandidate], tolerance: Double,
                         occlusionDepth: Double? = nil,
                         hidden: HiddenLines = .bodyEdgesHidden,
                         isOccluded: ((SIMD3<Double>) -> Bool)? = nil) -> LineHit? {
        let dir = simd_normalize(rayDirection)
        var hits: [LineHit] = []
        for candidate in candidates {
            guard let hit = nearest(rayOrigin: rayOrigin, direction: dir, candidate: candidate),
                  hit.distance <= tolerance else { continue }
            hits.append(LineHit(candidate: candidate, distance: hit.distance, at: hit.at, rayT: hit.rayT))
        }
        // Hidden: a surface lies in front of the line's own nearest point
        // (`isOccluded`), or else beyond the surface under the tap. Asked
        // lazily, best first, at most once per line.
        var cache: [Int: Bool] = [:]
        func occluded(_ index: Int) -> Bool {
            if let known = cache[index] { return known }
            let hit = hits[index]
            let result: Bool
            if let isOccluded {
                result = isOccluded(hit.at)
            } else if let depth = occlusionDepth {
                result = hit.rayT > depth + max(tolerance, 1e-3 * max(depth, 1))
            } else {
                result = false
            }
            cache[index] = result
            return result
        }
        func choose(hiding: HiddenLines) -> LineHit? {
            var live = Array(hits.indices)
            func hides(_ index: Int) -> Bool {
                hiding == .allHidden || hits[index].candidate.kind == .bodyEdge ? occluded(index) : false
            }
            while !live.isEmpty {
                guard let closest = live.min(by: { hits[$0].distance < hits[$1].distance }) else { return nil }
                if hides(closest) { live.removeAll { $0 == closest }; continue }
                let band = hits[closest].distance + tieFraction * tolerance
                let same = sameDistanceEpsilon * tolerance
                guard let best = live.filter({ hits[$0].distance <= band }).min(by: { i, j in
                    let a = hits[i], b = hits[j]
                    if a.candidate.kind != b.candidate.kind { return a.candidate.kind < b.candidate.kind }
                    // Lines in the same place on screen: the nearer one, so a
                    // far edge seen straight on never beats the near one.
                    if abs(a.distance - b.distance) <= same { return a.rayT < b.rayT }
                    return a.distance < b.distance
                }) else { return nil }
                if hides(best) { live.removeAll { $0 == best }; continue }
                return hits[best]
            }
            return nil
        }
        switch hidden {
        case .visibleFirst: return choose(hiding: .allHidden) ?? choose(hiding: .bodyEdgesHidden)
        default: return choose(hiding: hidden)
        }
    }

    /// Distances this close (a fraction of the tolerance) are the same place.
    static let sameDistanceEpsilon = 0.02

    /// The ray's closest approach to a candidate's polyline.
    private static func nearest(rayOrigin o: SIMD3<Double>, direction u: SIMD3<Double>,
                                candidate: LineCandidate)
        -> (distance: Double, rayT: Double, at: SIMD3<Double>)? {
        var best: (distance: Double, rayT: Double, at: SIMD3<Double>)?
        let points = candidate.points
        guard points.count >= 2 else { return nil }
        for i in 1..<points.count {
            let a = points[i - 1], b = points[i]
            guard let hit = RevolveAxisPicker.rayDistance(
                origin: o, direction: u, start: a, end: b, bounded: candidate.bounded),
                  best == nil || hit.distance < best!.distance else { continue }
            // The line's own point nearest the ray's closest point.
            let v = b - a
            let c = simd_dot(v, v)
            guard c > 1e-18 else { continue }
            var s = simd_dot(o + u * hit.rayT - a, v) / c
            if candidate.bounded { s = min(max(s, 0), 1) }
            best = (hit.distance, hit.rayT, a + v * s)
        }
        return best
    }

    /// Whether every point of a polyline lies on the line through its ends.
    static func isStraight(_ points: [SIMD3<Double>]) -> Bool {
        guard let start = points.first, let end = points.last, points.count >= 2 else { return false }
        let length = simd_length(end - start)
        guard length > 1e-9 else { return false }
        let u = (end - start) / length
        let tolerance = max(1e-6, length * 1e-3)
        return points.allSatisfy { p in
            simd_length((p - start) - u * simd_dot(p - start, u)) <= tolerance
        }
    }

    /// A sketch entity as world polylines for the curve slot: one per
    /// entity (a closed curve repeats its first point), or one per side of
    /// a rectangle or polygon.
    static func curvePolylines(of entity: SketchEntity, on plane: SketchPlane) -> [[SIMD3<Double>]] {
        func world(_ points: [SIMD2<Double>]) -> [SIMD3<Double>] { points.map(plane.toWorld) }
        func closed(_ points: [SIMD2<Double>]) -> [SIMD2<Double>] {
            guard let first = points.first else { return [] }
            return points + [first]
        }
        switch entity {
        case .line, .rect, .polygon:
            return RevolveAxisPicker.straightSides(of: entity).map { world([$0.0, $0.1]) }
        case let .arc(_, center, radius, startAngle, endAngle):
            let points = SketchEntity.arcPoints(
                center: center, radius: radius, startAngle: startAngle, endAngle: endAngle,
                segmentsPerTurn: SketchTessellator.circleSegments)
            return points.count >= 2 ? [world(points)] : []
        case let .circle(_, center, radius):
            guard radius > 1e-9 else { return [] }
            let points = SketchEntity.ellipsePoints(
                center: center, radiusX: radius, radiusY: radius, rotation: 0,
                segments: SketchTessellator.circleSegments)
            return [world(closed(points))]
        case let .ellipse(_, center, radiusX, radiusY, rotation):
            let points = SketchEntity.ellipsePoints(
                center: center, radiusX: radiusX, radiusY: radiusY, rotation: rotation,
                segments: SketchTessellator.circleSegments)
            return [world(closed(points))]
        case let .spline(_, points, isClosed):
            let curve = SketchEntity.splinePoints(points, closed: isClosed)
            guard curve.count >= 2 else { return [] }
            return [world(isClosed ? closed(curve) : curve)]
        }
    }

    // MARK: What a tap does to the picks

    enum SlotTap<Pick> {
        /// Fill the next slot.
        case append(Pick, ConstructionSource)
        /// Every slot was filled: start a fresh set with this pick.
        case restart(Pick, ConstructionSource)
        /// The tap is on a reference already picked for that slot kind.
        case remove(Int)
        /// Nothing the wanted slot takes is under the tap.
        case miss(ConstructionPickKind)
        /// Replace the pick at this index (same reference, new spot).
        case move(Int, Pick, ConstructionSource)
    }

    /// Where the tapped spot counts, once every slot is filled.
    enum SpotRule {
        case none
        /// One slot whose spot matters (a face at a point, a curve at a
        /// point): the same reference at another spot moves the pick.
        case own
        /// A reference then a point on it: the same reference at another
        /// spot moves the point and keeps the reference.
        case trailingPoint
    }

    /// One tap under slot-ordered construction. The tap is read as the
    /// kind the next slot wants; it removes a pick only when, read as that
    /// kind, it is a reference already picked for a slot of that kind (so
    /// a face then a point on that face fills the point slot). Once full,
    /// a tap on any picked reference removes it, and anything else the
    /// first slot takes starts over. `resolve` reads the tap as one kind.
    ///
    /// With a `spot` rule, `pickedSpots` gives each pick's current spot and
    /// `spot` a resolved pick's; a re-tap at the same spot (within
    /// `tolerance`) still removes.
    static func slotTap<Pick>(
        slots: [ConstructionPickKind], picked: [ConstructionSource], removable: Bool = true,
        tolerance: Double, spotRule: SpotRule = .none, pickedSpots: [ConstructionSource?] = [],
        spot: (Pick) -> ConstructionSource? = { _ in nil },
        resolve: (ConstructionPickKind) -> (Pick, ConstructionSource)?
    ) -> SlotTap<Pick> {
        func pickedIndex(of source: ConstructionSource, kind: ConstructionPickKind) -> Int? {
            picked.indices.first { slots[$0] == kind && picked[$0].isSame(as: source, tolerance: tolerance) }
        }
        func sameSpot(_ pick: Pick, _ index: Int) -> Bool {
            guard let a = spot(pick), index < pickedSpots.count, let b = pickedSpots[index] else { return true }
            return a.isSame(as: b, tolerance: tolerance)
        }
        if removable, picked.count >= slots.count {
            switch spotRule {
            case .none:
                break
            case .own where slots.count == 1:
                if let resolved = resolve(slots[0]), let index = pickedIndex(of: resolved.1, kind: slots[0]) {
                    return sameSpot(resolved.0, index) ? .remove(index) : .move(index, resolved.0, resolved.1)
                }
            case .trailingPoint where slots.count == 2 && slots[1] == .point:
                let point = resolve(.point)
                if let point, let index = pickedIndex(of: point.1, kind: .point) { return .remove(index) }
                if let point, let reference = resolve(slots[0]),
                   pickedIndex(of: reference.1, kind: slots[0]) != nil {
                    return .move(1, point.0, point.1)
                }
            default:
                break
            }
        }
        if picked.count < slots.count {
            let kind = slots[picked.count]
            guard let resolved = resolve(kind) else { return .miss(kind) }
            if removable, let index = pickedIndex(of: resolved.1, kind: kind) { return .remove(index) }
            return .append(resolved.0, resolved.1)
        }
        guard let first = slots.first else { return .miss(.point) }
        var firstRead: (Pick, ConstructionSource)?
        if removable {
            var seen: [ConstructionPickKind] = []
            for kind in slots where !seen.contains(kind) {
                seen.append(kind)
                guard let resolved = resolve(kind) else { continue }
                if kind == first { firstRead = resolved }
                if let index = pickedIndex(of: resolved.1, kind: kind) { return .remove(index) }
            }
        } else {
            firstRead = resolve(first)
        }
        guard let firstRead else { return .miss(first) }
        return .restart(firstRead.0, firstRead.1)
    }

    /// Indices to keep after dropping `removed`, or nil when what is left
    /// no longer sits in the slots in order (then clear them all).
    static func remaining(slots: [ConstructionPickKind]?, count: Int, removing removed: Set<Int>) -> [Int]? {
        let kept = (0..<count).filter { !removed.contains($0) }
        guard let slots else { return kept }
        for (newIndex, oldIndex) in kept.enumerated() where slots[newIndex] != slots[oldIndex] {
            return nil
        }
        return kept
    }
}

nonisolated extension AxisConstruction {
    /// What each pick slot must be, in order; nil for automatic, which
    /// takes whatever is tapped.
    var slots: [ConstructionPickKind]? {
        switch self {
        case .automatic: return nil
        case .twoPoints: return [.point, .point]
        case .twoPlanes: return [.face, .face]
        case .cylinder: return [.roundFace]
        case .alongEdge: return [.edge]
        case .perpendicularToFaceAtPoint: return [.face]
        }
    }
}

/// A mesh body's selectable edges joined end to end once per tap, so the
/// runs and smooth chains near a tap are walked without rebuilding it for
/// every segment. Follows `EdgeTopology.smoothChain`'s rule.
nonisolated struct ConstructionEdgeGraph {
    let edges: [SelectableEdge]
    private var byEndpoint: [SIMD3<Int64>: [Int]] = [:]
    private var byKernelEdge: [Int: [Int]] = [:]

    init(edges: [SelectableEdge]) {
        self.edges = edges
        for (i, e) in edges.enumerated() {
            byEndpoint[EdgeTopology.weldKey(e.start), default: []].append(i)
            byEndpoint[EdgeTopology.weldKey(e.end), default: []].append(i)
            if let k = e.kernelEdge { byKernelEdge[k, default: []].append(i) }
        }
    }

    /// The indices of the chain through `seed` whose steps turn less than
    /// `maxTurnDegrees`.
    func chain(from seed: Int, maxTurnDegrees: Float) -> [Int] {
        let cosTurn = cos(maxTurnDegrees * .pi / 180)
        func continues(_ a: SelectableEdge, _ b: SelectableEdge) -> Bool {
            guard abs(simd_dot(a.direction, b.direction)) >= cosTurn else { return false }
            let direct = min(simd_dot(a.normalA, b.normalA), simd_dot(a.normalB, b.normalB))
            let swapped = min(simd_dot(a.normalA, b.normalB), simd_dot(a.normalB, b.normalA))
            return max(direct, swapped) >= cosTurn
        }
        let initial = edges[seed].kernelEdge.flatMap { byKernelEdge[$0] } ?? [seed]
        var visited = Set(initial)
        var queue = initial
        while let i = queue.popLast() {
            let e = edges[i]
            for key in [EdgeTopology.weldKey(e.start), EdgeTopology.weldKey(e.end)] {
                for j in byEndpoint[key] ?? [] where !visited.contains(j) && continues(e, edges[j]) {
                    if let k = edges[j].kernelEdge, let group = byKernelEdge[k] {
                        for idx in group where visited.insert(idx).inserted { queue.append(idx) }
                    } else {
                        visited.insert(j)
                        queue.append(j)
                    }
                }
            }
        }
        return visited.sorted()
    }

    /// What a tapped segment means for a slot: for `.edge` its collinear
    /// run, refused (nil) when it is one facet of a round rim; for `.curve`
    /// its smooth chain. `covered` lists the segments this answer settles,
    /// so none of them is walked again this tap: a refused chain's facets,
    /// but not a run in it long enough to be accepted on its own.
    func meaning(of seed: Int, kind: ConstructionPickKind) -> (run: [Int]?, covered: [Int]) {
        let smooth = chain(from: seed, maxTurnDegrees: 20)
        guard kind == .edge else { return (smooth, smooth) }
        let run = chain(from: seed, maxTurnDegrees: 1)
        func straight(_ indices: [Int]) -> Bool {
            ConstructionPicker.isStraight(Self.ordered(indices.map { edges[$0] }))
        }
        func lengthOf(_ indices: [Int]) -> Float { indices.reduce(0) { $0 + edges[$1].length } }
        if straight(run) {
            if straight(smooth) { return (run, run) }
            // A bend continues the run: a real straight edge when clearly
            // longer than the pieces beside it, not one facet of a round rim.
            let ends = run.flatMap { [edges[$0].start, edges[$0].end] }
            let neighbours = smooth.filter { i in
                !run.contains(i) && ends.contains {
                    simd_length($0 - edges[i].start) < 1e-4 || simd_length($0 - edges[i].end) < 1e-4
                }
            }
            if let longest = neighbours.map({ edges[$0].length }).max(), lengthOf(run) >= 3 * longest {
                return (run, run)
            }
        }
        // Refused: the chain's short pieces are refused alike; a piece long
        // next to them may still be its own straight run.
        let lengths = smooth.map { edges[$0].length }.sorted()
        let typical = lengths[lengths.count / 2]
        return (nil, smooth.filter { edges[$0].length < 3 * typical })
    }

    /// Chain pieces end to end as points (local space).
    static func ordered(_ chain: [SelectableEdge]) -> [SIMD3<Double>] {
        guard let first = chain.first else { return [] }
        var remaining = Array(chain.dropFirst())
        var points = [SIMD3<Double>(first.start), SIMD3<Double>(first.end)]
        func near(_ a: SIMD3<Double>, _ b: SIMD3<Float>) -> Bool { simd_length(a - SIMD3<Double>(b)) < 1e-4 }
        while !remaining.isEmpty {
            if let last = points.last, let i = remaining.firstIndex(where: { near(last, $0.start) || near(last, $0.end) }) {
                let e = remaining.remove(at: i)
                points.append(near(last, e.start) ? SIMD3<Double>(e.end) : SIMD3<Double>(e.start))
            } else if let head = points.first,
                      let i = remaining.firstIndex(where: { near(head, $0.start) || near(head, $0.end) }) {
                let e = remaining.remove(at: i)
                points.insert(near(head, e.start) ? SIMD3<Double>(e.end) : SIMD3<Double>(e.start), at: 0)
            } else {
                break
            }
        }
        return points
    }
}
