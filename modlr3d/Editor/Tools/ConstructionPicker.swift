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
            // Two snapped points are the same only to the precision the
            // mesh stores, so two corners a hair apart stay two picks; free
            // spots share the screen reach.
            let exact = 1e-6 * max(1, simd_length(a), simd_length(b))
            return simd_length(a - b) <= (snappedA || snappedB ? exact : tolerance)
        default: return false
        }
    }

    /// The same points in the same order, either way round. A body's curve
    /// always starts at the same place (`ConstructionEdgeGraph.settled`), so
    /// a closed one needs no other comparison.
    private static func samePolyline(_ a: [SIMD3<Double>], _ b: [SIMD3<Double>], tolerance: Double) -> Bool {
        guard a.count == b.count, !a.isEmpty else { return false }
        func match(_ x: [SIMD3<Double>], _ y: [SIMD3<Double>]) -> Bool {
            zip(x, y).allSatisfy { simd_length($0 - $1) <= tolerance }
        }
        return match(a, b) || match(a, b.reversed())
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
        // A curve gives one hit per stretch in reach, so its visible part
        // can still be taken where another part of it is hidden.
        var hits: [LineHit] = []
        var owner: [Int] = []
        for (index, candidate) in candidates.enumerated() {
            for hit in approaches(rayOrigin: rayOrigin, direction: dir, candidate: candidate, within: tolerance) {
                hits.append(LineHit(candidate: candidate, distance: hit.distance, at: hit.at, rayT: hit.rayT))
                owner.append(index)
            }
        }
        // Hidden: a surface lies in front of the line's own nearest point
        // (`isOccluded`), or else beyond the surface under the tap. Asked
        // lazily, best first, at most once per stretch.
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
                let inBand = live.filter { hits[$0].distance <= band }
                guard let kind = inBand.map({ hits[$0].candidate.kind }).min() else { return nil }
                let ofKind = inBand.filter { hits[$0].candidate.kind == kind }
                guard let least = ofKind.map({ hits[$0].distance }).min() else { return nil }
                // Lines in the same place on screen: the nearer one, so a
                // far edge seen straight on never beats the near one, nor
                // the back of a rim its front.
                let samePlace = ofKind.filter { hits[$0].distance <= least + sameDistanceEpsilon * tolerance }
                guard let front = samePlace.min(by: { hits[$0].rayT < hits[$1].rayT }) else { return nil }
                // On that line, the point nearest the tap, not the nearest
                // to the eye.
                let best = samePlace.filter {
                    owner[$0] == owner[front] && hits[$0].rayT <= hits[front].rayT + tolerance
                }.min { hits[$0].distance < hits[$1].distance } ?? front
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

    /// Where the ray passes a candidate's polyline within `reach`: the
    /// closest approach of each stretch about a quarter of the reach long,
    /// so their number depends on the reach and not on the tessellation.
    private static func approaches(rayOrigin o: SIMD3<Double>, direction u: SIMD3<Double>,
                                   candidate: LineCandidate, within reach: Double)
        -> [(distance: Double, rayT: Double, at: SIMD3<Double>)] {
        var out: [(distance: Double, rayT: Double, at: SIMD3<Double>)] = []
        var best: (distance: Double, rayT: Double, at: SIMD3<Double>)?
        var stretch = 0.0
        func endStretch() {
            if let best { out.append(best) }
            best = nil
            stretch = 0
        }
        let points = candidate.points
        guard points.count >= 2 else { return [] }
        for i in 1..<points.count {
            let a = points[i - 1], b = points[i]
            let v = b - a
            let c = simd_dot(v, v)
            // A zero-length piece neither counts nor ends a stretch.
            guard c > 1e-18, let hit = RevolveAxisPicker.rayDistance(
                origin: o, direction: u, start: a, end: b, bounded: candidate.bounded) else { continue }
            guard hit.distance <= reach else { endStretch(); continue }
            if best == nil || hit.distance < best!.distance {
                // The line's own point nearest the ray's closest point.
                var s = simd_dot(o + u * hit.rayT - a, v) / c
                if candidate.bounded { s = min(max(s, 0), 1) }
                best = (hit.distance, hit.rayT, a + v * s)
            }
            stretch += c.squareRoot()
            if stretch >= reach / 4 { endStretch() }
        }
        endStretch()
        return out
    }

    /// The point on a polyline nearest a ray, and how far apart they are.
    /// Where the ray passes two parts of it equally closely, the nearer one.
    static func nearest(on points: [SIMD3<Double>], rayOrigin: SIMD3<Double>, direction: SIMD3<Double>)
        -> (point: SIMD3<Double>, distance: Double)? {
        let u = simd_normalize(direction)
        let slack = ConstructionPlaneKit.length(points) * 1e-6
        var best: (point: SIMD3<Double>, distance: Double, rayT: Double)?
        for (a, b) in zip(points, points.dropFirst()) {
            guard let hit = RevolveAxisPicker.rayDistance(origin: rayOrigin, direction: u, start: a, end: b,
                                                          bounded: true) else { continue }
            if let best, hit.distance > best.distance + slack
                || (hit.distance > best.distance - slack && hit.rayT >= best.rayT) { continue }
            let v = b - a
            let s = min(max(simd_dot(rayOrigin + u * hit.rayT - a, v) / simd_dot(v, v), 0), 1)
            best = (a + v * s, hit.distance, hit.rayT)
        }
        return best.map { ($0.point, $0.distance) }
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

    /// Where a pick of `kind` goes among picks of `kinds` so they stay in
    /// slot order.
    static func insertionIndex(of kind: ConstructionPickKind, among kinds: [ConstructionPickKind],
                               slots: [ConstructionPickKind]) -> Int {
        let slot = slots.firstIndex(of: kind) ?? slots.count
        return kinds.firstIndex { (slots.firstIndex(of: $0) ?? slots.count) > slot } ?? kinds.count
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
        case .perpendicularToFaceAtPoint: return [.face, .point]
        }
    }

    /// The slots hold different kinds and either may be filled first.
    var fillsInAnyOrder: Bool { self == .perpendicularToFaceAtPoint }
}

/// A mesh body's selectable edges joined end to end once per tap, so the
/// runs and smooth chains near a tap are walked without rebuilding it for
/// every segment. Follows `EdgeTopology.smoothChain`'s rule.
nonisolated struct ConstructionEdgeGraph {
    let edges: [SelectableEdge]
    private var byEndpoint: [SIMD3<Int64>: [Int]] = [:]
    private var byKernelEdge: [Int: [Int]] = [:]
    /// Smooth chains already walked, and which one each segment is in.
    private var smoothChains: [SmoothChain] = []
    private var smoothChainOf: [Int: Int] = [:]

    private struct SmoothChain {
        var members: [Int]
        var isStraight: Bool
        /// The median piece length.
        var typicalLength: Float
    }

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

    private mutating func smoothChain(of seed: Int) -> SmoothChain {
        if let known = smoothChainOf[seed] { return smoothChains[known] }
        let members = chain(from: seed, maxTurnDegrees: 20)
        let lengths = members.map { edges[$0].length }.sorted()
        let chain = SmoothChain(members: members, isStraight: areCollinear(members),
                                typicalLength: lengths[lengths.count / 2])
        for i in members { smoothChainOf[i] = smoothChains.count }
        smoothChains.append(chain)
        return chain
    }

    /// Whether the pieces all lie on one line, whatever their order.
    private func areCollinear(_ indices: [Int]) -> Bool {
        let points = indices.flatMap { [SIMD3<Double>(edges[$0].start), SIMD3<Double>(edges[$0].end)] }
        guard let any = points.first else { return false }
        func farthest(from p: SIMD3<Double>) -> SIMD3<Double> {
            points.max { simd_length_squared($0 - p) < simd_length_squared($1 - p) } ?? p
        }
        let end = farthest(from: any)
        return ConstructionPicker.isStraight([end] + points + [farthest(from: end)])
    }

    /// What a tapped segment means for a slot: for `.edge` its collinear
    /// run, refused (nil) when it is one facet of a round rim; for `.curve`
    /// its smooth chain. The run is in order, end to end, in local space.
    /// `covered` lists the segments this answer settles, so none of them is
    /// walked again this tap: a refused chain's facets, but not a run in it
    /// long enough to be accepted on its own.
    mutating func meaning(of seed: Int, kind: ConstructionPickKind) -> (run: [SIMD3<Double>]?, covered: [Int]) {
        let smooth = smoothChain(of: seed)
        guard kind == .edge else {
            let whole = path(through: seed, in: Set(smooth.members))
            return (whole.points, whole.pieces)
        }
        let run = path(through: seed, in: Set(chain(from: seed, maxTurnDegrees: 1)))
        if ConstructionPicker.isStraight(run.points) {
            if smooth.isStraight { return (run.points, run.pieces) }
            // A bend continues the run: a real straight edge when clearly
            // longer than the pieces beside it, not one facet of a round rim.
            let runPieces = Set(run.pieces)
            let inChain = Set(smooth.members)
            let keys = Set(run.pieces.flatMap {
                [EdgeTopology.weldKey(edges[$0].start), EdgeTopology.weldKey(edges[$0].end)]
            })
            let longest = keys.flatMap { byEndpoint[$0] ?? [] }
                .filter { inChain.contains($0) && !runPieces.contains($0) }
                .map { edges[$0].length }.max()
            let length = run.pieces.reduce(Float(0)) { $0 + edges[$1].length }
            if let longest, length >= 3 * longest { return (run.points, run.pieces) }
        }
        // Refused: the chain's short pieces are refused alike; a piece long
        // next to them may still be its own straight run.
        return (nil, smooth.members.filter { edges[$0].length < 3 * smooth.typicalLength })
    }

    /// The pieces of `members` end to end through `seed`, walked both ways
    /// until an end, a junction where more than two of them meet, or, for a
    /// closed loop, `seed` again (the first point is then repeated last).
    /// The points start and run the same way whichever piece is `seed`.
    func path(through seed: Int, in members: Set<Int>) -> (points: [SIMD3<Double>], pieces: [Int]) {
        var used: Set<Int> = [seed]
        func walk(from start: SIMD3<Float>) -> (points: [SIMD3<Double>], pieces: [Int]) {
            var points: [SIMD3<Double>] = []
            var pieces: [Int] = []
            var at = EdgeTopology.weldKey(start)
            while true {
                let here = (byEndpoint[at] ?? []).filter(members.contains)
                guard here.count == 2, let next = here.first(where: { !used.contains($0) }) else { break }
                used.insert(next)
                pieces.append(next)
                let e = edges[next]
                let far = EdgeTopology.weldKey(e.start) == at ? e.end : e.start
                points.append(SIMD3<Double>(far))
                at = EdgeTopology.weldKey(far)
            }
            return (points, pieces)
        }
        let after = walk(from: edges[seed].end)
        let before = walk(from: edges[seed].start)
        let points = before.points.reversed()
            + [SIMD3<Double>(edges[seed].start), SIMD3<Double>(edges[seed].end)] + after.points
        return (Self.settled(points), before.pieces.reversed() + [seed] + after.pieces)
    }

    /// The same polyline with a start and direction that depend only on its
    /// shape: from the end, or for a closed loop the corner, with the lowest
    /// coordinates. A position along a curve then means the same place
    /// whichever part of it was tapped.
    static func settled(_ points: [SIMD3<Double>]) -> [SIMD3<Double>] {
        func isBefore(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Bool {
            let i = EdgeTopology.weldKey(SIMD3<Float>(a)), j = EdgeTopology.weldKey(SIMD3<Float>(b))
            return (i.x, i.y, i.z) < (j.x, j.y, j.z)
        }
        guard let first = points.first, let last = points.last, points.count > 1 else { return points }
        guard points.count > 3,
              EdgeTopology.weldKey(SIMD3<Float>(first)) == EdgeTopology.weldKey(SIMD3<Float>(last)) else {
            return isBefore(last, first) ? points.reversed() : points
        }
        let loop = Array(points.dropLast())
        guard let start = loop.indices.min(by: { isBefore(loop[$0], loop[$1]) }) else { return points }
        var turned = Array(loop[start...] + loop[..<start])
        if isBefore(turned[turned.count - 1], turned[1]) {
            turned = [turned[0]] + turned.dropFirst().reversed()
        }
        return turned + [turned[0]]
    }
}
